"""One finite synthetic owned-map observer qualification; no Qt target or real observer thread."""
import base64
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tarfile
import time
import types

ROOT = Path('/workspace/wikidict')
OUT = Path(__file__).resolve().parent
FLOOR = 536870912

def pin(b):
    return {'bytes': len(b), 'sha256': hashlib.sha256(b).hexdigest()}

def read(row, content=True, retain=False):
    p = Path(row['path'])
    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        before = os.fstat(fd)
        assert stat.S_ISREG(before.st_mode) and before.st_size == row['bytes'], str(p)
        with os.fdopen(os.dup(fd), 'rb') as f:
            digest = hashlib.file_digest(f, 'sha256').hexdigest()
            f.seek(0)
            value = f.read(row['bytes'] + 1) if content else None
        after = os.fstat(fd)
        attrs = ('st_dev', 'st_ino', 'st_size', 'st_mtime_ns', 'st_ctime_ns')
        assert all(getattr(before, x) == getattr(after, x) for x in attrs), str(p)
        assert digest == row['sha256'], str(p)
        if content: assert len(value) == row['bytes'], str(p)
        if retain:
            held = os.dup(fd)
            os.set_inheritable(held, True)
            return held
        return value
    finally:
        os.close(fd)

def save(name, value):
    b = (json.dumps(value, sort_keys=True, ensure_ascii=False) + '\n').encode()
    assert len(b) <= 131072
    p = OUT / name
    with p.open('xb') as f:
        f.write(b); f.flush(); os.fsync(f.fileno())
    assert p.read_bytes() == b

def manifest(expected):
    b = (OUT / 'manifest.json').read_bytes()
    assert hashlib.sha256(b).hexdigest() == expected
    return json.loads(b)

def verify(m):
    for row in m['sources'] + m['runtime'] + m['helpers'] + [m['runner']]:
        read(row, content=False)

def sample():
    c = Path('/sys/fs/cgroup')
    host = int(next(s.split()[1] for s in Path('/proc/meminfo').read_text().splitlines()
                    if s.startswith('MemAvailable:'))) * 1024
    maximum = (c / 'memory.max').read_text().strip()
    available = host if maximum == 'max' else min(host, int(maximum) - int((c / 'memory.current').read_text()))
    maximum_tasks = (c / 'pids.max').read_text().strip()
    fs = os.statvfs(ROOT)
    return dict(memory=available, host=host, disk=fs.f_bavail * fs.f_frsize,
                tasks=None if maximum_tasks == 'max' else int(maximum_tasks) - int((c / 'pids.current').read_text()),
                cpus=sorted(os.sched_getaffinity(0)),
                psi=Path('/proc/pressure/memory').read_text() if Path('/proc/pressure/memory').exists() else None)

def fits(s, p):
    return (s['memory'] >= p['pss'] + p['hard_ram'] + p['reserve'] and
            s['disk'] >= FLOOR + p['own_growth'] + p['peer_growth'] and
            (s['tasks'] is None or s['tasks'] >= p['tasks']) and len(s['cpus']) >= p['cpus'])

