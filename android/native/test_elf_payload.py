"""App-gate unit cases. Synthetic inputs exercise staging, not producer qualification."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import elf_payload as elf
else:
    import elf_payload as elf


class AppGateTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.abi = "arm64-v8a"
        self.out = root / "ffi" / self.abi
        self.out.mkdir(parents=True)
        (self.out / "libdictffi.so").write_bytes(b"reader fixture")
        self.app = root / "libwikidict.so"
        self.app.write_bytes(b"app fixture")
        host = root / "toolchains/llvm/prebuilt/host"
        self.bin = host / "bin"
        self.stubs = host / "sysroot/usr/lib/aarch64-linux-android" / str(elf.API)
        self.stubs.mkdir(parents=True)
        (root / "meta").mkdir()
        (root / "meta/system_libs.json").write_text(json.dumps({"libc.so": 1, "libfuture.so": elf.API + 1}))
        for name in ("libc.so", "libprivate.so", "libfuture.so"):
            (self.stubs / name).touch()
        self.readelf = self.mock("readelf")
        self.headers = self.mock("check_headers")
        self.deps = self.mock("needed")
        self.edges = {self.app.name: {"libdictffi.so", "libc.so"}, "libdictffi.so": set()}
        self.deps.side_effect = lambda _, path: self.edges[path.name]
        self.report("FUNC GLOBAL DEFAULT 7 ANativeActivity_onCreate")

    def mock(self, name):
        p = patch.object(elf.verify, name)
        self.addCleanup(p.stop)
        return p.start()

    def report(self, *symbols):
        rows = ["0: 0000 0 NOTYPE LOCAL DEFAULT UND",
                "1: 0000 0 FUNC GLOBAL DEFAULT UND RegisterNatives"]
        rows.extend(f"{i}: 1000 16 {symbol}" for i, symbol in enumerate(symbols, 2))
        self.readelf.return_value = (f"Symbol table '.dynsym' contains {len(rows)} entries:\n"
                                     "Num: Value Size Type Bind Vis Ndx Name\n" + "\n".join(rows))

    def stage(self):
        elf.stage_app(self.bin, self.abi, self.app, self.out)

    def refused(self, reason):
        members = set(self.out.iterdir())
        with self.assertRaisesRegex(ValueError, reason):
            self.stage()
        self.assertEqual(set(self.out.iterdir()), members)
        self.assertEqual((self.out / "libdictffi.so").read_bytes(), b"reader fixture")

    def test_stage_once(self):
        self.stage()
        dest = self.out / self.app.name
        self.headers.assert_called_once_with(self.readelf.return_value, dest, self.abi)
        self.deps.assert_called_once_with(self.readelf.return_value, dest)
        with self.assertRaises(FileExistsError):
            self.stage()
        self.assertEqual(dest.read_bytes(), self.app.read_bytes())

    def test_producer_rejects_wrong_abi(self):
        self.headers.side_effect = ValueError("wrong ABI")
        self.refused("wrong ABI")
        self.deps.assert_not_called()

    def test_exports(self):
        entry = "FUNC GLOBAL DEFAULT 7 ANativeActivity_onCreate"
        for invalid in ("FUNC WEAK DEFAULT 7", "FUNC GLOBAL DEFAULT UND", "OBJECT GLOBAL DEFAULT 7",
                        "FUNC GLOBAL HIDDEN 7", "FUNC GLOBAL DEFAULT ABS"):
            with self.subTest(invalid=invalid):
                self.report(invalid + " ANativeActivity_onCreate")
                self.refused("ANativeActivity_onCreate")
        for jni in ("JNI_OnLoad", "Java_example_Foo_method"):
            self.report(entry, f"FUNC GLOBAL DEFAULT 7 {jni}")
            self.refused("JNI export")
        self.report(entry + "@OLD")
        self.refused("ANativeActivity_onCreate")
        self.report(entry + "@@APP", "FUNC GLOBAL DEFAULT UND open@LIBC (2)",
                    "FUNC GLOBAL DEFAULT 8 lzma_test_fixture")
        self.stage()  # App exports are not the raw-reader export policy.

    def test_reader_transitive_member_is_not_copied_again(self):
        mid, leaf = "libmid.so", "libleaf.so"
        (self.out / mid).touch()
        (self.out / leaf).write_bytes(b"leaf fixture")
        self.edges.update({"libdictffi.so": {mid, "libc.so"}, mid: {"libdictffi.so", leaf}})
        self.edges[self.app.name].add(leaf)
        self.stage()
        self.assertEqual((self.out / leaf).read_bytes(), b"leaf fixture")
        self.assertEqual({p.name for p in self.out.iterdir()}, {self.app.name, "libdictffi.so", mid, leaf})

    def test_private_dep_must_be_reachable_regular_and_not_self(self):
        extra = self.out / "libextra.so"
        extra.touch()
        self.edges[self.app.name].add(extra.name)
        self.refused("outside verified FFI closure")
        self.edges["libdictffi.so"].add(extra.name)
        extra.unlink()
        extra.symlink_to(self.out / "libdictffi.so")
        self.refused("indirect producer member")
        self.edges[self.app.name] = {"libdictffi.so", self.app.name}
        self.refused("depend on itself")

    def test_reader_and_public_sdk_deps(self):
        self.edges[self.app.name] = {"libc.so"}
        self.refused("missing direct")
        self.edges[self.app.name] = {"libdictffi.so", "libprivate.so"}
        self.refused("outside verified FFI closure")  # SDK file without inventory entry
        self.edges[self.app.name] = {"libdictffi.so", "libfuture.so"}
        (self.out / "libfuture.so").touch()
        self.refused("not a public")  # a local file cannot shadow a too-new platform library
        (self.stubs / "libc.so").unlink()
        self.edges[self.app.name] = {"libdictffi.so", "libc.so"}
        self.refused("not a public")

    def test_quoted_ndk_levels_still_gate_app_providers(self):
        inventory = self.bin.parents[4] / "meta/system_libs.json"
        inventory.write_text('{"libc.so":"21","libfuture.so":"32"}')
        self.edges[self.app.name].add("libfuture.so")
        self.refused("not a public")
        self.edges[self.app.name].remove("libfuture.so")
        self.stage()


if __name__ == "__main__":
    unittest.main()
