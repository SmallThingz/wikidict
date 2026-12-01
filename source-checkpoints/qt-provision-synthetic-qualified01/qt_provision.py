"""Pinned Qt provisioning component. PREPARED_UNRUN; no downloader or launcher.

Call only inside Parent's separately admitted, externally enforced finite
lifecycle. This module's clock checks bound ordinary progress; they do not
replace the supervisor's wall/AS/PSS/task limits or prove kernel-I/O latency.
Failure leaves an explicitly unsealed private tree for that owner to account
for and clean. No failed tree is eligible for consumption.
"""
import ctypes
import hashlib
import json
import lzma
import math
import os
import re
import stat
import struct
import sys
import time
import zlib

MIB = 1024 * 1024
CHUNK = 65536
SCRATCH_CAP = 96 * MIB
TRANSPORT_CHARGE = 16 * MIB
CMAKE_CAP = 64 * MIB
FFI_CAP = 8 * MIB
TREE_CAP = SCRATCH_CAP - TRANSPORT_CHARGE
DECODE_MEMORY = 32 * MIB
DISK_REQUIRED = 557842432
MAX_ENTRIES = 16384
MAX_METADATA = 4 * MIB
ROOT = "/workspace/wikidict/.tmp/"
CLOSURE_PIN = (10142, "537e720f63678c2ac2e87619726a4b9c9f269ada76c8ab805f6507d694a623d2")
PACKAGES = {
    "cmake": (11969144, "dee2fc94973325240604ffbca677a3f16b462fb6520946bd81be1ecbac770a02"),
    "cmake-data": (2268208, "d9060145be892f43cd1888024114ceab019c81479d4b0a3383fe14cebe2295cb"),
    "ffi": (2291792, "ae4a422e50a73faab81e8b48a5e63ac11289339940c4b004bda3800a084995db"),
}
EXPECTED = {
    "cmake/usr/bin/cmake": (13275056, "9a2692f4d712265eb29c90c3366bfc40df400ea586b0477edabbcf3bae745dc1"),
    "ffi/lib/libdictffi.so": (6650248, "e60c9aab4dec2017e36192426c8a6abaec024e0ceb0010100ebb66142134c38b"),
    "ffi/include/dict/dict.h": (2392, "43d2fb9c5726f522f5e0e20b705969cd5430b75137ed935b505c47467746bb99"),
}
REQUIRED_MODULES = (
    "Modules/CMake.cmake", "Modules/CMakeCXXCompilerId.cpp.in",
    "Modules/CTestTargets.cmake", "Modules/FindPython3.cmake",
    "Modules/CPack.cmake",
)
LIBRARIES = {
    "librhash.so.1": (
        "/workspace/wikidict/.tmp/parent-qt-local01/sdk/usr/lib/x86_64-linux-gnu/librhash.so.1.4.5",
        (218336, "2030a286a6e0647cdb76485617d096370e77b2e3b92f7885a2b613e24d105995")),
    "libuv.so.1": (
        "/workspace/wikidict/.tmp/parent-qt-local01/sdk/usr/lib/x86_64-linux-gnu/libuv.so.1.0.0",
        (213424, "45ab1c65e26ca96c0b44b752fd7ce8eadb35df2c6e05c641fc285c1ebec0878c")),
}


class Refused(RuntimeError):
    pass


def require(ok, message):
    if not ok:
        raise Refused(message)


def sig(data):
    return (len(data), hashlib.sha256(data).hexdigest())


def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns, info.st_nlink)


def preserve(first, error, phase):
    if first is None:
        return error
    # Secondary failures must never replace the original failure.
    try:
        first.add_note(phase + ": " + type(error).__name__)
    except BaseException:
        pass
    return first


def close_all(fds, first=None):
    for fd in reversed(fds):
        try:
            os.close(fd)
        except BaseException as error:
            try:
                error.add_note("close fd=" + str(fd))
            except BaseException:
                pass
            first = preserve(first, error, "close fd=" + str(fd))
    return first


