"""Inspect an assembled native APK for verify<Variant>NativeApk; never build, sign or install."""
import argparse
import hashlib
import json
import re
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path
from zipfile import BadZipFile, ZIP_STORED, ZipFile

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT / "android/app/src"
ABI = {"armeabi-v7a": (1, 40), "arm64-v8a": (2, 183), "x86": (1, 3), "x86_64": (2, 62)}
CERT = "451d06e1441fd8288e80d82b28598c36668478744db78f192c9e17ec459977fd"
ID = "app.smallthingz.dict"


def need(ok, message):
    if not ok:
        raise ValueError(message)


def files(root):
    result = {p.relative_to(root).as_posix(): p for p in root.rglob("*") if p.is_file()}
    need(result, f"missing or empty input: {root}")
    return result


def digest(stream):
    return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_apk(apk_dir, build_tools, jni_libs, bridge_jar, notices, application_id, variant):
    def tool(name, *args):
        return subprocess.check_output([build_tools / name, *args], text=True, stdin=subprocess.DEVNULL)

    need(re.search(r"(?m)^Pkg\.Revision\s*=\s*37\.0\.0\s*$", (build_tools / "source.properties").read_text()),
         "requires SDK Build Tools 37.0.0")
    meta = json.loads((apk_dir / "output-metadata.json").read_text())
    need(variant in ("debug", "performance", "release") and application_id in
         ([ID] if variant == "release" else [ID, ID + ".validation"]), "unexpected application identity")
    need(meta["variantName"] == variant and meta["applicationId"] == application_id and
         meta["artifactType"]["type"] == "APK" and len(meta["elements"]) == 1, "expected one matching Gradle APK")
    row, = meta["elements"]
    name = row["outputFile"]
    need(name == Path(name).name and name.endswith(".apk") and not row["filters"] and
         (row["versionCode"], row["versionName"]) == (4, "0.4.0"), "unexpected Gradle output")
    apk = apk_dir / name
    need(not apk.is_symlink(), "indirect APK output")
    before = apk.stat()
    libs, assets, extra = files(jni_libs), files(BASE / "main/assets"), files(notices)
    need(all(re.fullmatch(r"licenses/(native-ui|native-ui-components)/.+", n) for n in extra) and
         {"licenses/native-ui/LICENSE-MIT", "licenses/native-ui-components/NOTICE"} <= extra.keys(), "invalid notices")
    if variant == "debug":
        assets.update(files(BASE / "debug/assets"))
    assets.update(extra)
    need(all(len(n.split("/")) == 2 and n.split("/")[0] in ABI and n.endswith(".so") for n in libs) and
         all(f"{abi}/{so}" in libs for abi in ABI for so in ("libwikidict.so", "libdictffi.so")), "invalid JNI stage")
    with ZipFile(bridge_jar) as jar:
        bridge = {n[:-6] for n in jar.namelist() if n.endswith(".class")}
    need("io/smallthingz/nativeui/RustActivityWake" in bridge, "bridge JAR lacks RustActivityWake")
    tmp = ROOT / ".tmp"
    need(not tmp.is_symlink(), "indirect scratch root")
    tmp.mkdir(exist_ok=True)
    with apk.open("rb") as raw, ZipFile(raw) as z, tempfile.TemporaryDirectory(dir=tmp, prefix="verify-apk-") as work:
        names = z.namelist()
        need(len(names) == len(set(names)), "duplicate APK ZIP members")
        members = {n for n in names if not n.endswith("/")}
        for prefix, expected in (("lib/", libs), ("assets/", assets)):
            diff = {n[len(prefix):] for n in members if n.startswith(prefix)} ^ expected.keys()
            need(not diff, f"{prefix} inventory mismatch: {sorted(diff)}")
        for n in libs:
            info = z.getinfo("lib/" + n)
            with z.open(info) as src:
                h = src.read(20)
            cls, machine = ABI[n.split("/")[0]]
            need(info.compress_type == ZIP_STORED and len(h) == 20 and h[:6] == b"\x7fELF" + bytes((cls, 1))
                 and struct.unpack_from("<HH", h, 16) == (3, machine), f"invalid packaged ELF or compression: {n}")
        for n, path in assets.items():
            with path.open("rb") as src, z.open("assets/" + n) as packed:
                need(digest(src) == digest(packed), f"asset payload differs: {n}")
        dex = {n for n in members if n.endswith(".dex")}
        need(dex == {"classes.dex"} | {f"classes{i}.dex" for i in range(2, len(dex) + 1)}, "invalid DEX inventory")
        defined = set()
        for n in dex:
            path = Path(work) / n
            with z.open(n) as src, path.open("xb") as dst:
                shutil.copyfileobj(src, dst)
            dump = tool("dexdump", "-l", "plain", path)
            rows = re.findall(r"(?m)^[ \t]*Class descriptor[ \t]*:[ \t]*'L([^'\r\n]+);'[ \t]*$", dump)
            need(rows and len(rows) == len(set(rows)) and defined.isdisjoint(rows), f"missing/duplicate DEX definitions: {n}")
            defined.update(rows)
            path.unlink()
        need(bridge <= defined, f"missing bridge definitions: {sorted(bridge - defined)}")
        owned = sorted(c for c in defined if c.startswith("app/smallthingz/dict/") and
                       not re.fullmatch(r"app/smallthingz/dict/R(?:\$[a-z_]+)?", c))
        need(not owned, f"non-resource app classes in DEX: {owned}")
        if variant == "release":
            raw.seek(z.start_dir - 16)
            need(raw.read(16) != b"APK Sig Block 42" and not any(re.fullmatch(
                r"META-INF/(?:[^/]+\.(?:SF|RSA|DSA|EC)|SIG-[^/]+)", n, re.I) for n in members), "release already signed")
        raw.seek(0)
        sha = digest(raw)
    tool("zipalign", "-c", "-P", "16", "4", apk)
    badging = tool("aapt2", "dump", "badging", apk)
    for pattern, value in ((r"^package: name='([^']+)' versionCode='([^']+)' versionName='([^']+)'", (application_id, "4", "0.4.0")),
                           (r"^sdkVersion:'([^']+)'$", "31"), (r"^targetSdkVersion:'([^']+)'$", "37"),
                           (r"^launchable-activity: name='([^']+)'", ID + ".MainActivity")):
        need(re.findall(pattern, badging, re.M) == [value], f"unexpected APK badging: expected {value}")
    if variant != "release":
        report = tool("apksigner", "verify", "--print-certs", apk)
        need(re.findall(r"(?m)^Signer #\d+ certificate SHA-256 digest: (\w+)$", report) == [CERT], "unexpected signer")
    after = apk.stat()
    need((before.st_dev, before.st_ino, before.st_ctime_ns) == (after.st_dev, after.st_ino, after.st_ctime_ns),
         "APK changed during inspection")
    return dict(gate="APK ZIP/ELF and metadata inspection only; no device launch", apk=str(apk), sha256=sha,
                variant=variant, signer=CERT if variant != "release" else "unsigned container only")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("apk-dir", "build-tools", "jni-libs", "bridge-jar", "notices"):
        parser.add_argument("--" + flag, type=Path, required=True)
    parser.add_argument("--application-id", required=True)
    parser.add_argument("--variant", choices=("debug", "performance", "release"), required=True)
    try:
        print(json.dumps(verify_apk(**vars(parser.parse_args()))))
    except (OSError, ValueError, KeyError, BadZipFile, subprocess.CalledProcessError) as err:
        parser.exit(1, f"native APK verification: {err}\n")
