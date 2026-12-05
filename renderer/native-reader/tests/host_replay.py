"""Post-admission Linux qualification. No builds, installation or DSO copies.

id: locked input ID for WIKIDICT_READER_INPUT_ID at Cargo compile time.
abi: cargo-free C lookup only, NOT a Rust result. rust: run the exact edition
ELF from Cargo's --no-run JSON without Cargo. Supply independently approved
hashes; the parent guard controls disk, memory, tasks, CPU and wall time.
"""
import argparse
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

CRATE = Path(__file__).resolve().parents[1]
ROOT = CRATE.parents[1]
FIXTURE = ROOT / "desktop/tests/fixtures/bew-pisany"
MEMBER = "languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb"
PINS = {
    "languages.tsv": "f37cb21ccdba77fe1a681c2ac0adf299d05d4268842e3b5ee368f969652ec6bc",
    MEMBER: "f837afb12a46307490464f8604acd56b68f8c81b6bb35c9e67c18de7a517f2e7",
    "lookup.expected.json": "61dddeca2cd127ef498096682bd9f8f286a4c9e186ca3b932fc2d882a970b554",
}
TESTS = ("original_presentation_survives_failed_switch_and_worker_close",
         "neutral_aliases_preserve_exact_prefix_pages_and_one_hop_provenance",
         "one_byte_limit_rejects_both_hit_and_allocated_miss")


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def sha(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def inputs_id():
    files = [ROOT / "Cargo.toml", ROOT / "Cargo.lock", CRATE / "Cargo.toml",
             ROOT / "desktop/tests/fixtures/alias-cases/aliases.wikblb",
             *(FIXTURE / name for name in PINS),
             *CRATE.glob("src/**/*.rs"), *CRATE.glob("tests/**/*.rs")]
    return hashlib.sha256("".join(
        f"{sha(p)}  {p.relative_to(ROOT)}\n" for p in sorted(files)
    ).encode()).hexdigest()


def mapped(maps, fn, lib, st):
    address = C.cast(fn, C.c_void_p).value
    for line in maps.splitlines():
        cols = line.split(None, 5)
        if len(cols) != 6 or cols[5] != str(lib) or "x" not in cols[1]:
            continue
        lo, hi = (int(s, 16) for s in cols[0].split("-"))
        dev = os.makedev(*(int(s, 16) for s in cols[3].split(":")))
        if lo <= address < hi and dev == st.st_dev and int(cols[4]) == st.st_ino:
            return
    raise SystemExit(f"{fn.__name__} not mapped from {lib}")


def canonical(payload):
    def unique(pairs):
        obj = dict(pairs)
        require(len(obj) == len(pairs), "duplicate dictffi JSON key")
        return obj
    return json.dumps(json.loads(payload, object_pairs_hook=unique), sort_keys=True, allow_nan=False)


def abi_smoke(path, st, root, expected):
    lib = C.CDLL(str(path), mode=os.RTLD_LOCAL | os.RTLD_NOW)
    maps = Path("/proc/self/maps").read_text()
    ptr, size, text = C.c_void_p, C.c_size_t, C.c_char_p

    class Buffer(C.Structure):
        _fields_ = [("data", ptr), ("length", size)]

    def fn(name, result, *args):
        f = getattr(lib, name)
        f.argtypes, f.restype = args, result
        mapped(maps, f, path, st)
        return f

    abi = fn("dict_abi_version", C.c_uint32)
    op = fn("dict_open", C.c_int, text, size, C.POINTER(ptr))
    select = fn("dict_select", C.c_int, ptr, text, size, text, size)
    lookup = fn("dict_lookup_json", C.c_int, ptr, text, size, C.POINTER(Buffer))
    free = fn("dict_buffer_free", None, ptr, C.POINTER(Buffer))
    close = fn("dict_close", None, ptr)
    require(abi() == 10, "wrong dictffi ABI")
    h = ptr()
    p = os.fsencode(root)
    require(op(p, len(p), C.byref(h)) == 0 and h.value, "dict_open failed")
    try:
        require(select(h, b"Pol", 3, b"language", 8) == 0, "dict_select failed")
        buf = Buffer()
        try:
            require(lookup(h, b"pisany", 6, C.byref(buf)) == 0, "dict_lookup_json failed")
            require(buf.data and 0 < buf.length <= 128 * 1024, "out-of-contract response")
            payload = C.string_at(buf.data, buf.length)
        finally:
            free(h, C.byref(buf))
    finally:
        close(h)
    require(canonical(payload) == canonical(expected),
            "complete Pol/pisany envelope differs")
    return hashlib.sha256(payload).hexdigest()


def rust_replay(args, library, st):
    require(args.cargo_json and args.test_sha256, "rust requires --cargo-json and --test-sha256")
    candidates = set()
    with args.cargo_json.open() as stream:
        for line in stream:
            m = json.loads(line)
            if (m.get("reason") == "compiler-artifact" and m.get("executable")
                and m["target"]["kind"] == ["test"] and m["target"]["name"] == "edition"
                and Path(m["target"]["src_path"]).resolve() == CRATE / "tests/edition.rs"
                and Path(m["manifest_path"]).resolve() == CRATE / "Cargo.toml"):
                candidates.add(Path(m["executable"]).resolve(strict=True))
    require(len(candidates) == 1, "expected one matching Cargo integration test ELF")
    binary, = candidates
    require(sha(binary) == args.test_sha256, "test ELF digest mismatch")
    identity = inputs_id()
    dev = f"{os.major(st.st_dev):02x}:{os.minor(st.st_dev):02x}"
    env = dict(os.environ, WIKIDICT_TEST_DICTFFI_DEVICE=dev,
               LD_LIBRARY_PATH=str(library.parent), WIKIDICT_TEST_DICTFFI=str(library),
               WIKIDICT_READER_INPUT_ID=identity)
    for key in ("LD_PRELOAD", "LD_AUDIT", "RUST_TEST_NOCAPTURE"):
        env.pop(key, None)
    cmd = [str(binary), "--exact", "--test-threads=1", "--nocapture", *TESTS]
    with subprocess.Popen(cmd, env=env, cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) as child:
        log, _ = child.communicate()
    print(log, end="")
    require(child.returncode == 0 and f"test result: ok. {len(TESTS)} passed; 0 failed; 0 ignored;" in log,
            "not all selected edition tests passed")
    require(all(f"test {name} ... " in log for name in TESTS), "expected named tests absent")
    marker = (f"READER_MAPPED_DICTFFI path={library} inode={st.st_ino} inputs={identity}"
              f" dev={dev} pid={child.pid}")
    require(any(line.endswith(marker) for line in log.splitlines()), "missing child mapping/input attestation")
    require(sha(binary) == args.test_sha256 and inputs_id() == identity, "test inputs changed")
    return dict(elf=str(binary), elf_sha256=args.test_sha256, inputs=identity, argv=cmd, pid=child.pid)


def main():
    a = argparse.ArgumentParser(description=__doc__)
    a.add_argument("mode", choices=["id", "abi", "rust"])
    a.add_argument("--library", type=Path)
    a.add_argument("--library-sha256")
    a.add_argument("--cargo-json", type=Path)
    a.add_argument("--test-sha256")
    args = a.parse_args()
    if args.mode == "id":
        print(inputs_id())
        return
    require(sys.platform == "linux" and args.library and args.library.is_absolute()
            and args.library_sha256, "need approved absolute Linux .so and SHA-256")
    lib = args.library.resolve(strict=True)
    with lib.open("rb") as handle:
        st = os.fstat(handle.fileno())
        require(hashlib.file_digest(handle, "sha256").hexdigest() == args.library_sha256,
                "library digest mismatch")
        expected = (FIXTURE / "lookup.expected.json").read_bytes()
        require(hashlib.sha256(expected).hexdigest() == PINS["lookup.expected.json"], "oracle mismatch")
        for name in ("languages.tsv", MEMBER):
            require(sha(FIXTURE / name) == PINS[name], f"fixture mismatch: {name}")
        scratch = ROOT / ".tmp"
        require(scratch.resolve(strict=True) == scratch, "scratch is not checkout-local")
        vfs = os.statvfs(scratch)
        require(vfs.f_bavail * vfs.f_frsize >= (512 << 20) + (1 << 20),
                "insufficient checkout storage (512 MiB floor + 1 MiB replay allowance)")
        if args.mode == "abi":
            require(not any(os.environ.get(k) for k in ("LD_PRELOAD", "LD_AUDIT", "LD_LIBRARY_PATH")),
                    "start the ABI probe with a clean loader environment")
            with tempfile.TemporaryDirectory(prefix="native-reader-abi-", dir=scratch) as d:
                root = Path(d)
                (root / "languages").mkdir()
                for name in ("languages.tsv", MEMBER):
                    shutil.copyfile(FIXTURE / name, root / name)
                    require(sha(root / name) == PINS[name], f"staged fixture changed: {name}")
                details = dict(title="pisany", heading="Pol", pid=os.getpid(),
                               response_sha256=abi_smoke(lib, st, root, expected))
        else:
            details = rust_replay(args, lib, st)
        handle.seek(0)
        require(os.path.samestat(lib.stat(), st)
                and hashlib.file_digest(handle, "sha256").hexdigest() == args.library_sha256,
                "library changed during replay")
    print(json.dumps(dict(scope=args.mode, library=str(lib), sha256=args.library_sha256,
                          device=st.st_dev, inode=st.st_ino, size=st.st_size, fixtures=PINS,
                          replay_sha256=sha(Path(__file__)), **details)))


if __name__ == "__main__":
    main()