class Limits:
    def __init__(self, deadline, floor_fd):
        require(type(deadline) in (int, float) and math.isfinite(deadline),
                "finite deadline required")
        now = time.monotonic()
        require(now < deadline <= now + 1800, "deadline range")
        self.deadline = deadline
        self.floor_fd = floor_fd
        self.floor_identity = os.fstat(floor_fd).st_dev

    def check(self):
        require(time.monotonic() < self.deadline, "provisioning deadline")

    def floor(self):
        self.check()
        require(os.fstat(self.floor_fd).st_dev == self.floor_identity,
                "floor descriptor changed")
        value = os.fstatvfs(self.floor_fd)
        require(value.f_frsize > 0 and
                max(0, value.f_bavail) * value.f_frsize >= DISK_REQUIRED,
                "disk floor/peer/retention allowance")


def open_dir(path):
    require(type(path) is str and path.startswith("/") and
            "//" not in path and "\\" not in path, "absolute directory")
    parts = path.split("/")[1:]
    require(all(p and p not in (".", "..") for p in parts), "directory components")
    fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    first = None
    try:
        for part in parts:
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY |
                          os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
            old, fd = fd, nxt
            os.close(old)
        return fd
    except BaseException as error:
        first = error
    first = close_all([fd], first)
    raise first


class Pinned:
    def __init__(self, path, pin, limits):
        self.fd = None
        self.limits = limits
        self.path = path
        require(type(path) is str and path.startswith("/"), "absolute operand")
        require(type(pin[0]) is int and 0 <= pin[0] <= TRANSPORT_CHARGE,
                "operand bound")
        parent, name = path.rsplit("/", 1)
        require(name not in ("", ".", ".."), "operand name")
        directory = open_dir(parent)
        first = None
        try:
            self.fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW |
                              os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=directory)
            self.before = os.fstat(self.fd)
            require(stat.S_ISREG(self.before.st_mode) and
                    self.before.st_size == pin[0], "operand type/size")
            h = hashlib.sha256()
            offset = 0
            while offset < pin[0]:
                limits.check()
                block = os.pread(self.fd, min(CHUNK, pin[0] - offset), offset)
                require(bool(block), "operand truncated")
                h.update(block)
                offset += len(block)
            require(h.hexdigest() == pin[1], "operand digest")
            self.check()
        except BaseException as error:
            first = error
        first = close_all([directory], first)
        if first is not None:
            first = close_all([] if self.fd is None else [self.fd], first)
            self.fd = None
            raise first

    def check(self):
        self.limits.check()
        require(identity(os.fstat(self.fd)) == identity(self.before),
                "operand changed")
        parent, name = self.path.rsplit("/", 1)
        directory = open_dir(parent)
        first = None
        try:
            require(identity(os.stat(name, dir_fd=directory, follow_symlinks=False))
                    == identity(self.before), "operand named path changed")
        except BaseException as error:
            first = error
        first = close_all([directory], first)
        if first is not None:
            raise first

    def part(self, offset=0, size=None):
        if size is None:
            size = self.before.st_size - offset
        require(type(offset) is int and type(size) is int and
                0 <= offset <= offset + size <= self.before.st_size, "slice bound")
        return Slice(self, offset, size)


class Slice:
    def __init__(self, owner, offset, size):
        self.owner, self.offset, self.left = owner, offset, size

    def read(self, count):
        self.owner.limits.check()
        count = min(count, self.left, CHUNK)
        if not count:
            return b""
        out = os.pread(self.owner.fd, count, self.offset)
        require(len(out) == count, "short archive read")
        self.offset += count
        self.left -= count
        return out

    def exact(self, count):
        require(0 <= count <= CHUNK, "slice read bound")
        out = self.read(count)
        require(len(out) == count, "truncated slice")
        return out


def decimal(raw):
    require(bool(raw) and raw.isdigit(), "decimal field")
    return int(raw)


def deb_data(operand):
    source = operand.part()
    require(source.exact(8) == b"!<arch>\n", "deb ar magic")
    members = []
    while source.left:
        operand.limits.check()
        header = source.exact(60)
        require(header[58:] == b"\x60\n", "deb ar header")
        name = header[:16].rstrip(b" ")
        if name.endswith(b"/"):
            name = name[:-1]
        require(name in (b"debian-binary", b"control.tar.xz", b"control.tar.gz",
                         b"data.tar.xz", b"data.tar.gz", b"control.tar", b"data.tar"),
                "unsupported deb member/codec")
        size = decimal(header[48:58].strip())
        require(size <= source.left, "deb member length")
        members.append((name, source.offset, size))
        require(len(members) <= 3, "deb member count")
        source.offset += size
        source.left -= size
        if size & 1:
            require(source.exact(1) == b"\n", "deb ar padding")
    require(len(members) == 3 and members[0][0] == b"debian-binary"
            and members[1][0].startswith(b"control.tar")
            and members[2][0].startswith(b"data.tar"), "deb layout")
    require(operand.part(members[0][1], members[0][2]).exact(4) == b"2.0\n"
            and members[0][2] == 4, "deb version")
    name, offset, size = members[2]
    codec = "xz" if name.endswith(b".xz") else "gz" if name.endswith(b".gz") else "tar"
    return operand.part(offset, size), codec


