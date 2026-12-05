"""Packaging selector and verifier contracts; synthetic Cargo messages are not link receipts."""
import io
import os
from pathlib import Path
import shutil
import tempfile
import unittest
import warnings
from zipfile import ZipFile

from prepare import APP, _verify_classes, bridge_command, build_inputs, verify_bridge


TRIPLE = "aarch64-linux-android"
ROOT = Path("/synthetic")
TARGET = ROOT / "target"
IDS = {name: {name + "-pinned"} for name in ("native_ui", "smallthingz_native_ui", "jni", "jni_macros")}
JAR = "native-ui-android-bridge.jar"
RULES = "consumer-rules.pro"
PREFIX = "io/smallthingz/nativeui/"
WAKE = PREFIX + "RustActivityWake.class"
FOCUS = PREFIX + "RustFocusFallback.class"


def artifact(name, features=(), host=False, target=TARGET):
    # Cargo-shaped fixture records only. No files or crates exist at these paths.
    lib = name == "wikidict"
    macro = name == "jni_macros"
    kind = ["proc-macro"] if macro else ["rlib", "cdylib"] if lib else ["lib"]
    profile = (target if host else target / TRIPLE) / "debug"
    files = ([profile / "libwikidict.rlib", profile / "libwikidict.so"] if lib else
             [profile / "deps" / (f"lib{name}-1234567890abcdef" + (".so" if macro else ".rlib"))])
    return {"reason": "compiler-artifact", "package_id": name + "-pinned",
            "manifest_path": str(APP if lib else ROOT / name / "Cargo.toml"),
            "features": list(features), "filenames": [str(f) for f in files],
            "target": {"name": name, "kind": kind, "crate_types": kind}}


def messages(core=(), components=(), target=TARGET):
    return [artifact("jni_macros", host=True, target=target), artifact("jni", target=target),
            artifact("native_ui", core, target=target), artifact("smallthingz_native_ui", components, target=target),
            artifact("wikidict", ["android-activity-wake"], target=target)]


class BuildInputsTest(unittest.TestCase):
    def test_target_features_and_command(self):
        output = ROOT / "new bridge"
        base = ["bash", str(ROOT / "native_ui/android/build-jar.sh"), str(output)]
        for core in ((), ("paragraph-declaration",), ("icon-action",), ("icon-action", "paragraph-declaration")):
            for components in ((), ("mail-reader-actions",)):
                with self.subTest(core=core, components=components):
                    lib, ui = build_inputs(messages(core, components), TRIPLE, IDS)
                    self.assertEqual(lib, TARGET / TRIPLE / "debug/libwikidict.so")
                    self.assertEqual((ui.core, ui.components), (ROOT / "native_ui", ROOT / "smallthingz_native_ui"))
                    self.assertIsInstance(ui.core_features, frozenset)
                    self.assertIsInstance(ui.component_features, frozenset)
                    self.assertEqual((ui.core_features, ui.component_features), (frozenset(core), frozenset(components)))
                    icon = "icon-action" in core
                    self.assertEqual(ui.icon_action, icon)
                    cmd = list(map(os.fspath, bridge_command(ui, output)))
                    self.assertEqual(cmd, base + (["--icon-action"] if icon else []))

    def test_only_the_apps_exact_profile_root_selects_core(self):
        target = ROOT / TRIPLE / "target"
        # First: TRIPLE occurs only in an ancestor of the host profile.
        # Second: even the TRIPLE/debug/deps suffix matches, but the root does not.
        for host_root in (target, ROOT / "unrelated-target" / TRIPLE):
            with self.subTest(host_root=host_root):
                foreign = artifact("native_ui", ["icon-action"], host=True, target=host_root)
                records = messages(target=target) + [foreign]
                lib, ui = build_inputs(records, TRIPLE, IDS)
                self.assertEqual(lib, target / TRIPLE / "debug/libwikidict.so")
                self.assertFalse(ui.icon_action)
                del records[2]
                with self.assertRaises(ValueError):
                    build_inputs(records, TRIPLE, IDS)

    def test_refuse_additional_target_wires(self):
        for index, misplaced in ((2, "mail-reader-actions"), (3, "icon-action")):
            for extra in ("rich-paragraph", "android-file-intents", "saf-document", misplaced):
                with self.subTest(record=index, extra=extra):
                    records = messages(("paragraph-declaration",), ("mail-reader-actions",))
                    records[index]["features"].append(extra)
                    with self.assertRaises(ValueError):
                        build_inputs(records, TRIPLE, IDS)

    def test_unusable_or_unpinned_artifacts_fail(self):
        for change in (lambda r: r.pop(3), lambda r: r[-1]["features"].clear(),
                       lambda r: r[2].update(features=""),
                       lambda r: r[-1].update(manifest_path="/another/Cargo.toml"),
                       lambda r: r[0].update(package_id="unpatched-registry-macro"),
                       lambda r: r[1].update(package_id="unlocked-jni-version"),
                       lambda r: r.append(dict(r[2], manifest_path="/second/Cargo.toml")),
                       lambda r: r.append(dict(r[2], features=["paragraph-declaration"])),
                       lambda r: r.append(dict(r[3], features=["mail-reader-actions"]))):
            records = messages()
            change(records)
            with self.assertRaises(ValueError):
                build_inputs(records, TRIPLE, IDS)


