"""Read-only static gate for a raw-WIKBLB Android dictffi stage.

Both producer and packager pass an immutable tree: <ffi-root>/<abi>/lib*.so.
Only DT_NEEDED edges from libdictffi.so count. SDK providers are public stubs
from the selected ABI/API, never arbitrary siblings or host libraries. This
does not execute code, inspect APK ZIP alignment, or prove device loader
behavior or runtime ABI return values. Raw-only describes the projected input;
stock optional dlopen paths are not DT_NEEDED edges.
"""
import argparse
from collections import defaultdict
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import sys

NDK = "29.0.14206865"
API = 31
FFI = "libdictffi.so"
ABIS = {
    "arm64-v8a": ("ELF64", "AArch64", "aarch64-linux-android"),
    "armeabi-v7a": ("ELF32", "ARM", "arm-linux-androideabi"),
    "x86_64": ("ELF64", "Advanced Micro Devices X86-64", "x86_64-linux-android"),
    "x86": ("ELF32", "Intel 80386", "i686-linux-android"),
}
LIB = re.compile(r"lib[A-Za-z0-9_.+-]+\.so")
ROOT = Path(__file__).resolve().parents[3]


def require(ok, why):
    if not ok:
        raise ValueError(why)


def read_system_libs(path: Path) -> dict[str, int]:
    """Normalize r29's decimal strings and existing integer inventories at ingress."""
    def pairs(items):
        result = {}
        for name, level in items:
            require(LIB.fullmatch(name), f"{path}: invalid library name {name!r}")
            require(name not in result, f"{path}: duplicate library {name!r}")
            if isinstance(level, str) and re.fullmatch(r"[1-9][0-9]*", level):
                level = int(level)
            require(type(level) is int and level > 0, f"{path}: invalid API level for {name}")
            result[name] = level
        return result

    levels = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=pairs)
    require(isinstance(levels, dict) and "libc.so" in levels, f"{path}: missing NDK system library inventory")
    return levels


def one(pattern, text, context):
    hits = re.findall(pattern, text, re.MULTILINE)
    require(len(hits) == 1, f"{context}: missing or ambiguous {pattern}")
    return hits[0]


def contract():
    header = (ROOT / "renderer/src/ffi/dict.h").read_text()
    header = re.sub(r"/\*.*?\*/|//[^\n]*", "", header, flags=re.S)
    public = set(re.findall(r"\b(dict_\w+)\s*\([^();]*\)\s*;", header))
    version = one(r"^#define\s+DICT_ABI_VERSION\s+(\d+)u?$", header, "dict.h")
    require("dict_abi_version" in public and re.search(
        r"\buint32_t\s+dict_abi_version\s*\(\s*void\s*\)\s*;", header), "missing ABI version probe")
    require(version == "10", f"expected dict.h ABI 10, found {version}")
    return public, int(version)