class Decoded:
    def __init__(self, source, codec, limit):
        self.source, self.codec, self.limit = source, codec, limit
        self.total, self.buffer, self.tail, self.done = 0, b"", b"", False
        self.decoder = (lzma.LZMADecompressor(format=lzma.FORMAT_XZ,
                                            memlimit=DECODE_MEMORY)
                        if codec == "xz" else
                        zlib.decompressobj(16 + zlib.MAX_WBITS) if codec == "gz"
                        else None)

    def pump(self):
        self.source.owner.limits.check()
        if self.done:
            return b""
        if self.decoder is None:
            out = self.source.read(CHUNK)
            self.done = not out
        else:
            if self.decoder.eof:
                require(not self.decoder.unused_data and not self.tail and
                        self.source.left == 0, "compressed trailing data")
                self.done = True
                return b""
            if self.codec == "xz":
                block = self.source.read(CHUNK) if self.decoder.needs_input else b""
                require(bool(block) or not self.decoder.needs_input,
                        "truncated xz stream")
                out = self.decoder.decompress(block, max_length=CHUNK)
            else:
                block = self.tail or self.source.read(CHUNK)
                out = self.decoder.decompress(block, CHUNK)
                self.tail = self.decoder.unconsumed_tail
                require(bool(block) or bool(out) or self.decoder.eof,
                        "truncated gzip stream")
        self.total += len(out)
        require(self.total <= self.limit, "decoded archive limit")
        return out

    def read(self, count):
        require(0 <= count <= CHUNK, "decoded read bound")
        while len(self.buffer) < count and not self.done:
            self.buffer += self.pump()
        out, self.buffer = self.buffer[:count], self.buffer[count:]
        return out

    def exact(self, count):
        out = self.read(count)
        require(len(out) == count, "truncated tar")
        return out

    def finish_zero(self):
        while True:
            block = self.read(CHUNK)
            if not block:
                break
            require(not any(block), "tar trailing data")
        require(self.done, "decoder incomplete")


def tar_string(raw):
    first, sep, rest = raw.partition(b"\0")
    require(not sep or not any(rest), "noncanonical tar string")
    return first.decode("utf-8", "strict")


def octal(raw):
    value = raw.strip(b"\0 ")
    require(bool(value) and all(48 <= c <= 55 for c in value), "tar octal")
    return int(value, 8)


def clean_path(value, directory=False):
    require(type(value) is str and len(value.encode()) <= 1024 and
            "\0" not in value and "\\" not in value, "tar path")
    if value.startswith("./"):
        value = value[2:]
    if directory:
        value = value.rstrip("/")
    if value in ("", ".") and directory:
        return ""
    parts = value.split("/")
    require(0 < len(parts) <= 32 and
            all(p and p not in (".", "..") for p in parts), "tar path escape")
    require(not value.startswith("/"), "absolute tar path")
    return value


def pax_fields(data):
    fields = {}
    while data:
        head, space, rest = data.partition(b" ")
        require(space and head.isdigit() and len(head) <= 6, "pax length")
        size = int(head)
        require(len(head) + 4 <= size <= len(data), "pax record bound")
        record, data = data[len(head) + 1:size], data[size:]
        require(record.endswith(b"\n"), "pax newline")
        key, sep, value = record[:-1].partition(b"=")
        require(sep and key not in fields and key in
                (b"path", b"linkpath", b"size", b"mtime", b"atime", b"ctime",
                 b"uid", b"gid", b"uname", b"gname"), "pax field")
        fields[key] = value.decode("utf-8", "strict")
    return fields


