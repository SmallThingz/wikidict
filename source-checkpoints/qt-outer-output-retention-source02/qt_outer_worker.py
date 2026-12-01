"""Qt three-fix outer worker. SOURCE_ONLY_UNRUN; no automatic entry point.

run_worker is called only by Parent's separately admitted private worker.
It never admits, downloads, acquires shared locks, writes durable receipts or
claims qualification. Its returned evidence is in RAM. The outer controller
owns guard enforcement, namespace construction, retention and terminal exit.
Missing concrete gate operands refuse before provisioning or command launch.
"""
import ctypes
import hashlib
import json
import math
import os
import select
import signal
import stat
import subprocess
import sys
import time
import types
import xml.etree.ElementTree as ET

MIB = 1024 * 1024
ROSTER_PIN = (17186, "bc2f2d94a8b00d013390f66605a665bedd877e214ee24c170c25ccbe3a72e6c0")
DESIGN_PIN = (17680, "0ca6324efc54719c0bc83ce542c29835b0b116fcf30ff7a91e0bc913b168bf4c")
ORIGINAL_ROSTER_PIN = (17132, "362391050b04121ae79474d5c4a0842ba7684dfd50d0227e1f0b269513649cf4")
PROVISION_CLOSURE_PIN = (10142, "537e720f63678c2ac2e87619726a4b9c9f269ada76c8ab805f6507d694a623d2")
MODULE_PINS = {
    "build_disk_limits": (15580, "162ea16f3de25d4309260f7fd3be775fd2a63b74634bedd5aa4e41367ab47347"),
    "build_resource_limits": (66948, "7e5f28987eb31ab030eed0eff1c89012fcb88ab12b0741457849dc2a82e1f5a4"),
    "qt_provision": (37742, "0eaa4ee06ea3fd20bb1241b3a7ee9b1cb636a29c940bbc1d3acfaba6d97838bd"),
    "qt_owned_maps": (18590, "90cb84558160be02a3ff3c7199c9030a6f65847435619ef6bbe7565f03c1bedd"),
}
IDS = (
    "configure", "selected-build-command-census", "build",
    "compiler-dependency-census", "heading-build", "heading-controls",
    "cell-paint-controls", "three-fix-mainwindow-controls",
)
GRAPH_KEYS = (
    "cmake-cache", "compile-commands", "selected-build-commands",
    "compiler-dependencies", "heading-dependencies",
)
RUNTIMES = IDS[-3:]
PROFILE = {
    "cpu": 1, "parallel_jobs": 1, "pss": 4831838208,
    "address_space": 8589934592, "tmpfs": 536870912,
    "prep_ram": 67108864, "host_reserve": 536870912,
    "required_memory": 5972688896, "tasks": 96,
    "queue_seconds": 3600, "work_seconds": 1800, "closing_seconds": 30,
    "max_total_seconds": 5430, "disk_floor": 536870912,
    "peer_allowance": 16777216, "durable_root_cap": 4194304,
    "evidence_cap": 2097152, "metadata_diagnostics_source_binding_cap": 2097152,
    "required_disk": 557842432, "durable_elf": False,
}


class Refused(RuntimeError):
    pass


class WorkerFailure(RuntimeError):
    def __init__(self, primary, report, evidence, retained):
        super().__init__("Qt worker refused; inspect primary and report")
        self.primary, self.report = primary, report
        self.evidence, self.retained = evidence, retained


def need(value, message):
    if not value:
        raise Refused(message)


def sig(data):
    return (len(data), hashlib.sha256(data).hexdigest())


def pin_shape(value, maximum):
    need(isinstance(value, (list, tuple)) and len(value) == 2 and
         type(value[0]) is int and 0 <= value[0] <= maximum and
         type(value[1]) is str and len(value[1]) == 64 and
         all(c in "0123456789abcdef" for c in value[1]), "pin shape")
    return tuple(value)


def ident(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns, info.st_nlink)


def path_ok(path):
    need(type(path) is str and path.startswith("/") and len(path.encode()) <= 4096 and
         "\0" not in path and "\n" not in path and
         all(p and p not in (".", "..") for p in path.split("/")[1:]), "absolute path")
    return path


def relative(path):
    need(type(path) is str and path and not path.startswith("/") and
         "\0" not in path and "\n" not in path and
         all(p and p not in (".", "..") for p in path.split("/")), "relative path")
    return path


def exact_json(raw, pin, maximum):
    need(type(raw) is bytes and sig(raw) == pin_shape(pin, maximum), "JSON source pin")
    def unique(pairs):
        result = {}
        for key, value in pairs:
            need(key not in result, "duplicate JSON key")
            result[key] = value
        return result
    return json.loads(raw, object_pairs_hook=unique,
                      parse_constant=lambda value: (_ for _ in ()).throw(Refused("JSON constant")))


