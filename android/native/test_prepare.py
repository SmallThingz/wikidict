"""Compiler-message selection tests. No cargo, Android compiler, or APK involved."""
import unittest
from pathlib import Path

from prepare import APP, build_inputs


TRIPLE = "aarch64-linux-android"
ROOT = Path("/synthetic")
IDS = {name: {name + "-pinned"} for name in ("native_ui", "smallthingz_native_ui", "jni", "jni_macros")}


def artifact(name, features=(), host=False):
    lib = name == "wikidict"
    kind = ["proc-macro"] if name == "jni_macros" else ["rlib", "cdylib"] if lib else ["lib"]
    base = ROOT if host else ROOT / TRIPLE
    return {"reason": "compiler-artifact", "package_id": name + "-pinned",
            "manifest_path": str(APP if lib else ROOT / name / "Cargo.toml"),
            "features": list(features), "filenames": [str(base / ("lib" + name + (".so" if lib else ".rlib")))],
            "target": {"name": name, "kind": kind, "crate_types": kind}}


def messages():
    return [artifact("jni_macros", host=True), artifact("jni"), artifact("native_ui"),
            artifact("smallthingz_native_ui"), artifact("wikidict", ["android-activity-wake"])]


class BuildInputsTest(unittest.TestCase):
    def test_target_feature_set_drives_emitter_not_host(self):
        records = messages() + [artifact("native_ui", ["icon-action"], host=True)]
        lib, ui = build_inputs(records, TRIPLE, IDS)
        self.assertEqual(lib, ROOT / TRIPLE / "libwikidict.so")
        self.assertEqual(ui.core, ROOT / "native_ui")
        self.assertFalse(ui.icon_action)
        records[2]["features"].append("icon-action")
        self.assertTrue(build_inputs(records, TRIPLE, IDS)[1].icon_action)

    def test_unusable_or_unpinned_artifacts_fail(self):
        for change in (lambda r: r.pop(3), lambda r: r[-1]["features"].clear(),
                       lambda r: r[-1].update(manifest_path="/another/Cargo.toml"),
                       lambda r: r[0].update(package_id="unpatched-registry-macro"),
                       lambda r: r[1].update(package_id="unlocked-jni-version"),
                       lambda r: r.append(dict(r[2], manifest_path="/second/Cargo.toml"))):
            records = messages()
            change(records)
            with self.assertRaises(ValueError):
                build_inputs(records, TRIPLE, IDS)


if __name__ == "__main__":
    unittest.main()
