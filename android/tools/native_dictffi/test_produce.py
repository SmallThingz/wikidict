"""CLI, argv, header-kit and filesystem publication contracts; no compiler or ELF inputs."""

from contextlib import redirect_stderr
import errno
import io
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

if __package__:
    from . import produce
else:
    import produce


# Independent expectations: Zig target, Zig CPU, Clang target, unversioned NDK tuple.
TARGETS = {
    "armeabi-v7a": ("arm-linux-androideabi.31", "baseline+v7a+vfp3d16",
                    "armv7a-linux-androideabi31", "arm-linux-androideabi"),
    "arm64-v8a": ("aarch64-linux-android.31", "baseline+reserve_x18",
                  "aarch64-linux-android31", "aarch64-linux-android"),
    "x86": ("x86-linux-android.31", "pentium4", "i686-linux-android31", "i686-linux-android"),
    "x86_64": ("x86_64-linux-android.31", "baseline", "x86_64-linux-android31", "x86_64-linux-android"),
}


class CommandLine(unittest.TestCase):
    def test_object_accepts_either_header_source(self):
        for source, key in (("--sysroot", "sysroot"), ("--ndk", "ndk")):
            with self.subTest(source=source):
                a = produce.parse_args(["object", "--abi", "armeabi-v7a", source, "kit",
                                        "--xz-include", "xz", "--out", "reader.o",
                                        "--jobs", "3", "--zig", "my-zig"])
                self.assertEqual((a.mode, a.abi, str(getattr(a, key)), str(a.xz_include), str(a.out),
                                  a.jobs, str(a.zig)), ("object", "armeabi-v7a", "kit", "xz", "reader.o", 3, "my-zig"))
                self.assertIsNone(getattr(a, "ndk" if key == "sysroot" else "sysroot"))

    def test_link_and_all_have_distinct_outputs(self):
        a = produce.parse_args(["link", "--abi", "x86", "--ndk", "ndk", "--object", "reader.o",
                                "--out", str(Path("stage") / "x86")])
        self.assertEqual((a.mode, a.abi, a.object, a.ndk, a.out),
                         ("link", "x86", Path("reader.o"), Path("ndk"), Path("stage/x86")))
        a = produce.parse_args(["all", "--ndk", "ndk", "--xz-include", "xz", "--out", "stage"])
        self.assertEqual((a.mode, a.ndk, a.xz_include, a.out, a.jobs, a.zig),
                         ("all", Path("ndk"), Path("xz"), Path("stage"), 1, "zig"))

    def test_link_rejects_wrong_destination_before_opening_ndk(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            args = produce.parse_args(["link", "--abi", "x86", "--out", str(root / "x86_64"),
                                       "--ndk", str(root / "absent-ndk"), "--object", str(root / "absent.o")])
            with self.assertRaisesRegex(ValueError, "x86"):
                produce.produce(args)
            self.assertEqual(list(root.iterdir()), [])

    def test_reject_invalid_phase_options(self):
        obj = ["object", "--abi", "x86", "--xz-include", "xz", "--out", "reader.o"]
        link = ["link", "--abi", "x86", "--object", "reader.o", "--out", "x86"]
        all_ = ["all", "--ndk", "ndk", "--xz-include", "xz", "--out", "stage"]
        for args in ([], obj, obj + ["--ndk", "ndk", "--sysroot", "sys"],
                     ["object", "--abi", "armv7", "--sysroot", "sys", "--xz-include", "xz", "--out", "reader.o"],
                     obj + ["--sysroot", "sys", "--jobs", "NaN"],
                     link, link + ["--sysroot", "sys"], link + ["--ndk", "ndk", "--xz-include", "xz"],
                     link + ["--ndk", "ndk", "--zig", "zig"],
                     ["link", "--abi", "x86", "--ndk", "ndk", "--out", "x86"],
                     all_ + ["--abi", "x86"], all_ + ["--object", "reader.o"]):
            with self.subTest(args=args), redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    produce.parse_args(args)
                self.assertEqual(failure.exception.code, 2)


class DriverArguments(unittest.TestCase):
    maxDiff = None

    def test_exact_argument_vectors(self):
        pre = Path("/toolchains/llvm/prebuilt/linux-x86_64")
        sysroot = pre / "sysroot"
        common = sysroot / "usr/include"
        work, zig = Path("/work with spaces"), Path("/custom/bin/zig")
        for abi, (target, cpu, driver, triple) in TARGETS.items():
            with self.subTest(abi=abi):
                prefix = work / abi
                obj, exports = work / "retained object.o", work / "exports.map"
                dso = work / "stage" / abi / "libdictffi.so"
                self.assertEqual(list(map(str, produce.object_argv(abi, zig, work, prefix, sysroot, 3))), [
                    str(zig), "build", "--system", str(work / "packages"), "--cache-dir", str(work / "cache"),
                    "--prefix", str(prefix), "-j3", f"-Dtarget={target}", f"-Dcpu={cpu}",
                    f"-Dkit={prefix / 'libc.txt'}", f"-Dxz={work / 'include'}",
                    f"-Dabi-inc={common / triple}", f"-Dsys-inc={common}",
                ])
                self.assertEqual(list(map(str, produce.link_argv(abi, pre, obj, exports, dso))), [
                    str(pre / "bin/clang"), "--no-default-config", f"--target={driver}", f"--sysroot={sysroot}",
                    "-fuse-ld=lld", f"--ld-path={pre / 'bin/ld.lld'}", "-shared", "-s",
                    "-Wl,-z,defs,-soname,libdictffi.so,-z,max-page-size=16384",
                    "-Wl,-z,common-page-size=16384,-z,relro,-z,now,-z,noexecstack",
                    "-Xlinker", "--version-script", "-Xlinker", str(exports),
                    "-Wl,--no-undefined-version,--exclude-libs,ALL,--as-needed",
                    str(obj), "-ldl", "-lm", "-o", str(dso),
                ])


class HeaderKit(unittest.TestCase):
    def test_only_selected_tuple_and_common_headers_are_required(self):
        for abi, (_, _, _, triple) in TARGETS.items():
            with self.subTest(abi=abi), TemporaryDirectory() as tmp:
                root = Path(tmp).resolve()
                sysroot = root / "prebuilt" / "sysroot"
                common = sysroot / "usr/include"
                specific = common / triple
                arch_header, stdint = specific / "asm/unistd.h", common / "stdint.h"
                arch_header.parent.mkdir(parents=True)
                arch_header.write_text("/* target syscall header sentinel */\n")
                stdint.write_text("/* common header sentinel */\n")
                kit = root / "libc.txt"
                produce.object_kit(kit, sysroot, abi)
                fields = dict(line.split("=", 1) for line in kit.read_text().splitlines()
                              if line.strip() and not line.startswith("#"))
                crt = str(sysroot / "usr/lib" / triple / "31")
                self.assertEqual(fields, dict(include_dir=str(specific), sys_include_dir=str(common),
                                             crt_dir=crt, cc_dir=crt, msvc_lib_dir="", kernel32_lib_dir="",
                                             darwin_sdk_dir=""))
                self.assertFalse((sysroot / "usr/lib").exists())
                self.assertFalse((sysroot.parent / "bin").exists())
                for header in (arch_header, stdint):
                    header.unlink()
                    with self.subTest(missing=header.name), self.assertRaises((OSError, ValueError)):
                        produce.object_kit(root / "missing.txt", sysroot, abi)
                    header.write_text("/* restored sentinel */\n")


@unittest.skipUnless(sys.platform in ("linux", "darwin"), "requires a supported no-replace rename")
class Publication(unittest.TestCase):
    def test_publishes_file_and_directory_by_rename(self):
        for directory in (False, True):
            with self.subTest(directory=directory), TemporaryDirectory() as tmp:
                stage, dest = Path(tmp) / "candidate", Path(tmp) / "published"
                if directory:
                    stage.mkdir()
                (stage / "member" if directory else stage).write_bytes(b"payload")
                original = stage.stat()
                produce.publish(stage, dest)
                self.assertFalse(stage.exists())
                self.assertEqual(dest.stat().st_ino, original.st_ino)
                self.assertEqual((dest / "member" if directory else dest).read_bytes(), b"payload")

    def test_collision_after_preflight_preserves_both_entries(self):
        for kind in ("file", "empty directory", "nonempty directory"):
            with self.subTest(kind=kind), TemporaryDirectory() as tmp:
                stage, dest = Path(tmp) / "candidate", Path(tmp) / "published"
                if kind != "file":
                    stage.mkdir()
                candidate = stage if kind == "file" else stage / "candidate-only"
                candidate.write_bytes(b"candidate")
                self.assertFalse(dest.exists())
                if kind == "file":
                    dest.write_bytes(b"incumbent")
                else:
                    dest.mkdir()
                    if kind == "nonempty directory":
                        (dest / "incumbent-only").write_bytes(b"incumbent")
                old_stage, old_dest = stage.stat(), dest.stat()
                with self.assertRaises(OSError) as refused:
                    produce.publish(stage, dest)
                self.assertIn(refused.exception.errno, (errno.EEXIST, errno.ENOTEMPTY))
                self.assertEqual((stage.stat().st_ino, dest.stat().st_ino), (old_stage.st_ino, old_dest.st_ino))
                self.assertEqual(candidate.read_bytes(), b"candidate")
                if kind == "file":
                    self.assertEqual(dest.read_bytes(), b"incumbent")
                else:
                    self.assertEqual(sorted(p.name for p in dest.iterdir()),
                                     [] if kind == "empty directory" else ["incumbent-only"])
                    if kind == "nonempty directory":
                        self.assertEqual((dest / "incumbent-only").read_bytes(), b"incumbent")


if __name__ == "__main__":
    unittest.main()
