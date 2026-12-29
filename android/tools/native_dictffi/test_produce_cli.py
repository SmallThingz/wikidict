"""Real CLI boundaries, with exactly one *optional* external-tool operation.

Default cases start only Python, never Zig or the NDK. To opt in, select
WIKIDICT_TEST_FFI_PHASE=object or link and set WIKIDICT_TEST_FFI_ABI
and WIKIDICT_TEST_FFI_WORK to a suitable existing scratch parent.
Object needs WIKIDICT_TEST_FFI_SYSROOT and WIKIDICT_TEST_FFI_XZ (optionally
WIKIDICT_TEST_FFI_ZIG and WIKIDICT_TEST_FFI_PROJECT). Link needs WIKIDICT_TEST_FFI_NDK and an existing
WIKIDICT_TEST_FFI_OBJECT of that ABI. Link never creates an input object.
Use the producer in a complete source checkout. No target DSO is executed.
"""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

if __package__:
    from . import produce
else:
    import produce


def cli(*args, check=True):
    return subprocess.run([sys.executable, "-B", produce.__file__, *args], stdin=subprocess.DEVNULL,
                          check=check, text=True, stderr=None if check else subprocess.PIPE)


class CliBoundary(unittest.TestCase):
    def test_existing_object_output_rejected_before_compiler_or_kit(self):
        with TemporaryDirectory() as td:
            root = Path(td)
            out = root / "kept.o"
            out.write_bytes(b"existing output")
            proc = cli("object", "--abi", "x86", "--sysroot", root / "absent",
                       "--xz-include", root / "absent", "--zig", root / "absent",
                       "--out", out, check=False)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn(str(out), proc.stderr)
            self.assertEqual(out.read_bytes(), b"existing output")
            self.assertEqual(list(root.iterdir()), [out])

    def test_invalid_object_job_count_never_starts_zig(self):
        with TemporaryDirectory() as td:
            root = Path(td)
            proc = cli("object", "--abi", "x86_64", "--sysroot", root, "--project", root,
                       "--xz-include", root, "--jobs", "0", "--zig", sys.executable,
                       "--out", root / "reader.o", check=False)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("positive --jobs", proc.stderr)
            self.assertEqual(list(root.iterdir()), [])

    def test_adapter_does_not_install_into_project_or_add_host_headers(self):
        # Exercise filesystem layout only. No fixture is a compilable project or SDK.
        with TemporaryDirectory() as td:
            work, xz, project = (Path(td) / d for d in ("work", "xz", "project"))
            work.mkdir()
            project.mkdir()
            for name in ("build.zig", "build.zig.zon"):
                (project / name).write_text("unchanged")
            (xz / "lzma").mkdir(parents=True)
            for name in ("lzma.h", "lzma/base.h", "stdint.h", "lzma/unused.c"):
                (xz / name).write_text(name)
            produce.prepare_adapter(work, xz, project)
            self.assertEqual((work / "project").resolve(), project)
            self.assertEqual((work / "build.zig").read_text(), produce.ADAPTER)
            self.assertEqual((work / "build.zig.zon").read_text(), produce.MANIFEST)
            staged = {p.relative_to(work / "include").as_posix(): p.read_text()
                      for p in (work / "include").rglob("*") if p.is_file()}
            self.assertEqual(staged, {"lzma.h": "lzma.h", "lzma/base.h": "lzma/base.h"})
            self.assertEqual({p.name: p.read_text() for p in project.iterdir()},
                             {"build.zig": "unchanged", "build.zig.zon": "unchanged"})

    @unittest.skipUnless(os.environ.get("WIKIDICT_TEST_FFI_PHASE"), "real inputs and explicit phase required")
    def test_selected_real_phase(self):
        def setting(name):
            return os.environ["WIKIDICT_TEST_FFI_" + name]

        phase, abi = setting("PHASE"), setting("ABI")
        self.assertIn(phase, ("object", "link"))
        self.assertIn(abi, produce.verify.ABIS)
        with TemporaryDirectory(dir=Path(setting("WORK")).resolve(strict=True)) as td:
            root = Path(td)
            if phase == "object":
                out = root / "reader.o"
                cli("object", "--abi", abi, "--sysroot", setting("SYSROOT"), "--xz-include", setting("XZ"),
                    "--project", os.environ.get("WIKIDICT_TEST_FFI_PROJECT", produce.verify.ROOT),
                    "--zig", os.environ.get("WIKIDICT_TEST_FFI_ZIG", "zig"), "--out", out)
                produce.check_object(out, abi)
            else:
                obj = Path(setting("OBJECT")).resolve(strict=True)
                with obj.open("rb") as f:
                    before = hashlib.file_digest(f, "sha256").digest()
                out = root / abi
                cli("link", "--abi", abi, "--ndk", setting("NDK"), "--object", obj, "--out", out)
                self.assertEqual({p.name for p in out.iterdir()}, {produce.verify.FFI})
                with obj.open("rb") as f:
                    self.assertEqual(hashlib.file_digest(f, "sha256").digest(), before)
            self.assertEqual(list(root.iterdir()), [out])


if __name__ == "__main__":
    unittest.main()
