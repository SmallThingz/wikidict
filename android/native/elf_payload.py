"""App-only gate. verify_stage must have accepted the private FFI tree first."""
import json
from pathlib import Path
import re
import shutil
import sys

_TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(_TOOLS))
try:
    from native_dictffi import verify
finally:
    del sys.path[0]
if Path(verify.__file__).resolve() != _TOOLS / "native_dictffi/verify.py":
    raise ImportError("expected the checkout's native_dictffi verifier")

API, NDK, verify_stage = verify.API, verify.NDK, verify.verify_stage
TARGETS = {abi: ("armv7-linux-androideabi", "armv7a-linux-androideabi") if abi == "armeabi-v7a"
           else (triple, triple) for abi, (_, _, triple) in verify.ABIS.items()}
_APP = "libwikidict.so"


def _app_exports(report, dest):
    """Check only exported app symbols; undefined/versioned imports are not reader exports."""
    table = re.search(r"^Symbol table '\.dynsym' contains (\d+) entries:\s*Num:[^\n]*\n", report, re.M)
    verify.require(table, f"{dest}: missing dynsym")
    rows = report[table.end():].split("\n\n", 1)[0].strip().splitlines()
    verify.require(len(rows) == int(table[1]) > 0, f"{dest}: incomplete dynsym")
    entry = False
    for i, row in enumerate(rows):
        f = row.split()
        if len(f) == 9 and re.fullmatch(r"\(\d+\)", f[-1]):
            f.pop()
        verify.require(len(f) == (8 if i else 7) and f[0] == f"{i}:", f"{dest}: invalid dynsym row: {row}")
        if not i or f[6] == "UND" or f[4] == "LOCAL" or f[5] not in {"DEFAULT", "PROTECTED"}:
            continue
        verify.require(not f[7].startswith(("Java_", "JavaCritical_", "JNI_")), f"{dest}: unexpected JNI export {f[7]}")
        entry |= (f[7].partition("@@")[0] == "ANativeActivity_onCreate" and f[3:5] == ["FUNC", "GLOBAL"]
                  and f[6].isdecimal() and int(f[6]) > 0)
    verify.require(entry, f"{dest}: missing defined global ANativeActivity_onCreate")


def _ffi_members(tool, out, levels, requested):
    """Only needed for direct private edges other than libdictffi. Never adopt a sibling by filename."""
    seen, todo = set(), {verify.FFI}
    while todo and not requested <= seen:
        name = todo.pop()
        member = out / name
        verify.require(name != _APP and not member.is_symlink() and member.is_file(),
                       f"{out}: missing or indirect producer member {name}")
        seen.add(name)
        if not requested <= seen:
            todo.update(verify.needed(verify.readelf(tool, member, "-d"), member) - levels.keys() - seen)
    verify.require(requested <= seen, f"{out}: outside verified FFI closure: {sorted(requested - seen)}")


def stage_app(ndk_bin: Path, abi: str, app_so: Path, out: Path) -> None:
    """Add only the app. Caller keeps producer-verified ABI members immutable through staging."""
    ffi = out / verify.FFI
    verify.require(abi in TARGETS and out.name == abi and not out.is_symlink() and
                   ffi.is_file() and not ffi.is_symlink(), f"expected the producer-verified {abi} directory: {out}")
    verify.require(app_so.name == _APP and app_so.is_file() and not app_so.is_symlink(), f"expected regular {_APP}")
    dest = out / _APP
    with app_so.open("rb") as src:
        target = dest.open("xb")
        try:
            with target:
                shutil.copyfileobj(src, target)
            tool = ndk_bin / "llvm-readelf"
            report = verify.readelf(tool, dest, "-h", "-l", "-d", "--dyn-syms")
            verify.check_headers(report, dest, abi)
            deps = verify.needed(report, dest)  # includes the exact app SONAME check
            verify.require(verify.FFI in deps, f"{dest}: missing direct DT_NEEDED {verify.FFI}")
            verify.require(_APP not in deps, f"{dest}: app cannot depend on itself")
            _app_exports(report, dest)
            levels = json.loads((ndk_bin.parents[4] / "meta/system_libs.json").read_text())
            stubs = ndk_bin.parent / "sysroot/usr/lib" / verify.ABIS[abi][2] / str(API)
            for dep in deps & levels.keys():
                level = levels[dep]
                verify.require(type(level) is int and level <= API and (stubs / dep).is_file(),
                               f"{dest}: {dep} is not a public API-{API} {abi} library")
            private = deps - levels.keys() - {verify.FFI}
            if private:
                _ffi_members(tool, out, levels, private)
        except BaseException:
            dest.unlink()
            raise
