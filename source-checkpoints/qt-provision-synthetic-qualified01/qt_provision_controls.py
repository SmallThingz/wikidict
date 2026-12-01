"""Focused controls for qt_provision.py. PREPARED_UNRUN.

suite(api) accepts the already authenticated provision module. No discovery,
download, target loading, subprocess or filesystem fixture is used here.
These are synthetic parser/FD/consumer controls, not exact-package compatibility
or qualification evidence. Invoking the returned suite requires separate scope.
"""
import hashlib
import lzma
import stat
import struct
import types
import unittest
from unittest import mock
import zlib


class Memory:
    def __init__(self, data, limits=None):
        self.data, self.offset, self.left = data, 0, len(data)
        self.owner = types.SimpleNamespace(limits=limits or
                                          types.SimpleNamespace(check=lambda: None))

    def read(self, size):
        value = self.data[self.offset:self.offset + min(size, self.left, 65536)]
        self.offset += len(value)
        self.left -= len(value)
        return value

    def exact(self, size):
        value = self.read(size)
        if len(value) != size:
            raise ValueError("synthetic truncated input")
        return value


def header(name, size=0, kind=b"0", link=""):
    value = bytearray(512)
    def field(start, length, data):
        if len(data) > length:
            raise ValueError("synthetic field bound")
        value[start:start + length] = data.ljust(length, b"\0")
    field(0, 100, name.encode())
    field(100, 8, b"0000400")
    field(108, 8, b"0000000")
    field(116, 8, b"0000000")
    field(124, 12, ("%011o" % size).encode())
    field(136, 12, b"00000000000")
    value[148:156] = b"        "
    value[156:157] = kind
    field(157, 100, link.encode())
    value[257:263] = b"ustar\0"
    value[263:265] = b"00"
    value[148:156] = ("%06o" % sum(value)).encode() + b"\0 "
    return bytes(value)


def member(name, data=b"", kind=b"0", link=""):
    return header(name, len(data), kind, link) + data + bytes((-len(data)) % 512)


def tar(*items):
    return b"".join(items) + bytes(1024)


def ar_item(name, body):
    h = ((name + "/").ljust(16) + "0".ljust(12) + "0".ljust(6) +
         "0".ljust(6) + "100644".ljust(8) + str(len(body)).ljust(10) + "\x60\n")
    if len(h) != 60:
        raise ValueError("synthetic ar header")
    return h.encode() + body + (b"\n" if len(body) & 1 else b"")


def deb(data, data_name="data.tar.xz"):
    return (b"!<arch>\n" + ar_item("debian-binary", b"2.0\n") +
            ar_item("control.tar.xz", b"authenticated ignored control") +
            ar_item(data_name, data))


def pax_record(key, value):
    body = key.encode() + b"=" + value.encode() + b"\n"
    size = len(body) + 2
    while True:
        raw = str(size).encode() + b" " + body
        if len(raw) == size:
            return raw
        size = len(raw)


def info(size=4, mode=None):
    return types.SimpleNamespace(st_dev=27, st_ino=77,
        st_mode=stat.S_IFREG | 0o400 if mode is None else mode, st_size=size,
        st_mtime_ns=3, st_ctime_ns=4, st_nlink=1, st_uid=1000, st_blocks=8)