class State:
    def __init__(self, root, floor_fd, work, hard_close):
        self.root, self.ram, self.floor_fd = root, root + "/ram", floor_fd
        self.work, self.hard_close = work, hard_close
        self.closing = False
        self.close_end = None
        self.first = None
        self.errors, self.commands, self.evidence = [], [], {}
        self.evidence_bytes = 0
        self.attempted = 0
        self.returned = 0
        self.unclosed = []
        self.artifacts = {}
        self.module_names = []

    def error(self, error, phase):
        if self.first is None:
            self.first = error
        if len(self.errors) < 64:
            self.errors.append({"phase": phase, "type": type(error).__name__})
        if self.first is not error:
            try:
                self.first.add_note("Qt worker " + phase + ": " + type(error).__name__)
            except BaseException:
                pass

    def close_phase(self):
        if not self.closing:
            self.closing = True
            try:
                self.close_end = min(self.hard_close, time.monotonic() + 30)
            except BaseException as error:
                self.error(error, "closing_entry")
                self.close_end = None
        return self.close_end

    def remaining(self, end):
        try:
            return max(0.0, end - time.monotonic()) if end is not None else 0.0
        except BaseException as error:
            self.error(error, "cleanup_clock")
            return 0.0

    def check(self):
        end = self.close_end if self.closing else self.work
        need(end is not None and time.monotonic() < end, "worker deadline")
        fs = os.fstatvfs(self.floor_fd)
        need(fs.f_frsize > 0 and fs.f_bavail * fs.f_frsize >= PROFILE["required_disk"],
             "worker floor plus frozen allowances")

    def close_fd(self, fd, phase):
        if fd is not None:
            try:
                os.close(fd)
            except BaseException as error:
                self.error(error, phase)

    def retain(self, key, raw):
        need(type(raw) is bytes and key not in self.evidence, "evidence key/type")
        need(self.evidence_bytes + len(raw) <= PROFILE["evidence_cap"], "complete evidence cap")
        self.evidence[key] = raw
        self.evidence_bytes += len(raw)
        return sig(raw)


def read_file(state, path, expected=None, maximum=32*MIB, with_identity=False):
    path_ok(path)
    if expected is not None:
        expected = pin_shape(expected, maximum)
    state.check()
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    first, result = None, None
    try:
        before = os.fstat(fd)
        need(stat.S_ISREG(before.st_mode) and 0 <= before.st_size <= maximum, "file type/size")
        if expected is not None:
            need(before.st_size == expected[0], "file expected size")
        parts, total = [], 0
        while True:
            state.check()
            data = os.read(fd, min(65536, before.st_size + 1 - total))
            state.check()
            if not data:
                break
            total += len(data)
            need(total <= before.st_size, "file grew")
            parts.append(data)
        result = b"".join(parts)
        need(len(result) == before.st_size and ident(os.fstat(fd)) == ident(before) and
             ident(os.stat(path, follow_symlinks=False)) == ident(before), "file changed")
        if expected is not None:
            need(sig(result) == expected, "file content pin")
    except BaseException as error:
        first = error
        state.error(error, "read_primary")
    try:
        os.close(fd)
    except BaseException as error:
        if first is None:
            first = error
        else:
            state.error(error, "read_fd_close")
    if first is not None:
        raise first
    return (result, ident(before)) if with_identity else result


def loaded_modules(state, sources):
    need(set(sources) == set(MODULE_PINS), "exact component source roles")
    modules = {}
    for name, expected in MODULE_PINS.items():
        need(name not in sys.modules, "component name already loaded")
        raw = sources[name]
        need(type(raw) is bytes and sig(raw) == expected, "component source pin")
        module = types.ModuleType(name)
        module.__file__ = state.root + "/source-inputs/" + name + ".py"
        sys.modules[name] = module
        state.module_names.append(name)
        exec(compile(raw, module.__file__, "exec", dont_inherit=True, optimize=0),
             module.__dict__)
        modules[name] = module
    return modules


def expand(value, tokens):
    for key in sorted(tokens, key=len, reverse=True):
        value = value.replace(key, tokens[key])
    need("@" not in value and "\0" not in value, "unexpanded command token")
    return value


def normalized(raw, tokens):
    # The detached gate pins use this byte-for-byte transformation, not a
    # permissive parser that discards flags, paths, commands or dependencies.
    value = raw
    for key, path in sorted(tokens.items(), key=lambda item: len(item[1]), reverse=True):
        value = value.replace(path.encode(), key.encode())
    return value


