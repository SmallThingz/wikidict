"""Owned MainWindow runtime-map observation. SOURCE_ONLY_PREPARED_UNRUN.

No CLI, process launch, signal, target import or output writer is provided.
Construct after the outer worker receives the direct native Popen handle and
records its positive /proc start-time ticks. The worker owns all child cleanup.
Call finish() in the worker's finally, preserving its primary exception.

The outer worker supplies real procfs, an exclusively owned staged executable,
an already bounded work/closing lifecycle and the required mapped path roster.
A stable pair is a point-in-time observation, not a process freeze or proof of
complete dynamic-library coverage over the command's lifetime.
"""
import hashlib
import math
import os
import re
import stat
import threading
import time

MAP_CAP = 256 * 1024
READ_CHUNK = 16384
STAT_CAP = 8192
EXE_CAP = 128 * 1024 * 1024
MAX_LINES = 4096
PERIOD = 0.02


class ObservationRefused(RuntimeError):
    pass


def require(value, message):
    if not value:
        raise ObservationRefused(message)


def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns, info.st_nlink, info.st_uid)


def first_error(first, error, phase):
    if first is None:
        return error
    if first is not error:
        try:
            first.add_note("map observer " + phase + ": " + type(error).__name__)
        except BaseException:
            pass
    return first


def close_fd(fd, first=None):
    try:
        os.close(fd)
    except BaseException as error:
        first = first_error(first, error, "fd_close")
    return first


def absolute_path(value):
    require(type(value) is str and value.startswith("/") and
            len(value.encode()) <= 4096 and "\0" not in value and "\n" not in value and
            all(part and part not in (".", "..") for part in value.split("/")[1:]),
            "absolute path contract")
    return value


def parse_maps(raw):
    require(type(raw) is bytes and 0 < len(raw) <= MAP_CAP and
            raw.endswith(b"\n") and b"\0" not in raw, "map framing")
    lines = raw[:-1].split(b"\n")
    require(0 < len(lines) <= MAX_LINES, "map line count")
    rows, previous_end = [], 0
    pattern = re.compile(
        rb"([0-9a-f]+)-([0-9a-f]+) ([r-][w-][x-][ps]) ([0-9a-f]+) "
        rb"([0-9a-f]+):([0-9a-f]+) ([0-9]+)(?:[ \t]+(.*))?")
    for line in lines:
        require(len(line) <= 8192, "map line bound")
        match = pattern.fullmatch(line)
        require(match is not None, "map line syntax")
        start, end = int(match[1], 16), int(match[2], 16)
        require(previous_end <= start < end, "map range/order")
        previous_end = end
        path = (match[8] or b"").decode("utf-8", "strict")
        rows.append({"start": start, "end": end,
                     "permissions": match[3].decode("ascii"),
                     "offset": int(match[4], 16),
                     "device": (int(match[5], 16), int(match[6], 16)),
                     "inode": int(match[7]), "path": path})
    return rows