def suite(api):
    class Controls(unittest.TestCase):
        def unpack(self, data, codec="tar", limit=1024 * 1024):
            rows = []
            def consume(name, kind, size, stream):
                body = bytearray()
                while size:
                    piece = stream.exact(min(size, 65536))
                    body.extend(piece)
                    size -= len(piece)
                rows.append((name, kind, bytes(body)))
            stream = api.Decoded(Memory(data), codec, limit)
            api.tar_members(stream, consume)
            return rows

        def test_real_decoders_and_exact_tar_body(self):
            raw = tar(member("./directory", b"", b"5"), member("./directory/a", b"abc"))
            gzip = zlib.compressobj(wbits=31)
            cases = [("tar", raw), ("xz", lzma.compress(raw)),
                     ("gz", gzip.compress(raw) + gzip.flush())]
            for codec, packed in cases:
                with self.subTest(codec=codec):
                    self.assertEqual(self.unpack(packed, codec),
                                     [("directory", b"5", b""),
                                      ("directory/a", b"0", b"abc")])

        def test_decoder_trailing_truncation_and_decoded_bound(self):
            raw = tar(member("a", b"x"))
            gzip = zlib.compressobj(wbits=31)
            for codec, packed in [("xz", lzma.compress(raw)),
                                  ("gz", gzip.compress(raw) + gzip.flush())]:
                for value in (packed + b"x", packed[:-1], packed + packed):
                    with self.subTest(codec=codec, bytes=len(value)):
                        with self.assertRaises((api.Refused, lzma.LZMAError, zlib.error)):
                            self.unpack(value, codec)
                with self.assertRaises(api.Refused):
                    self.unpack(packed, codec, len(raw) - 1)

        def test_tar_refusals(self):
            bad_checksum = bytearray(member("a", b"x"))
            bad_checksum[0] ^= 1
            bad_padding = bytearray(member("a", b"x"))
            bad_padding[513] = 1
            cases = [
                tar(member("../escape", b"x")),
                tar(member("/absolute", b"x")),
                tar(member("a", b"x"), member("./a", b"y")),
                tar(member("fifo", b"", b"6")),
                tar(member("link", b"", b"2", "../escape")),
                tar(member("hard", b"", b"1", "unseen")),
                tar(bytes(bad_checksum)), tar(bytes(bad_padding)),
                member("a", b"x") + bytes(512),
                tar(member("a", b"x")) + b"x",
                tar(member("metadata", pax_record("GNU.sparse.size", "1"), b"x")),
            ]
            for index, value in enumerate(cases):
                with self.subTest(index=index):
                    with self.assertRaises((api.Refused, ValueError)):
                        self.unpack(value)

        def test_long_name_pax_and_ambiguous_name(self):
            name = "directory/" + "long" * 30
            self.assertEqual(self.unpack(tar(
                member("././@LongLink", name.encode() + b"\0", b"L"),
                member("short", b"abc"))), [(name, b"0", b"abc")])
            self.assertEqual(self.unpack(tar(
                member("pax", pax_record("path", name), b"x"),
                member("short", b"abc"))), [(name, b"0", b"abc")])
            with self.assertRaises(api.Refused):
                self.unpack(tar(
                    member("././@LongLink", name.encode() + b"\0", b"L"),
                    member("pax", pax_record("path", name), b"x"),
                    member("short", b"abc")))

        def test_deb_framing_and_codec_refusal(self):
            packed = lzma.compress(tar(member("usr/bin/cmake", b"candidate")))
            def operand(raw):
                value = types.SimpleNamespace(limits=types.SimpleNamespace(check=lambda: None))
                def part(offset=0, size=None):
                    return Memory(raw[offset:] if size is None else raw[offset:offset + size])
                value.part = part
                return value
            source, codec = api.deb_data(operand(deb(packed)))
            self.assertEqual(codec, "xz")
            self.assertEqual(source.read(len(packed)), packed)
            for raw in (deb(packed) + ar_item("data.tar.xz", packed),
                        deb(packed, "data.tar.zst"),
                        deb(packed)[:-1],
                        b"badmagic" + deb(packed)[8:]):
                with self.assertRaises((api.Refused, ValueError)):
                    api.deb_data(operand(raw))

        def test_selected_links_and_special_files_never_written(self):
            tree = types.SimpleNamespace(write=mock.Mock())
            select = api.select_into(tree, "cmake-data")
            for kind in (b"1", b"2", b"6"):
                with self.assertRaises(api.Refused):
                    select("usr/share/cmake-3.31/Modules/file", kind, 0, Memory(b""))
            tree.write.assert_not_called()

        def test_selected_namespace_and_output_pin(self):
            tree = types.SimpleNamespace(write=mock.Mock())
            source = Memory(b"abcdefgh")
            api.select_into(tree, "cmake")("other", b"0", 4, source)
            self.assertEqual(source.offset, 4)
            tree.write.assert_not_called()
            api.select_into(tree, "cmake")("usr/bin/cmake", b"0", 4, source)
            call = tree.write.call_args
            self.assertEqual(call.args[:2], ("cmake/usr/bin/cmake", 4))
            self.assertEqual(call.args[3:], ("cmake", api.EXPECTED["cmake/usr/bin/cmake"], 0o500))

        def test_pinned_type_size_precedes_operand_read(self):
            limits = types.SimpleNamespace(check=lambda: None)
            for status in (info(size=999), info(mode=stat.S_IFIFO | 0o600)):
                with mock.patch.object(api, "open_dir", return_value=10), \
                     mock.patch.object(api.os, "open", return_value=11), \
                     mock.patch.object(api.os, "fstat", return_value=status), \
                     mock.patch.object(api.os, "pread") as read, \
                     mock.patch.object(api.os, "close") as close:
                    with self.assertRaises(api.Refused):
                        api.Pinned("/held/input", (4, "0" * 64), limits)
                    read.assert_not_called()
                    self.assertEqual([call.args[0] for call in close.call_args_list], [10, 11])

        def test_close_attempts_every_fd_and_preserves_primary(self):
            original = ValueError("primary")
            calls = []
            def close(fd):
                calls.append(fd)
                if fd in (1, 2):
                    raise OSError("close fault")
            with mock.patch.object(api.os, "close", side_effect=close):
                self.assertIs(api.close_all([1, 2, 3], original), original)
            self.assertEqual(calls, [3, 2, 1])
            self.assertEqual(len(original.__notes__), 2)

        def test_writer_double_fault_preserves_write_and_closes_both(self):
            tree = api.Tree.__new__(api.Tree)
            tree.sealed, tree.manifest = False, {}
            tree.data_bytes = {"cmake": 0, "ffi": 0, "support": 0}
            tree.reserve, tree.record = mock.Mock(), mock.Mock()
            tree.parent = lambda name: (20, "leaf")
            tree.limits = types.SimpleNamespace(check=lambda: None, floor=lambda: None)
            primary = OSError("write failed")
            with mock.patch.object(api.os, "open", return_value=21), \
                 mock.patch.object(api.os, "write", side_effect=primary), \
                 mock.patch.object(api.os, "close", side_effect=OSError("close failed")) as close:
                with self.assertRaises(OSError) as caught:
                    tree.write("cmake/leaf", 1, lambda size: b"x", "cmake")
            self.assertIs(caught.exception, primary)
            self.assertEqual([c.args[0] for c in close.call_args_list], [20, 21])
            self.assertEqual(tree.manifest, {})

        def test_quota_refuses_before_creation(self):
            tree = api.Tree.__new__(api.Tree)
            tree.allocation = {"already": api.SCRATCH_CAP - api.TRANSPORT_CHARGE}
            tree.limits = types.SimpleNamespace(floor=lambda: None)
            with mock.patch.object(api.os, "open") as opened:
                with self.assertRaises(api.Refused):
                    tree.reserve(1)
                opened.assert_not_called()

        def test_consumer_final_deadline_refusal(self):
            status = info()
            loader = types.SimpleNamespace(fd=4, path="/loader", before=status, check=lambda: None)
            archives = [types.SimpleNamespace(fd=i, path="/archive" + str(i),
                        before=status, check=lambda: None) for i in (1, 2, 3)]
            failure = api.Refused("final deadline")
            tree = types.SimpleNamespace(sealed=True, path="/private", manifest={},
                verify=lambda: 4096,
                limits=types.SimpleNamespace(check=mock.Mock(side_effect=failure)))
            prepared = api.Prepared(tree, archives + [loader], {},
                {"interpreter": "/loader"}, {"ld-linux-x86-64.so.2": {"path": "/loader"}})
            with mock.patch.object(api.os, "stat", return_value=status), \
                 mock.patch.object(api.os, "fstat", return_value=status):
                with self.assertRaises(api.Refused) as caught:
                    prepared.consume()
            self.assertIs(caught.exception, failure)

        def test_actual_elf_parser_and_needed_name_refusal(self):
            def image(name, string_bound=None):
                body = bytearray(1024)
                ident = b"\x7fELF\x02\x01\x01" + bytes(9)
                body[:64] = struct.pack("<16sHHIQQQIHHHHHH", ident,
                    3, 62, 1, 0, 64, 0, 0, 64, 56, 3, 0, 0, 0)
                strings = name.encode() + b"\0"
                interp = b"/lib64/ld-linux-x86-64.so.2\0"
                body[64:120] = struct.pack("<IIQQQQQQ", 1, 4, 0, 0, 0, 1024, 1024, 4096)
                body[120:176] = struct.pack("<IIQQQQQQ", 2, 4, 256, 256, 0, 64, 64, 8)
                body[176:232] = struct.pack("<IIQQQQQQ", 3, 4, 700, 700, 0,
                                            len(interp), len(interp), 1)
                tags = ((5, 512), (10, len(strings) if string_bound is None else string_bound),
                        (1, 0), (0, 0))
                body[256:320] = b"".join(struct.pack("<qQ", *tag) for tag in tags)
                body[512:512 + len(strings)] = strings
                body[700:700 + len(interp)] = interp
                data = bytes(body)
                return types.SimpleNamespace(before=types.SimpleNamespace(st_size=len(data)),
                    part=lambda offset=0, size=None: Memory(
                        data[offset:] if size is None else data[offset:offset + size]),
                    check=lambda: None)
            self.assertEqual(api.elf_dynamic(image("libc.so.6")),
                {"needed": ["libc.so.6"], "search": [],
                 "interpreter": "/lib64/ld-linux-x86-64.so.2"})
            with self.assertRaises(api.Refused):
                api.elf_dynamic(image("../outside"))
            with self.assertRaises(api.Refused):
                api.elf_dynamic(image("libc.so.6", api.MIB + 1))

        def test_roster_digest_refusal_before_json(self):
            with mock.patch.object(api.json, "loads") as decode:
                with self.assertRaises(api.Refused):
                    api.library_roster(b"{}")
                decode.assert_not_called()

    return unittest.defaultTestLoader.loadTestsFromTestCase(Controls)