def tar_members(stream, consume):
    seen, pending, long_name, long_link = {}, {}, None, None
    count = metadata = 0
    while True:
        header = stream.exact(512)
        if not any(header):
            require(not any(stream.exact(512)) and not pending and
                    long_name is None and long_link is None, "tar end")
            stream.finish_zero()
            return
        count += 1
        require(count <= MAX_ENTRIES, "tar entry count")
        checksum = octal(header[148:156])
        require(sum(header[:148]) + 8 * 32 + sum(header[156:]) == checksum,
                "tar checksum")
        require(header[257:263] in (b"ustar\0", b"ustar "), "tar format")
        size = octal(header[124:136])
        kind = header[156:157]
        if kind in (b"x", b"L", b"K"):
            require(size <= CHUNK, "tar metadata record limit")
            value = stream.exact(size)
            require(not any(stream.exact((-size) % 512)), "tar metadata padding")
            metadata += size
            require(metadata <= MAX_METADATA, "tar metadata total")
            if kind == b"x":
                require(not pending, "duplicate pax header")
                pending = pax_fields(value)
            elif kind == b"L":
                require(long_name is None and value.endswith(b"\0"), "GNU long name")
                long_name = value[:-1].decode("utf-8", "strict")
            else:
                require(long_link is None and value.endswith(b"\0"), "GNU long link")
                long_link = value[:-1].decode("utf-8", "strict")
            continue
        require(kind in (b"\0", b"0", b"5", b"1", b"2"), "tar special file")
        require(not (long_name is not None and b"path" in pending) and
                not (long_link is not None and b"linkpath" in pending),
                "ambiguous tar name")
        name = tar_string(header[:100])
        # GNU headers use this area for other fields, not a ustar prefix.
        if header[257:263] == b"ustar\0":
            prefix = tar_string(header[345:500])
            if prefix:
                name = prefix + "/" + name
        name = pending.get(b"path", long_name if long_name is not None else name)
        link = pending.get(b"linkpath", long_link if long_link is not None
                           else tar_string(header[157:257]))
        if b"size" in pending:
            raw_size = pending[b"size"].encode()
            size = decimal(raw_size)
        pending, long_name, long_link = {}, None, None
        require(0 <= size <= stream.limit, "tar member size")
        name = clean_path(name, kind == b"5")
        require(name not in seen, "duplicate tar path")
        metadata += len(name.encode()) + 96
        require(metadata <= MAX_METADATA, "tar inventory limit")
        if kind in (b"5", b"1", b"2"):
            require(size == 0, "nonregular tar payload")
        if kind in (b"1", b"2"):
            require(link and not link.startswith("/") and "\0" not in link,
                    "tar link")
            # Validate lexical resolution even for ignored links.
            parts = [] if kind == b"1" else name.split("/")[:-1]
            for part in link.split("/"):
                if part in ("", "."):
                    continue
                if part == "..":
                    require(bool(parts), "tar link escape")
                    parts.pop()
                else:
                    parts.append(part)
            target = clean_path("/".join(parts))
            if kind == b"1":
                require(seen.get(target) in (b"0", b"\0"), "unbound hardlink")
        seen[name] = kind
        consume(name, kind, size, stream)
        require(not any(stream.exact((-size) % 512)), "tar payload padding")


