"""Synthetic actual-function controls for qt_owned_maps.py. PREPARED_UNRUN.

suite(api) receives the authenticated component. All OS, procfs, time, Event
and Thread interfaces used by the component are scripted in memory. No thread,
process, filesystem fixture, target import or native command is started.
"""
import contextlib
import hashlib
import stat
import types
import unittest
from unittest import mock


def file_info(size, inode=77, mode=None):
    return types.SimpleNamespace(st_dev=27, st_ino=inode,
        st_mode=stat.S_IFREG | 0o500 if mode is None else mode, st_size=size,
        st_mtime_ns=3, st_ctime_ns=4, st_nlink=1, st_uid=1000)


class FakeEvent:
    def __init__(self, owner):
        self.owner, self.flag = owner, False
        self.set_error = None

    def is_set(self):
        return self.flag

    def set(self):
        if self.set_error is not None:
            raise self.set_error
        self.flag = True

    def wait(self, timeout):
        self.owner.clock += timeout
        return self.flag


class FakeThread:
    def __init__(self, owner, target, name, daemon):
        self.owner, self.target = owner, target
        self.name, self.daemon = name, daemon
        self.ident, self.alive = None, False
        self.join_calls = []
        self.join_error = None
        self.start_error = None

    def start(self):
        if self.start_error is not None:
            raise self.start_error
        self.ident, self.alive = 777, True
        try:
            # Deliberately synchronous. This invokes the actual observer body,
            # while never starting a Python or native thread.
            self.target()
        finally:
            self.alive = False

    def join(self, timeout):
        self.join_calls.append(timeout)
        if self.join_error is not None:
            raise self.join_error

    def is_alive(self):
        return self.alive


