"""Resource envelopes for the corpus builder's entire process tree.

The default requires a delegated cgroup v2 subtree and kernel-enforced limits.
The explicit watchdog mode samples an owned process tree and is best effort.
Neither mode changes limits on an existing, possibly shared cgroup.
"""
import os
from pathlib import Path
import ctypes
import fcntl
import json
import math
import resource
import signal
import stat
import subprocess
import sys
import time
import uuid

from build_disk_limits import BUILD_DISK_RESERVE_BYTES

CGROUP_ROOT = Path('/sys/fs/cgroup')
SUPERVISOR_CHILD_RESERVE = 256 * 1024**2
MAX_BUILD_MEMORY = 8 * 1024**3
MAX_BUILD_PIDS = 256
CHILD_CGROUP = 'WIKIDICT_BUILD_CHILD_CGROUP'
PIDS_PARENT_RESERVE = 16
WATCHDOG_TOKEN = 'WIKIDICT_BUILD_WATCHDOG_TOKEN'
WATCHDOG_PARENT_PID = 'WIKIDICT_BUILD_WATCHDOG_PARENT_PID'
WATCHDOG_PROOF_FD = 'WIKIDICT_BUILD_WATCHDOG_PROOF_FD'
WATCHDOG_DEADLINE_MONOTONIC = 'WIKIDICT_BUILD_DEADLINE_MONOTONIC'
WATCHDOG_WALL_SECONDS = 2 * 60 * 60
MAX_WATCHDOG_WALL_SECONDS = 7 * 24 * 60 * 60
WATCHDOG_POLL_SECONDS = 0.2
# Full PSS walks are slower than ownership/task checks; this is a sampling policy, not a hard cap.
WATCHDOG_PSS_SECONDS = 1.0
# Same allowance as the independent guardian; never extends build admission.
WATCHDOG_GUARDIAN_CLEANUP_SECONDS = 30.0
_verified_watchdog_pid = None


class ContainmentUnavailable(RuntimeError):
    pass


def _number(path):
    value = path.read_text().strip()
    if value == 'max':
        return None
    result = int(value)
    if result < 0:
        raise ValueError(f'Negative cgroup limit: {path}')
    return result


def _self_cgroup(root=CGROUP_ROOT):
    lines = Path('/proc/self/cgroup').read_text().splitlines()
    paths = [line[3:] for line in lines if line.startswith('0::')]
    if len(paths) != 1 or not paths[0].startswith('/') or '..' in Path(paths[0]).parts:
        raise ContainmentUnavailable('Cannot identify current cgroup v2')
    relative = paths[0].lstrip('/')
    candidate = root / relative
    if (candidate / 'cgroup.procs').is_file():
        return candidate
    # A cgroup namespace may mount the current cgroup as its root.
    if (root / 'cgroup.procs').is_file() and paths[0] == '/':
        return root
    raise ContainmentUnavailable('Current cgroup is not visible in the cgroup v2 mount')


def _limits(parent, affinity_cpus, root=None, current=None):
    if root is None:
        root = parent
    if parent != root and root not in parent.parents:
        raise ContainmentUnavailable('Current cgroup is outside the mounted hierarchy')
    if current is None:
        current = parent
    if current != parent and parent not in current.parents:
        raise ContainmentUnavailable('Supervisor cgroup is outside the delegated subtree')
    required = {'cpu', 'memory', 'pids'}
    enabled = set((parent / 'cgroup.subtree_control').read_text().split())
    if not required <= enabled:
        raise ContainmentUnavailable('A delegated cgroup with cpu, memory and pids controllers is required')
    memory_limit = MAX_BUILD_MEMORY
    effective_cpus = affinity_cpus
    pids_headroom = MAX_BUILD_PIDS
    # A sibling build group will not inherit limits on the supervisor's leaf.
    # Use those limits as additional admission caps rather than escaping them.
    ancestor = current
    while True:
        # The actual cgroup v2 hierarchy root has no controller limit files.
        # A namespace can instead expose a limited subtree as its mount root.
        if ancestor == root and root.stat().st_ino == 1 and not (root / 'cgroup.type').exists():
            break
        memory_parent = _number(ancestor / 'memory.max')
        if memory_parent is not None:
            memory_limit = min(memory_limit, memory_parent)
        cpu_tokens = (ancestor / 'cpu.max').read_text().split()
        if len(cpu_tokens) != 2:
            raise ContainmentUnavailable('Cannot determine ancestor cgroup CPU quota')
        quota, period = cpu_tokens
        period = int(period)
        if period <= 0:
            raise ContainmentUnavailable('Cannot determine effective CPU capacity')
        if quota != 'max':
            effective_cpus = min(effective_cpus, int(quota) / period)
        pids_parent = _number(ancestor / 'pids.max')
        pids_used = int((ancestor / 'pids.current').read_text())
        if pids_parent is not None:
            pids_headroom = min(pids_headroom, pids_parent - pids_used - PIDS_PARENT_RESERVE)
        if ancestor == root:
            break
        ancestor = ancestor.parent
    if memory_limit < 1536 * 1024**2 + SUPERVISOR_CHILD_RESERVE:
        raise ContainmentUnavailable('Insufficient inherited memory cap for a contained build')
    if affinity_cpus < 1:
        raise ContainmentUnavailable('Cannot determine effective CPU capacity')
    cpu_quota = int(effective_cpus * 0.75 * 100000)
    if cpu_quota < 25000:
        raise ContainmentUnavailable('Insufficient CPU quota for a contained build')
    pids_limit = pids_headroom
    if pids_limit < 32:
        raise ContainmentUnavailable('Insufficient process slots for a contained build')
    if not (parent / 'cgroup.procs').is_file():
        raise ContainmentUnavailable('Current cgroup does not expose cgroup.procs')
    return {'memory.max': str(memory_limit), 'memory.swap.max': '0',
            'cpu.max': f'{cpu_quota} 100000', 'pids.max': str(pids_limit),
            'memory.oom.group': '1'}


def _delegated_parent(current, root):
    """Find an already-enabled writable ancestor; the supervisor stays in its leaf."""
    if current != root and root not in current.parents:
        raise ContainmentUnavailable('Current cgroup is outside the mounted hierarchy')
    required = {'cpu', 'memory', 'pids'}
    ancestor = current
    while True:
        if required <= set((ancestor / 'cgroup.subtree_control').read_text().split()) \
                and os.access(ancestor, os.W_OK):
            return ancestor
        if ancestor == root:
            break
        ancestor = ancestor.parent
    raise ContainmentUnavailable('A writable delegated cgroup with cpu, memory and pids controllers is required')


def _cleanup(group):
    events = dict(line.split() for line in (group / 'cgroup.events').read_text().splitlines())
    if events.get('populated') == '1':
        (group / 'cgroup.kill').write_text('1')
    for _ in range(40):
        if (group / 'cgroup.events').read_text().find('populated 0') >= 0:
            group.rmdir()
            return
        time.sleep(0.05)
    raise ContainmentUnavailable(f'Private build cgroup did not empty: {group}')


def _interrupt(signum, _frame):
    raise KeyboardInterrupt(f'Build supervisor interrupted by signal {signum}')


def child_memory_limit_bytes():
    """Return the verified child's aggregate memory cap, or None outside it."""
    marker = os.environ.get(CHILD_CGROUP)
    if not marker:
        return None
    return _number(Path(marker) / 'memory.max')


