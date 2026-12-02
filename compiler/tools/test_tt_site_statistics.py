"""Replay the Tatar statistics capture against its dated namespace registry."""
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
import unittest

import build_wiktionaries as builder
import prepare_site_info as site


FIXTURES = Path(__file__).with_name('testdata')
WIKI = 'ttwiktionary'
DATE = '20261001'


class TatarSiteStatisticsTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'capture'
        shutil.copytree(FIXTURES / 'tt-site-statistics', self.root)
        namespace = FIXTURES / 'tt-autonym-capitalization/namespace-registry.tsv'
        self.namespace = self.root / 'site-info.namespace-registry.tsv'
        shutil.copyfile(namespace, self.namespace)
        # The independently captured files have the same hashes in both manifests.
        for name in site.SOURCE_PINS:
            leaf = 'site-info.source-' + name
            shutil.copyfile(FIXTURES / 'ab-site-statistics/normal-site-info' / leaf, self.root / leaf)
        self.snapshot = self.root / site.SNAPSHOT

    def test_verified_capture_reaches_builder(self):
        manifest = site.validate_snapshot(self.snapshot, WIKI, DATE)
        self.assertEqual(manifest['core'], '2cc57e980dd9a87e4317e8bc149645123deaaed3')
        self.assertEqual(manifest['scribunto'], 'ce115abd8ef15beb000c375d54a3137b4e56c52b')
        self.assertEqual(json.loads(self.snapshot.read_bytes())['query']['statistics']['articles'], 4536)
        roles = {'site-info': self.snapshot, 'namespace-registry': self.namespace}
        self.assertEqual(builder.verified_auxiliary_hashes(roles, WIKI, DATE), {
            'site-info': '1922852bc8f74ce62927e8a9320afd2f4baa8f7a1ca75c618ac382452c42490a',
            'namespace-registry': '3fc3fced067d56b1189b30365748b7282d5e773c11b8bfe2a6ae6ae421388de0',
        })

    def test_wrong_namespace_date_profile_and_changed_counts_are_refused(self):
        body = (self.root / 'site-info.01.raw.json').read_bytes()
        data = json.loads(body)
        digest = hashlib.sha256(body).hexdigest()
        for wiki, language, profile, date in [
                ('idwiktionary', 'id', site.PROFILE, DATE), (WIKI, 'en', site.PROFILE, DATE),
                (WIKI, 'tt', site.FIGURE_PROFILE, DATE), (WIKI, 'tt', site.PROFILE, '20261002')]:
            with self.subTest(wiki=wiki, language=language, profile=profile, date=date), self.assertRaises(ValueError):
                site.response(data, wiki, language, profile, date=date, raw_sha=digest)
        request = json.loads((self.root / 'site-info.request.json').read_bytes())
        request['namespace_registry_sha256'] = '0' * 64
        with self.assertRaisesRegex(ValueError, 'statistics namespace'):
            site.render(data, request, '2026-11-27T00:00:00Z', digest)
        changed = body.replace(b'"articles":4536', b'"articles":4537')
        self.assertNotEqual(changed, body)
        with self.assertRaisesRegex(ValueError, 'statistics observation'):
            site.response(json.loads(changed), WIKI, 'tt', site.PROFILE,
                          date=DATE, raw_sha=hashlib.sha256(changed).hexdigest())
        with self.assertRaisesRegex(ValueError, 'file defaults'):
            site.validate_snapshot(self.snapshot, WIKI, DATE, file_defaults=True)