class ProcScript:
    def __init__(self, api):
        self.api, self.clock = api, 100.0
        self.pid, self.parent, self.birth = 321, 123, 500
        self.exe = "/workspace/wikidict/.tmp/map-component-unit/ram/build/src/dict-qt-tests"
        self.required = "/bound/libdictffi.so"
        self.bytes = b"\x7fELFsynthetic"
        self.pin = (len(self.bytes), hashlib.sha256(self.bytes).hexdigest())
        self.artifact = file_info(len(self.bytes))
        self.proc_exe = file_info(len(self.bytes))
        self.next_fd, self.opened, self.closed = 20, [], []
        self.fds = {9: {"role": "borrowed"}, 10: {"role": "artifact"}}
        self.closed_set = set()
        self.chunk = 16384
        self.read_calls = []
        self.maps_versions, self.stat_versions = [], []
        self.map_index, self.stat_index, self.link_index = 0, 0, 0
        self.link_versions = []
        self.close_error_roles = set()
        self.read_error = None
        self.read_error_after = 0
        self.after_read = None
        self.after_close = None
        self.event = FakeEvent(self)
        self.threads = []
        self.process = types.SimpleNamespace(pid=self.pid, returncode=0,
                                              wait=mock.Mock(return_value=0))

    def stat_body(self, pid=None, parent=None, birth=None, state=b"R"):
        fields = [b"0"] * 24
        fields[0] = state
        fields[1] = str(self.parent if parent is None else parent).encode()
        fields[19] = str(self.birth if birth is None else birth).encode()
        value = self.pid if pid is None else pid
        return str(value).encode() + b" (qt (reader)) " + b" ".join(fields) + b"\n"

    def maps_body(self, required=True, extra=False, inode=77):
        body = ("00400000-00401000 r-xp 00000000 00:1b " + str(inode) + " " +
                self.exe + "\n").encode()
        if required:
            body += ("00500000-00501000 r--p 00000000 00:1b 88 " +
                     self.required + "\n").encode()
        if extra:
            body += b"00600000-00601000 rw-p 00000000 00:00 0 [heap]\n"
        return body

    def choose(self, values, index, default):
        return default if not values else values[min(index, len(values) - 1)]

    def live(self, fd):
        if fd in self.closed_set:
            raise AssertionError("synthetic use after close")
        if fd not in self.fds:
            raise AssertionError("synthetic unknown fd")
        return self.fds[fd]

    def open(self, path, flags, dir_fd=None):
        if path == "/proc/" + str(self.pid):
            if dir_fd is not None or not flags & self.api.os.O_DIRECTORY:
                raise AssertionError("synthetic proc directory route")
            role, data = "proc", b""
        else:
            if self.live(dir_fd)["role"] != "proc":
                raise AssertionError("synthetic unanchored proc read")
            role = path
            if path == "stat":
                data = self.choose(self.stat_versions, self.stat_index, self.stat_body())
                self.stat_index += 1
            elif path == "maps":
                data = self.choose(self.maps_versions, self.map_index, self.maps_body())
                self.map_index += 1
            elif path == "exe":
                data = b""
            else:
                raise AssertionError("synthetic unexpected operand")
        fd = self.next_fd
        self.next_fd += 1
        self.fds[fd] = {"role": role, "data": data, "offset": 0}
        self.opened.append((fd, role, flags))
        return fd

    def read(self, fd, size):
        row = self.live(fd)
        self.read_calls.append((row["role"], size))
        if (self.read_error is not None and row["role"] == "maps" and
                row["offset"] >= self.read_error_after):
            raise self.read_error
        start = row["offset"]
        value = row["data"][start:start + min(size, self.chunk)]
        row["offset"] += len(value)
        if self.after_read is not None:
            self.after_read(row, value)
        return value

    def pread(self, fd, size, offset):
        if self.live(fd)["role"] != "artifact":
            raise AssertionError("synthetic unexpected pread")
        return self.bytes[offset:offset + size]

    def fstat(self, fd):
        role = self.live(fd)["role"]
        if role in ("artifact", "borrowed"):
            return self.artifact
        if role == "exe":
            return self.proc_exe
        return file_info(0, inode=fd,
                         mode=stat.S_IFDIR | 0o555 if role == "proc" else stat.S_IFREG | 0o400)

    def named_stat(self, path, follow_symlinks=False):
        if path != self.exe or follow_symlinks is not False:
            raise AssertionError("synthetic unexpected named executable check")
        return self.artifact

    def readlink(self, path, dir_fd=None):
        if path != "exe" or self.live(dir_fd)["role"] != "proc":
            raise AssertionError("synthetic unexpected readlink")
        value = self.choose(self.link_versions, self.link_index, self.exe)
        self.link_index += 1
        return value

    def dup(self, fd):
        self.live(fd)
        if fd != 9:
            raise AssertionError("synthetic unexpected duplication")
        return 10

    def close(self, fd):
        role = self.fds[fd]["role"]
        self.closed.append((fd, role))
        if fd in self.closed_set:
            raise AssertionError("synthetic double close")
        self.closed_set.add(fd)
        if self.after_close is not None:
            self.after_close(fd, role)
        if role in self.close_error_roles:
            raise OSError("synthetic close " + role)

    def thread(self, **kwargs):
        value = FakeThread(self, **kwargs)
        self.threads.append(value)
        return value

    @contextlib.contextmanager
    def bound(self):
        with mock.patch.multiple(self.api.os, open=self.open, read=self.read,
                pread=self.pread, fstat=self.fstat, stat=self.named_stat,
                readlink=self.readlink, dup=self.dup, close=self.close,
                getpid=lambda: self.parent, set_inheritable=lambda fd, value: None), \
             mock.patch.object(self.api.time, "monotonic", side_effect=lambda: self.clock), \
             mock.patch.object(self.api.threading, "Event", side_effect=lambda: self.event), \
             mock.patch.object(self.api.threading, "Thread", side_effect=self.thread):
            yield self

    def observer(self, pin=None, deadline=None):
        return self.api.OwnedMapObserver(self.process, self.birth, 9, self.exe,
            self.pin if pin is None else pin, [self.required],
            self.clock + 1 if deadline is None else deadline)