def supervise(*, root=CGROUP_ROOT, argv=None, affinity_cpus=None):
    """Return the child status under hard cgroup limits.

    argv contains arguments for sys.executable, as in supervise_watchdog().
    """
    try:
        current = _self_cgroup(root)
        parent = _delegated_parent(current, root)
        if affinity_cpus is None:
            affinity_cpus = len(os.sched_getaffinity(0))
        limits = _limits(parent, affinity_cpus, root, current)
        group = parent / ('wikidict-build-' + uuid.uuid4().hex)
        group.mkdir(mode=0o700)
        status = None
        child = None
        old_int = old_term = None
        try:
            for name, value in limits.items():
                (group / name).write_text(value)
            if not os.access(group / 'cgroup.procs', os.W_OK) or not os.access(group / 'cgroup.kill', os.W_OK):
                raise ContainmentUnavailable('Delegated cgroup cannot join or reap its build children')
            env = os.environ.copy()
            env[CHILD_CGROUP] = str(group)
            command = [sys.executable, *(sys.argv if argv is None else argv)]

            def enter_cgroup():
                # Runs in the child before exec: every Zig and xz descendant inherits it.
                (group / 'cgroup.procs').write_text(str(os.getpid()))

            old_int = signal.signal(signal.SIGINT, _interrupt)
            old_term = signal.signal(signal.SIGTERM, _interrupt)
            child = subprocess.Popen(command, env=env, preexec_fn=enter_cgroup)
            status = child.wait()
        finally:
            if old_int is not None:
                signal.signal(signal.SIGINT, signal.SIG_IGN)
            if old_term is not None:
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
            try:
                _cleanup(group)
                if child is not None and status is None:
                    child.wait(timeout=2)
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                raise ContainmentUnavailable(f'Could not reap private build cgroup (child exit status {status}): {error}') from error
            finally:
                if old_int is not None:
                    signal.signal(signal.SIGINT, old_int)
                if old_term is not None:
                    signal.signal(signal.SIGTERM, old_term)
        return status
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise ContainmentUnavailable(f'Cannot enforce build process-tree limits: {error}') from error


_verified_watchdog_physical_limit = None

def watchdog_physical_memory_limit_bytes():
    if not inside_watchdog() or _verified_watchdog_physical_limit is None:
        raise ContainmentUnavailable('Unlimited affinity admission requires an authenticated physical watchdog budget')
    return _verified_watchdog_physical_limit

def inside_watchdog():
    """Validate a one-use parent proof and the child's private session."""
    global _verified_watchdog_pid, _verified_watchdog_physical_limit
    if _verified_watchdog_pid == os.getpid():
        return True
    values = [os.environ.get(name) for name in
              (WATCHDOG_TOKEN, WATCHDOG_PARENT_PID, WATCHDOG_PROOF_FD)]
    if not any(values):
        return False
    if not all(values):
        raise ContainmentUnavailable('Incomplete watchdog child proof')
    fd = None
    try:
        token, parent, proof_fd = values
        fd = int(proof_fd)
        if not token or len(token) != 32 or os.getppid() != int(parent):
            raise ContainmentUnavailable('Invalid watchdog parent proof')
        if os.getsid(0) != os.getpid() or os.getpgrp() != os.getpid():
            raise ContainmentUnavailable('Watchdog child is outside its private session')
        proof = os.read(fd, 64)
        _verified_watchdog_physical_limit = None
        if proof != token.encode('ascii'):
            pieces = proof.split(b':')
            if len(pieces) != 3 or pieces[0] != token.encode('ascii') or pieces[2] != b'unlimited':
                raise ContainmentUnavailable('Invalid watchdog child proof')
            physical_limit = int(pieces[1])
            if not 0 < physical_limit <= MAX_BUILD_MEMORY:
                raise ContainmentUnavailable('Invalid watchdog physical budget proof')
            _verified_watchdog_physical_limit = physical_limit
        _verified_watchdog_pid = os.getpid()
        return True
    except (OSError, ValueError, UnicodeError) as error:
        raise ContainmentUnavailable(f'Cannot verify watchdog child: {error}') from error
    finally:
        if fd is not None:
            try: os.close(fd)
            except OSError: pass


def _process_table():
    """Read process identity, parent, session, thread count, and RSS without ps."""
    table = {}
    page_bytes = os.sysconf('SC_PAGE_SIZE')
    for entry in os.scandir('/proc'):
        if not entry.name.isdigit():
            continue
        try:
            # The parenthesized command name is an opaque byte string. Only
            # the following ASCII fields through rss are needed for custody.
            with open(entry.path + '/stat', 'rb', buffering=0) as status:
                raw = status.read()
            fields = raw[raw.rfind(b')') + 2:].split(None, 22)
            table[int(entry.name)] = {
                'state': fields[0].decode('ascii'), 'ppid': int(fields[1]), 'pgrp': int(fields[2]),
                'session': int(fields[3]), 'nice': int(fields[16]), 'threads': int(fields[17]),
                'start': int(fields[19]), 'vsize': int(fields[20]),
                'rss': int(fields[21]) * page_bytes,
            }
        except (FileNotFoundError, ProcessLookupError):
            continue
        except (OSError, ValueError, IndexError) as error:
            raise ContainmentUnavailable(f'Cannot inspect process {entry.name}: {error}') from error
    return table


def _thread_accounting(pid):
    """A leader may lose its mm while live threads still have the group mm."""
    try:
        tasks = Path('/proc', str(pid), 'task').iterdir()
        for task in tasks:
            if task.name == str(pid):
                continue
            try:
                lines = (task / 'smaps_rollup').read_text().splitlines()
                pss_kib = next(int(line.split()[1]) for line in lines if line.startswith('Pss:'))
                status = (task / 'status').read_text().splitlines()
                threads = next(int(line.split()[1]) for line in status if line.startswith('Threads:'))
                return pss_kib, threads
            except (FileNotFoundError, ProcessLookupError):
                continue
    except (FileNotFoundError, ProcessLookupError):
        return None
    except (OSError, ValueError, StopIteration) as error:
        raise ContainmentUnavailable(f'Cannot inspect threads of owned process {pid}: {error}') from error
    return None


def _live_mm_siblings(pid):
    """After task smaps vanish, distinguish exit from a live unmeasured mm."""
    try:
        with os.scandir(Path('/proc', str(pid), 'task')) as tasks:
            for task in tasks:
                if not task.name.isdigit() or task.name == str(pid):
                    continue
                try:
                    raw = Path(task.path, 'stat').read_text()
                    fields = raw[raw.rfind(')') + 2:].split()
                    if fields[0] not in ('Z', 'X', 'x') and int(fields[20]) > 0:
                        return True
                except (FileNotFoundError, ProcessLookupError):
                    continue
    except (FileNotFoundError, ProcessLookupError):
        return None
    except (OSError, ValueError, IndexError) as error:
        raise ContainmentUnavailable(f'Cannot inspect live threads of process {pid}: {error}') from error
    return False


def _owned_census(child_pid, child_start, known, supervisor_pid, preexisting=frozenset()):
    table = _process_table()
    root = table.get(child_pid)
    if root is not None and root['start'] != child_start:
        raise ContainmentUnavailable('Watchdog child PID was reused')
    owned = {pid for pid, start in known.items()
             if pid in table and table[pid]['start'] == start}
    if root is not None:
        owned.add(child_pid)
    # Session members remain identifiable after their parent exits. Parent
    # links find descendants that changed process group or created a session.
    changed = True
    while changed:
        before = len(owned)
        owned.update(pid for pid, info in table.items()
                     if info['start'] >= child_start and
                     (info['session'] == child_pid or
                      info['ppid'] in owned or
                      (info['ppid'] == supervisor_pid and
                       (pid, info['start']) not in preexisting)))
        changed = len(owned) != before
    for pid in owned:
        known[pid] = table[pid]['start']
    return table, owned