def gate_preflight(state, gates, roster, design, source_paths, tokens):
    need(gates.get("schema") == "ohm.qt.outer-worker.concrete-gates.v1", "gate schema")
    need(gates.get("unresolved") == [], "unresolved gate operands")
    need(gates.get("root") == state.root and gates.get("profile") == PROFILE,
         "root/frozen profile binding")
    need(tuple(gates.get("roster_pin", ())) == ROSTER_PIN and
         tuple(gates.get("design_pin", ())) == DESIGN_PIN, "gate source binding")
    need(set(gates.get("graph_pins", {})) == set(GRAPH_KEYS), "complete generated graph gates")
    for value in gates["graph_pins"].values():
        pin_shape(value, PROFILE["evidence_cap"])
    external = gates.get("external_files")
    need(isinstance(external, dict) and 1 <= len(external) <= 32768, "external closure")
    for path, row in external.items():
        path_ok(path)
        need(set(row) == {"resolved", "pin"}, "external row shape")
        path_ok(row["resolved"])
        pin_shape(row["pin"], 128*MIB)
    need(set(gates.get("required_maps", {})) == set(RUNTIMES), "runtime required-map roles")
    for values in gates["required_maps"].values():
        need(isinstance(values, list) and 1 <= len(values) <= 64 and
             len(set(values)) == len(values), "required-map bounds")
        for value in values:
            path_ok(expand(value, tokens))
    need(set(source_paths) == set(roster["files"]) and roster["count"] == 123 and
         len(roster["files"]) == 123 and roster["logical_bytes"] == 43957097,
         "exact corrected source roster")
    for name, source in source_paths.items():
        relative(name)
        path_ok(source)
    for overlay in roster["overlays"]:
        relative(overlay["path"])
        if overlay["kind"] == "checkpoint_file":
            need(source_paths[overlay["path"]] == overlay["source_path"], "checkpoint input route")
    need([command["id"] for command in design["commands"]] == list(IDS), "exact command sequence")
    need(tuple(design["source_roster_pin"]) == ORIGINAL_ROSTER_PIN and
         design["profile"] == PROFILE, "immutable design predecessor")
    # This implementation explicitly binds the separately corrected roster.
    # An unrelated design/roster cannot be relabelled through caller metadata.
    for command in design["commands"]:
        argv = [expand(value, tokens) for value in command["argv"]]
        if not argv[0].startswith(state.ram + "/"):
            need(argv[0] in external, "unbound direct tool")
    qtbase = "/workspace/wikidict/.tmp/parent-qt-local01/qt-build/qtbase/"
    required_main = {
        expand("@BUILD@/src/dict-qt-tests", tokens), expand("@FFI@", tokens),
        *(qtbase + "lib/libQt6" + name + ".so.6.12.0"
          for name in ("Core", "Gui", "Widgets", "Test")),
        qtbase + "plugins/platforms/libqoffscreen.so",
    }
    need(required_main <= {expand(path, tokens) for path in gates["required_maps"][RUNTIMES[-1]]},
         "MainWindow Qt/FFI/offscreen minimum map roster")
    need(required_main - {expand("@BUILD@/src/dict-qt-tests", tokens), expand("@FFI@", tokens)}
         <= set(gates.get("runtime_file_paths", [])), "MainWindow library rows missing")
    need(set(gates.get("runtime_file_paths", [])) <= set(external) and
         len(gates["runtime_file_paths"]) > 0, "runtime loader closure paths")
    need(isinstance(gates.get("heading_result"), dict) and
         gates["heading_result"].get("passed") is True and
         gates["heading_result"].get("whole_client") is False and
         type(gates["heading_result"].get("checks")) is int and
         gates["heading_result"]["checks"] > 0, "exact heading outcome operand")
    need(isinstance(gates.get("paint_result"), dict) and
         gates["paint_result"].get("passed") is True and
         gates["paint_result"].get("native_tables") == 3 and
         gates["paint_result"].get("flow_tables") == 3 and
         gates["paint_result"].get("pixel_reflows") == 9 and
         gates["paint_result"].get("whole_grant") is False, "exact paint outcome operand")


def external_check(state, gates):
    result = {}
    for alias, row in gates["external_files"].items():
        state.check()
        need(os.path.realpath(alias) == row["resolved"], "external alias resolution")
        raw, before = read_file(state, row["resolved"], row["pin"], 128*MIB, with_identity=True)
        del raw
        need(os.statvfs(row["resolved"]).f_flag & os.ST_RDONLY, "external input not read-only")
        need(ident(os.stat(alias)) == before, "external alias inode")
        result[alias] = (row["resolved"], before, tuple(row["pin"]))
    return result


