"""Prepare the inputs to one opt-in Android variant. Never build the reader or fetch dependencies."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib
import zipfile
from dataclasses import dataclass

from elf_payload import API, NDK, TARGETS, stage_app, verify_stage


MODULE = Path(__file__).resolve().parent
ROOT = MODULE.parent.parent
APP = MODULE.parent / "native-app/Cargo.toml"


def ndk_tools(ndk):
    props = dict(line.split("=", 1) for line in (ndk / "source.properties").read_text().splitlines() if "=" in line)
    if not any(k.strip() == "Pkg.Revision" and v.strip() == NDK for k, v in props.items()):
        raise ValueError(f"requires Android NDK {NDK}, not {ndk}")
    tag = {"linux": "linux-x86_64", "darwin": "darwin-x86_64"}.get(sys.platform)
    if not tag:
        raise ValueError("native Android packaging needs a POSIX NDK host and bash")
    return ndk / "toolchains/llvm/prebuilt" / tag / "bin"


@dataclass(frozen=True)
class UiSources:
    core: Path
    components: Path
    core_features: frozenset[str]
    component_features: frozenset[str]

    @property
    def icon_action(self):
        return "icon-action" in self.core_features

    def __post_init__(self):
        # Only the ordinary Activity bridge is packaged here. A richer target
        # must not silently get the plain JAR (or omit a components sidecar).
        for crate, features, supported in (
            ("native-ui", self.core_features, {"paragraph-declaration", "icon-action"}),
            ("smallthingz-native-ui", self.component_features, {"mail-reader-actions"}),
        ):
            if features - supported:
                raise ValueError(f"unsupported {crate} target features: {sorted(features - supported)}")


def profile_dir(path):
    return path.parent.parent if path.parent.name == "deps" else path.parent


def target_features(msg):
    features = msg["features"]
    if not isinstance(features, list) or not all(isinstance(f, str) and f for f in features):
        raise ValueError("invalid Cargo target features")
    return frozenset(features)


def frozen_sources():
    """Cargo's own lock must name the selected official revisions, not substitutes."""
    with (ROOT / "Cargo.toml").open("rb") as f:
        manifest = tomllib.load(f)
    with (ROOT / "Cargo.lock").open("rb") as f:
        packages = tomllib.load(f)["package"]
    deps = manifest["workspace"]["dependencies"]
    macros = manifest["patch"]["crates-io"]["jni-macros"]
    if any(macros[k] != deps["native-ui"][k] for k in ("git", "rev")):
        raise ValueError("jni-macros and native-ui must resolve from the same source revision")
    ids = {}
    for name, dep in (("native-ui", deps["native-ui"]),
                      ("smallthingz-native-ui", deps["smallthingz-native-ui"]),
                      ("jni-macros", macros),
                      ("jni", None)):
        if dep is None:
            source = "registry+https://github.com/rust-lang/crates.io-index"
        else:
            source = f"git+{dep['git']}?rev={dep['rev']}#{dep['rev']}"
        versions = [p["version"] for p in packages if p["name"] == name and p.get("source") == source]
        if len(versions) != 1 or name in ("jni", "jni-macros") and versions != ["0.22.4"]:
            raise ValueError(f"expected one pinned {name} in Cargo.lock, got {versions}")
        prefix = source.split("#", 1)[0]
        # Cargo can abbreviate a PackageIdSpec when the URL implies the package name.
        ids[name.replace("-", "_")] = {f"{prefix}#{name}@{versions[0]}", f"{prefix}#{versions[0]}"}
    return ids


def build_inputs(messages, triple, ids):
    """Use target artifacts, *not* workspace metadata/features or a second UI checkout."""
    artifacts, libraries = [], set()
    for msg in messages:
        if msg["reason"] != "compiler-artifact":
            continue
        name = msg["target"]["name"].replace("-", "_")
        if name in ids:
            artifacts.append((name, msg))
        elif (name == "wikidict" and Path(msg["manifest_path"]).resolve() == APP
              and "cdylib" in msg["target"]["crate_types"]):
            for path in map(Path, msg["filenames"]):
                profile = profile_dir(path)
                if (path.name == "libwikidict.so" and profile.name in ("debug", "release")
                        and profile.parent.name == triple):
                    if "android-activity-wake" not in target_features(msg):
                        raise ValueError("refusing to package without android-activity-wake")
                    libraries.add(path)
    if len(libraries) != 1:
        raise ValueError(f"{triple}: expected one WikiDict cdylib")
    library = libraries.pop()
    profile = profile_dir(library)
    used, ui = set(), {}
    for name, msg in artifacts:
        if name == "jni_macros":
            if "proc-macro" not in msg["target"]["kind"] or not msg["filenames"]:
                continue
        elif not any(profile_dir(p) == profile for p in map(Path, msg["filenames"])):
            continue  # Not the target output directory of this exact app artifact.
        if msg["package_id"] not in ids[name]:
            raise ValueError(f"unexpected compiled {name}: {msg['package_id']}")
        used.add(name)
        if name in ("native_ui", "smallthingz_native_ui"):
            item = (Path(msg["manifest_path"]).resolve().parent, target_features(msg))
            if ui.setdefault(name, item) != item:
                raise ValueError(f"{triple}: inconsistent {name} sources or target features")
    if used != ids.keys():
        raise ValueError(f"{triple}: missing pinned compiler artifacts: {sorted(ids.keys() - used)}")
    core, features = ui["native_ui"]
    component, component_features = ui["smallthingz_native_ui"]
    return library, UiSources(core, component, features, component_features)


