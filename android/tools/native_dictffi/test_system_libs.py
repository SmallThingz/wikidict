"""NDK inventory boundary controls; no tool execution or ELF qualification."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

if __package__:
    from . import verify
else:
    import verify


class SystemLibsTest(unittest.TestCase):
    def setUp(self):
        root = TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.meta = self.root / "meta/system_libs.json"
        self.meta.parent.mkdir()

    def parse(self, text):
        self.meta.write_text(text, encoding="utf-8")
        return verify.read_system_libs(self.meta)

    def test_normalizes_public_library_names_and_levels_without_filtering(self):
        # r29 encodes API levels as strings; the existing app fixture uses integers.
        got = self.parse('{"libc.so":"21","libGLESv1_CM.so":"21","libstdc++.so":"21",'
                         '"libicu.so":"31","libfuture.so":"32","libold.so":1}')
        self.assertEqual(got, {"libc.so": 21, "libGLESv1_CM.so": 21, "libstdc++.so": 21,
                               "libicu.so": 31, "libfuture.so": 32, "libold.so": 1})
        self.assertTrue(all(type(level) is int for level in got.values()))

    def test_invalid_levels_fail_even_for_unused_provider(self):
        for token in ('""', '"0"', '"01"', '"+21"', '"-21"', '" 21"', '"21 "', '"2.1"',
                      '"2e1"', '"２１"', '"٢١"', '0', '-1', '21.0', '2e1',
                      'true', 'false', 'null', 'NaN', '[]', '{}'):
            with self.subTest(token=token), self.assertRaises(ValueError):
                self.parse('{"libc.so":"21","libunused.so":' + token + '}')

    def test_rejects_bad_shape_names_and_duplicate_members_before_collapse(self):
        for text in ('[]', 'null', '{"libdl.so":"21"}', '{"libc.so":21,}',
                     '{"libc.so":"21","libc.so":"21"}', r'{"libc.so":"32","lib\u0063.so":21}',
                     '{"libc.so":"21","../libdl.so":21}', '{"libc.so":"21","libx.so.1":"21"}'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                self.parse(text)

    def test_stage_dispatch_passes_normalized_levels_to_each_abi(self):
        self.meta.write_text('{"libc.so":"21","libfuture.so":"32"}')
        (self.root / "source.properties").write_text("Pkg.Revision = " + verify.NDK + "\n")
        tool = self.root / "toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf"
        tool.parent.mkdir(parents=True)
        tool.touch(mode=0o700)  # existence check only; verify_abi is intercepted
        stage = self.root / "stage"
        for abi in verify.ABIS:
            (stage / abi).mkdir(parents=True)
        with patch.object(verify.sys, "platform", "linux"), patch.object(verify, "contract", return_value=(set(), 10)), \
                patch.object(verify, "verify_abi") as verify_one:
            self.assertEqual(verify.verify_stage(self.root, stage), 10)
        self.assertEqual([c.args[4] for c in verify_one.call_args_list], list(verify.ABIS))
        for c in verify_one.call_args_list:
            self.assertEqual(c.args[2], {"libc.so": 21, "libfuture.so": 32})