def stage(m, digest, mode):
    verify(m)
    assert mode == 'synthetic'
    fds = []
    args = ['/usr/bin/bwrap', '--die-with-parent', '--unshare-net', '--clearenv', '--ro-bind', '/', '/',
            '--bind', str(OUT), str(OUT), '--proc', '/proc', '--dev', '/dev',
            '--size', str(m['profile']['tmpfs']), '--tmpfs', str(OUT / 'ram')]
    runtime_fds = []
    for row in m['runtime']:
        fd = read(row, content=False, retain=True)
        fds.append(fd); runtime_fds.append(fd)
        args += ['--ro-bind', '/proc/self/fd/' + str(fd), row['path']]
    total = 0
    for row in m['sources']:
        b = read(row)
        total += (len(b) + 4095) // 4096 * 4096
        assert total <= m['profile']['source_cap']
        fd = os.memfd_create('qt-map-observer-control-source', os.MFD_ALLOW_SEALING)
        fds.append(fd)
        with os.fdopen(os.dup(fd), 'wb') as f:
            f.write(b); f.flush()
        os.lseek(fd, 0, 0)
        fcntl.fcntl(fd, 1033, 15)
        assert fcntl.fcntl(fd, 1034) == 15
        os.set_inheritable(fd, True)
        args += ['--perms', '0444', '--ro-bind-data', str(fd), row['target']]
    for key, value in {
        'HOME': str(OUT / 'ram'), 'TMPDIR': str(OUT / 'ram'),
        'XDG_CONFIG_HOME': str(OUT / 'ram/config'), 'XDG_CACHE_HOME': str(OUT / 'ram/cache'),
        'XDG_DATA_HOME': str(OUT / 'ram/data'), 'XDG_RUNTIME_DIR': str(OUT / 'ram/runtime'),
        'PYTHONDONTWRITEBYTECODE': '1', 'LANG': 'C.UTF-8', 'PATH': '/usr/bin:/bin',
        'MAP_OBSERVER_CONTROL_RUNTIME_FDS': json.dumps(runtime_fds),
    }.items(): args += ['--setenv', key, value]
    args += ['--chdir', str(OUT), sys.executable, '-I', '-S', '-B',
             '-X', 'pycache_prefix=' + str(OUT / 'empty-bytecode'),
             str(OUT / 'run.py'), '--inside', digest, mode]
    os.execv(args[0], args)


def inside(m, mode):
    import unittest
    assert mode == 'synthetic'
    runtime_fds = json.loads(os.environ.pop('MAP_OBSERVER_CONTROL_RUNTIME_FDS'))
    assert len(runtime_fds) == len(m['runtime']) and len(set(runtime_fds)) == len(runtime_fds)
    for fd, row in zip(runtime_fds, m['runtime']):
        assert type(fd) is int and fd > 2
        held = os.fstat(fd); mounted = os.stat(row['path'])
        assert (held.st_dev, held.st_ino) == (mounted.st_dev, mounted.st_ino)
        read(row, content=False)
    for fd in runtime_fds: os.close(fd)
    for row in m['sources']: read(dict(row, path=row['target']), content=False)
    ram = OUT / 'ram'; v = os.statvfs(ram)
    assert v.f_blocks * v.f_frsize == m['profile']['tmpfs']
    for name in ('config', 'cache', 'data', 'runtime'): (ram / name).mkdir(mode=0o700)
    modules = {}
    for role in ('api', 'controls'):
        row = next(row for row in m['sources'] if row.get('role') == role)
        module = types.ModuleType('map_observer_control_' + role)
        module.__file__ = row['target']; sys.modules[module.__name__] = module
        exec(compile(read(dict(row, path=row['target'])), row['target'], 'exec', dont_inherit=True, optimize=0), module.__dict__)
        modules[role] = module
    suite = modules['controls'].suite(modules['api'])
    def flatten(value):
        for test in value:
            if isinstance(test, unittest.TestSuite): yield from flatten(test)
            else: yield test.id().rsplit('.', 1)[-1]
    names = list(flatten(suite))
    assert names == m['selectors'] and len(names) == 18
    # The authored suite calls observer functions with scripted OS/procfs,
    # clocks and synchronous Thread/Event fakes. No real observer thread,
    # child process, filesystem fixture, Qt/FFI target or prepare() is invoked.
    log = io.StringIO()
    result = unittest.TextTestRunner(stream=log, verbosity=2).run(suite)
    text = log.getvalue(); encoded = text.encode('utf-8')
    assert len(encoded) <= 65536
    outcome = dict(mode=mode, tests_run=result.testsRun, failures=len(result.failures),
        errors=len(result.errors), skipped=len(result.skipped), expected_failures=len(result.expectedFailures),
        unexpected_successes=len(result.unexpectedSuccesses), selectors=names,
        passed=result.wasSuccessful() and result.testsRun == 18 and not result.skipped and
               not result.expectedFailures and not result.unexpectedSuccesses,
        log=text, log_pin=pin(encoded))
    save('result-' + mode + '.json', outcome)
    return 0 if outcome['passed'] else 1