def _owned_sample(child_pid, child_start, known, supervisor_pid, preexisting=frozenset(), *, _census=None):
    table, owned = (_owned_census(child_pid, child_start, known, supervisor_pid, preexisting)
                    if _census is None else _census)
    pss = rss = tasks = 0
    live = {}
    for pid in owned:
        info = table[pid]
        if info['state'] == 'Z' and info['threads'] <= 1:
            continue
        accounting = 'smaps_rollup'
        try:
            lines = Path('/proc', str(pid), 'smaps_rollup').read_text().splitlines()
            pss_kib = next(int(line.split()[1]) for line in lines if line.startswith('Pss:'))
            status = Path('/proc', str(pid), 'status').read_text().splitlines()
            threads = next(int(line.split()[1]) for line in status if line.startswith('Threads:'))
        except (FileNotFoundError, ProcessLookupError):
            # A leader's mm can vanish before the whole thread group exits.
            alternate = _thread_accounting(pid)
            if alternate is not None:
                pss_kib, threads = alternate
                accounting = 'thread_smaps_rollup'
            else:
                fresh = _process_table().get(pid)
                if fresh is None or fresh['start'] != info['start']:
                    continue
                if fresh['state'] == 'Z' and fresh['threads'] <= 1:
                    continue
                if fresh['vsize'] == 0:
                    if fresh['threads'] <= 1:
                        continue
                    live_mm = _live_mm_siblings(pid)
                    if live_mm is None:
                        latest = _process_table().get(pid)
                        if latest is None or latest['start'] != info['start'] or (
                                latest['state'] == 'Z' and latest['threads'] <= 1):
                            continue
                    if live_mm is not False:
                        raise ContainmentUnavailable(f'Cannot measure live threads of process {pid}')
                    # All visible sibling tasks have released their mm. Keep
                    # charging the earlier RSS and thread count while stat
                    # catches up with their exit.
                    pss_kib = (max(info['rss'], fresh['rss']) + 1023) // 1024
                    threads = fresh['threads']
                    pss += pss_kib * 1024
                    rss += info['rss']
                    tasks += threads
                    live[pid] = dict(info, pss_bytes=pss_kib * 1024,
                                     measured_tasks=threads,
                                     accounting='released_mm_approximate_rss_fallback')
                    continue
                # ENOENT during exit/exec may persist beyond one sample. Keep
                # the existing approximate proc-stat RSS fallback until smaps
                # returns; asynchronous RSS accounting is not a guaranteed bound.
                pss_kib = (fresh['rss'] + 1023) // 1024
                threads = fresh['threads']
                accounting = 'approximate_rss_fallback'
        except (OSError, ValueError, StopIteration) as error:
            raise ContainmentUnavailable(f'Cannot measure owned process {pid}: {error}') from error
        pss += pss_kib * 1024
        rss += info['rss']
        tasks += threads
        live[pid] = dict(info, pss_bytes=pss_kib * 1024,
                         measured_tasks=threads, accounting=accounting)
    return {'pss_bytes': pss, 'rss_bytes': rss, 'tasks': tasks, 'live': live}


def _signal_owned(known, sig):
    """Pin each owned PID before signalling so reuse cannot hit another job."""
    for pid, start in tuple(known.items()):
        if pid == os.getpid():
            continue
        try:
            pidfd = os.pidfd_open(pid)
        except ProcessLookupError:
            continue
        try:
            raw = Path('/proc', str(pid), 'stat').read_text()
            fields = raw[raw.rfind(')') + 2:].split()
            if int(fields[19]) == start:
                signal.pidfd_send_signal(pidfd, sig)
        except (FileNotFoundError, ProcessLookupError):
            pass
        finally:
            os.close(pidfd)


def _guardian_child_start(path, child_pid, supervisor_pid, supervisor_start, guardian_pid):
    """Recover the private child's birth from the guardian's pre-exec ACK."""
    try:
        record = json.loads(path.read_text())
        expected = {'root_pid': child_pid, 'supervisor_pid': supervisor_pid,
                    'supervisor_start': supervisor_start, 'guardian_pid': guardian_pid}
        if not isinstance(record, dict) or any(
                type(record.get(key)) is not int or record[key] != value
                for key, value in expected.items()):
            raise ValueError('Guardian identity does not match this invocation')
        start = record.get('root_start')
        if (type(start) is not int or start < supervisor_start or start <= 0 or
                child_pid in (supervisor_pid, guardian_pid) or
                record.get('status') not in ('observing', 'cleanup', 'disarmed',
                                             'owned_session_gone', 'cleanup_incomplete')):
            raise ValueError('Guardian did not verify a private child session')
        return start
    except (OSError, ValueError, TypeError) as error:
        raise ContainmentUnavailable(f'Cannot recover watchdog child identity: {error}') from error


def _write_watchdog_report(path, report):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + '.part')
    with temporary.open('w') as output:
        json.dump(report, output, sort_keys=True)
        output.write('\n')
        output.flush()
        os.fsync(output.fileno())
    temporary.replace(path)


def _monitor_usage(pid, start):
    """PSS/tasks for one live controller process, with exact PID identity."""
    try:
        raw = Path('/proc', str(pid), 'stat').read_text()
        fields = raw[raw.rfind(')') + 2:].split()
        if int(fields[19]) != start or fields[0] in ('Z', 'X'):
            raise ContainmentUnavailable(f'Build monitor {pid} exited or changed identity')
        values = {}
        for line in Path('/proc', str(pid), 'smaps_rollup').read_text().splitlines():
            key, _, rest = line.partition(':')
            if key in ('Pss', 'Rss'):
                values[key] = int(rest.split()[0]) * 1024
        status = Path('/proc', str(pid), 'status').read_text().splitlines()
        threads = next(int(line.split()[1]) for line in status if line.startswith('Threads:'))
        if not {'Pss', 'Rss'} <= values.keys() or threads < 1:
            raise ValueError('Missing monitor accounting fields')
        return {'pss_bytes': values['Pss'], 'rss_bytes': values['Rss'], 'tasks': threads}
    except (OSError, ValueError, IndexError, StopIteration) as error:
        raise ContainmentUnavailable(f'Cannot measure build monitor {pid}: {error}') from error


def _monitor_identity(pid, start):
    """Cheap current identity/tasks; RSS is informational, never a PSS bound."""
    try:
        raw = Path('/proc', str(pid), 'stat').read_text()
        fields = raw[raw.rfind(')') + 2:].split()
        if int(fields[19]) != start or fields[0] in ('Z', 'X'):
            raise ContainmentUnavailable(f'Build monitor {pid} exited or changed identity')
        threads = int(fields[17])
        if threads < 1:
            raise ValueError('Missing monitor task count')
        return dict(tasks=threads, rss_bytes=int(fields[21]) * os.sysconf('SC_PAGE_SIZE'))
    except (OSError, ValueError, IndexError) as error:
        raise ContainmentUnavailable(f'Cannot inspect build monitor {pid}: {error}') from error