def build_app(ndk_bin, abi, ffi, optimized, ids):
    triple, driver = TARGETS[abi]
    key = triple.replace("-", "_")
    cc = ndk_bin / f"{driver}{API}-clang"
    env = dict(os.environ)
    env.update({
        f"CARGO_TARGET_{key.upper()}_LINKER": str(cc),
        f"CC_{key}": str(cc), f"CXX_{key}": str(cc) + "++",
        f"AR_{key}": str(ndk_bin / "llvm-ar"),
        f"RANLIB_{key}": str(ndk_bin / "llvm-ranlib"),
    })
    # Apply FFI lookup and ELF layout to this final target, not to Cargo host tools.
    cmd = ["cargo", "rustc", "--frozen", "--manifest-path", str(APP), "--package",
           "wikidict-native-app", "--lib", "--features", "android-activity-wake", "--target",
           triple, "--message-format=json-render-diagnostics"]
    if optimized:
        cmd.append("--release")
    cmd += ["--", "-L", f"native={ffi}", "-C", "link-arg=-Wl,-z,max-page-size=16384",
            "-C", "link-arg=-Wl,-soname,libwikidict.so"]
    result = subprocess.run(cmd, cwd=ROOT, env=env, stdout=subprocess.PIPE, text=True, check=True)
    return build_inputs(map(json.loads, result.stdout.splitlines()), triple, ids)


# Contract of the common wake emitter. Icon-action is a Rust target feature;
# its retained --icon-action switch emits precisely the same classes and rules.
# Fingerprint member contents, not the ZIP container, dates or JDK manifest.
_CLASS_DIR = "io/smallthingz/nativeui/"
_COMMON_CLASSES = frozenset(_CLASS_DIR + name + ".class" for name in (
    "ActionFrameLayout", "ActionTextView", "ControlledRadioView", "GuardedButtonListener",
    "PointerRootLayout", "RadioAccessibilityDelegate", "RadioActivationRequest",
    "RustActionListener", "RustActivityWake", "RustBackAnimation", "RustBackCommit",
    "RustCheckbox", "RustFocusFallback", "RustSeekBarListener", "RustTextWatcher",
    "RustWindowMetrics",
))
# SHA256 of sorted "<sha256 of bytes>  <class member>\n" lines. This also
# rejects stale or substituted bytecode under the right JNI declaring name.
_COMMON_WIRE = "949aa41522a9ea839bcf80dc49695f83fe4ff1fe5132cf6d9652f9d015eccd90"
_COMMON_RULES = "f15d560f397fe5481168f3824c075ef897488c84ed00c10fffd5f25121cf73ee"


def bridge_command(sources, output):
    cmd = ["bash", str(sources.core / "android/build-jar.sh"), str(output)]
    if sources.icon_action:
        cmd.append("--icon-action")
    return cmd


def _verify_classes(jar):
    entries = jar.infolist()
    members = {entry.filename for entry in entries}
    if len(entries) != len(members) or any(entry.orig_filename != entry.filename for entry in entries):
        raise ValueError("duplicate or aliased native-ui bridge member")
    metadata = {"META-INF/MANIFEST.MF", "META-INF/", "io/", "io/smallthingz/", _CLASS_DIR}
    payload = members - metadata
    if payload != _COMMON_CLASSES:
        raise ValueError(f"native-ui bridge differs: missing {sorted(_COMMON_CLASSES - payload)}, "
                         f"unexpected {sorted(payload - _COMMON_CLASSES)}")
    wire = hashlib.sha256()
    for name in sorted(payload):
        with jar.open(name) as member:
            digest = hashlib.file_digest(member, "sha256").hexdigest()
        wire.update(f"{digest}  {name}\n".encode("ascii"))
    if wire.hexdigest() != _COMMON_WIRE:
        raise ValueError("unrecognized native-ui class wire")


def verify_bridge(output, source_rules):
    with zipfile.ZipFile(output / "native-ui-android-bridge.jar") as jar:
        _verify_classes(jar)
    # Check the complete keep declarations (including unconditional focus and
    # wake), not a class-name substring that could occur in a comment. Check
    # the target's source too; old emitters appended a feature-only keep.
    rules = (output / "consumer-rules.pro").read_bytes()
    if hashlib.sha256(rules).hexdigest() != _COMMON_RULES or rules != source_rules.read_bytes():
        raise ValueError("unrecognized or mismatched native-ui keep rules")