class Tree:
    def __init__(self, root_fd, root_path, limits):
        self.fd, self.path, self.limits = root_fd, root_path, limits
        self.root_identity = (os.fstat(root_fd).st_dev, os.fstat(root_fd).st_ino)
        self.manifest = {}
        self.allocation = {}
        self.directories = {""}
        self.data_bytes = {"cmake": 0, "ffi": 0, "support": 0}
        self.sealed = False
        self.record("", root_fd)

    def record(self, name, fd):
        info = os.fstat(fd)
        self.allocation[name] = info.st_blocks * 512
        require(sum(self.allocation.values()) + TRANSPORT_CHARGE <= SCRATCH_CAP,
                "actual provisioning allocation")

    def reserve(self, amount):
        self.limits.floor()
        require(sum(self.allocation.values()) + TRANSPORT_CHARGE +
                amount <= SCRATCH_CAP, "projected provisioning allocation")

    def parent(self, name):
        parts = clean_path(name).split("/")
        fd = os.dup(self.fd)
        current = []
        try:
            for part in parts[:-1]:
                current.append(part)
                rel = "/".join(current)
                if rel not in self.directories:
                    self.reserve(65536)
                    os.mkdir(part, 0o700, dir_fd=fd)
                    self.record("/".join(current[:-1]), fd)
                    self.directories.add(rel)
                nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY |
                              os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
                old, fd = fd, nxt
                os.close(old)
                self.record(rel, fd)
            return fd, parts[-1]
        except BaseException as error:
            raise close_all([fd], error)

    def write(self, name, size, reader, group, expected=None, mode=0o400):
        require(not self.sealed and name not in self.manifest, "sealed/duplicate output")
        cap = CMAKE_CAP if group == "cmake" else FFI_CAP if group == "ffi" else MIB
        require(type(size) is int and size >= 0 and
                self.data_bytes[group] + size <= cap, "selected output size")
        self.reserve(65536)
        parent, leaf = self.parent(name)
        fd = None
        first = None
        h, offset = hashlib.sha256(), 0
        try:
            fd = os.open(leaf, os.O_RDWR | os.O_CREAT | os.O_EXCL |
                         os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=parent)
            self.record(name.rpartition("/")[0], parent)
            while offset < size:
                block = reader(min(CHUNK, size - offset))
                require(bool(block) and len(block) <= size - offset, "selected payload")
                # Reserve a whole chunk plus allocation granularity before writing.
                self.reserve(len(block) + 65536)
                view = memoryview(block)
                while view:
                    self.limits.check()
                    written = os.write(fd, view)
                    require(written > 0, "short output write")
                    view = view[written:]
                h.update(block)
                offset += len(block)
                self.record(name, fd)
            actual = (size, h.hexdigest())
            require(expected is None or actual == expected, "selected output pin")
            os.fchmod(fd, mode)
            os.fsync(fd)
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and
                    info.st_size == size, "selected output identity")
            check, pos = hashlib.sha256(), 0
            while pos < size:
                self.limits.check()
                block = os.pread(fd, min(CHUNK, size - pos), pos)
                require(bool(block), "output readback short")
                check.update(block)
                pos += len(block)
            require(check.hexdigest() == actual[1] and
                    identity(os.fstat(fd)) == identity(info), "output readback changed")
            self.record(name, fd)
            self.limits.floor()
            self.data_bytes[group] += size
            self.manifest[name] = {"pin": actual, "mode": mode, "group": group}
        except BaseException as error:
            first = error
        first = close_all(([fd] if fd is not None else []) + [parent], first)
        if first is not None:
            raise first

    def verify(self):
        self.limits.floor()
        root = os.fstat(self.fd)
        require((root.st_dev, root.st_ino) == self.root_identity, "stage root identity")
        found, dirs = set(), set()
        total = 0

        def visit(prefix, fd, depth):
            nonlocal total
            require(depth <= 32, "directory depth")
            info = os.fstat(fd)
            require(info.st_dev == self.root_identity[0] and
                    info.st_uid == os.geteuid() and
                    stat.S_IMODE(info.st_mode) == 0o700, "directory custody")
            dirs.add(prefix)
            total += info.st_blocks * 512
            names = os.listdir(fd)
            require(len(names) <= MAX_ENTRIES, "directory entry count")
            for name in names:
                self.limits.check()
                rel = prefix + "/" + name if prefix else name
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISDIR(info.st_mode):
                    require(rel in self.directories, "unexpected directory")
                    child = os.open(name, os.O_RDONLY | os.O_DIRECTORY |
                                    os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
                    error = None
                    try:
                        visit(rel, child, depth + 1)
                    except BaseException as caught:
                        error = caught
                    error = close_all([child], error)
                    if error is not None:
                        raise error
                    continue
                require(rel in self.manifest and stat.S_ISREG(info.st_mode)
                        and info.st_nlink == 1, "unexpected output")
                item = self.manifest[rel]
                require(info.st_dev == self.root_identity[0] and
                        info.st_uid == os.geteuid() and
                        info.st_size == item["pin"][0] and
                        stat.S_IMODE(info.st_mode) == item["mode"], "output size/mode")
                file_fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW |
                                  os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=fd)
                error = None
                try:
                    require(identity(os.fstat(file_fd)) == identity(info),
                            "output changed on open")
                    h, pos = hashlib.sha256(), 0
                    while pos < info.st_size:
                        self.limits.check()
                        block = os.pread(file_fd, min(CHUNK, info.st_size - pos), pos)
                        require(bool(block), "consumer read short")
                        h.update(block)
                        pos += len(block)
                    require(h.hexdigest() == item["pin"][1] and
                            identity(os.fstat(file_fd)) == identity(info),
                            "consumer digest/identity")
                except BaseException as caught:
                    error = caught
                error = close_all([file_fd], error)
                if error is not None:
                    raise error
                found.add(rel)
                total += info.st_blocks * 512
                require(total + TRANSPORT_CHARGE <= SCRATCH_CAP, "consumer allocation")

        visit("", self.fd, 0)
        require(found == set(self.manifest) and dirs == self.directories,
                "consumer tree membership")
        require(total + TRANSPORT_CHARGE <= SCRATCH_CAP, "final allocation")
        self.limits.floor()
        self.limits.check()
        return total