class _WatchdogAccounting:
    """Keep fast custody checks separate from explicitly slower PSS sampling."""
    def __init__(self, child_pid, child_start, known, supervisor_pid, supervisor_start,
                 guardian_pid, guardian_start, preexisting):
        self.child_pid, self.child_start = child_pid, child_start
        self.known, self.preexisting = known, preexisting
        self.supervisor_pid, self.supervisor_start = supervisor_pid, supervisor_start
        self.guardian_pid, self.guardian_start = guardian_pid, guardian_start
        self.memory = None
        self.memory_identities = frozenset()
        self.sample_started = self.sample_finished = None
        self.samples = 0
        self.trigger = None
        self.tasks = self.rss_bytes = 0

    def poll(self):
        census = _owned_census(self.child_pid, self.child_start, self.known,
                               self.supervisor_pid, self.preexisting)
        table, owned = census
        live = {pid: table[pid] for pid in owned
                if not (table[pid]['state'] == 'Z' and table[pid]['threads'] <= 1)}
        if any(info['threads'] < 1 for info in live.values()):
            raise ContainmentUnavailable('Invalid owned task count')
        identities = frozenset((pid, info['start']) for pid, info in live.items())
        supervisor = _monitor_identity(self.supervisor_pid, self.supervisor_start)
        guardian = _monitor_identity(self.guardian_pid, self.guardian_start)
        self.tasks = sum(info['threads'] for info in live.values()) + supervisor['tasks'] + guardian['tasks']
        self.rss_bytes = sum(info['rss'] for info in live.values()) + supervisor['rss_bytes'] + guardian['rss_bytes']
        now = time.monotonic()
        initial = self.memory is None
        added = bool(identities - self.memory_identities)
        due = initial or added or now - self.sample_started >= WATCHDOG_PSS_SECONDS
        if due:
            self.trigger = 'initial' if initial else 'new_owned_identity' if added else 'interval'
            sample = _owned_sample(self.child_pid, self.child_start, self.known,
                                   self.supervisor_pid, self.preexisting, _census=census)
            supervisor_usage = _monitor_usage(self.supervisor_pid, self.supervisor_start)
            guardian_usage = _monitor_usage(self.guardian_pid, self.guardian_start)
            self.memory = sample, supervisor_usage, guardian_usage
            self.sample_started, self.sample_finished = now, time.monotonic()
            self.memory_identities = identities
            self.samples += 1
            # PSS collection can observe more tasks than the preceding census.
            self.tasks = max(self.tasks, sample['tasks'] + supervisor_usage['tasks'] + guardian_usage['tasks'])
        return self.memory

    def age(self):
        return 0.0 if self.sample_finished is None else max(0.0, time.monotonic() - self.sample_finished)

    def delay(self):
        if self.sample_started is None:
            return 0.0
        return min(WATCHDOG_POLL_SECONDS,
                   max(0.0, self.sample_started + WATCHDOG_PSS_SECONDS - time.monotonic()))


class _DiskFloorReached(ContainmentUnavailable):
    pass


def _watchdog_disk_roots(paths):
    """Resolve existing output ancestors once and sample each filesystem once."""
    roots = {}
    for value in paths:
        path = Path(value).resolve()
        while True:
            try:
                info = path.stat()
                break
            except FileNotFoundError:
                if path == path.parent:
                    raise ContainmentUnavailable(f'No existing disk monitor root for {value}')
                path = path.parent
        if not stat.S_ISDIR(info.st_mode):
            raise ContainmentUnavailable(f'Disk monitor root is not a directory: {path}')
        roots.setdefault(info.st_dev, {'path': str(path), 'device': info.st_dev})
    if not roots:
        raise ContainmentUnavailable('At least one disk monitor path is required')
    return list(roots.values())


def _check_watchdog_disk_floor(report):
    """Best effort only: concurrent writers can consume space between samples."""
    for record in report['disk_space']:
        path = Path(record['path'])
        try:
            info = path.stat()
            if info.st_dev != record['device'] or not stat.S_ISDIR(info.st_mode):
                raise ContainmentUnavailable(f'Disk monitor filesystem changed: {path}')
            usage = os.statvfs(path)
            if usage.f_frsize <= 0:
                raise ContainmentUnavailable(f'Invalid filesystem block size for {path}')
            available = max(0, usage.f_bavail) * usage.f_frsize
        except OSError as error:
            raise ContainmentUnavailable(f'Cannot measure free disk space at {path}: {error}') from error
        record['available_bytes'] = available
        record['minimum_available_bytes'] = min(record.get('minimum_available_bytes', available), available)
        if available < report['disk_floor_bytes']:
            raise _DiskFloorReached(
                f'Free disk space below build reserve at {path}: '
                f'{available} bytes available, {report["disk_floor_bytes"]} bytes required')




def _backed_swap_free_bytes():
    """Count only active swap on verified non-virtual block devices.

    Swap files and unknown/virtual backing (including zram) are conservative
    exclusions; their capacity must not be counted twice as available RAM.
    """
    available = 0
    for line in Path('/proc/swaps').read_text().splitlines()[1:]:
        fields = line.split()
        if len(fields) != 5 or fields[1] != 'partition':
            continue
        size, used = int(fields[2]), int(fields[3])
        if not 0 <= used <= size:
            raise ValueError('Invalid swap device accounting')
        try:
            try:
                info = Path(fields[0]).stat()
            except FileNotFoundError:
                # A container may hide /dev nodes while exposing the host's
                # active swap and sysfs. Cross-check both kernel sysfs indexes.
                device = Path('/sys/class/block', Path(fields[0]).name)
                backing = device.resolve(strict=True)
                major, minor = map(int, (device / 'dev').read_text().strip().split(':'))
                if Path('/sys/dev/block', f'{major}:{minor}').resolve(strict=True) != backing:
                    continue
            else:
                if not stat.S_ISBLK(info.st_mode):
                    continue
                backing = Path('/sys/dev/block', f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}').resolve(strict=True)
            if 'virtual' in backing.parts or not backing.is_dir():
                continue
        except OSError:
            continue
        available += (size - used) * 1024
    return available


def sample_host_memory():
    """Observe RAM/swap/PSI without changing admission or process ownership."""
    memory = {}
    for line in Path('/proc/meminfo').read_text().splitlines():
        key, value = line.split(':', 1)
        fields = value.split()
        if key in ('MemTotal', 'MemAvailable', 'SwapTotal', 'SwapFree'):
            if len(fields) != 2 or fields[1] != 'kB':
                raise ValueError('Unexpected host memory units')
            memory[key] = int(fields[0]) * 1024
    try:
        pressure_text = Path('/proc/pressure/memory').read_text()
    except OSError:
        # Some kernels and containers do not expose this advisory telemetry.
        psi_some = psi_full = None
    else:
        pressure = {}
        for line in pressure_text.splitlines():
            fields = line.split()
            pressure[fields[0]] = dict(x.split('=', 1) for x in fields[1:])
        psi_some = float(pressure['some']['avg10'])
        psi_full = float(pressure['full']['avg10'])
    backed_swap = min(memory['SwapFree'], _backed_swap_free_bytes())
    return dict(mem_total_bytes=memory['MemTotal'],
                mem_available_bytes=memory['MemAvailable'],
                swap_total_bytes=memory['SwapTotal'], swap_free_bytes=memory['SwapFree'],
                backed_swap_free_bytes=backed_swap,
                psi_some_avg10=psi_some, psi_full_avg10=psi_full, observed_unix=time.time())


