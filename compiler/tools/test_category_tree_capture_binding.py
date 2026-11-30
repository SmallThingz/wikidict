"""Header-only joins using the retained 2026-10-01 Chinese capture metadata."""
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import build_wiktionaries as b

FIXTURE = Path(__file__).with_name('testdata')/'category-tree-siteinfo-element'
PINS = {
    'capture.complete.json': '731e1e2f6b15598687538aa035bb05378f1dc959dbefa1e45852ecef128990f1',
    'dump-siteinfo.xml': 'c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07',
    'category-tree.manifest.json': 'e815f42383c45c2982392f66f5d127c251935e99dfe254b130ca2cffd80d6a43',
}


class CategoryTreeSiteinfoBindingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for name, expected in PINS.items():
            raw = (FIXTURE/name).read_bytes()
            self.assertEqual(hashlib.sha256(raw).hexdigest(), expected)
            (self.root/name).write_bytes(raw)
        self.capture = json.loads((self.root/'capture.complete.json').read_bytes())
        self.record = json.loads((self.root/'category-tree.manifest.json').read_bytes())
        self.selected = [self.capture['source_xml'], *self.record['sources'].values()]
        self.tree = self.root/'category-tree.tsv'
        # The unit fixture tests header provenance, not the 240 MB SQL output.
        # The real retained manifest/header bytes above remain independently pinned.
        self.tree.write_bytes(b'# header-binding unit output\n')
        self.record['output_bytes'] = self.tree.stat().st_size
        self.record['output_sha256'] = b.sha256_file(self.tree)

    def validate(self, record=None, capture=None, root=True):
        record = self.record if record is None else record
        (self.root/'category-tree.manifest.json').write_text(json.dumps(record))
        b.validate_captured_snapshot('category-tree', self.tree,
            self.capture if capture is None else capture, self.selected,
            self.root if root else None)

    def replace_header(self, raw):
        (self.root/'dump-siteinfo.xml').write_bytes(raw)
        self.capture['artifacts']['dump-siteinfo.xml'] = hashlib.sha256(raw).hexdigest()
        parent = json.dumps(self.capture).encode()
        (self.root/'capture.complete.json').write_bytes(parent)
        self.record['parent_capture_sha256'] = hashlib.sha256(parent).hexdigest()

    def test_authentic_element_joins_through_normal_entry_point(self):
        self.validate()
        self.assertEqual(self.record['dump_siteinfo_sha256'],
            '2eccfd7124b8637f04b99e93d969d36d069a87c4f96381856b90841459c4b7aa')

    def test_legacy_whole_wrapper_remains_supported_without_capture_root(self):
        record = dict(self.record)
        for key in ('dump_siteinfo_form', 'source_xml', 'parent_capture_sha256'):
            record.pop(key)
        record['dump_siteinfo_sha256'] = self.capture['artifacts']['dump-siteinfo.xml']
        self.validate(record, root=False)
        record['dump_siteinfo_sha256'] = '0'*64
        with self.assertRaisesRegex(ValueError, 'Category tree capture mismatch'):
            self.validate(record)

    def test_explicit_form_and_provenance_cannot_take_legacy_shortcut(self):
        variants = [
            {'dump_siteinfo_form': None},
            {'dump_siteinfo_form': 'unknown'},
            {'source_xml': {}},
            {'source_xml': {**self.record['source_xml'], 'date': '20260901'}},
            {'parent_capture_sha256': '0'*64},
            {'dump_siteinfo_sha256': '0'*64},
            {'dump_siteinfo_sha256': self.capture['artifacts']['dump-siteinfo.xml']},
            {'dump_siteinfo_form': 'unknown',
             'dump_siteinfo_sha256': self.capture['artifacts']['dump-siteinfo.xml']},
            {'dump_siteinfo_form': None,
             'dump_siteinfo_sha256': self.capture['artifacts']['dump-siteinfo.xml']},
        ]
        for changed in variants:
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                self.validate({**self.record, **changed})
        with self.assertRaises(ValueError):
            self.validate(root=False)

    def test_capture_object_must_equal_the_pinned_parent_bytes(self):
        capture = copy.deepcopy(self.capture)
        capture['retrieved_utc'] += 'changed'
        with self.assertRaises(ValueError):
            self.validate(capture=capture)
        (self.root/'capture.complete.json').write_bytes(b'{}\n')
        with self.assertRaises(ValueError):
            self.validate()

    def test_changed_wrapper_refused_even_with_unchanged_element(self):
        path = self.root/'dump-siteinfo.xml'
        path.write_bytes(path.read_bytes().replace(b'<mediawiki ', b'<mediawiki changed="1" ', 1))
        with self.assertRaises(ValueError):
            self.validate()

    def test_only_real_direct_element_bytes_are_accepted(self):
        wrappers = [
            b'<mediawiki><!-- <siteinfo></siteinfo> --></mediawiki>',
            b'<mediawiki><siteinfo/><!----></mediawiki>',
            b'<mediawiki><siteinfo></siteinfo><siteinfo></siteinfo></mediawiki>',
            b'<mediawiki><other><siteinfo></siteinfo></other></mediawiki>',
            b'<mediawiki></siteinfo><siteinfo></mediawiki>',
            b'<other><siteinfo></siteinfo></other>',
            b'<!DOCTYPE mediawiki [<!ENTITY body "x">]><mediawiki><siteinfo>&body;</siteinfo></mediawiki>',
        ]
        for raw in wrappers:
            with self.subTest(raw=raw):
                self.replace_header(raw)
                self.record['dump_siteinfo_sha256'] = hashlib.sha256(b'<siteinfo></siteinfo>').hexdigest()
                with self.assertRaises(ValueError):
                    self.validate()

    def test_nested_siteinfo_refused_even_when_outer_span_hash_matches(self):
        element = b'<siteinfo><siteinfo></siteinfo></siteinfo>'
        self.replace_header(b'<mediawiki>'+element+b'</mediawiki>')
        self.record['dump_siteinfo_sha256'] = hashlib.sha256(element).hexdigest()
        with self.assertRaises(ValueError):
            self.validate()

    def test_no_reserialization_or_namespace_only_equivalence(self):
        raw = (self.root/'dump-siteinfo.xml').read_bytes()
        self.replace_header(raw.replace(b'  </siteinfo>', b'   </siteinfo>'))
        with self.assertRaises(ValueError):
            self.validate()

    def test_metadata_symlink_and_oversize_refusals(self):
        for name, limit in [('dump-siteinfo.xml', 65536),
                            ('capture.complete.json', 2*1024*1024)]:
            path = self.root/name
            original = path.read_bytes()
            with self.subTest(name=name, mutation='symlink'):
                backing = self.root/(name+'.original')
                path.rename(backing)
                path.symlink_to(backing)
                with self.assertRaises(ValueError):
                    self.validate()
                path.unlink()
                backing.rename(path)
            with self.subTest(name=name, mutation='oversized'):
                path.write_bytes(b'x'*(limit+1))
                with self.assertRaises(ValueError):
                    self.validate()
                path.write_bytes(original)

    def test_changed_metadata_identity_during_join_refused(self):
        original = b._figure_replay_identity
        target = self.root/'dump-siteinfo.xml'
        calls = 0
        def changed(path, **kwargs):
            nonlocal calls
            value = original(path, **kwargs)
            if Path(path) == target:
                calls += 1
                if calls == 2:
                    with target.open('ab') as stream:
                        stream.write(b'\n')
                    return original(path, **kwargs)
            return value
        with patch.object(b, '_figure_replay_identity', side_effect=changed):
            with self.assertRaises(ValueError):
                self.validate()

    def test_sql_inventory_and_output_size_still_refuse(self):
        record = copy.deepcopy(self.record)
        record['sources']['page']['sha1'] = '0'*40
        with self.assertRaisesRegex(ValueError, 'Captured source differs'):
            self.validate(record)
        record = dict(self.record, output_bytes=self.record['output_bytes']+1)
        with self.assertRaisesRegex(ValueError, 'Category tree capture mismatch'):
            self.validate(record)

    def test_namespace_role_keeps_whole_wrapper_contract(self):
        path = self.root/'namespace-registry.tsv'
        path.touch()
        record = dict(source_dump_files=[self.capture['source_xml']],
            raw_siteinfo_sha256=self.capture['artifacts']['namespace-siteinfo.raw.json'],
            dump_siteinfo_sha256=self.record['dump_siteinfo_sha256'],
            retrieved_utc=self.capture['retrieved_utc'],
            source_url=self.capture['siteinfo_source_url'],
            supplementary_api_scope=self.capture['siteinfo_temporal_scope'])
        manifest = path.with_suffix('.manifest.json')
        manifest.write_text(json.dumps(record))
        with self.assertRaisesRegex(ValueError, 'Namespace capture hash mismatch'):
            b.validate_captured_snapshot('namespace-registry', path, self.capture, self.selected, self.root)
        record['dump_siteinfo_sha256'] = self.capture['artifacts']['dump-siteinfo.xml']
        manifest.write_text(json.dumps(record))
        b.validate_captured_snapshot('namespace-registry', path, self.capture, self.selected, self.root)


if __name__ == '__main__':
    unittest.main()