def external_recheck(state, bound):
    for alias, (resolved, before, pin) in bound.items():
        state.check()
        need(os.path.realpath(alias) == resolved and
             ident(os.stat(resolved, follow_symlinks=False)) == before and
             ident(os.stat(alias)) == before and
             os.statvfs(resolved).f_flag & os.ST_RDONLY, "external closure changed")


def make_dirs(state):
    for rel in ("source", "build", "tmp", "home", "config", "cache", "data", "runtime", "runs"):
        os.mkdir(state.ram + "/" + rel, 0o700)
    for group in ("heading", "paint", "mainwindow"):
        base = state.ram + "/runs/" + group
        os.mkdir(base, 0o700)
        for leaf in ("config", "cache", "data", "runtime"):
            os.mkdir(base + "/" + leaf, 0o700)


def stage_sources(state, roster, source_paths):
    target = state.ram + "/source"
    total = 0
    for name, expected in roster["files"].items():
        state.check()
        raw = read_file(state, source_paths[name], expected)
        total += len(raw)
        need(total <= PROFILE["prep_ram"], "source staging cap")
        dest = target + "/" + relative(name)
        os.makedirs(os.path.dirname(dest), mode=0o700, exist_ok=True)
        fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o400)
        first = None
        try:
            view = memoryview(raw)
            while view:
                state.check()
                count = os.write(fd, view[:65536])
                need(count > 0, "staged write stalled")
                view = view[count:]
            os.fsync(fd)
        except BaseException as error:
            first = error
            state.error(error, "source_write_primary")
        try:
            os.close(fd)
        except BaseException as error:
            state.error(error, "source_writer_close")
            if first is None:
                first = error
        if first is not None:
            raise first
        read_file(state, dest, expected)
    need(total == roster["logical_bytes"], "complete source bytes")
    allocated = 0
    for folder, dirs, files in os.walk(target, topdown=False, followlinks=False):
        state.check()
        for name in files:
            info = os.lstat(folder + "/" + name)
            need(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "staged source custody")
            allocated += info.st_blocks * 512
        info = os.lstat(folder)
        need(stat.S_ISDIR(info.st_mode), "staged directory")
        allocated += info.st_blocks * 512
        os.chmod(folder, 0o500)
    need(allocated <= PROFILE["prep_ram"], "source allocation cap")


def source_recheck(state, roster, source_paths):
    for name, pin in roster["files"].items():
        read_file(state, state.ram + "/source/" + name, pin)
        read_file(state, source_paths[name], pin)


def artifact(state, path):
    raw, before = read_file(state, path, maximum=128*MIB, with_identity=True)
    need(before[6] == 1 and before[2] & 0o111 and raw[:4] == b"\x7fELF",
         "private compiled ELF")
    state.artifacts[path] = (sig(raw), before)
    return state.artifacts[path]


def graph_gate(state, gates, tokens, name, raw):
    state.retain(name, raw)
    need(sig(normalized(raw, tokens)) == tuple(gates["graph_pins"][name]),
         "unreviewed generated graph/dependency bytes: " + name)


def birth(process, limits):
    row = limits._process_table().get(process.pid)
    need(row is not None and row["ppid"] == os.getpid() and
         type(row["start"]) is int and row["start"] > 0, "returned child birth unavailable")
    return row["start"]


def census(process, start, known, preexisting, limits):
    table, owned = limits._owned_census(process.pid, start, known, os.getpid(), preexisting)
    return {pid: table[pid] for pid in owned if pid != process.pid}


def drain_adopted(state, members):
    for pid in members:
        try:
            os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            pass
        except BaseException as error:
            state.error(error, "descendant_reap")


def finish_process(state, process, start, known, preexisting, limits, end, failed):
    """Never close Prepared while a returned handle/tree remains unresolved."""
    if process is None:
        return True
    tree_empty, returned = False, False
    try:
        if start is not None:
            census(process, start, known, preexisting, limits)
    except BaseException as error:
        state.error(error, "cleanup_census")
    if failed:
        try:
            limits._signal_owned(known, signal.SIGTERM)
        except BaseException as error:
            state.error(error, "cleanup_term")
        try:
            process.wait(timeout=min(0.25, state.remaining(end)))
        except subprocess.TimeoutExpired:
            pass
        except BaseException as error:
            state.error(error, "cleanup_term_wait")
    try:
        if process.poll() is None or failed:
            limits._signal_owned(known, signal.SIGKILL)
    except BaseException as error:
        state.error(error, "cleanup_kill")
    try:
        process.wait(timeout=state.remaining(end))
        returned = type(process.returncode) is int
    except BaseException as error:
        state.error(error, "cleanup_handle_wait")
    if start is not None:
        while True:
            try:
                members = census(process, start, known, preexisting, limits)
                drain_adopted(state, members)
                members = census(process, start, known, preexisting, limits)
                if not members:
                    tree_empty = True
                    break
                limits._signal_owned({pid: row["start"] for pid, row in members.items()}, signal.SIGKILL)
            except BaseException as error:
                state.error(error, "cleanup_descendants")
                break
            if state.remaining(end) <= 0:
                break
            time.sleep(min(0.02, state.remaining(end)))
    if not returned or not tree_empty:
        state.error(Refused("returned handle/tree closure unresolved"), "process_closure")
        state.unclosed.append({"process": process, "start": start, "known": dict(known)})
    return returned and tree_empty