class OwnedMapObserver:
    """One observer thread; finish joins it and never signals the child.

    expected_fd is borrowed; only the duplicate owned here is closed.
    required_paths proves observed presence, not library-byte authentication.
    The outer worker must validate the returned raw maps against its complete
    pinned loader closure, including libraries not in required_paths.
    """
    def __init__(self, process, start_ticks, expected_fd, expected_path,
                 expected_pin, required_paths, work_deadline):
        now = time.monotonic()
        require(type(work_deadline) in (int, float) and
                math.isfinite(work_deadline) and 0 < work_deadline - now <= 1800,
                "work deadline")
        require(type(process.pid) is int and process.pid > 0 and
                process.pid != os.getpid(), "returned child pid")
        require(type(start_ticks) is int and start_ticks > 0, "child birth")
        require(type(expected_fd) is int and expected_fd >= 3, "borrowed executable fd")
        self.exe_path = absolute_path(expected_path)
        require(self.exe_path.startswith("/workspace/wikidict/.tmp/"),
                "executable outside owned stage")
        require(isinstance(expected_pin, (list, tuple)) and len(expected_pin) == 2 and
                type(expected_pin[0]) is int and 0 < expected_pin[0] <= EXE_CAP and
                type(expected_pin[1]) is str and
                re.fullmatch(r"[0-9a-f]{64}", expected_pin[1]) is not None,
                "executable pin shape")
        require(isinstance(required_paths, (list, tuple)) and
                1 <= len(required_paths) <= 64 and
                len(set(required_paths)) == len(required_paths), "required map roster")
        self.required = tuple(absolute_path(path) for path in required_paths)
        self.process, self.pid, self.start_ticks = process, process.pid, start_ticks
        self.parent_pid = os.getpid()
        self.exe_pin, self.deadline = tuple(expected_pin), float(work_deadline)
        self.stop = threading.Event()
        self.thread = None
        self.started = False
        self.finished = False
        self.snapshot = None
        self.failure = None
        self.attempts = 0
        self.last_retry = None
        self.errors = []
        self.receipt = None
        self.exe_fd = None
        first = None
        try:
            self.exe_fd = os.dup(expected_fd)
            os.set_inheritable(self.exe_fd, False)
            before = os.fstat(self.exe_fd)
            require(stat.S_ISREG(before.st_mode) and
                    before.st_size == self.exe_pin[0] and before.st_nlink == 1,
                    "executable type/size/link custody")
            self.exe_identity = identity(before)
            digest, offset = hashlib.sha256(), 0
            while offset < before.st_size:
                self._deadline()
                data = os.pread(self.exe_fd, min(READ_CHUNK, before.st_size - offset), offset)
                require(0 < len(data) <= before.st_size - offset, "executable short read")
                digest.update(data)
                offset += len(data)
            require(not os.pread(self.exe_fd, 1, offset), "executable grew")
            require(digest.hexdigest() == self.exe_pin[1], "executable pin")
            self._artifact()
            self._deadline()
        except BaseException as error:
            first = error
        if first is not None:
            if self.exe_fd is not None:
                first = close_fd(self.exe_fd, first)
                self.exe_fd = None
            raise first

    def _deadline(self):
        require(time.monotonic() < self.deadline, "map work deadline")

    def _artifact(self):
        require(self.exe_fd is not None and
                identity(os.fstat(self.exe_fd)) == self.exe_identity and
                identity(os.stat(self.exe_path, follow_symlinks=False)) == self.exe_identity,
                "expected executable changed")

    def _read_at(self, proc_fd, name, limit):
        self._deadline()
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK |
                     os.O_CLOEXEC, dir_fd=proc_fd)
        first, result = None, None
        try:
            require(stat.S_ISREG(os.fstat(fd).st_mode), "proc operand type")
            pieces, total = [], 0
            while True:
                self._deadline()
                try:
                    piece = os.read(fd, min(READ_CHUNK, limit + 1 - total))
                except InterruptedError:
                    continue
                self._deadline()
                if not piece:
                    break
                total += len(piece)
                require(total <= limit, "proc operand bound")
                pieces.append(piece)
            result = b"".join(pieces)
        except BaseException as error:
            first = error
        first = close_fd(fd, first)
        if first is not None:
            raise first
        return result

    def _birth(self, proc_fd):
        raw = self._read_at(proc_fd, "stat", STAT_CAP)
        opening, closing = raw.find(b" ("), raw.rfind(b") ")
        require(0 < opening < closing, "proc stat framing")
        pid_text = raw[:opening]
        fields = raw[closing + 2:].split()
        require(pid_text.isdigit() and int(pid_text) == self.pid and
                len(fields) > 19 and fields[1].isdigit() and fields[19].isdigit(),
                "proc stat identity fields")
        require(int(fields[19]) == self.start_ticks and
                int(fields[1]) == self.parent_pid, "child birth/parent changed")
        require(fields[0] not in (b"Z", b"X", b"x"), "child exited before stable maps")

    def _executable(self, proc_fd):
        self._deadline()
        require(os.readlink("exe", dir_fd=proc_fd) == self.exe_path,
                "child executable path changed")
        # /proc/<owned-pid>/exe is deliberately followed. The anchored proc
        # directory, birth checks and opened regular-file identity bind it.
        fd = os.open("exe", os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC,
                     dir_fd=proc_fd)
        first = None
        try:
            require(identity(os.fstat(fd)) == self.exe_identity,
                    "child executable identity changed")
            require(os.readlink("exe", dir_fd=proc_fd) == self.exe_path,
                    "child executable path changed during open")
            self._deadline()
        except BaseException as error:
            first = error
        first = close_fd(fd, first)
        if first is not None:
            raise first

    def sample(self):
        """Read one bounded stable-pair candidate; None means maps not ready."""
        self._deadline()
        began = time.monotonic()
        proc_fd = os.open("/proc/" + str(self.pid),
                          os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        first, result = None, None
        self.attempts += 1
        try:
            require(stat.S_ISDIR(os.fstat(proc_fd).st_mode), "proc directory type")
            self._birth(proc_fd)
            self._executable(proc_fd)
            left = self._read_at(proc_fd, "maps", MAP_CAP)
            self._birth(proc_fd)
            self._executable(proc_fd)
            right = self._read_at(proc_fd, "maps", MAP_CAP)
            self._birth(proc_fd)
            self._executable(proc_fd)
            self._artifact()
            self._deadline()
            # Parse both complete reads: malformed/oversized/partial framing is
            # a refusal, not a reason to wait for a conveniently valid sample.
            left_rows, right_rows = parse_maps(left), parse_maps(right)
            if left != right:
                self.last_retry = "maps_changed_between_reads"
            else:
                paths = {row["path"] for row in right_rows}
                major, minor = os.major(self.exe_identity[0]), os.minor(self.exe_identity[0])
                require(any(row["path"] == self.exe_path and
                            row["device"] == (major, minor) and
                            row["inode"] == self.exe_identity[1] and
                            row["permissions"][2] == "x" for row in right_rows),
                        "expected executable mapping absent")
                if not all(path in paths for path in self.required):
                    self.last_retry = "required_mapping_not_yet_observed"
                else:
                    ended = time.monotonic()
                    require(ended < self.deadline, "final map read exceeded deadline")
                    result = {"pid": self.pid, "start_ticks": self.start_ticks,
                              "parent_pid": self.parent_pid, "exe_path": self.exe_path,
                              "exe_pin": self.exe_pin, "exe_identity": self.exe_identity,
                              "maps": right, "maps_pin": (len(right), hashlib.sha256(right).hexdigest()),
                              "map_lines": len(right_rows), "stable_pair": True,
                              "sample_begin_monotonic": began, "sample_end_monotonic": ended,
                              "attempts": self.attempts, "required_paths": self.required,
                              "loader_closure_verified": False}
        except BaseException as error:
            first = error
        first = close_fd(proc_fd, first)
        if first is not None:
            raise first
        self._deadline()
        return result

    def _run(self):
        try:
            while not self.stop.is_set():
                self._deadline()
                value = self.sample()
                if value is not None:
                    self.snapshot = value
                    return
                self.stop.wait(min(PERIOD, max(0.0, self.deadline - time.monotonic())))
            raise ObservationRefused("observer stopped without complete stable maps")
        except BaseException as error:
            self.failure = error

    def start(self):
        require(not self.started and self.thread is None and not self.finished,
                "observer start state")
        self._deadline()
        self.thread = threading.Thread(target=self._run,
                                       name="qt-owned-map-observer", daemon=False)
        try:
            self.thread.start()
            self.started = True
        except BaseException as error:
            self.failure = error
            raise
        return self

    def _error(self, first, error, phase):
        if len(self.errors) < 32:
            self.errors.append({"phase": phase, "type": type(error).__name__})
        return first_error(first, error, phase)

    def finish(self, close_deadline, primary=None):
        """Stop/join observation, confirm the caller's already returned child.

        Child wait(timeout=0) only confirms/reaps the supplied direct handle.
        A running child is refused and remains the outer worker's cleanup duty.
        Descendant custody and reaping remain entirely with the outer worker.
        If the observer cannot be joined, its executable FD is deliberately
        retained instead of being closed under a live reader. The enclosing
        owned worker must then fail and undergo bounded process cleanup.
        """
        require(not self.finished, "observer finish called twice")
        first = primary
        valid_deadline = False
        try:
            now = time.monotonic()
            valid_deadline = (type(close_deadline) in (int, float) and
                              math.isfinite(close_deadline) and
                              0 < close_deadline - now <= 30)
            require(valid_deadline, "closing deadline")
        except BaseException as error:
            first = self._error(first, error, "closing_entry")
        try:
            self.stop.set()
        except BaseException as error:
            first = self._error(first, error, "stop")
        alive = None
        joined = False
        if self.thread is not None:
            try:
                # ident remains set after a started thread exits.
                if self.thread.ident is not None:
                    allowance = 0.0
                    if valid_deadline:
                        try:
                            allowance = max(0.0, close_deadline - time.monotonic())
                        except BaseException as error:
                            first = self._error(first, error, "join_clock")
                    self.thread.join(timeout=allowance)
                    joined = True
                alive = self.thread.is_alive()
                if alive:
                    first = self._error(first, ObservationRefused("observer join deadline"), "join_alive")
            except BaseException as error:
                first = self._error(first, error, "join")
                try:
                    alive = self.thread.is_alive()
                except BaseException as followup:
                    first = self._error(first, followup, "join_state")
        else:
            alive = False
        if self.failure is not None:
            first = self._error(first, self.failure, "observer")
        if self.snapshot is None:
            first = self._error(first, ObservationRefused("no stable owned runtime maps"), "no_map")
        if not self.started or not joined or alive is not False:
            first = self._error(first, ObservationRefused("observer not joined"), "observer_closure")
        code, child_returned = None, False
        try:
            require(self.process.pid == self.pid, "returned handle pid changed")
            code = self.process.wait(timeout=0)
            child_returned = (type(code) is int and
                              type(self.process.returncode) is int and self.process.returncode == code)
            require(child_returned, "returned child exit status unavailable")
            require(code == 0, "native child failed")
        except BaseException as error:
            first = self._error(first, error, "child_return")
        exe_closed = self.exe_fd is None
        if alive is False and self.exe_fd is not None:
            try:
                self._artifact()
            except BaseException as error:
                first = self._error(first, error, "final_executable_identity")
            fd, self.exe_fd = self.exe_fd, None
            try:
                os.close(fd)
                exe_closed = True
            except BaseException as error:
                exe_closed = False
                first = self._error(first, error, "executable_close")
        try:
            require(valid_deadline and time.monotonic() < close_deadline,
                    "closing deadline exceeded")
        except BaseException as error:
            first = self._error(first, error, "closing_postcheck")
        self.finished = True
        self.receipt = {"captured": self.snapshot is not None, "observer_joined": joined and alive is False,
                        "child_returned": child_returned, "child_exit_code": code,
                        "executable_fd_closed": exe_closed,
                        "executable_fd_retained": self.exe_fd is not None,
                        "attempts": self.attempts, "last_retry": self.last_retry,
                        "errors": list(self.errors), "loader_closure_verified": False}
        if first is not None:
            raise first
        return {"observation": self.snapshot, "closure": self.receipt}