def discard(stream, size):
    while size:
        block = stream.exact(min(CHUNK, size))
        size -= len(block)


def select_into(tree, group):
    def consume(name, kind, size, stream):
        destination = None
        if group == "cmake" and name == "usr/bin/cmake":
            destination = "cmake/usr/bin/cmake"
        elif group == "cmake-data" and name.startswith("usr/share/cmake-3.31/"):
            destination = "cmake/" + name
        elif group == "ffi" and name in ("lib/libdictffi.so", "include/dict/dict.h"):
            destination = "ffi/" + name
        if destination is None or kind == b"5":
            discard(stream, size)
            return
        require(kind in (b"0", b"\0"), "selected link/special file")
        tree.write(destination, size, stream.exact,
                   "ffi" if group == "ffi" else "cmake",
                   EXPECTED.get(destination),
                   0o500 if destination.endswith("/bin/cmake") else 0o400)
    return consume


def require_tmpfs(fd):
    require(sys.platform == "linux" and ctypes.sizeof(ctypes.c_long) == 8,
            "Linux 64-bit tmpfs contract")
    libc = ctypes.CDLL(None, use_errno=True)
    call = libc.fstatfs
    call.argtypes = (ctypes.c_int, ctypes.c_void_p)
    call.restype = ctypes.c_int
    data = ctypes.create_string_buffer(256)
    require(call(fd, data) == 0 and
            ctypes.c_long.from_buffer(data).value == 0x01021994, "private tmpfs required")
    value = os.fstatvfs(fd)
    require(0 < value.f_frsize <= 65536 and value.f_blocks * value.f_frsize <= 512 * MIB,
            "outer tmpfs cap")



def elf_dynamic(operand):
    """Read only a bounded ELF64-LE program/dynamic table; never load code."""
    def at(offset, size):
        source = operand.part(offset, size)
        chunks = []
        while source.left:
            chunks.append(source.read(CHUNK))
        return b"".join(chunks)
    header = at(0, 64)
    fields = struct.unpack("<16sHHIQQQIHHHHHH", header)
    require(header[:7] == b"\x7fELF\x02\x01\x01" and
            fields[1] in (2, 3) and fields[2] == 62 and fields[3] == 1 and
            fields[8] == 64 and fields[9] == 56 and 0 < fields[10] <= 128,
            "ELF64 x86-64 header")
    raw = at(fields[5], fields[9] * fields[10])
    loads, dynamic, interpreter = [], None, None
    for offset in range(0, len(raw), 56):
        kind, flags, pos, address, physical, size, memory, align = struct.unpack(
            "<IIQQQQQQ", raw[offset:offset + 56])
        require(pos + size <= operand.before.st_size, "ELF segment range")
        if kind == 1:
            require(size <= memory, "ELF load range")
            loads.append((address, pos, size))
        elif kind == 2:
            require(dynamic is None and 0 < size <= CHUNK and size % 16 == 0,
                    "ELF dynamic range")
            dynamic = at(pos, size)
        elif kind == 3:
            require(interpreter is None and 1 < size <= 256, "ELF interpreter size")
            data = at(pos, size)
            require(data[-1:] == b"\0" and b"\0" not in data[:-1], "ELF interpreter")
            interpreter = data[:-1].decode("ascii")
    require(dynamic is not None, "ELF dynamic table")
    tags, ended = {}, False
    for offset in range(0, len(dynamic), 16):
        tag, value = struct.unpack("<qQ", dynamic[offset:offset + 16])
        if tag == 0:
            ended = True
            break
        tags.setdefault(tag, []).append(value)
    require(ended and len(tags.get(5, [])) == 1 and len(tags.get(10, [])) == 1,
            "ELF string table")
    address, size = tags[5][0], tags[10][0]
    require(0 < size <= MIB, "ELF string bound")
    positions = [pos + address - virtual for virtual, pos, length in loads
                 if virtual <= address and address + size <= virtual + length]
    require(len(positions) == 1, "ELF string mapping")
    strings = at(positions[0], size)
    def string(index):
        require(0 <= index < len(strings), "ELF string offset")
        end = strings.find(b"\0", index)
        require(index <= end <= index + 1024, "ELF string termination")
        return strings[index:end].decode("ascii")
    needed = [string(index) for index in tags.get(1, [])]
    require(len(needed) <= 128 and len(set(needed)) == len(needed) and
            all(re.fullmatch(r"[A-Za-z0-9_.+-]+", name) for name in needed),
            "ELF needed names")
    search = [string(index) for tag in (15, 29) for index in tags.get(tag, [])]
    operand.check()
    return {"needed": sorted(needed), "search": search, "interpreter": interpreter}


