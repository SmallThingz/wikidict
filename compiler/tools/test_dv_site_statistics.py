"""Replay the retained Divehi site statistics and formatnum observations offline."""
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
import unittest

import build_wiktionaries as builder
import prepare_file_metadata as evidence
import prepare_site_info as site
import prepare_site_statistics_format as formatting


TESTDATA = Path(__file__).with_name('testdata')
FIXTURES = TESTDATA / 'dv-site-statistics'
SHARED = TESTDATA / 'ab-site-statistics'
WIKI = 'dvwiktionary'
DATE = '20261001'
SITE_SHA = '75dcb24c1f778648290f4e7c4676ad0de30ada53537dff4358189da51582d90c'
FORMAT_SHA = '16f48ced82122d74cb7a97684ee9f9ac328724e1c6270a6d8340de25f3f4c0e6'
NAMESPACE_SHA = '205dc3bcccdc8cb2a040af07ecc995bd809161555c70efe72c00caf855b62d3a'


class DvSiteStatisticsTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.site_root = root / 'site'
        self.format_root = root / 'format'
        shutil.copytree(FIXTURES / 'site', self.site_root)
        shutil.copytree(FIXTURES / 'format', self.format_root)
        # Reuse byte-identical provenance already pinned by the AB fixture.
        for name in site.SOURCE_PINS:
            name = 'site-info.source-' + name
            shutil.copyfile(SHARED / 'normal-site-info' / name, self.site_root / name)
        for name in ('capture-producer.py', 'profile-producer.py',
                     'date-numbering-helper.py', 'capture-evidence-helper.py'):
            shutil.copyfile(SHARED / 'normal-site-statistics-format' / name, self.format_root / name)
        shutil.copyfile(self.site_root / site.SNAPSHOT, self.format_root / 'original-site-info.json')
        # The before/after general requests have identical bytes and separate HTTP receipts.
        shutil.copyfile(self.format_root / '01.request.json', self.format_root / '03.request.json')
        self.roles = {
            'site-info': self.site_root / site.SNAPSHOT,
            'site-statistics-format': self.format_root / formatting.OUTPUT,
            'namespace-registry': self.site_root / 'site-info.namespace-registry.tsv',
        }

    def test_qualified_site_and_format_roles(self):
        manifest = site.verify(self.site_root)
        formatted = formatting.verify(self.format_root)
        self.assertEqual(manifest['core'], 'f74cd9c2a46b176e91f3d374c5860a1cc7942974')
        self.assertEqual(manifest['scribunto'], '950d27e5449c1197a4728ec7984441a2ec9cd0d8')
        self.assertEqual(formatted['configuration']['site_info_sha256'], SITE_SHA)
        self.assertEqual(builder.verified_auxiliary_hashes(self.roles, WIKI, DATE), {
            'site-info': SITE_SHA, 'site-statistics-format': FORMAT_SHA,
            'namespace-registry': NAMESPACE_SHA,
        })
        data = json.loads(self.roles['site-info'].read_bytes())
        self.assertEqual(data['query']['statistics']['articles'], 253)
        values = {row['key']: (row['raw'], row['formatted']) for row in
                  json.loads(self.roles['site-statistics-format'].read_bytes())['values']}
        self.assertEqual(values['articles'], ('253', '253'))
        self.assertEqual(values['edits'], ('9430', '9,430'))

    def test_cross_wiki_roles_are_refused(self):
        for role in ('site-info', 'site-statistics-format'):
            with self.subTest(role=role), self.assertRaisesRegex(ValueError, 'edition/date'):
                builder.validated_auxiliary_capture(role, self.roles[role], 'abwiktionary', DATE)
        ab_site = SHARED / 'normal-site-info' / site.SNAPSHOT
        with self.assertRaisesRegex(ValueError, 'different selected site-info snapshot'):
            builder.verified_auxiliary_hashes({**self.roles, 'site-info': ab_site})

    def test_statistics_cannot_authorize_figure_defaults(self):
        raw = (self.site_root / 'site-info.01.raw.json').read_bytes()
        with self.assertRaisesRegex(ValueError, 'edition/language/source mismatch'):
            site.response(json.loads(raw), WIKI, 'dv', site.FIGURE_PROFILE,
                          raw_sha=hashlib.sha256(raw).hexdigest(), date=DATE)
        with self.assertRaisesRegex(ValueError, 'Site statistics do not contain file defaults'):
            site.validate_snapshot(self.roles['site-info'], WIKI, DATE, file_defaults=True)

    def reseal_changed_response(self, root, verifier, inventory, receipt_name, before, after):
        receipt = root / receipt_name
        recorded = json.loads(receipt.read_bytes())
        response = root / recorded['response']
        raw = response.read_bytes()
        self.assertEqual(raw.count(before), 1)
        raw = raw.replace(before, after)
        response.write_bytes(raw)
        # The capture writer creates new files exclusively. Replace only disposable test files.
        receipt.write_bytes(evidence.encoded({
            **recorded, 'response_bytes': len(raw), 'response_sha256': hashlib.sha256(raw).hexdigest(),
        }))
        manifest_path = root / verifier.MANIFEST
        manifest = json.loads(manifest_path.read_bytes())
        if 'revalidation' in manifest:
            manifest['revalidation']['receipt_sha256'] = hashlib.sha256(receipt.read_bytes()).hexdigest()
        manifest['artifacts'] = inventory(root)
        manifest_raw = evidence.encoded(manifest)
        manifest_path.write_bytes(manifest_raw)
        (root / verifier.COMPLETE).write_bytes(evidence.encoded({
            'schema': manifest['schema'], 'manifest_sha256': hashlib.sha256(manifest_raw).hexdigest(),
        }))

    def test_changed_site_count_is_outside_reviewed_observation(self):
        self.reseal_changed_response(self.site_root, site, site.payload, 'site-info.01.receipt.json',
                                     b'"articles":253', b'"articles":254')
        with self.assertRaisesRegex(ValueError, 'Unreviewed Divehi site statistics observation'):
            builder.validated_auxiliary_capture('site-info', self.roles['site-info'], WIKI, DATE)

    def test_changed_format_count_is_refused_during_replay(self):
        self.reseal_changed_response(
            self.format_root, formatting, formatting.artifacts, '02-01.receipt.json',
            rb'articles=253\narticles-RAW=253', rb'articles=254\narticles-RAW=254',
        )
        with self.assertRaisesRegex(ValueError, 'Formatting key/raw control differs'):
            builder.validated_auxiliary_capture(
                'site-statistics-format', self.roles['site-statistics-format'], WIKI, DATE,
            )


if __name__ == '__main__':
    unittest.main()