class HostMemoryObservation:
    """Explicit RAM/backed-swap admission; runtime pressure is diagnostic only."""
    def __init__(self, policy, sampler=sample_host_memory):
        # The caller binds the complete reviewed receipt policy; no global hook.
        self.policy = dict(policy)
        if (type(policy['admission_mem_available_bytes']) is not int or
                policy['admission_mem_available_bytes'] <= 0 or
                policy['admission_pressure_advisory'] is not True or
                policy['runtime_termination_enabled'] is not False or
                type(policy['swap_counted_as_ram_headroom']) is not bool or
                policy['poll_seconds'] != WATCHDOG_POLL_SECONDS):
            raise ValueError('Invalid host observation policy')
        self.sampler = sampler

    def sample(self):
        value = self.sampler()
        self.validate_sample(value)
        return value

    @staticmethod
    def validate_sample(value):
        for key in ('mem_total_bytes', 'mem_available_bytes', 'swap_total_bytes', 'swap_free_bytes'):
            if type(value[key]) is not int or value[key] < 0:
                raise ValueError('Invalid host memory sample: ' + key)
        if not 0 < value['mem_total_bytes'] or value['mem_available_bytes'] > value['mem_total_bytes']:
            raise ValueError('Invalid available host memory')
        if value['swap_free_bytes'] > value['swap_total_bytes']:
            raise ValueError('Invalid available swap')
        backed = value.get('backed_swap_free_bytes', 0)
        if type(backed) is not int or not 0 <= backed <= value['swap_free_bytes']:
            raise ValueError('Invalid backed swap headroom')
        psi = (value['psi_some_avg10'], value['psi_full_avg10'])
        if psi != (None, None) and any(type(avg10) not in (int, float) or not 0 <= avg10 <= 100
                                      for avg10 in psi):
            raise ValueError('Invalid memory pressure sample')

    def admission_reason(self, sample):
        self.validate_sample(sample)
        available = sample['mem_available_bytes']
        if self.policy['swap_counted_as_ram_headroom']:
            available += sample.get('backed_swap_free_bytes', 0)
        if available < self.policy['admission_mem_available_bytes']:
            return 'host_ram_admission_reserve'
        return None

    def __call__(self, report):
        state = report.setdefault('host_pressure_guard', dict(policy=dict(self.policy), stopped=False))
        admission = 'child_pid' not in report
        try:
            current = self.sample()
            stop = self.admission_reason(current) if admission else None
            state.update(last_sample=current, last_check='admission' if admission else 'runtime')
            state['minimum_mem_available_bytes'] = min(state.get('minimum_mem_available_bytes', current['mem_available_bytes']), current['mem_available_bytes'])
            full_avg10 = current['psi_full_avg10']
            if full_avg10 is not None:
                state['maximum_full_psi_avg10'] = max(state.get('maximum_full_psi_avg10', full_avg10), full_avg10)
        except (OSError, ValueError, KeyError, IndexError, TypeError, OverflowError) as error:
            state.update(observation_error=str(error), last_check='admission' if admission else 'runtime')
            if admission:
                state.update(stopped=True, stop_reason='host_pressure_observation_failed')
                raise ContainmentUnavailable('Host pressure observation failed: ' + str(error)) from error
            return
        if stop:
            state.update(stopped=True, stop_reason=stop)
            raise ContainmentUnavailable('Host pressure safety stop: ' + stop)


def _check_watchdog_observation(report, host_observation=None):
    # Disk failures precede host telemetry at admission and during execution.
    _check_watchdog_disk_floor(report)
    if host_observation is not None:
        host_observation(report)


class AdmissionRefused(ContainmentUnavailable):
    def __init__(self, reason, sample=None):
        super().__init__(reason)
        self.reason, self.sample = reason, sample


def wait_for_build_admission(*, deadline_unix, locks, host_observation,
                             final_guard, record_refusal, once=False, poll_seconds=60):
    """Return held lock FDs and fresh sample; caller owns release after admission.

    record_refusal receives (reason, sample); it owns durable numbering/writes.
    No child, guardian, monitor, retry owner or source policy is created here.
    """
    if (type(deadline_unix) not in (int, float) or not math.isfinite(deadline_unix) or
            type(poll_seconds) not in (int, float) or not math.isfinite(poll_seconds) or
            poll_seconds <= 0 or type(once) is not bool or not locks):
        raise ValueError('Invalid finite admission parameters')
    while time.time() < deadline_unix:
        sample = host_observation.sample()
        reason = host_observation.admission_reason(sample)
        fds = []
        admitted = False
        try:
            if reason is None:
                for lock in locks:
                    fd = os.open(lock['path'], os.O_RDWR | os.O_NOFOLLOW)
                    fds.append(fd)
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        reason = 'shared_resource_owner'
                        break
                    info = os.fstat(fd)
                    if (info.st_dev, info.st_ino) != (lock['dev'], lock['ino']):
                        raise ContainmentUnavailable('Admission lock identity changed')
                if reason is None:
                    final_guard()
                    sample = host_observation.sample()
                    reason = host_observation.admission_reason(sample)
                    if reason is None:
                        if time.time() >= deadline_unix:
                            raise AdmissionRefused('deadline-before-admission', sample)
                        admitted = True
                        return fds, sample
        finally:
            if not admitted:
                for fd in fds:
                    os.close(fd)
        record_refusal(reason, sample)
        if once:
            raise AdmissionRefused(reason, sample)
        time.sleep(min(poll_seconds, max(0, deadline_unix - time.time())))
    raise AdmissionRefused('deadline-before-admission')


def _watchdog_cpu_set(max_cpus, available):
    if type(max_cpus) is not int or not 1 <= max_cpus <= 8:
        raise ContainmentUnavailable('Invalid watchdog CPU limit')
    available = sorted(available)
    if not available:
        raise ContainmentUnavailable('No available CPUs for watchdog child')
    # Use separate physical cores first. CPU numbers often interleave SMT
    # siblings, so taking the lowest IDs can halve effective core capacity.
    first, siblings, seen = [], [], set()
    try:
        for cpu in available:
            topology = Path(f'/sys/devices/system/cpu/cpu{cpu}/topology')
            package = int((topology / 'physical_package_id').read_text().strip())
            core = int((topology / 'core_id').read_text().strip())
            if package < 0 or core < 0:
                raise ValueError('Invalid CPU topology')
            identity = (package, core)
            (siblings if identity in seen else first).append(cpu)
            seen.add(identity)
        available = first + siblings
    except (OSError, ValueError):
        # Missing/partial topology data must not expand the affinity mask.
        pass
    # Reserve four logical CPUs when available.
    slots = min(max_cpus, len(available)) if max_cpus <= 4 else min(max_cpus, max(1, len(available) - 4))
    return available[:slots]


def watchdog_open_files_limit(requested, inherited_hard):
    """Validate a finite request and never raise the inherited hard limit."""
    if type(requested) is not int or not 1 <= requested <= sys.maxsize:
        raise ContainmentUnavailable('Watchdog open-file limit must be a finite positive integer')
    effective = requested if inherited_hard == resource.RLIM_INFINITY else min(requested, inherited_hard)
    if effective <= 0:
        raise ContainmentUnavailable('Inherited open-file limit admits no descriptors')
    return effective


def _watchdog_child_nice(requested, inherited):
    """Inherit caller priority by default; explicit targets may only lower it."""
    if requested is None:
        return inherited
    if type(requested) is not int or not 0 <= requested <= 19:
        raise ContainmentUnavailable('Watchdog child nice priority must be an integer from 0 through 19')
    if requested < inherited:
        raise ContainmentUnavailable('Watchdog child nice priority cannot raise inherited priority')
    return requested


