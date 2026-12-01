"""Outer-worker pending-output controls. PREPARED_UNRUN.

suite(api) uses authenticated worker source. OS, process and observer surfaces
are scripted. No worker entry point, real thread, process or filesystem runs.
The finalizer case calls actual command(); only its child/observer providers
are fakes. Existing source and observer suites are retained separately.
"""
import stat
import types
import unittest
from unittest import mock


class Pipe:
    def __init__(self, events):
        self.events, self.closed = events, False
        self.close_error = None

    def fileno(self):
        if self.closed:
            raise AssertionError("read after fixture close")
        return 42

    def close(self):
        if self.closed:
            raise AssertionError("double fixture close")
        self.events.append("pipe_close")
        self.closed = True
        if self.close_error is not None:
            raise self.close_error


def work(api):
    return api.State("/bound", 9, 101.0, 131.0)


def suite(api):
    class Controls(unittest.TestCase):
        def test_complete_pending_tail_preserves_existing_primary(self):
            state = work(api)
            original = ValueError("primary")
            state.error(original, "original")
            pipe = Pipe([])
            output = bytearray(b"head")
            with mock.patch.object(api.time, "monotonic", return_value=100.0), \
                 mock.patch.object(api.os, "set_blocking") as blocking, \
                 mock.patch.object(api.os, "read", side_effect=[b"ta", b"il", b""]) as read:
                self.assertTrue(api.drain_output(state, pipe, output, 101.0))
            self.assertEqual(output, b"headtail")
            self.assertIs(state.first, original)
            self.assertFalse(pipe.closed)
            blocking.assert_called_once_with(42, False)
            self.assertEqual(read.call_count, 3)

        def test_interrupt_and_not_ready_retry_before_complete_eof(self):
            state = work(api)
            output = bytearray()
            with mock.patch.object(api.time, "monotonic", return_value=100.0), \
                 mock.patch.object(api.os, "set_blocking"), \
                 mock.patch.object(api.os, "read",
                                   side_effect=[InterruptedError(), BlockingIOError(), b"tail", b""]), \
                 mock.patch.object(api.select, "select", return_value=([42], [], [])) as wait:
                self.assertTrue(api.drain_output(state, Pipe([]), output, 101.0))
            self.assertEqual(output, b"tail")
            wait.assert_called_once_with([42], [], [], 0.02)

        def test_full_retention_budget_can_still_confirm_eof(self):
            state = work(api)
            # Symbolic existing retention charge; no large allocation or fit claim.
            state.evidence_bytes = api.PROFILE["evidence_cap"] - 2
            output = bytearray(b"ab")
            with mock.patch.object(api.time, "monotonic", return_value=100.0), \
                 mock.patch.object(api.os, "set_blocking"), \
                 mock.patch.object(api.os, "read", return_value=b"") as read:
                self.assertTrue(api.drain_output(state, Pipe([]), output, 101.0))
            read.assert_called_once_with(42, 1)
            self.assertEqual(output, b"ab")

        def test_overflow_refuses_and_keeps_collected_bytes(self):
            state = work(api)
            state.evidence_bytes = api.PROFILE["evidence_cap"] - 1
            output = bytearray()
            pipe = Pipe([])
            with mock.patch.object(api.time, "monotonic", return_value=100.0), \
                 mock.patch.object(api.os, "set_blocking"), \
                 mock.patch.object(api.os, "read", return_value=b"xy") as read:
                with self.assertRaises(api.Refused):
                    api.drain_output(state, pipe, output, 101.0)
            read.assert_called_once_with(42, 2)
            self.assertEqual(output, b"xy")
            self.assertFalse(pipe.closed)

        def test_final_eof_read_past_allowance_does_not_earn_completion(self):
            state = work(api)
            clock = [100.0]
            def eof(fd, size):
                clock[0] = 102.0
                return b""
            with mock.patch.object(api.time, "monotonic", side_effect=lambda: clock[0]), \
                 mock.patch.object(api.os, "set_blocking"), \
                 mock.patch.object(api.os, "read", side_effect=eof):
                with self.assertRaises(api.Refused):
                    api.drain_output(state, Pipe([]), bytearray(), 101.0)

        def test_partial_tail_then_read_fault_preserves_available_bytes(self):
            state = work(api)
            original = ValueError("primary")
            state.error(original, "original")
            followup = OSError("tail read")
            output = bytearray(b"head")
            with mock.patch.object(api.time, "monotonic", return_value=100.0), \
                 mock.patch.object(api.os, "set_blocking"), \
                 mock.patch.object(api.os, "read", side_effect=[b"tail", followup]):
                with self.assertRaises(OSError) as caught:
                    api.drain_output(state, Pipe([]), output, 101.0)
            self.assertIs(caught.exception, followup)
            self.assertIs(state.first, original)
            self.assertEqual(output, b"headtail")

        def test_successful_observer_shrinking_log_capacity_refuses(self):
            # Symbolic retained charge exercises the predecessor's accounting;
            # no large allocation, current policy limit or fit is asserted.
            for maps, expected_log, truncated in (
                (b"", b"abcdef", False),
                (b"XYZ", b"abc", True),
                (b"UVWXYZ", b"", True),
            ):
                with self.subTest(maps=maps):
                    state = work(api)
                    state.evidence_bytes = api.PROFILE["evidence_cap"] - 6
                    state.check = mock.Mock()
                    events = []
                    pipe = Pipe(events)
                    process = types.SimpleNamespace(pid=321, returncode=0, stdout=pipe,
                        poll=mock.Mock(return_value=0))
                    opened = types.SimpleNamespace(st_dev=27, st_ino=77,
                        st_mode=stat.S_IFREG | 0o500, st_size=4,
                        st_mtime_ns=3, st_ctime_ns=4, st_nlink=1)
                    path = "/bound/program"
                    state.artifacts[path] = (api.sig(b"\x7fELF"), api.ident(opened))
                    observer = types.SimpleNamespace(start=mock.Mock(), snapshot=None,
                        receipt={"observer_joined": True})
                    def finish(end, primary):
                        events.append("observer_finish")
                        self.assertIsNone(primary)
                        self.assertIsNone(state.first)
                        self.assertEqual(end, 130.0)
                        return {"observation": {"maps": maps}}
                    observer.finish = mock.Mock(side_effect=finish)
                    observers = types.SimpleNamespace(
                        OwnedMapObserver=mock.Mock(return_value=observer))
                    limits = types.SimpleNamespace(_process_table=mock.Mock(return_value={}))
                    pieces = iter((b"abcdef", b""))
                    def read(fd, size):
                        self.assertFalse(pipe.closed)
                        self.assertEqual(fd, 42)
                        self.assertGreater(size, 0)
                        events.append("stdout_read")
                        return next(pieces)
                    def cleanup(*args):
                        events.append("child_cleanup")
                        self.assertIs(args[1], process)
                        self.assertFalse(args[-1])
                        self.assertIsNone(state.first)
                        return True
                    def close(fd):
                        events.append("executable_close")
                        self.assertEqual(fd, 9)
                    spec = {"id": api.RUNTIMES[-1], "argv": [path], "cwd": "/bound"}
                    with mock.patch.object(api.time, "monotonic", return_value=100.0), \
                         mock.patch.object(api.os, "open", return_value=9), \
                         mock.patch.object(api.os, "fstat", return_value=opened), \
                         mock.patch.object(api.os, "close", side_effect=close) as closed, \
                         mock.patch.object(api.os, "set_blocking"), \
                         mock.patch.object(api.os, "read", side_effect=read) as reads, \
                         mock.patch.object(api.select, "select", return_value=([42], [], [])), \
                         mock.patch.object(api, "birth", return_value=500), \
                         mock.patch.object(api, "census", return_value={}), \
                         mock.patch.object(api, "finish_process", side_effect=cleanup), \
                         mock.patch.object(api, "drain_output",
                                           side_effect=AssertionError("completed pipe redrained")) as drain, \
                         mock.patch.object(api.subprocess, "Popen", return_value=process) as launch:
                        if truncated:
                            with self.assertRaisesRegex(api.Refused,
                                    "^command output retention incomplete$") as caught:
                                api.command(state, spec, {}, {}, limits, observers, [path])
                            self.assertIs(state.first, caught.exception)
                        else:
                            self.assertEqual(api.command(state, spec, {}, {}, limits,
                                observers, [path]), b"abcdef")
                            self.assertIsNone(state.first)
                    row = state.commands[0]
                    self.assertEqual(events, ["stdout_read", "stdout_read",
                        "child_cleanup", "observer_finish", "pipe_close", "executable_close"])
                    self.assertEqual(row["output_truncated"], truncated)
                    self.assertTrue(row["output_complete"])
                    self.assertTrue(row["tree_closed"])
                    self.assertEqual(row["observer_closed"], {"observer_joined": True})
                    self.assertEqual(row["exit_code"], 0)
                    self.assertTrue(pipe.closed)
                    self.assertEqual(state.unclosed, [])
                    self.assertEqual(state.evidence[spec["id"] + ".maps"], maps)
                    self.assertEqual(state.evidence[spec["id"] + ".log"], expected_log)
                    self.assertEqual(row["log_pin"], api.sig(expected_log))
                    self.assertEqual(state.evidence_bytes, api.PROFILE["evidence_cap"])
                    self.assertEqual(state.errors, [{"phase": "command_log_retention",
                        "type": "Refused"}] if truncated else [])
                    self.assertEqual(state.attempted, 1)
                    self.assertEqual(state.returned, 1)
                    observer.start.assert_called_once_with()
                    observer.finish.assert_called_once_with(130.0, primary=None)
                    reads.assert_has_calls([mock.call(42, 7), mock.call(42, 1)])
                    self.assertEqual(reads.call_count, 2)
                    closed.assert_called_once_with(9)
                    launch.assert_called_once()
                    drain.assert_not_called()

        def test_actual_command_finalizer_drains_and_survives_double_fault(self):
            for double_fault in (False, True):
                with self.subTest(double_fault=double_fault):
                    state = work(api)
                    original = ValueError("command primary")
                    tail_error, close_error = OSError("tail read"), OSError("pipe close")
                    events = []
                    pipe = Pipe(events)
                    pipe.close_error = close_error if double_fault else None
                    process = types.SimpleNamespace(pid=321, returncode=0, stdout=pipe)
                    opened = types.SimpleNamespace(st_dev=27, st_ino=77,
                        st_mode=stat.S_IFREG | 0o500, st_size=4,
                        st_mtime_ns=3, st_ctime_ns=4, st_nlink=1)
                    path = "/bound/program"
                    state.artifacts[path] = (api.sig(b"\x7fELF"), api.ident(opened))
                    checks = [0]
                    def check():
                        checks[0] += 1
                        if checks[0] > 1:
                            raise original
                    state.check = check
                    observer = types.SimpleNamespace(start=mock.Mock(),
                        snapshot=None, receipt={"observer_joined": True})
                    def finish(end, primary):
                        events.append("observer_finish")
                        self.assertIs(primary, original)
                        self.assertEqual(end, 130.0)
                        raise primary
                    observer.finish = mock.Mock(side_effect=finish)
                    observers = types.SimpleNamespace(
                        OwnedMapObserver=mock.Mock(return_value=observer))
                    limits = types.SimpleNamespace(_process_table=mock.Mock(return_value={}))
                    reads = [0]
                    def read(fd, size):
                        self.assertFalse(pipe.closed)
                        self.assertEqual(fd, 42)
                        reads[0] += 1
                        events.append("tail_read")
                        if reads[0] == 1:
                            return b"tail"
                        if double_fault:
                            raise tail_error
                        return b""
                    def child_cleanup(*args):
                        events.append("child_cleanup")
                        return True
                    def close(fd):
                        events.append("executable_close")
                        self.assertEqual(fd, 9)
                    spec = {"id": api.RUNTIMES[-1], "argv": [path], "cwd": "/bound"}
                    with mock.patch.object(api.time, "monotonic", return_value=100.0), \
                         mock.patch.object(api.os, "open", return_value=9), \
                         mock.patch.object(api.os, "fstat", return_value=opened), \
                         mock.patch.object(api.os, "close", side_effect=close) as closed, \
                         mock.patch.object(api.os, "set_blocking"), \
                         mock.patch.object(api.os, "read", side_effect=read), \
                         mock.patch.object(api, "birth", return_value=500), \
                         mock.patch.object(api, "finish_process", side_effect=child_cleanup), \
                         mock.patch.object(api.subprocess, "Popen", return_value=process) as launch:
                        with self.assertRaises(ValueError) as caught:
                            api.command(state, spec, {}, {}, limits, observers, [path])
                    self.assertIs(caught.exception, original)
                    self.assertIs(state.first, original)
                    self.assertEqual(events, ["child_cleanup", "observer_finish",
                        "tail_read", "tail_read", "pipe_close", "executable_close"])
                    self.assertTrue(pipe.closed)
                    self.assertEqual(state.evidence[api.RUNTIMES[-1] + ".log"], b"tail")
                    self.assertEqual(state.commands[0]["output_complete"], not double_fault)
                    self.assertFalse(state.commands[0]["output_truncated"])
                    self.assertEqual(state.commands[0]["exit_code"], 0)
                    self.assertEqual(state.attempted, 1)
                    self.assertEqual(state.returned, 1)
                    closed.assert_called_once_with(9)
                    launch.assert_called_once()
                    if double_fault:
                        phases = [item["phase"] for item in state.errors]
                        self.assertIn("command_tail_drain", phases)
                        self.assertIn("command_pipe_close", phases)

    return unittest.defaultTestLoader.loadTestsFromTestCase(Controls)