class BridgeInventoryTest(unittest.TestCase):
    def test_empty_archive_is_missing_both_unconditional_listeners(self):
        data = io.BytesIO()
        with ZipFile(data, "w"):
            pass
        with ZipFile(data) as jar, self.assertRaises(ValueError) as rejected:
            _verify_classes(jar)
        for required in (FOCUS, WAKE):
            self.assertIn(required, str(rejected.exception))

    def test_member_names_alone_do_not_authenticate_bytecode(self):
        # Deliberately empty entries: a rejection fixture, never a positive bridge artifact.
        names = ("ActionFrameLayout ActionTextView ControlledRadioView GuardedButtonListener PointerRootLayout "
                 "RadioAccessibilityDelegate RadioActivationRequest RustActionListener RustActivityWake "
                 "RustBackAnimation RustBackCommit RustCheckbox RustFocusFallback RustSeekBarListener "
                 "RustTextWatcher RustWindowMetrics").split()
        data = io.BytesIO()
        with ZipFile(data, "w") as jar:
            for name in names:
                jar.writestr(PREFIX + name + ".class", b"")
        with ZipFile(data) as jar, self.assertRaisesRegex(ValueError, "class wire"):
            _verify_classes(jar)


class RealBridgeTest(unittest.TestCase):
    """Opt-in read-only donor. An explicitly provided but incomplete/wrong donor must fail."""
    @classmethod
    def setUpClass(cls):
        path = os.environ.get("WIKIDICT_TEST_WAKE_BRIDGE")
        if path is None:
            raise unittest.SkipTest("set WIKIDICT_TEST_WAKE_BRIDGE to a real emitted default bridge directory")
        if not path:
            raise ValueError("empty WIKIDICT_TEST_WAKE_BRIDGE")
        cls.donor = Path(path)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.output = root / "bridge"
        self.output.mkdir()
        self.source_rules = root / RULES
        for name in (JAR, RULES):
            shutil.copyfile(self.donor / name, self.output / name)
        shutil.copyfile(self.donor / RULES, self.source_rules)
        self.assertIsNone(verify_bridge(self.output, self.source_rules))

    def test_common_classes_by_member_and_bytes(self):
        with ZipFile(self.output / JAR) as jar:
            members = [(i.filename, jar.read(i)) for i in jar.infolist()]
        classes = {n: b for n, b in members if n.endswith(".class")}
        self.assertEqual(len(classes), 16)
        self.assertNotEqual(classes[WAKE], classes[FOCUS])

        def repack(entries):
            with ZipFile(self.output / JAR, "w") as jar:
                for name, payload in entries:
                    jar.writestr(name, payload)

        # Container timestamps/order/compression are not the class identity.
        repack(reversed(members))
        self.assertIsNone(verify_bridge(self.output, self.source_rules))
        for case, entries in (
                ("missing common focus", [(n, b) for n, b in members if n != FOCUS]),
                ("missing wake", [(n, b) for n, b in members if n != WAKE]),
                ("swapped real bytes", [(n, classes[FOCUS] if n == WAKE else classes[WAKE] if n == FOCUS else b)
                                        for n, b in members]),
                ("duplicate wake", members + [(WAKE, classes[WAKE])]),
                ("unexpected class", members + [(PREFIX + "Unexpected.class", classes[WAKE])])):
            with self.subTest(case=case):
                with warnings.catch_warnings():
                    warnings.filterwarnings("ignore", message="Duplicate name: ", category=UserWarning)
                    repack(entries)
                with self.assertRaises(ValueError):
                    verify_bridge(self.output, self.source_rules)

    def test_source_and_emitted_rules_must_both_match(self):
        emitted = self.output / RULES
        original = emitted.read_bytes()
        rule = b"-keep class io.smallthingz.nativeui.RustFocusFallback { *; }"
        self.assertEqual(original.count(rule), 1)
        changed = original.replace(rule, b"# " + rule)  # still contains the class name
        for source, output in ((changed, original), (original, changed), (changed, changed)):
            with self.subTest(source_changed=source != original, output_changed=output != original):
                self.source_rules.write_bytes(source)
                emitted.write_bytes(output)
                with self.assertRaises(ValueError):
                    verify_bridge(self.output, self.source_rules)


if __name__ == "__main__":
    unittest.main()
