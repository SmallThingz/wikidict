import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


HERE = Path(__file__).resolve().parent
A = "{http://schemas.android.com/apk/res/android}"
BASE = ET.parse(HERE.parent / "app/src/main/AndroidManifest.xml").getroot()
NATIVE = ET.parse(HERE / "src/main/AndroidManifest.xml").getroot()


def signature(node):
    # Compare full subtrees, retaining duplicates and each filter's own data.
    return node.tag, tuple(sorted(node.attrib.items())), tuple(sorted(map(signature, node)))


class NativeManifestTest(unittest.TestCase):
    def test_package_and_application(self):
        self.assertNotIn("package", NATIVE.attrib)
        self.assertIsNone(NATIVE.find("uses-sdk"))
        self.assertEqual(NATIVE.get(A + "versionCode"), "4")
        self.assertEqual(NATIVE.get(A + "versionName"), "0.4.0")
        self.assertCountEqual([c.tag for c in NATIVE], [c.tag for c in BASE])
        for tag in ("uses-permission", "queries"):
            expected = BASE.findall(tag)
            self.assertTrue(expected, tag)
            self.assertCountEqual(map(signature, NATIVE.findall(tag)), map(signature, expected))
        self.assertEqual(NATIVE.find("application").attrib, BASE.find("application").attrib)
        self.assertNotEqual(NATIVE.find("application").get(A + "hasCode"), "false")

    def test_native_entry_and_alias(self):
        app = NATIVE.find("application")
        self.assertEqual([c.tag for c in app], ["activity", "activity-alias"])
        target, alias = app
        self.assertEqual(target.attrib[A + "name"], "android.app.NativeActivity")
        self.assertEqual(target.attrib[A + "exported"], "false")
        self.assertEqual(target.attrib[A + "launchMode"], "singleTop")
        self.assertCountEqual(target.attrib[A + "configChanges"].split("|"),
                              ["orientation", "screenSize", "keyboardHidden"])
        self.assertFalse(target.findall("intent-filter"))
        self.assertEqual(alias.attrib, {A + "name": ".MainActivity", A + "exported": "true",
                                        A + "targetActivity": target.attrib[A + "name"]})
        for component in (target, alias):
            with self.subTest(component=component.tag):
                metadata = component.findall(f"meta-data[@{A}name='android.app.lib_name']")
                self.assertEqual([m.attrib for m in metadata],
                                 [{A + "name": "android.app.lib_name", A + "value": "wikidict"}])

    def test_public_intent_filters(self):
        filters = BASE.findall(f"application/activity[@{A}name='.MainActivity']/intent-filter")
        self.assertCountEqual([f.find("action").attrib[A + "name"] for f in filters],
                              ["android.intent.action." + action for action in ("MAIN", "VIEW", "SEND")])
        actual = NATIVE.findall(f"application/activity-alias[@{A}name='.MainActivity']/intent-filter")
        self.assertCountEqual(map(signature, actual), map(signature, filters))


if __name__ == "__main__":
    unittest.main()