def supervise_watchdog(*, argv=None, report_path=None, wall_seconds=WATCHDOG_WALL_SECONDS,
                       memory_limit_bytes=MAX_BUILD_MEMORY, max_tasks=MAX_BUILD_PIDS, max_cpus=4,
                       address_space_limit_bytes=None, disk_paths=None,
                       disk_floor_bytes=BUILD_DISK_RESERVE_BYTES, child_nice=None,
                       host_observation=None, max_open_files=512):
    """Supervise a Python invocation with sampled resource limits.

    Pass interpreter arguments such as ['-m', 'unittest', 'test_example'].
    To run a native executable, replace the supervised Python process in place:
    ['-c', 'import os,sys; os.execv(sys.argv[1], sys.argv[1:])', absolute_executable, *arguments].
    """
    inherited_nice = os.getpriority(os.PRIO_PROCESS, 0)
    effective_open_files = watchdog_open_files_limit(
        max_open_files, resource.getrlimit(resource.RLIMIT_NOFILE)[1])
    expected_child_nice = _watchdog_child_nice(child_nice, inherited_nice)
    if type(wall_seconds) not in (int, float) or not 0 < wall_seconds <= MAX_WATCHDOG_WALL_SECONDS:
        raise ContainmentUnavailable('Invalid watchdog wall limit')
    if not 0 < memory_limit_bytes <= MAX_BUILD_MEMORY or not 0 < max_tasks <= MAX_BUILD_PIDS:
        raise ContainmentUnavailable('Invalid watchdog resource limit')
    address_space_limit_bytes = memory_limit_bytes if address_space_limit_bytes is None else address_space_limit_bytes
    unlimited_address_space = address_space_limit_bytes == 'unlimited'
    if unlimited_address_space:
        if resource.getrlimit(resource.RLIMIT_AS)[1] != resource.RLIM_INFINITY:
            raise ContainmentUnavailable('Unlimited watchdog address space requires an unlimited inherited hard limit')
    elif type(address_space_limit_bytes) is not int or not memory_limit_bytes <= address_space_limit_bytes <= MAX_BUILD_MEMORY:
        raise ContainmentUnavailable('Invalid finite watchdog address-space limit')
    if type(disk_floor_bytes) is not int or disk_floor_bytes <= 0:
        raise ContainmentUnavailable('Invalid watchdog disk reserve')
    disk_roots = _watchdog_disk_roots((Path.cwd(),) if disk_paths is None else disk_paths)
    original_affinity = os.sched_getaffinity(0)
    cpus = _watchdog_cpu_set(max_cpus, original_affinity)
    report_path = Path('.tmp/build-watchdog-report.json') if report_path is None else Path(report_path)
    token = uuid.uuid4().hex
    proof_read, proof_write = os.pipe()
    child = None
    guardian = None
    guardian_liveness_read = guardian_liveness_write = None
    guardian_identity_read = guardian_identity_write = None
    guardian_ack_read = guardian_ack_write = None
    old_int = old_term = None
    old_mask = None
    signals_masked = False
    libc = ctypes.CDLL(None, use_errno=True)
    was_subreaper = ctypes.c_int()
    subreaper_set = False
    known = {}
    preexisting = frozenset()
    child_reaped = descendants_empty = guardian_disarmed = guardian_joined = False
    started = time.monotonic()
    report = {'mode': 'watchdog', 'aggregate_limit': 'sampled best effort, not kernel hard cap',
              'memory_limit_bytes': memory_limit_bytes, 'address_space_limit_bytes': address_space_limit_bytes, 'max_tasks': max_tasks,
              'cpus': cpus, 'max_cpus': max_cpus,
              'requested_child_nice': child_nice, 'inherited_nice': inherited_nice,
              'expected_child_nice': expected_child_nice, 'child_nice': None,
              'requested_max_open_files': max_open_files, 'max_open_files': effective_open_files,
              'disk_floor_bytes': disk_floor_bytes, 'disk_space': disk_roots,
              'disk_sample_interval_seconds': WATCHDOG_POLL_SECONDS,
              'ownership_sample_interval_seconds': WATCHDOG_POLL_SECONDS,
              'pss_sample_interval_seconds': WATCHDOG_PSS_SECONDS,
              'pss_sample_age_seconds': None, 'pss_samples': 0,
              'last_pss_sample_elapsed_seconds': None, 'last_pss_sample_trigger': None,
              'memory_sampling_policy': 'periodic PSS plus immediate new-owned-identity sample; no hard cap or unchanged detection latency',
              'memory_swap_accounting': 'existing resident PSS arithmetic; swap exclusion unchanged',
              'disk_limit': 'sampled free-space reserve; expansion and concurrent writes are not bounded',
              'wall_seconds': wall_seconds, 'deadline_monotonic': started + wall_seconds, 'peak_pss_bytes': 0,
              'peak_rss_bytes': 0, 'peak_tasks': 0, 'termination_reason': 'starting',
              'cleanup_complete': False, 'runtime_started': False,
              'admission_refused': False}
    admission_observed = False
    reason = None
    try:
        # Refuse before creating a child when the reserve is already spent.
        _check_watchdog_observation(report, host_observation)
        admission_observed = True
        # The supervisor and guardian share the build's selected CPU set.
        os.sched_setaffinity(0, cpus)
        if libc.prctl(37, ctypes.byref(was_subreaper), 0, 0, 0) != 0 or \
           libc.prctl(36, 1, 0, 0, 0) != 0:
            raise ContainmentUnavailable('Cannot enable watchdog child reaping')
        subreaper_set = True
        proof = token.encode('ascii')
        if unlimited_address_space:
            proof += b':' + str(memory_limit_bytes).encode('ascii') + b':unlimited'
        os.write(proof_write, proof)
        os.close(proof_write)
        proof_write = None
        env = os.environ.copy()
        env.update({WATCHDOG_TOKEN: token, WATCHDOG_PARENT_PID: str(os.getpid()),
                    WATCHDOG_PROOF_FD: str(proof_read),
                    WATCHDOG_DEADLINE_MONOTONIC: str(started + wall_seconds)})
        guardian_liveness_read, guardian_liveness_write = os.pipe()
        guardian_identity_read, guardian_identity_write = os.pipe()
        guardian_ack_read, guardian_ack_write = os.pipe()
        guardian_report = report_path.with_name(report_path.stem + '-guardian.json')
        guardian_log = report_path.with_name(report_path.stem + '-guardian.log')
        report_path.parent.mkdir(parents=True, exist_ok=True)
        guardian_script = Path(__file__).with_name('build_watchdog_guardian.py')
        if not guardian_script.is_file() or not hasattr(os, 'pidfd_open') or \
                not hasattr(signal, 'pidfd_send_signal'):
            raise ContainmentUnavailable('Independent watchdog guardian is unavailable')
        supervisor_stat = Path('/proc/self/stat').read_text()
        supervisor_start = int(supervisor_stat[supervisor_stat.rfind(')') + 2:].split()[19])
        guardian_cpu = cpus[-1]
        guardian_python = ['-B']
        if sys._xoptions.get('wikidict_prepared_source') == '1':
            if not (sys.flags.isolated and sys.flags.no_site and isinstance(sys.pycache_prefix, str)):
                raise ContainmentUnavailable('Prepared guardian requires isolated startup and bound bytecode prefix')
            # Keep its explicitly bound script-directory helper import, while
            # suppressing environment/user/system site startup before that import.
            guardian_python = ['-E', '-s', '-S', '-B', '-X', 'pycache_prefix=' + sys.pycache_prefix]
        guardian_command = [sys.executable, *guardian_python, str(guardian_script),
                            '--supervisor-pid', str(os.getpid()),
                            '--supervisor-start', str(supervisor_start),
                            '--liveness-fd', str(guardian_liveness_read),
                            '--identity-fd', str(guardian_identity_read),
                            '--identity-ack-fd', str(guardian_ack_write),
                            '--wall-seconds', str(max(1, math.ceil(wall_seconds))),
                            '--observer-cpu', str(guardian_cpu),
                            '--report', str(guardian_report)]
        with guardian_log.open('ab', buffering=0) as output:
            guardian = subprocess.Popen(
                guardian_command, stdin=subprocess.DEVNULL, stdout=output,
                stderr=subprocess.STDOUT, start_new_session=True,
                pass_fds=(guardian_liveness_read, guardian_identity_read,
                          guardian_ack_write))
        os.close(guardian_liveness_read)
        guardian_liveness_read = None
        os.close(guardian_identity_read)
        guardian_identity_read = None
        os.close(guardian_ack_write)
        guardian_ack_write = None
        guardian_info = _process_table().get(guardian.pid)
        if guardian_info is None or guardian.poll() is not None:
            raise ContainmentUnavailable('Independent watchdog guardian did not start')
        report['guardian_pid'] = guardian.pid
        report['guardian_start_time_ticks'] = guardian_info['start']
        report['guardian_report'] = str(guardian_report)
        report['guardian_cpu'] = guardian_cpu
        preexisting = frozenset((pid, info['start']) for pid, info in _process_table().items()
                                if info['ppid'] == os.getpid())
        def child_setup():
            signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
            # The guardian receives identity before exec; the child cannot
            # begin native work before its private session is known.
            if libc.prctl(1, signal.SIGKILL, 0, 0, 0) != 0:
                os._exit(125)
            if os.getppid() != int(env[WATCHDOG_PARENT_PID]):
                os._exit(125)
            os.sched_setaffinity(0, cpus)
            inherited = os.getpriority(os.PRIO_PROCESS, 0)
            target_nice = _watchdog_child_nice(child_nice, inherited)
            adjustment = target_nice - inherited
            if os.nice(adjustment) != target_nice:
                os._exit(125)
            def bound_rlimit(name, requested):
                inherited_hard = resource.getrlimit(name)[1]
                bounded = requested if inherited_hard == resource.RLIM_INFINITY else min(requested, inherited_hard)
                resource.setrlimit(name, (bounded, bounded))
            if unlimited_address_space:
                resource.setrlimit(resource.RLIMIT_AS, (resource.RLIM_INFINITY, resource.RLIM_INFINITY))
            else:
                bound_rlimit(resource.RLIMIT_AS, address_space_limit_bytes)
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
            bound_rlimit(resource.RLIMIT_NOFILE, max_open_files)
            cpu_limit = max(1, min(MAX_WATCHDOG_WALL_SECONDS, int(wall_seconds)))
            bound_rlimit(resource.RLIMIT_CPU, cpu_limit)
            child_stat = Path('/proc/self/stat').read_text()
            child_start = int(child_stat[child_stat.rfind(')') + 2:].split()[19])
            os.write(guardian_identity_write, f'{os.getpid()} {child_start}\n'.encode())
            os.close(guardian_identity_write)
            if os.read(guardian_ack_read, 1) != b'1':
                os._exit(125)
            os.close(guardian_ack_read)
        command = [sys.executable, *(sys.argv if argv is None else argv)]
        old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
        signals_masked = True
        old_int = signal.signal(signal.SIGINT, _interrupt)
        old_term = signal.signal(signal.SIGTERM, _interrupt)
        if guardian.poll() is not None:
            raise ContainmentUnavailable('Independent watchdog guardian exited before build launch')
        child = subprocess.Popen(command, env=env,
                                 pass_fds=(proof_read, guardian_identity_write,
                                           guardian_ack_read),
                                 start_new_session=True, preexec_fn=child_setup)
        report['runtime_started'] = True
        os.close(guardian_identity_write)
        guardian_identity_write = None
        os.close(guardian_ack_read)
        guardian_ack_read = None
        signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
        signals_masked = False
        report['child_pid'] = child.pid
        os.close(proof_read)
        proof_read = None
        first = _process_table().get(child.pid)
        if first is None:
            raise ContainmentUnavailable('Cannot identify watchdog child')
        child_start = first['start']
        report['child_start_time_ticks'] = child_start
        report['child_nice'] = first['nice']
        known[child.pid] = child_start
        last_report = 0.0
        accounting = _WatchdogAccounting(child.pid, child_start, known, os.getpid(), supervisor_start,
                                         guardian.pid, guardian_info['start'], preexisting)
        while True:
            if guardian.poll() is not None:
                reason = 'guardian_lost'
                report['error'] = f'Independent guardian exited {guardian.returncode}'
                break
            try:
                sample, supervisor_usage, guardian_usage = accounting.poll()
            except ContainmentUnavailable:
                if guardian.poll() is not None:
                    reason = 'guardian_lost'
                    report['error'] = f'Independent guardian exited {guardian.returncode}'
                    break
                raise
            overhead_pss = supervisor_usage['pss_bytes'] + guardian_usage['pss_bytes']
            overhead_rss = supervisor_usage['rss_bytes'] + guardian_usage['rss_bytes']
            overhead_tasks = supervisor_usage['tasks'] + guardian_usage['tasks']
            aggregate_pss = sample['pss_bytes'] + overhead_pss
            aggregate_rss = sample['rss_bytes'] + overhead_rss
            aggregate_tasks = sample['tasks'] + overhead_tasks
            elapsed = time.monotonic() - started
            report['peak_child_pss_bytes'] = max(
                report.get('peak_child_pss_bytes', 0), sample['pss_bytes'])
            report['peak_watchdog_overhead_pss_bytes'] = max(
                report.get('peak_watchdog_overhead_pss_bytes', 0), overhead_pss)
            if aggregate_pss > report['peak_pss_bytes']:
                # Retain this sequential sample, not independently peaked rows.
                # No additional /proc reads or command-line capture are needed.
                processes = [dict(role='child_tree', pid=pid,
                                  start_time_ticks=info['start'], parent_pid=info['ppid'],
                                  pss_bytes=info['pss_bytes'], rss_bytes=info['rss'],
                                  tasks=info['measured_tasks'], accounting=info['accounting'])
                             for pid, info in sorted(sample['live'].items())]
                for role, pid, birth, usage in (
                        ('supervisor', os.getpid(), supervisor_start, supervisor_usage),
                        ('guardian', guardian.pid, guardian_info['start'], guardian_usage)):
                    processes.append(dict(role=role, pid=pid, start_time_ticks=birth,
                                          pss_bytes=usage['pss_bytes'], rss_bytes=usage['rss_bytes'],
                                          tasks=usage['tasks'], accounting='smaps_rollup'))
                report['peak_pss_observation'] = dict(
                    sample_finished_unix=time.time(), elapsed_seconds=elapsed,
                    sequential_sample=True, pss_bytes=aggregate_pss,
                    rss_bytes=aggregate_rss, tasks=aggregate_tasks, processes=processes)
            report['peak_pss_bytes'] = max(report['peak_pss_bytes'], aggregate_pss)
            report['peak_rss_bytes'] = max(report['peak_rss_bytes'], aggregate_rss)
            report['peak_tasks'] = max(report['peak_tasks'], aggregate_tasks)
            report['elapsed_seconds'] = elapsed
            # Between PSS walks only task/RSS telemetry is refreshed. Approximate
            # RSS is never substituted for the selected PSS memory-limit test.
            aggregate_tasks = accounting.tasks
            report['peak_tasks'] = max(report['peak_tasks'], aggregate_tasks)
            report['peak_rss_bytes'] = max(report['peak_rss_bytes'], accounting.rss_bytes)
            report['pss_sample_age_seconds'] = accounting.age()
            report['pss_samples'] = accounting.samples
            report['last_pss_sample_elapsed_seconds'] = accounting.sample_finished - started
            report['last_pss_sample_trigger'] = accounting.trigger
            _check_watchdog_observation(report, host_observation)
            if aggregate_pss > memory_limit_bytes:
                reason = 'sampled_pss_limit'
            elif aggregate_tasks > max_tasks:
                reason = 'task_limit'
            elif elapsed >= wall_seconds:
                reason = 'wall_limit'
            status = child.poll()
            if status is not None:
                sample = _owned_sample(child.pid, child_start, known, os.getpid(), preexisting)
                if any(pid != child.pid for pid in sample['live']):
                    reason = reason or 'controller_exited_with_descendants'
                else:
                    reason = reason or 'child_exit'
            if elapsed - last_report >= 5 or reason:
                report['termination_reason'] = reason or 'running'
                _write_watchdog_report(report_path, report)
                last_report = elapsed
            if reason:
                break
            time.sleep(accounting.delay())
    except (OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt,
            ContainmentUnavailable) as error:
        reason = ('disk_free_floor' if isinstance(error, _DiskFloorReached) else
                  'interrupted' if isinstance(error, KeyboardInterrupt) else 'monitor_error')
        report['error'] = str(error)
        admission = report.get('host_pressure_guard', {})
        if (not admission_observed and child is None and guardian is None
                and admission.get('last_check') == 'admission'
                and admission.get('stopped') is True
                and admission.get('stop_reason') in ('host_ram_admission_reserve', 'host_pressure_observation_failed')):
            report['admission_refused'] = True
            report['admission_reason'] = admission['stop_reason']
    finally:
        if old_int is not None:
            signal.signal(signal.SIGINT, signal.SIG_IGN)
        if old_term is not None:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if signals_masked:
            signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
        try:
            if child is not None:
                if reason != 'child_exit':
                    if child.pid in known:
                        try:
                            _signal_owned(known, signal.SIGTERM)
                            deadline = time.monotonic() + 1.0
                            while time.monotonic() < deadline:
                                try:
                                    if not _owned_sample(child.pid, known[child.pid], known,
                                                         os.getpid(), preexisting)['live']:
                                        break
                                except ContainmentUnavailable:
                                    break
                                time.sleep(0.05)
                        finally:
                            _signal_owned(known, signal.SIGKILL)
                    elif child.poll() is None:
                        # The guardian persists the verified PID/birth before
                        # ACKing child_setup. Never fall back to an unpinned PID.
                        child_start = _guardian_child_start(
                            guardian_report, child.pid, os.getpid(),
                            supervisor_start, guardian.pid)
                        known[child.pid] = child_start
                        report['child_start_time_ticks'] = child_start
                        report['child_identity_source'] = 'guardian_handshake'
                        _signal_owned(known, signal.SIGKILL)
                child.wait(timeout=2)
                child_reaped = type(child.returncode) is int
                # Drain adopted children before dropping subreaper ownership.
                if child.pid in known:
                    deadline = time.monotonic() + 2.0
                    while True:
                        remaining = _owned_sample(child.pid, known[child.pid], known,
                                                  os.getpid(), preexisting)['live']
                        for pid in tuple(known):
                            if pid != child.pid:
                                try: os.waitpid(pid, os.WNOHANG)
                                except ChildProcessError: pass
                        if not remaining:
                            descendants_empty = True
                            break
                        if time.monotonic() >= deadline:
                            raise ContainmentUnavailable('Owned watchdog descendants did not exit')
                        _signal_owned(known, signal.SIGKILL)
                        time.sleep(0.05)
            report['child_exit_status'] = child.returncode if child is not None else None
        except (OSError, ValueError, subprocess.SubprocessError, ContainmentUnavailable) as error:
            reason = 'cleanup_error'
            report['error'] = str(error)
        finally:
            for fd in (guardian_identity_read, guardian_identity_write,
                       guardian_ack_read, guardian_ack_write, guardian_liveness_read):
                if fd is not None:
                    try: os.close(fd)
                    except OSError: pass
            if guardian_liveness_write is not None:
                try:
                    if guardian is not None and guardian.poll() is None and \
                            reason != 'cleanup_error' and child is not None and \
                            child.poll() is not None:
                        os.write(guardian_liveness_write, b'DONE\n')
                        guardian_disarmed = True
                except OSError as error:
                    reason = 'cleanup_error'
                    report['error'] = f'Could not disarm independent guardian: {error}'
                finally:
                    os.close(guardian_liveness_write)
            if guardian is not None:
                try:
                    # A normal disarm includes an owned-tree scan and durable
                    # report I/O. Give it the guardian's existing cleanup
                    # allowance, capped by this invocation's original wall.
                    cleanup_deadline = min(
                        time.monotonic() + WATCHDOG_GUARDIAN_CLEANUP_SECONDS,
                        started + wall_seconds + WATCHDOG_GUARDIAN_CLEANUP_SECONDS)
                    guardian.wait(timeout=max(0.0, cleanup_deadline - time.monotonic()))
                    report['guardian_exit_status'] = guardian.returncode
                    guardian_joined = guardian.returncode == 0
                    if guardian.returncode != 0:
                        if reason != 'guardian_lost':
                            reason = 'cleanup_error'
                        report['guardian_error'] = f'Independent guardian exited {guardian.returncode}'
                except subprocess.TimeoutExpired:
                    reason = 'cleanup_error'
                    report['error'] = 'Independent guardian did not finish cleanup'
            for fd in (proof_read, proof_write):
                if fd is not None:
                    try: os.close(fd)
                    except OSError: pass
            if subreaper_set:
                libc.prctl(36, was_subreaper.value, 0, 0, 0)
            os.sched_setaffinity(0, original_affinity)
            if old_int is not None:
                signal.signal(signal.SIGINT, old_int)
            if old_term is not None:
                signal.signal(signal.SIGTERM, old_term)
            report['elapsed_seconds'] = time.monotonic() - started
            report['termination_reason'] = reason or 'monitor_error'
            report['runtime_started'] = child is not None
            report['cleanup_scope'] = ('watchdog_owned_processes' if child is not None or guardian is not None
                                       else 'no_child_or_guardian_launched')
            # Legacy closure remains false without the child/guardian join. The
            # no-launch scope does not certify the outer owner's process closure.
            # Operational failure is independent of the exact owned-tree join.
            report['cleanup_complete'] = (child_reaped and descendants_empty
                                          and guardian_disarmed and guardian_joined)
            _write_watchdog_report(report_path, report)
    if reason != 'child_exit':
        if report['admission_refused']:
            raise ContainmentUnavailable(
                f"Watchdog admission refused: {report['admission_reason']}; "
                f'runtime_started=false; see {report_path}')
        raise ContainmentUnavailable(f'Watchdog stopped build: {reason}; see {report_path}')
    return child.returncode