def readelf(tool, path, *options):
    tool = Path(tool).absolute()
    real = tool.resolve(strict=True)
    require(tool.name == "llvm-readelf" and tool.parent.name == "bin" and
            tool.parents[2].parts[-3:] == ("toolchains", "llvm", "prebuilt") and
            real.parent == tool.parent.resolve() and real.name in {"llvm-readelf", "llvm-readobj"},
            f"not an NDK llvm-readelf: {tool}")
    p = subprocess.run([tool, "--elf-output-style=GNU", "--wide", *options, path],
                       env={"LC_ALL": "C"}, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
    require(p.returncode == 0 and not re.search(r"\b(?:warning|error):", p.stderr, re.I),
            f"{path}: llvm-readelf ({p.returncode}): {p.stderr.strip()}")
    return p.stdout


def section_bytes(report, path, name):
    # -W -S: [Nr] Name Type Address Off Size ... ; read bytes, not a formatted hexdump.
    off, size = one(r"^\s*\[\s*\d+\]\s+" + re.escape(name) +
                    r"\s+\S+\s+[\da-fA-F]+\s+([\da-fA-F]+)\s+([\da-fA-F]+)\s", report, path)
    off, size = int(off, 16), int(size, 16)
    require(off + size <= path.stat().st_size, f"{path}: truncated {name}")
    with path.open("rb") as f:
        f.seek(off)
        return f.read(size)


def android_note(report, path):
    note = section_bytes(report, path, ".note.android.ident")
    require(len(note) >= 24 and note[12:20] == b"Android\0", f"{path}: missing Android CRT note")
    return note


def check_headers(report, path, abi):
    """Check an NDK readelf -W -h -l report for a staged DSO (including the app)."""
    def field(name):
        return one(r"^[ \t]*" + name + r":[ \t]+(.+)$", report, path).strip()

    cls, machine, _ = ABIS[abi]
    require(field("Class") == cls and field("Machine") == machine and
            field("Data") == "2's complement, little endian" and field("Type").split()[0] == "DYN" and
            field("OS/ABI") in {"UNIX - System V", "UNIX - GNU", "UNIX - Linux"} and
            int(field("Entry point address"), 16) == 0, f"{path}: expected little-endian {abi} shared object")
    flags = int(field("Flags").split(",")[0], 16)
    require(flags in ((0x5000000, 0x5000200) if abi == "armeabi-v7a" else (0,)), f"{path}: wrong ELF flags")
    loads = re.findall(r"^[ \t]*LOAD[ \t]+(.+)$", report, re.M)
    require(loads and re.search(r"^\s*DYNAMIC\s+0x", report, re.M) and
            not re.search(r"^\s*INTERP\s+0x", report, re.M), f"{path}: not a loadable DSO")
    size = path.stat().st_size
    executable = False
    for row in loads:
        cols = row.split()
        require(len(cols) >= 7, f"{path}: invalid PT_LOAD: {row}")
        off, addr, _, filesz, memsz, align = (int(v, 16) for v in (*cols[:5], cols[-1]))
        perms = set("".join(cols[5:-1]))
        require(perms <= set("RWE") and not {"W", "E"} <= perms, f"{path}: invalid permissions: {row}")
        executable |= "E" in perms and filesz > 0
        require(filesz <= memsz and off + filesz <= size and align >= (16384 if cls == "ELF64" else 4096)
                and not (align & (align - 1)) and (addr - off) % align == 0, f"{path}: invalid PT_LOAD: {row}")
    require(executable, f"{path}: no executable PT_LOAD")


def needed(report, path):
    """Check SONAME/DSO tags and return DT_NEEDED basenames; no app or reader policy."""
    count = int(one(r"^Dynamic section at offset 0x[\da-fA-F]+ contains (\d+) entries:$", report, path))
    tags = re.findall(r"^[ \t]*(0x[\da-fA-F]+)[ \t]+\(?([A-Z][A-Z0-9_]*)\)?[ \t]+([^\n]*)$", report, re.M)
    require(len(tags) == count > 0 and int(tags[-1][0], 16) == 0, f"{path}: incomplete dynamic table")
    sonames, deps = [], []
    for raw, tag, value in tags:
        require(tag not in {"TEXTREL", "RPATH", "RUNPATH", "AUXILIARY", "FILTER"} and not
                (tag in {"FLAGS_1", "FLAGS"} and re.search(r"\b(PIE|TEXTREL)\b", value)), f"{path}: {tag} {value}")
        number = int(raw, 16)
        if number in (1, 14):  # DT_NEEDED / DT_SONAME
            m = re.fullmatch(r"(?:Shared library|Library soname): \[([^\]]+)\]", value.strip())
            require(m and LIB.fullmatch(m[1]), f"{path}: unsupported {tag}: {value}")
            (deps if number == 1 else sonames).append(m[1])
    require(sonames == [path.name], f"{path}: expected SONAME {path.name}, got {sonames}")
    return set(deps)


@dataclass
class Symbols:
    # Keys are bare (unversioned/default) and/or qualified (name@version).
    provides: dict
    imports: list
    public: set  # (spelling, type, binding, section-defined)


def symbols(report, path, sdk=False):
    table = re.search(r"^Symbol table '\.dynsym' contains (\d+) entries:\s*Num:[^\n]*\n", report, re.M)
    require(table, f"{path}: missing dynamic symbols")
    count = int(table[1])
    rows = report[table.end():].split("\n", count)[:count]
    require(len(rows) == count > 0, f"{path}: incomplete dynsym")
    provides, imports, public = defaultdict(set), [], set()
    versym = None
    for i, row in enumerate(rows):
        fields = row.split()
        # GNU may append the version index as a separate '(2)' column.
        if fields and re.fullmatch(r"\(\d+\)", fields[-1]):
            fields.pop()
        require(len(fields) in (7, 8) and fields[0] == f"{i}:", f"{path}: unexpected dynsym row {row}")
        if i == 0:
            continue
        require(len(fields) == 8, f"{path}: unnamed dynamic symbol")
        _, _, _, typ, bind, vis, section, name = fields
        bare = name.split("@", 1)[0]
        if section == "UND":
            if not sdk and bind != "WEAK":
                require(bind == "GLOBAL" and vis == "DEFAULT", f"{path}: unsupported import {name}")
                index = None
                if "@" in name:
                    if versym is None:
                        versym = section_bytes(report, path, ".gnu.version")
                        require(len(versym) == 2 * len(rows), f"{path}: incomplete GNU versym table")
                    index = int.from_bytes(versym[2*i:2*i+2], "little") & 0x7fff
                imports.append((name, typ, index))
        elif bind != "LOCAL" and vis in {"DEFAULT", "PROTECTED"}:
            if path.name == FFI:
                public.add((bare if "@@" in name else name, typ, bind, section.isdecimal() and int(section) > 0))
            provides[name.replace("@@", "@")].add(typ)
            if "@@" in name:
                provides[bare].add(typ)
    return Symbols(provides, imports, public)


def version_owners(report):
    owners = {}
    current = None
    for line in report.splitlines():
        m = re.match(r"\s*0x\w+:\s+Version:\s*\d+\s+File:\s*(\S+)\s+Cnt:", line)
        if m:
            current = m[1]
        elif current:
            m = re.match(r"\s*0x\w+:\s+Name:\s*(\S+)\s+Flags:.*\bVersion:\s*(\d+)", line)
            if m:
                owners[int(m[2])] = (current, m[1])
    return owners


def closure(start, edges):
    reached, pending = set(), [start]
    while pending:
        name = pending.pop()
        if name not in reached:
            reached.add(name)
            pending.extend(edges.get(name, ()))
    return reached


def compatible(typ, types):
    return types and (typ == "NOTYPE" or typ in types or "NOTYPE" in types or
                      (typ == "FUNC" and "IFUNC" in types))


def verify_abi(tool, stubdir, levels, stage, abi, public):
    directory = stage / abi
    require(directory.is_dir() and not directory.is_symlink(), f"missing or indirect ABI directory: {directory}")
    files = {}
    for p in directory.iterdir():
        require(LIB.fullmatch(p.name) and p.is_file() and not p.is_symlink() and p.name not in levels,
                f"unexpected stage member: {p}")
        files[p.name] = p
    edges, syms, owners = {}, {}, {}
    pending = [FFI]
    while pending:
        name = pending.pop()
        if name in syms:
            continue
        if name in levels:
            stub = stubdir / name
            require(type(levels[name]) is int and levels[name] <= API and stub.is_file(),
                    f"{abi}: no public API-{API} stub for {name}")
            syms[name] = symbols(readelf(tool, stub, "--dyn-syms"), stub, sdk=True)
            continue
        require(name in files, f"{abi}: missing staged dependency {name}")
        p = files[name]
        report = readelf(tool, p, "-h", "-l", "-S", "-d", "--dyn-syms", "-V")
        check_headers(report, p, abi)
        edges[name] = needed(report, p)
        require(not any(d.startswith(("liblzma", "libxz")) for d in edges[name]),
                f"{p}: an external XZ library is not part of the raw-WIKBLB stage")
        syms[name] = symbols(report, p)
        owners[name] = version_owners(report)
        note = android_note(report, p)
        min_api = int.from_bytes(note[20:24], "little")
        require(0 < min_api <= API, f"{p}: Android CRT API {min_api} exceeds target or is invalid")
        if name == FFI:
            crt = stubdir / "crtbegin_so.o"
            require(min_api == API and note == android_note(readelf(tool, crt, "-S"), crt),
                    f"{p}: not the r29 API-{API} CRT note")
            expected = {(n, "FUNC", "GLOBAL", True) for n in public}
            actual = syms[name].public
            require(actual == expected, f"{p}: export mismatch: missing={sorted(expected-actual)}, extra={sorted(actual-expected)}")
        pending.extend(edges[name])
    stray = files.keys() - edges.keys()
    require(not stray, f"{abi}: libraries not reachable from {FFI}: {sorted(stray)}")

    for name, direct in edges.items():
        reachable = closure(name, edges)
        for symbol, typ, index in syms[name].imports:
            candidates = reachable
            if index is not None:
                owner, version = owners[name].get(index, (None, None))
                require(owner in direct and version == symbol.split("@", 1)[1],
                        f"{abi}/{name}: no matching DT_VERNEED provider for {symbol} ({index})")
                candidates = (owner,)
            require(any(compatible(typ, syms[p].provides.get(symbol)) for p in candidates),
                    f"{abi}/{name}: no compatible reachable definition of {symbol} ({typ})")


def verify_stage(ndk: Path, root: Path) -> int:
    """Check all four ABI directories; return source ABI version, or raise on failure."""
    ndk, stage = Path(ndk).resolve(strict=True), Path(root).resolve(strict=True)
    revision = one(r"^Pkg\.Revision[ \t]*=[ \t]*(\S+)[ \t]*$", (ndk / "source.properties").read_text(), ndk)
    require(revision == NDK, f"expected NDK {NDK}, got {revision}")
    host = {"linux": "linux-x86_64", "darwin": "darwin-x86_64"}.get(sys.platform)
    require(host, f"unsupported NDK host: {sys.platform}")
    prebuilt = ndk / "toolchains/llvm/prebuilt" / host
    tool = prebuilt / "bin/llvm-readelf"  # preserve multicall executable basename
    require(tool.is_file() and os.access(tool, os.X_OK) and tool.resolve().is_relative_to(prebuilt),
            f"missing NDK llvm-readelf: {tool}")
    levels = read_system_libs(ndk / "meta/system_libs.json")
    require({p.name for p in stage.iterdir()} == ABIS.keys(), f"{stage}: expected exactly {sorted(ABIS)}")
    public, version = contract()
    for abi, (_, _, triple) in ABIS.items():
        verify_abi(tool, prebuilt / "sysroot/usr/lib" / triple / str(API), levels, stage, abi, public)
    return version


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ndk", type=Path, required=True)
    parser.add_argument("--ffi-root", type=Path, required=True)
    args = parser.parse_args()
    try:
        version = verify_stage(args.ndk, args.ffi_root)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"dictffi verification failed: {exc}")
    print(f"Static ELF checks passed for {len(ABIS)} ABIs (API {API}, header ABI {version}); no runtime probe.")