def drain_output(state, stream, output, end):
    """Collect pending pipe bytes before close, within the current allowance.

    This helper neither closes the stream nor replaces the caller's primary.
    EOF is credited only after the final read's clock postcheck. Overflow or
    any read/clock fault leaves collected bytes for the caller to retain.
    """
    fd = stream.fileno()
    os.set_blocking(fd, False)
    while True:
        need(state.remaining(end) > 0, "output drain allowance exhausted")
        room = PROFILE["evidence_cap"] - state.evidence_bytes - len(output)
        need(room >= 0, "output drain retention overflow")
        try:
            data = os.read(fd, min(65536, room + 1))
        except InterruptedError:
            continue
        except BlockingIOError:
            remaining = state.remaining(end)
            need(remaining > 0, "output drain allowance exhausted")
            select.select([fd], [], [], min(0.02, remaining))
            continue
        if data:
            output.extend(data)
            need(state.evidence_bytes + len(output) <= PROFILE["evidence_cap"],
                 "output drain retention overflow")
        else:
            need(state.remaining(end) > 0, "final output read exceeded allowance")
            return True


def command(state, spec, tokens, env, limits, observer_api, required_maps):
    argv = [expand(value, tokens) for value in spec["argv"]]
    cwd = expand(spec["cwd"], tokens)
    process = observer = None
    exe_fd = None
    start = None
    known = {}
    preexisting = frozenset((pid, row["start"]) for pid, row in limits._process_table().items()
                           if row["ppid"] == os.getpid())
    output = bytearray()
    row = {"id": spec["id"], "invocation_intended": False, "handle_returned": False,
           "pid": None, "start": None, "exit_code": None, "tree_closed": False,
           "output_complete": False, "observer_closed": None}
    state.commands.append(row)
    state.check()
    try:
        if spec["id"] == RUNTIMES[-1]:
            exe_pin, exe_identity = state.artifacts[argv[0]]
            exe_fd = os.open(argv[0], os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
            need(ident(os.fstat(exe_fd)) == exe_identity, "MainWindow executable changed")
        state.attempted += 1
        row["invocation_intended"] = True
        process = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, close_fds=True,
            start_new_session=True, bufsize=0)
        state.returned += 1
        row.update(handle_returned=True, pid=process.pid)
        start = birth(process, limits)
        row["start"] = start
        known[process.pid] = start
        if spec["id"] == RUNTIMES[-1]:
            observer = observer_api.OwnedMapObserver(process, start, exe_fd, argv[0],
                exe_pin, required_maps, state.work)
            observer.start()
        fd = process.stdout.fileno()
        os.set_blocking(fd, False)
        eof = False
        while True:
            state.check()
            members = census(process, start, known, preexisting, limits)
            code = process.poll()
            if code is not None:
                row["exit_code"] = code
                need(not members, "controller exited with descendants")
            if eof and code is not None:
                row["output_complete"] = True
                need(code == 0, "command failed: " + spec["id"])
                break
            ready, _, _ = select.select([] if eof else [fd], [], [], min(0.02, state.work - time.monotonic()))
            if ready:
                data = os.read(fd, min(65536, PROFILE["evidence_cap"] - state.evidence_bytes - len(output) + 1))
                if data:
                    output.extend(data)
                    need(state.evidence_bytes + len(output) <= PROFILE["evidence_cap"], "command output cap")
                else:
                    eof = True
    except BaseException as error:
        state.error(error, "command:" + spec["id"])
    finally:
        # Enter once, contain clock failure, then still attempt owned cleanup.
        end = state.close_phase() if state.first is not None or spec["id"] == RUNTIMES[-1] else state.work
        try:
            row["tree_closed"] = finish_process(state, process, start, known, preexisting,
                                                limits, end, state.first is not None)
        except BaseException as error:
            state.error(error, "process_cleanup_exception")
            row["tree_closed"] = False
            if process is not None:
                state.unclosed.append({"process": process, "start": start, "known": dict(known)})
        if process is not None:
            row["exit_code"] = process.returncode
        if observer is not None:
            try:
                value = observer.finish(end, primary=state.first)
                row["observation"] = {k: v for k, v in value["observation"].items() if k != "maps"}
                state.retain(spec["id"] + ".maps", value["observation"]["maps"])
            except BaseException as error:
                state.error(error, "observer_finish")
                if observer.snapshot is not None and spec["id"] + ".maps" not in state.evidence:
                    try:
                        state.retain(spec["id"] + ".maps", observer.snapshot["maps"])
                    except BaseException as followup:
                        state.error(followup, "failed_observer_map_retention")
            row["observer_closed"] = observer.receipt
            if observer.receipt is None or not observer.receipt["observer_joined"]:
                state.unclosed.append({"observer": observer})
        if process is not None and process.stdout is not None:
            if not row["output_complete"]:
                try:
                    row["output_complete"] = drain_output(state, process.stdout, output, end)
                except BaseException as error:
                    state.error(error, "command_tail_drain")
            try:
                process.stdout.close()
            except BaseException as error:
                state.error(error, "command_pipe_close")
        state.close_fd(exe_fd, "compiled_executable_fd_close")
        try:
            # Retain all collected bytes; overflow remains explicit failure.
            available = max(0, PROFILE["evidence_cap"] - state.evidence_bytes)
            row["output_truncated"] = len(output) > available
            if row["output_truncated"]:
                state.error(Refused("command output retention incomplete"), "command_log_retention")
            row["log_pin"] = state.retain(spec["id"] + ".log", bytes(output[:available]))
        except BaseException as error:
            state.error(error, "command_log_retention")
        row["observed_descendant_identities"] = sorted((pid, tick) for pid, tick in known.items()
                                                     if process is not None and pid != process.pid)
    if state.first is not None:
        raise state.first
    return bytes(output)