def inside_envelope(root=CGROUP_ROOT):
    """Check the re-executed builder is in its private, bounded cgroup."""
    marker = os.environ.get(CHILD_CGROUP)
    if not marker:
        return False
    try:
        current = _self_cgroup(root)
        if not current.samefile(marker) or not current.name.startswith('wikidict-build-'):
            raise ContainmentUnavailable('Build child did not enter its private cgroup')
        for name in ('memory.max', 'memory.swap.max', 'pids.max'):
            value = _number(current / name)
            if value is None or (name == 'memory.swap.max' and value != 0):
                raise ContainmentUnavailable(f'Build cgroup has no safe {name} limit')
            if name == 'memory.max' and not 0 < value <= MAX_BUILD_MEMORY:
                raise ContainmentUnavailable('Build memory cap exceeds the supported maximum')
            if name == 'pids.max' and not 0 < value <= MAX_BUILD_PIDS:
                raise ContainmentUnavailable('Build process cap exceeds the supported maximum')
        cpu = (current / 'cpu.max').read_text().split()
        if len(cpu) != 2 or cpu[0] == 'max' or int(cpu[0]) <= 0 or int(cpu[1]) <= 0:
            raise ContainmentUnavailable('Build cgroup has no CPU quota')
        if int(cpu[0]) / int(cpu[1]) > len(os.sched_getaffinity(0)) * 0.75:
            raise ContainmentUnavailable('Build CPU quota exceeds the supported maximum')
    except (OSError, ValueError) as error:
        raise ContainmentUnavailable(f'Cannot verify build cgroup: {error}') from error
    return True