def stage_bridge(sources, work):
    output = work / "bridge"
    subprocess.run(bridge_command(sources, output), cwd=ROOT,
                   env={**os.environ, "TMPDIR": str(work)}, check=True)
    verify_bridge(output, sources.core / "android/consumer-rules.pro")
    licenses = work / "assets/licenses"
    core = licenses / "native-ui"
    core.mkdir(parents=True)
    for name in ("LICENSE-APACHE", "LICENSE-MIT"):
        shutil.copyfile(sources.core.parents[1] / name, core / name)
    shutil.copyfile(sources.core / "src/localization/LICENSE-UNICODE", core / "LICENSE-UNICODE")
    shutil.copyfile(sources.core.parent / "skia-rs-canvas/LICENSE-SKIA", core / "LICENSE-SKIA")
    components = licenses / "native-ui-components"
    components.mkdir()
    for name in ("NOTICE", "LICENSE"):
        shutil.copyfile(sources.components / name, components / name)
    shutil.copytree(sources.components / "LICENSES", components / "LICENSES")


def prepare(ndk, ffi_root, libraries, notices, bridge_dir, optimized):
    if not ffi_root.is_absolute():
        raise ValueError("--ffi-root must be an absolute path")
    ndk_bin = ndk_tools(ndk.resolve())
    for tool in ("cargo", "rustc", "bash", "jar"):
        if not shutil.which(tool):
            raise ValueError(f"missing {tool} on PATH")
    for tool in ("llvm-readelf", "llvm-ar", "llvm-ranlib", *(f"{driver}{API}-clang{suffix}"
                 for _, driver in TARGETS.values() for suffix in ("", "++"))):
        if not os.access(ndk_bin / tool, os.X_OK):
            raise ValueError(f"missing NDK executable: {ndk_bin / tool}")
    for path in (ROOT / "Cargo.lock", APP, *(ffi_root / abi / "libdictffi.so" for abi in TARGETS)):
        if not path.is_file():
            raise ValueError(f"missing required packaging input: {path}")
    # The bridge location is ours; AGP assigns distinct generated directories to
    # assets and jniLibs. Accept only non-overlapping child outputs of this build.
    bridge_dir = bridge_dir.resolve()
    build_dir = bridge_dir.parents[3]
    if (bridge_dir.parent.parent != build_dir / "generated/nativeUi"
            or bridge_dir.name != "bridge" or bridge_dir.parent.name not in {"debug", "release", "performance"}):
        raise ValueError("expected a generated/nativeUi variant bridge directory")
    destinations = {"jniLibs": libraries.resolve(), "assets": notices.resolve(), "bridge": bridge_dir}
    for key, dst in destinations.items():
        if (build_dir not in dst.parents or any(other.is_relative_to(dst) for k, other in
                                                destinations.items() if k != key)):
            raise ValueError(f"unsafe {key} destination: {dst}")
    ids = frozen_sources()
    # The producer stage is immutable throughout this task. Its gate validates
    # the exact API-31 SDK/DSO closure; it never invokes Zig or target code.
    if verify_stage(ndk, ffi_root) != 10:
        raise ValueError("requires reader ABI 10")
    build_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".prepare-", dir=build_dir) as scratch:
        work = Path(scratch)
        bridge = None
        for abi in TARGETS:
            ffi = (ffi_root / abi).resolve()
            lib, resolved = build_app(ndk_bin, abi, ffi, optimized, ids)
            if bridge is not None and resolved != bridge:
                raise ValueError(f"{abi}: native-ui source/features differ between ABIs")
            bridge = resolved
            dest = work / "jniLibs" / abi
            dest.mkdir(parents=True)
            for member in ffi.iterdir():
                shutil.copyfile(member, dest / member.name)
            stage_app(ndk_bin, abi, lib, dest)
        stage_bridge(bridge, work)
        # Consumers depend on this task: publish only after all four payloads and the JAR pass.
        for key, dst in destinations.items():
            dst.parent.mkdir(parents=True, exist_ok=True)
            if dst.exists():
                dst.rename(work / ("previous-" + key))
            (work / key).rename(dst)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("ndk", "ffi-root", "libraries", "notices", "bridge"):
        parser.add_argument("--" + arg, type=Path, required=True)
    parser.add_argument("--profile", choices=("release", "debug"), required=True)
    args = parser.parse_args()
    try:
        prepare(args.ndk, args.ffi_root, args.libraries, args.notices, args.bridge, args.profile == "release")
    except (OSError, ValueError, subprocess.CalledProcessError, zipfile.BadZipFile) as err:
        sys.exit(f"native Android packaging: {err}")