def maps_gate(state, raw, executable, required, gates, bound, selected, observer_api):
    rows = observer_api.parse_maps(raw)
    files = {}
    for alias in gates["runtime_file_paths"]:
        resolved, before, expected = bound[alias]
        files[alias] = (before, expected)
        files[resolved] = (before, expected)
    for path, (expected, before) in state.artifacts.items():
        files[path] = (before, expected)
    for rel, info in selected["manifest"].items():
        path = state.ram + "/provision/" + rel
        # Prepared.consume has just rehashed every output.
        record = os.stat(path, follow_symlinks=False)
        files[path] = (ident(record), tuple(info["pin"]))
    seen = set()
    for row in rows:
        path = row["path"]
        if not path or path.startswith("["):
            need(row["inode"] == 0 and
                 (row["permissions"][2] != "x" or path == "[vdso]"), "unbound executable anonymous mapping")
            continue
        need(path in files, "mapped file outside exact loader closure")
        before, expected = files[path]
        current = os.stat(path)
        need(ident(current) == before and
             row["device"] == (os.major(current.st_dev), os.minor(current.st_dev)) and
             row["inode"] == current.st_ino, "mapped file identity")
        if expected is not None:
            read_file(state, os.path.realpath(path), expected, 128*MIB)
        seen.add(path)
    need(executable in seen and set(required) <= seen, "missing required loader maps")
    return {"all_observed_file_mappings_bound": True, "required_present": True,
            "scope": "one complete snapshot; not all lifetime loads"}


def qtest_gate(raw):
    need(b"<!DOCTYPE" not in raw and b"<!ENTITY" not in raw, "XML declarations refused")
    root = ET.fromstring(raw)
    need(root.tag == "TestCase", "QTest XML root")
    expected = ["initTestCase", "alignedFirstHeadingRemainsAnOwnedBodyBlock",
                "readerClippedTooltipOnlyParagraphKeepsOwnedText", "cleanupTestCase"]
    functions = root.findall("TestFunction")
    need([item.get("name") for item in functions] == expected, "QTest selector census")
    for item in functions:
        incidents = item.findall(".//Incident")
        need(incidents and all(value.get("type") == "pass" for value in incidents),
             "QTest skipped/failed/expected/blacklisted outcome")
    need(all(item.get("type") == "pass" for item in root.findall(".//Incident")),
         "QTest extra incident")


def json_result(raw, expected):
    lines = raw.splitlines()
    candidates = []
    for line in lines:
        if line.startswith(b"{"):
            candidates.append(json.loads(line))
    need(len(candidates) == 1 and candidates[0] == expected, "exact native result")


