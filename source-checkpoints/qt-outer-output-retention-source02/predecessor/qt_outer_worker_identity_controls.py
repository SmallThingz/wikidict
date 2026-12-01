"""Focused opened-identity handoff controls. PREPARED_UNRUN.

suite(api) receives authenticated qt_outer_worker source. All file operations
are mocked. No worker invocation, provisioning, subprocess or target occurs.
These cases test identity propagation, not a runtime admission policy.
"""
import hashlib
import stat
import types
import unittest
from unittest import mock


def info(data, inode=77):
    return types.SimpleNamespace(st_dev=27, st_ino=inode,
        st_mode=stat.S_IFREG | 0o500, st_size=len(data), st_mtime_ns=3,
        st_ctime_ns=4, st_nlink=1)


def state():
    value = types.SimpleNamespace(first=None, errors=[], artifacts={}, check=mock.Mock())
    def record(error, phase):
        if value.first is None:
            value.first = error
        value.errors.append((phase, error))
    value.error = record
    return value


def suite(api):
    class Controls(unittest.TestCase):
        def test_read_returns_identity_from_the_verified_opened_file(self):
            raw = b"\x7fELFproof"
            opened = info(raw)
            work = state()
            expected = (len(raw), hashlib.sha256(raw).hexdigest())
            closed = mock.Mock()
            with mock.patch.multiple(api.os, open=mock.Mock(return_value=40),
                    read=mock.Mock(side_effect=[raw[:3], raw[3:], b""]),
                    fstat=mock.Mock(return_value=opened),
                    stat=mock.Mock(return_value=opened), close=closed):
                result = api.read_file(work, "/bound/program", expected,
                                       maximum=64, with_identity=True)
                closed.assert_called_once_with(40)
            self.assertEqual(result, (raw, (27, 77, stat.S_IFREG | 0o500,
                                           len(raw), 3, 4, 1)))
            self.assertIsNone(work.first)

        def test_default_read_keeps_bytes_only_api(self):
            raw = b"content"
            opened = info(raw)
            with mock.patch.multiple(api.os, open=mock.Mock(return_value=40),
                    read=mock.Mock(side_effect=[raw, b""]),
                    fstat=mock.Mock(return_value=opened),
                    stat=mock.Mock(return_value=opened), close=mock.Mock()):
                result = api.read_file(state(), "/bound/file", maximum=64)
            self.assertIs(type(result), bytes)
            self.assertEqual(result, raw)

        def test_named_replacement_during_read_is_refused(self):
            raw = b"content"
            work = state()
            closed = mock.Mock()
            with mock.patch.multiple(api.os, open=mock.Mock(return_value=40),
                    read=mock.Mock(side_effect=[raw, b""]),
                    fstat=mock.Mock(return_value=info(raw)),
                    stat=mock.Mock(return_value=info(raw, inode=78)),
                    close=closed):
                with self.assertRaises(api.Refused) as caught:
                    api.read_file(work, "/bound/file", maximum=64, with_identity=True)
                closed.assert_called_once_with(40)
            self.assertIs(work.first, caught.exception)

        def test_read_pin_failure_survives_close_failure(self):
            raw = b"content"
            opened = info(raw)
            work = state()
            close_error = OSError("close fault")
            with mock.patch.multiple(api.os, open=mock.Mock(return_value=40),
                    read=mock.Mock(side_effect=[raw, b""]),
                    fstat=mock.Mock(return_value=opened),
                    stat=mock.Mock(return_value=opened),
                    close=mock.Mock(side_effect=close_error)):
                with self.assertRaises(api.Refused) as caught:
                    api.read_file(work, "/bound/file", (len(raw), "0" * 64),
                                  maximum=64, with_identity=True)
            self.assertIs(work.first, caught.exception)
            self.assertIn(("read_fd_close", close_error), work.errors)

        def test_artifact_uses_read_identity_without_a_fresh_stat(self):
            raw = b"\x7fELFproof"
            original = (27, 77, stat.S_IFREG | 0o500, len(raw), 3, 4, 1)
            work = state()
            path = "/bound/program"
            with mock.patch.object(api, "read_file", return_value=(raw, original)) as read, \
                 mock.patch.object(api.os, "stat", side_effect=AssertionError("unbound restat")):
                result = api.artifact(work, path)
            read.assert_called_once_with(work, path, maximum=128*api.MIB, with_identity=True)
            self.assertEqual(result, ((len(raw), hashlib.sha256(raw).hexdigest()), original))
            self.assertEqual(work.artifacts, {path: result})

        def test_external_replacement_cannot_inherit_old_content_pin(self):
            raw = b"tool"
            old = (27, 77, stat.S_IFREG | 0o500, len(raw), 3, 4, 1)
            alias, resolved = "/bound/tool-alias", "/bound/tool"
            pin = [len(raw), hashlib.sha256(raw).hexdigest()]
            gates = {"external_files": {alias: {"resolved": resolved, "pin": pin}}}
            work = state()
            with mock.patch.object(api, "read_file", return_value=(raw, old)), \
                 mock.patch.object(api.os.path, "realpath", return_value=resolved), \
                 mock.patch.object(api.os, "statvfs",
                                   return_value=types.SimpleNamespace(f_flag=api.os.ST_RDONLY)), \
                 mock.patch.object(api.os, "stat", return_value=info(raw, inode=78)):
                with self.assertRaises(api.Refused):
                    api.external_check(work, gates)

        def test_external_binding_keeps_exact_read_identity(self):
            raw = b"tool"
            opened = info(raw)
            original = (27, 77, stat.S_IFREG | 0o500, len(raw), 3, 4, 1)
            alias, resolved = "/bound/tool-alias", "/bound/tool"
            pin = [len(raw), hashlib.sha256(raw).hexdigest()]
            gates = {"external_files": {alias: {"resolved": resolved, "pin": pin}}}
            work = state()
            with mock.patch.object(api, "read_file", return_value=(raw, original)) as read, \
                 mock.patch.object(api.os.path, "realpath", return_value=resolved), \
                 mock.patch.object(api.os, "statvfs",
                                   return_value=types.SimpleNamespace(f_flag=api.os.ST_RDONLY)), \
                 mock.patch.object(api.os, "stat", return_value=opened) as named:
                result = api.external_check(work, gates)
            read.assert_called_once_with(work, resolved, pin, 128*api.MIB, with_identity=True)
            named.assert_called_once_with(alias)
            self.assertEqual(result, {alias: (resolved, original, tuple(pin))})

    return unittest.defaultTestLoader.loadTestsFromTestCase(Controls)