def guarded(limits, m, digest, mode):
    # Keep returned Popen handles even if the provider raises during teardown.
    # The maintained provider owns normal cleanup; this is bounded exception cleanup.
    handles = []
    preexisting = frozenset((pid, value['start']) for pid, value in limits._process_table().items()
                           if value['ppid'] == os.getpid())
    original = limits.subprocess
    class ProcessObserver:
        def __getattr__(self, name):
            return getattr(original, name)
        def Popen(self, *args, **kwargs):
            process = original.Popen(*args, **kwargs)
            item = {'handle': process, 'start': None}
            handles.append(item)
            try:
                item['start'] = limits._process_table().get(process.pid, {}).get('start')
            except BaseException:
                pass
            return process
    limits.subprocess = ProcessObserver()
    failure = None; code = None; guard = {}; closure = {'handles': [], 'errors': [], 'tree_empty': False}
    # The provider's own finite wall and 30-second guardian closing allowance
    # govern this call. Do not inject the outer alarm into its finally block.
    signal.setitimer(signal.ITIMER_REAL, 0)
    try:
        code = limits.supervise_watchdog(
            argv=['-I', '-S', '-B', '-X', 'pycache_prefix=' + str(OUT / 'empty-bytecode'),
                  str(OUT / 'run.py'), '--stage', digest, mode],
            report_path=OUT / ('guard-' + mode + '.json'), wall_seconds=m['profile']['stage_seconds'],
            memory_limit_bytes=m['profile']['pss'], max_cpus=1, max_tasks=m['profile']['tasks'],
            max_open_files=m['profile']['open_files'],
            address_space_limit_bytes=m['profile']['address_space'], disk_paths=[ROOT], disk_floor_bytes=FLOOR)
    except BaseException as error:
        failure = {'type': type(error).__name__, 'message': str(error)[:2000]}
    finally:
        limits.subprocess = original
        try:
            guard = json.loads((OUT / ('guard-' + mode + '.json')).read_bytes())
        except BaseException as error:
            closure['errors'].append({'phase': 'guard_read', 'type': type(error).__name__})
        # Guardian is returned first, supervised child second. Only recorded
        # births and their verified descendants are eligible for signals.
        guardian = handles[0] if handles else None
        child = handles[1] if len(handles) == 2 else None
        if len(handles) > 2:
            closure['errors'].append({'phase': 'unexpected_handle_count'})
        known = {}
        excluded = preexisting | (frozenset({(guardian['handle'].pid, guardian['start'])}) if guardian else frozenset())
        deadline = time.monotonic() + 15
        try:
            if child is not None and child['start'] is not None:
                known[child['handle'].pid] = child['start']
                while True:
                    sample = limits._owned_sample(child['handle'].pid, child['start'], known, os.getpid(), excluded)
                    live = {pid: value['start'] for pid, value in sample['live'].items()}
                    for pid in known:
                        if pid not in (item['handle'].pid for item in handles):
                            try: os.waitpid(pid, os.WNOHANG)
                            except ChildProcessError: pass
                    if not live:
                        closure['tree_empty'] = True
                        break
                    limits._signal_owned(live, signal.SIGKILL)
                    if time.monotonic() >= deadline: raise TimeoutError('owned child closure deadline')
                    time.sleep(.05)
        except BaseException as error:
            closure['errors'].append({'phase': 'bounded_tree_closure', 'type': type(error).__name__, 'message': str(error)[:1000]})
        for item in reversed(handles):
            try:
                process = item['handle']
                if process.poll() is None:
                    if item['start'] is None: raise RuntimeError('returned process lacks verified birth')
                    limits._signal_owned({process.pid: item['start']}, signal.SIGTERM)
                    try: process.wait(timeout=min(1, max(0, deadline - time.monotonic())))
                    except subprocess.TimeoutExpired:
                        limits._signal_owned({process.pid: item['start']}, signal.SIGKILL)
                process.wait(timeout=max(0, deadline - time.monotonic()))
            except BaseException as error:
                closure['errors'].append({'phase': 'bounded_handle_closure', 'type': type(error).__name__, 'message': str(error)[:1000]})
        for item in handles:
            process = item['handle']
            closure['handles'].append({'pid': process.pid, 'start': item['start'], 'exit': process.poll()})
        closure['provider_cleanup_complete'] = guard.get('cleanup_complete') is True
        closure['returned_handles_reaped'] = all(type(item['exit']) is int for item in closure['handles'])
        closure['no_launch'] = len(handles) == 0 and not guard.get('runtime_started', False)
        closure['proved'] = closure['no_launch'] or (closure['provider_cleanup_complete'] and
            closure['returned_handles_reaped'] and closure['tree_empty'] and not closure['errors'])
        save('closure-' + mode + '.json', closure)
    return code, guard, closure, failure