def suite(api):
    class Controls(unittest.TestCase):
        def assert_closed(self, script):
            expected = {fd for fd, role, flags in script.opened} | {10}
            self.assertEqual({fd for fd, role in script.closed}, expected)
            self.assertNotIn(9, [fd for fd, role in script.closed])

        def test_complete_short_reads_bind_birth_executable_and_full_bytes(self):
            script = ProcScript(api)
            script.chunk = 3
            with script.bound():
                observer = script.observer().start()
                value = observer.finish(script.clock + 1)
            self.assertEqual(value["observation"]["maps"], script.maps_body())
            self.assertEqual(value["observation"]["maps_pin"],
                (len(script.maps_body()), hashlib.sha256(script.maps_body()).hexdigest()))
            self.assertEqual(value["observation"]["start_ticks"], script.birth)
            self.assertEqual(value["observation"]["exe_pin"], script.pin)
            self.assertTrue(value["observation"]["stable_pair"])
            self.assertTrue(value["closure"]["observer_joined"])
            self.assertTrue(value["closure"]["child_returned"])
            self.assertTrue(value["closure"]["executable_fd_closed"])
            self.assertFalse(value["observation"]["loader_closure_verified"])
            self.assertGreater(len(script.read_calls), 20)
            script.process.wait.assert_called_once_with(timeout=0)
            self.assert_closed(script)
            closed_proc = next(fd for fd, role, flags in script.opened if role == "proc")
            # The scripted OS must reject late operations, not merely double-close.
            for operation in (
                lambda: script.read(10, 1),
                lambda: script.pread(10, 1, 0),
                lambda: script.fstat(10),
                lambda: script.dup(10),
                lambda: script.readlink("exe", dir_fd=closed_proc),
                lambda: script.open("maps", api.os.O_RDONLY, dir_fd=closed_proc),
            ):
                with self.assertRaisesRegex(AssertionError, "synthetic use after close"):
                    operation()

        def test_pin_refusal_before_proc_access(self):
            script = ProcScript(api)
            with script.bound():
                with self.assertRaises(api.ObservationRefused):
                    script.observer(pin=(len(script.bytes), "0" * 64))
            self.assertEqual(script.opened, [])
            self.assertEqual(script.closed, [(10, "artifact")])

        def test_wrong_pid_birth_parent_and_zombie_refuse(self):
            for change in ({"pid": 322}, {"birth": 501}, {"parent": 124}, {"state": b"Z"}):
                with self.subTest(change=change):
                    script = ProcScript(api)
                    script.stat_versions = [script.stat_body(**change)]
                    with script.bound():
                        observer = script.observer().start()
                        with self.assertRaises(api.ObservationRefused):
                            observer.finish(script.clock + 1)
                    self.assertIsNone(observer.snapshot)
                    self.assertEqual(script.map_index, 0)
                    self.assert_closed(script)

        def test_birth_change_between_complete_maps_refuses(self):
            script = ProcScript(api)
            script.stat_versions = [script.stat_body(), script.stat_body(birth=501)]
            with script.bound():
                observer = script.observer().start()
                with self.assertRaises(api.ObservationRefused):
                    observer.finish(script.clock + 1)
            self.assertIsNone(observer.snapshot)
            self.assertEqual(script.map_index, 1)
            self.assert_closed(script)

        def test_wrong_executable_path_and_opened_identity_refuse(self):
            for kind in ("path", "opened_inode", "path_during_open"):
                with self.subTest(kind=kind):
                    script = ProcScript(api)
                    if kind == "path":
                        script.link_versions = ["/different/executable"]
                    elif kind == "opened_inode":
                        script.proc_exe = file_info(len(script.bytes), inode=78)
                    else:
                        script.link_versions = [script.exe, "/different/executable"]
                    with script.bound():
                        observer = script.observer().start()
                        with self.assertRaises(api.ObservationRefused):
                            observer.finish(script.clock + 1)
                    self.assertIsNone(observer.snapshot)
                    self.assert_closed(script)

        def test_truncated_frame_and_oversized_map_refuse(self):
            for case in ("no_final_newline", "empty", "oversized", "map_inode"):
                with self.subTest(case=case):
                    script = ProcScript(api)
                    raw = {"no_final_newline": script.maps_body()[:-1],
                           "empty": b"", "oversized": b"x" * (api.MAP_CAP + 1),
                           "map_inode": script.maps_body(inode=78)}[case]
                    script.maps_versions = [raw]
                    with script.bound():
                        observer = script.observer().start()
                        with self.assertRaises(api.ObservationRefused):
                            observer.finish(script.clock + 1)
                    self.assertIsNone(observer.snapshot)
                    self.assertLessEqual(max(size for role, size in script.read_calls), api.READ_CHUNK)
                    self.assert_closed(script)

        def test_unstable_pair_retries_and_requires_a_later_identical_pair(self):
            script = ProcScript(api)
            left, right = script.maps_body(), script.maps_body(extra=True)
            script.maps_versions = [left, right, right, right]
            with script.bound():
                observer = script.observer().start()
                value = observer.finish(script.clock + 1)
            self.assertEqual(value["observation"]["maps"], right)
            self.assertEqual(value["observation"]["attempts"], 2)
            self.assertEqual(value["closure"]["last_retry"], "maps_changed_between_reads")
            self.assert_closed(script)

        def test_missing_required_map_never_earns_a_snapshot(self):
            script = ProcScript(api)
            script.maps_versions = [script.maps_body(required=False)]
            with script.bound():
                observer = script.observer(deadline=script.clock + 0.05).start()
                with self.assertRaises(api.ObservationRefused):
                    observer.finish(script.clock + 1)
            self.assertIsNone(observer.snapshot)
            self.assertGreater(observer.attempts, 1)
            self.assertEqual(observer.last_retry, "required_mapping_not_yet_observed")
            self.assert_closed(script)

        def test_completed_last_read_after_deadline_is_refused(self):
            script = ProcScript(api)
            def advance(row, data):
                if row["role"] == "maps" and script.map_index == 2 and not data:
                    script.clock = 102.0
            script.after_read = advance
            with script.bound():
                observer = script.observer(deadline=101.0).start()
                with self.assertRaises(api.ObservationRefused):
                    observer.finish(script.clock + 1)
            self.assertIsNone(observer.snapshot)
            self.assert_closed(script)

        def test_partial_read_error_and_close_fault_keep_original(self):
            script = ProcScript(api)
            original = OSError("primary read")
            script.chunk = 3
            script.read_error_after = 3
            script.read_error = original
            script.close_error_roles = {"maps", "proc", "artifact"}
            with script.bound():
                observer = script.observer().start()
                with self.assertRaises(OSError) as caught:
                    observer.finish(script.clock + 1)
            self.assertIs(caught.exception, original)
            self.assertIsNone(observer.snapshot)
            self.assertEqual([row["offset"] for row in script.fds.values()
                              if row["role"] == "maps"], [3])
            self.assertFalse(observer.receipt["executable_fd_closed"])
            self.assert_closed(script)

        def test_nonzero_exit_and_unreturned_handle_refuse_after_capture(self):
            for kind in ("nonzero", "wait_error", "unknown_returncode"):
                with self.subTest(kind=kind):
                    script = ProcScript(api)
                    if kind == "nonzero":
                        script.process.returncode = 7
                        script.process.wait.return_value = 7
                    elif kind == "wait_error":
                        script.process.wait.side_effect = TimeoutError("still running")
                    else:
                        script.process.returncode = None
                    with script.bound():
                        observer = script.observer().start()
                        with self.assertRaises((api.ObservationRefused, TimeoutError)):
                            observer.finish(script.clock + 1)
                    self.assertIsNotNone(observer.snapshot)
                    self.assert_closed(script)

        def test_primary_stop_join_wait_close_faults_attempt_every_phase(self):
            script = ProcScript(api)
            original = ValueError("outer primary")
            with script.bound():
                observer = script.observer().start()
                script.event.set_error = OSError("stop fault")
                script.threads[0].join_error = OSError("join fault")
                script.process.wait.side_effect = OSError("wait fault")
                script.close_error_roles = {"artifact"}
                with self.assertRaises(ValueError) as caught:
                    observer.finish(script.clock + 1, primary=original)
            self.assertIs(caught.exception, original)
            self.assertEqual(len(script.threads[0].join_calls), 1)
            script.process.wait.assert_called_once_with(timeout=0)
            phases = {row["phase"] for row in observer.receipt["errors"]}
            self.assertTrue({"stop", "join", "child_return", "executable_close"} <= phases)
            self.assert_closed(script)

        def test_join_timeout_retains_fd_and_cannot_report_closure(self):
            script = ProcScript(api)
            with script.bound():
                observer = script.observer().start()
                script.threads[0].alive = True
                with self.assertRaises(api.ObservationRefused):
                    observer.finish(script.clock + 0.2)
            self.assertFalse(observer.receipt["observer_joined"])
            self.assertTrue(observer.receipt["executable_fd_retained"])
            self.assertFalse(observer.receipt["executable_fd_closed"])
            self.assertNotIn((10, "artifact"), script.closed)
            self.assertLessEqual(script.threads[0].join_calls[0], 0.2 + 1e-12)

        def test_closing_clock_failure_still_stops_joins_waits_and_closes(self):
            script = ProcScript(api)
            original = OSError("closing clock")
            with script.bound():
                observer = script.observer().start()
                with mock.patch.object(api.time, "monotonic", side_effect=original):
                    with self.assertRaises(OSError) as caught:
                        observer.finish(101.0)
            self.assertIs(caught.exception, original)
            self.assertTrue(script.event.flag)
            self.assertEqual(script.threads[0].join_calls, [0.0])
            script.process.wait.assert_called_once_with(timeout=0)
            self.assert_closed(script)

        def test_final_close_crossing_deadline_refuses_even_with_maps(self):
            script = ProcScript(api)
            def advance(fd, role):
                if role == "artifact":
                    script.clock = 102.0
            with script.bound():
                observer = script.observer().start()
                script.after_close = advance
                with self.assertRaises(api.ObservationRefused):
                    observer.finish(101.0)
            self.assertIsNotNone(observer.snapshot)
            self.assertTrue(observer.receipt["observer_joined"])
            self.assertTrue(observer.receipt["executable_fd_closed"])
            self.assert_closed(script)

        def test_changed_executable_after_capture_still_closes_owned_fd(self):
            script = ProcScript(api)
            with script.bound():
                observer = script.observer().start()
                script.artifact = file_info(len(script.bytes), inode=78)
                with self.assertRaises(api.ObservationRefused):
                    observer.finish(script.clock + 1)
            self.assertIsNotNone(observer.snapshot)
            self.assertTrue(observer.receipt["executable_fd_closed"])
            self.assertIn("final_executable_identity",
                          [row["phase"] for row in observer.receipt["errors"]])
            self.assert_closed(script)

        def test_changed_returned_handle_pid_is_not_waited(self):
            script = ProcScript(api)
            with script.bound():
                observer = script.observer().start()
                script.process.pid = 322
                with self.assertRaises(api.ObservationRefused):
                    observer.finish(script.clock + 1)
            script.process.wait.assert_not_called()
            self.assertFalse(observer.receipt["child_returned"])
            self.assert_closed(script)

        def test_start_failure_and_no_start_cannot_earn_map_credit(self):
            for start in (False, True):
                with self.subTest(start=start):
                    script = ProcScript(api)
                    original = OSError("thread start")
                    with script.bound():
                        observer = script.observer()
                        if start:
                            factory = script.thread
                            def refuse_thread(**kwargs):
                                thread = factory(**kwargs)
                                thread.start_error = original
                                return thread
                            with mock.patch.object(api.threading, "Thread", side_effect=refuse_thread):
                                with self.assertRaises(OSError) as caught:
                                    observer.start()
                            self.assertIs(caught.exception, original)
                        with self.assertRaises((api.ObservationRefused, OSError)):
                            observer.finish(script.clock + 1)
                    self.assertIsNone(observer.snapshot)
                    self.assert_closed(script)

    return unittest.defaultTestLoader.loadTestsFromTestCase(Controls)