def library_roster(raw):
    require(type(raw) is bytes and sig(raw) == CLOSURE_PIN, "library roster pin")
    value = json.loads(raw)
    require(set(value) == {"schema", "libraries"} and
            value["schema"] == "ohm.qt.cmake-static-libraries.v1" and
            len(value["libraries"]) == 47, "library roster shape")
    rows = {item["soname"]: item for item in value["libraries"]}
    require(len(rows) == 47 and all(set(item["needed"]) <= set(rows)
                                  for item in rows.values()), "library graph closure")
    return rows


class Prepared:
    def __init__(self, tree, operands, receipt, cmake_elf, library_rows):
        self.tree, self.operands, self.receipt = tree, operands, receipt
        self.cmake_elf, self.library_rows = cmake_elf, library_rows
        self.closed = False
        self.loader = next(item for item in operands if
                           item.path == library_rows["ld-linux-x86-64.so.2"]["path"])

    def __enter__(self):
        require(not self.closed, "closed provision")
        return self

    def __exit__(self, kind, error, traceback):
        result = self.close(error)
        if result is not None and result is not error:
            raise result
        return False

    def consume(self):
        """Rehash exact outputs and borrowed operands; return paths, never launch.

        The outer owner must keep this object open and exclusively own this
        stage through every consumer. This is not a race-free executable
        handle, an admission receipt, or a replacement process supervisor.
        """
        require(not self.closed and self.tree.sealed, "unsealed/closed provision")
        for operand in self.operands:
            operand.check()
        require(sum(os.fstat(item.fd).st_blocks * 512 for item in self.operands[:3])
                <= TRANSPORT_CHARGE, "consumer transport allocation")
        allocated = self.tree.verify()
        require(identity(os.stat(self.cmake_elf["interpreter"]))
                == identity(self.loader.before), "consumer interpreter changed")
        result = {
            "cmake": self.tree.path + "/cmake/usr/bin/cmake",
            "cmake_root": self.tree.path + "/cmake/usr/share/cmake-3.31",
            "cmake_library_directory": self.tree.path + "/support",
            "ffi_library": self.tree.path + "/ffi/lib/libdictffi.so",
            "ffi_header": self.tree.path + "/ffi/include/dict/dict.h",
            "cmake_elf": dict(self.cmake_elf),
            "library_roster_pin": CLOSURE_PIN,
            "actual_tree_allocated": allocated,
            "charged_with_transport": allocated + TRANSPORT_CHARGE,
            "manifest": {key: dict(value) for key, value in self.tree.manifest.items()},
        }
        self.tree.limits.check()
        return result

    def close(self, primary=None):
        if self.closed:
            return primary
        self.closed = True
        fds = [self.tree.fd] + [x.fd for x in self.operands if x.fd is not None]
        for operand in self.operands:
            operand.fd = None
        return close_all(fds, primary)