def controller(m, digest):
    assert sys.flags.isolated and sys.flags.no_site and not sys.flags.optimize
    assert sys.dont_write_bytecode and sys.pycache_prefix
    assert sys._xoptions.get('wikidict_prepared_source') == '1'
    assert sys.pycache_prefix == str(OUT / 'empty-bytecode')
    assert not any((OUT / 'empty-bytecode').rglob('*'))
    assert OUT.parent == ROOT / '.tmp' and OUT.resolve() == OUT
    assert not (OUT / 'terminal.json').exists() and not (OUT / 'admission.json').exists()
    stop = time.monotonic() + m['profile']['total_seconds']
    def timeout(signum, frame):
        raise TimeoutError('original finite controller deadline')
    signal.signal(signal.SIGALRM, timeout)
    signal.setitimer(signal.ITIMER_REAL, m['profile']['total_seconds'])
    result = {'passed': False, 'stages': [], 'errors': [], 'terminal_written_under_lock': False,
              'process_closure_proved': True}
    fd = None; locked = False
    try:
        verify(m)
        lock = m['lock']; fd = os.open(lock['path'], os.O_RDONLY | os.O_NOFOLLOW)
        info = os.fstat(fd)
        assert stat.S_ISREG(info.st_mode) and [info.st_dev, info.st_ino] == lock['identity']
        queue_end = min(stop, time.monotonic() + m['profile']['queue_seconds'])
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); locked = True; break
            except BlockingIOError:
                if time.monotonic() >= queue_end:
                    raise TimeoutError('startup lock deadline; no target launched')
                time.sleep(.1)
        verify(m)
        s = sample()
        if not fits(s, m['profile']):
            save('fit-refusal.json', {'sample': s, 'profile': m['profile'], 'target_started': False})
            raise RuntimeError('fresh serialized fit refused; no target launched')
        os.sched_setaffinity(0, {s['cpus'][0]})
        save('admission.json', {'sample': s, 'profile': m['profile'], 'manifest_sha256': digest,
                                'controller_pid': os.getpid(), 'lock_held': True})
        os.environ.update(PYTHONDONTWRITEBYTECODE='1', TMPDIR=str(OUT / 'ram'))
        # Exact helper source, with no cached bytecode selected for provider imports.
        for row in m['helpers']:
            name = Path(row['path']).stem
            module = types.ModuleType(name); module.__file__ = row['path']; sys.modules[name] = module
            exec(compile(read(row), row['path'], 'exec', dont_inherit=True, optimize=0), module.__dict__)
        limits = sys.modules['build_resource_limits']
        for mode in ('synthetic',):
            assert time.monotonic() + m['profile']['stage_seconds'] + 70 < stop
            result['process_closure_proved'] = False
            code, guard, closure, failure = guarded(limits, m, digest, mode)
            result['process_closure_proved'] = closure['proved']
            assert time.monotonic() < stop, 'finite total deadline exceeded during provider closure'
            signal.setitimer(signal.ITIMER_REAL, max(.001, stop - time.monotonic()))
            item = {'mode': mode, 'guard_exit': code, 'cleanup_complete': guard.get('cleanup_complete'),
                    'child_exit_status': guard.get('child_exit_status'), 'guardian_exit_status': guard.get('guardian_exit_status'),
                    'failure': failure, 'returned_handles_reaped': closure['returned_handles_reaped']}
            result['stages'].append(item)
            assert failure is None and closure['proved'], item
            assert code == 0 and guard.get('cleanup_complete') is True and guard.get('guardian_exit_status') == 0, item
            outcome = json.loads((OUT / ('result-' + mode + '.json')).read_bytes())
            assert outcome['passed'] and outcome['tests_run'] == 18 and not outcome['skipped'], outcome
            verify(m)
            assert not any((OUT / 'ram').iterdir())
        result['passed'] = True
    except BaseException as e:
        result['errors'].append({'type': type(e).__name__, 'message': str(e)[:2000]})
        result['passed'] = False
    finally:
        # Closure and durable terminal readback are both required for clearance.
        signal.setitimer(signal.ITIMER_REAL, 0)
        result['passed'] = result['passed'] and not result['errors'] and time.monotonic() < stop
        result['terminal_written_under_lock'] = False
        release = {'unlock_attempted': False, 'unlocked': False, 'closed': False,
                   'errors': [], 'admission_clearance': False}
        if not result['process_closure_proved']:
            result['passed'] = False
            result['handoff_required'] = True
            try:
                save('handoff-required.json', {'status': 'UNRESOLVED_OWNERSHIP', 'admission_clearance': False,
                    'action': 'Parent must resolve exact owned-process closure before successor admission',
                    'physical_flock_will_close_on_exit': True, 'stages': result['stages'], 'errors': result['errors']})
            except BaseException as e:
                release['errors'].append({'phase': 'handoff', 'type': type(e).__name__})
        try:
            result['terminal_written_under_lock'] = locked
            save('terminal.json', result)
            release['admission_clearance'] = bool(locked and result['process_closure_proved'])
        except BaseException as e:
            result['passed'] = False
            result['terminal_written_under_lock'] = False
            result['handoff_required'] = True
            release['admission_clearance'] = False
            release['errors'].append({'phase': 'terminal', 'type': type(e).__name__})
        if fd is not None:
            try:
                if locked and release['admission_clearance']:
                    release['unlock_attempted'] = True
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    release['unlocked'] = True
            except BaseException as e:
                release['admission_clearance'] = False
                release['errors'].append({'phase': 'unlock', 'type': type(e).__name__})
            finally:
                try:
                    os.close(fd)
                    release['closed'] = True
                except BaseException as e:
                    release['admission_clearance'] = False
                    release['errors'].append({'phase': 'close', 'type': type(e).__name__})
        release['deadline_met'] = time.monotonic() < stop
        release['physical_lock_released'] = bool(locked and (release['closed'] or release['unlocked']))
        release['admission_clearance'] = bool(release['admission_clearance'] and
            release['closed'] and release['unlocked'] and release['deadline_met'] and not release['errors'])
        release['status'] = 'CLOSED' if release['admission_clearance'] else 'HANDOFF_REQUIRED'
        result['passed'] = bool(result['passed'] and release['admission_clearance'])
        release['passed'] = result['passed']
        try:
            save('release.json', release)
        except BaseException as e:
            result['passed'] = False
            result['handoff_required'] = True
            release.update(passed=False, admission_clearance=False, status='HANDOFF_REQUIRED')
            release['errors'].append({'phase': 'release', 'type': type(e).__name__})
        result['release'] = release
    print(json.dumps(result), flush=True)
    return 0 if result['passed'] else 1

if __name__ == '__main__':
    assert len(sys.argv) in (3, 4)
    m = manifest(sys.argv[2])
    if sys.argv[1] == '--stage': stage(m, sys.argv[2], sys.argv[3])
    elif sys.argv[1] == '--inside': raise SystemExit(inside(m, sys.argv[3]))
    else:
        assert sys.argv[1] == '--launch'
        raise SystemExit(controller(m, sys.argv[2]))