def run_worker(*, root, floor_fd, work_deadline, hard_close_deadline,
               roster_bytes, design_bytes, gates_bytes, gates_pin,
               module_sources, closure_bytes, input_paths, source_paths):
    """Executable callable source, inert until explicitly invoked.

    gates_pin is detached trusted input owned by Parent, not read from gates.
    No gate packet is supplied by this source candidate: current invocation
    remains blocked until actual tool/loader/graph/result operands are bound.
    """
    path_ok(root)
    need(root.startswith("/workspace/wikidict/.tmp/") and
         "/" not in root[len("/workspace/wikidict/.tmp/"):] and
         "bridge13" not in root and "bridge14" not in root, "distinct outer root")
    need(sys.flags.isolated and sys.flags.no_site and not sys.flags.optimize and
         sys.dont_write_bytecode and isinstance(sys.pycache_prefix, str) and
         sys.pycache_prefix == root + "/empty-bytecode", "worker startup discipline")
    now = time.monotonic()
    need(type(work_deadline) in (int, float) and math.isfinite(work_deadline) and
         0 < work_deadline - now <= 1800 and
         type(hard_close_deadline) in (int, float) and math.isfinite(hard_close_deadline) and
         work_deadline <= hard_close_deadline <= work_deadline + 30, "original lifecycle bounds")
    state = State(root, floor_fd, work_deadline, hard_close_deadline)
    prepared = None
    old_subreaper = ctypes.c_int()
    subreaper_set = False
    source_staged = False
    libc = None
    bound = {}
    modules = {}
    report = {}
    try:
        roster = exact_json(roster_bytes, ROSTER_PIN, 65536)
        design = exact_json(design_bytes, DESIGN_PIN, 65536)
        gates = exact_json(gates_bytes, gates_pin, 2*MIB)
        need(sig(closure_bytes) == PROVISION_CLOSURE_PIN, "CMake library closure pin")
        tokens = {
            "@ROOT@": root, "@RAM@": state.ram, "@SOURCE@": state.ram + "/source",
            "@BUILD@": state.ram + "/build", "@CMAKE@": state.ram + "/provision/cmake/usr/bin/cmake",
            "@CMAKE_SUPPORT@": state.ram + "/provision/support",
            "@FFI@": state.ram + "/provision/ffi/lib/libdictffi.so",
            "@FFI_DIR@": state.ram + "/provision/ffi/lib",
        }
        gate_preflight(state, gates, roster, design, source_paths, tokens)
        floor_info = os.fstat(floor_fd)
        need(stat.S_ISDIR(floor_info.st_mode) and
             floor_info.st_dev == os.stat("/workspace/wikidict").st_dev,
             "borrowed repository floor descriptor")
        state.check()
        for path in (root, state.ram, root + "/empty-bytecode"):
            info = os.stat(path, follow_symlinks=False)
            need(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid() and
                 stat.S_IMODE(info.st_mode) == 0o700, "private worker directory")
        need(not os.listdir(state.ram) and not os.listdir(root + "/empty-bytecode"), "fresh RAM/cache")
        fs = os.statvfs(state.ram)
        need(fs.f_blocks * fs.f_frsize == PROFILE["tmpfs"], "frozen RAM size")
        modules = loaded_modules(state, module_sources)
        provision = modules["qt_provision"]
        observer_api = modules["qt_owned_maps"]
        limits = modules["build_resource_limits"]
        ram_fd = os.open(state.ram, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            provision.require_tmpfs(ram_fd)
        finally:
            state.close_fd(ram_fd, "ram_type_fd_close")
        need(state.first is None, "RAM descriptor close failure")
        bound = external_check(state, gates)
        make_dirs(state)
        stage_sources(state, roster, source_paths)
        source_staged = True
        prepared = provision.prepare(state.ram, "provision", input_paths, floor_fd,
                                     work_deadline, closure_bytes)
        selected = prepared.consume()
        need(selected["cmake"] == tokens["@CMAKE@"] and
             selected["cmake_library_directory"] == tokens["@CMAKE_SUPPORT@"] and
             selected["ffi_library"] == tokens["@FFI@"], "exact Prepared consumer paths")
        read_file(state, selected["ffi_header"], roster["files"]["renderer/src/ffi/dict.h"])
        need(signal.getsignal(signal.SIGCHLD) == signal.SIG_DFL, "direct child wait custody")
        libc = ctypes.CDLL(None, use_errno=True)
        need(libc.prctl(37, ctypes.byref(old_subreaper), 0, 0, 0) == 0, "query child subreaper")
        need(libc.prctl(36, 1, 0, 0, 0) == 0, "enable child subreaper")
        subreaper_set = True
        for spec in design["commands"]:
            state.check()
            selected = prepared.consume()
            external_recheck(state, bound)
            for name, pin in roster["files"].items():
                read_file(state, state.ram + "/source/" + name, pin)
            env = {key: expand(value, tokens) for key, value in design["environments"][spec["env"]].items()}
            required = [expand(value, tokens) for value in gates["required_maps"].get(spec["id"], [])]
            if spec["id"] in RUNTIMES:
                exe = expand(spec["argv"][0], tokens)
                need(exe in required, "required maps omit exact native executable")
                artifact(state, exe)
            raw = command(state, spec, tokens, env, limits, observer_api, required)
            if spec["id"] == "configure":
                for label, path in (("cmake-cache", "/CMakeCache.txt"),
                                    ("compile-commands", "/compile_commands.json")):
                    graph_gate(state, gates, tokens, label,
                               read_file(state, tokens["@BUILD@"] + path, maximum=2*MIB))
            elif spec["id"] == "selected-build-command-census":
                graph_gate(state, gates, tokens, "selected-build-commands", raw)
            elif spec["id"] == "compiler-dependency-census":
                graph_gate(state, gates, tokens, "compiler-dependencies", raw)
            elif spec["id"] == "heading-build":
                graph_gate(state, gates, tokens, "heading-dependencies",
                           read_file(state, tokens["@BUILD@"] + "/heading.d", maximum=2*MIB))
            elif spec["id"] in RUNTIMES:
                if spec["id"] == RUNTIMES[-1]:
                    maps = state.evidence[spec["id"] + ".maps"]
                    xml = read_file(state, state.ram + "/runs/mainwindow/result.xml", maximum=262144)
                    state.retain("mainwindow-result.xml", xml)
                    qtest_gate(xml)
                else:
                    folder = "heading" if spec["id"] == RUNTIMES[0] else "paint"
                    maps = read_file(state, state.ram + "/runs/" + folder + "/runtime-maps.txt", maximum=262144)
                    state.retain(spec["id"] + ".maps", maps)
                    json_result(raw, gates[folder + "_result"])
                # Keep Prepared open through identity/readback acceptance.
                # consume checks outputs and borrowed path/FD identities; it
                # does not rehash borrowed archives after their initial hash.
                selected = prepared.consume()
                state.commands[-1]["maps"] = maps_gate(state, maps, exe, required, gates,
                                                       bound, selected, observer_api)
    except BaseException as error:
        state.error(error, "worker")
    finally:
        state.close_phase()
        # These attempts are independent: a failed source check cannot skip
        # Prepared/FD cleanup, and a live consumer cannot lose Prepared custody.
        if source_staged:
            try:
                source_recheck(state, roster, source_paths)
            except BaseException as error:
                state.error(error, "source_postcheck")
        try:
            external_recheck(state, bound)
        except BaseException as error:
            state.error(error, "external_postcheck")
        if prepared is not None and not state.unclosed:
            try:
                prepared.consume()
            except BaseException as error:
                state.error(error, "prepared_final_consume")
            try:
                closing_error = prepared.close(state.first)
                if closing_error is not None:
                    state.error(closing_error, "prepared_close")
            except BaseException as error:
                state.error(error, "prepared_close_exception")
        elif prepared is not None:
            state.error(Refused("Prepared retained for unresolved consumer"), "prepared_retained")
        if subreaper_set and not state.unclosed:
            try:
                need(libc.prctl(36, old_subreaper.value, 0, 0, 0) == 0, "restore subreaper")
            except BaseException as error:
                state.error(error, "subreaper_restore")
        try:
            state.check()
        except BaseException as error:
            state.error(error, "closing_postcheck")
        report = {
            "schema": "ohm.qt.outer-worker.result.v1",
            "status": "WORKER_COMPLETE_NOT_QUALIFICATION" if state.first is None else "REFUSED",
            "attempted_commands": state.attempted, "direct_handles_returned": state.returned,
            "commands": state.commands, "errors": state.errors,
            "closing_deadline": state.close_end,
            "prepared_closed": prepared.closed if prepared is not None else None,
            "unresolved_consumer_count": len(state.unclosed),
            "evidence_bytes": state.evidence_bytes,
            "evidence_pins": {key: sig(raw) for key, raw in state.evidence.items()},
            "roster_pin": ROSTER_PIN, "design_predecessor_pin": DESIGN_PIN,
            "gates_pin": gates_pin,
            "qualification": "Requires original outer exit, complete retention, full closure and release outcomes.",
        }
        try:
            need(len(json.dumps(report, sort_keys=True, separators=(",", ":")).encode()) <=
                 PROFILE["metadata_diagnostics_source_binding_cap"], "metadata cap")
        except BaseException as error:
            state.error(error, "metadata_bound")
            report["status"] = "REFUSED"
    if state.first is not None:
        retained = {"consumers": state.unclosed}
        if prepared is not None and not prepared.closed:
            retained["prepared"] = prepared
        raise WorkerFailure(state.first, report, state.evidence, retained) from state.first
    return report, state.evidence