def prepare(parent_path, leaf, input_paths, floor_fd, deadline, closure_bytes):
    """Create one absent private leaf, using already-acquired pinned inputs.

    Parent supplies a held borrowed floor FD and externally enforced deadline.
    Returned Prepared owns its tree/input FDs; floor_fd is never closed here.
    A failure is terminal for this leaf. No retry, download, cleanup deletion,
    import of extracted code, configuration, subprocess, or target launch occurs.
    """
    require(sys.flags.optimize == 0 and sys.flags.isolated and sys.flags.no_site
            and sys.dont_write_bytecode, "isolated nonoptimized no-site -B startup")
    require(type(parent_path) is str and parent_path.startswith(ROOT) and
            not parent_path.endswith("/"), "private checkout parent")
    require(type(leaf) is str and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", leaf),
            "private leaf")
    require(set(input_paths) == set(PACKAGES), "exact package roster")
    rows = library_roster(closure_bytes)
    limits = Limits(deadline, floor_fd)
    limits.floor()
    parent = open_dir(parent_path)
    root_fd = None
    operands = []
    first = None
    tree = None
    try:
        info = os.fstat(parent)
        require(info.st_uid == os.geteuid() and
                stat.S_IMODE(info.st_mode) == 0o700, "exclusive private parent")
        require_tmpfs(parent)
        # Authenticate complete input archives before creating any output.
        for name in ("cmake", "cmake-data", "ffi"):
            operands.append(Pinned(input_paths[name], PACKAGES[name], limits))
        require(sum(p.before.st_size for p in operands) <= TRANSPORT_CHARGE and
                sum(p.before.st_blocks * 512 for p in operands) <= TRANSPORT_CHARGE,
                "transport allocation charge")
        host_operands = {}
        for name, row in rows.items():
            operand = Pinned(row["path"], tuple(row["pin"]), limits)
            operands.append(operand)
            host_operands[name] = operand
            dynamic = elf_dynamic(operand)
            require(dynamic["needed"] == row["needed"] and not dynamic["search"],
                    "library dynamic contract")
        os.mkdir(leaf, 0o700, dir_fd=parent)
        root_fd = os.open(leaf, os.O_RDONLY | os.O_DIRECTORY |
                          os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent)
        tree = Tree(root_fd, parent_path + "/" + leaf, limits)
        for group, operand in zip(("cmake", "cmake-data", "ffi"), operands[:3]):
            part, codec = (operand.part(), "xz") if group == "ffi" else deb_data(operand)
            stream = Decoded(part, codec, 96 * MIB if group != "ffi" else 16 * MIB)
            tar_members(stream, select_into(tree, group))
            operand.check()
        for name, (path, pin) in LIBRARIES.items():
            operand = host_operands[name]
            require(rows[name]["path"] == path and tuple(rows[name]["pin"]) == pin,
                    "support library roster")
            tree.write("support/" + name, pin[0], operand.part().exact,
                       "support", pin)
            operand.check()
        require(set(EXPECTED) <= set(tree.manifest), "required selected outputs")
        require(all("cmake/usr/share/cmake-3.31/" + name in tree.manifest
                    for name in REQUIRED_MODULES), "required CMake modules")
        actual = tree.verify()
        cmake = Pinned(tree.path + "/cmake/usr/bin/cmake",
                       EXPECTED["cmake/usr/bin/cmake"], limits)
        operands.append(cmake)
        cmake_elf = elf_dynamic(cmake)
        require(set(cmake_elf["needed"]) <= set(rows) and
                not cmake_elf["search"], "CMake dynamic closure")
        loader = host_operands["ld-linux-x86-64.so.2"]
        require(cmake_elf["interpreter"] in
                ("/lib64/ld-linux-x86-64.so.2",
                 "/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2") and
                identity(os.stat(cmake_elf["interpreter"])) == identity(loader.before),
                "CMake interpreter identity")
        for operand in operands:
            operand.check()
        tree.sealed = True
        receipt = {
            "status": "PROVISIONED_ONLY_NOT_QUALIFIED",
            "archives": dict(PACKAGES),
            "actual_tree_allocated": actual,
            "charged_with_transport": actual + TRANSPORT_CHARGE,
            "scratch_cap": SCRATCH_CAP,
            "decoded_code_executed": False,
        }
        limits.check()
    except BaseException as error:
        first = error
    first = close_all([parent], first)
    if first is None:
        try:
            limits.check()
        except BaseException as error:
            first = error
    if first is not None:
        if tree is not None:
            tree.sealed = False
        first = close_all(([root_fd] if root_fd is not None else []) +
                          [x.fd for x in operands if x.fd is not None], first)
        raise first
    return Prepared(tree, operands, receipt, cmake_elf, rows)
