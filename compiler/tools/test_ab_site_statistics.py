"""Offline regression with the actual AB main statistics and formatting captures."""
import copy
import gzip
import hashlib
import json
from pathlib import Path
import re
import tempfile
import unittest

import build_wiktionaries as builder
import prepare_site_info as site
import prepare_site_statistics_format as formatting


FIXTURES = Path(__file__).with_name('testdata') / 'ab-site-statistics'
WIKI = 'abwiktionary'
DATE = '20261001'
SITE_SHA = '71b3d46b5de8e0b5c4a3a2664415870a94a27f8af590995a567002e339ec3240'
FORMAT_SHA = '67a4b98f290f465856d57a9446e82ceeec95673609bfc9b67f39f02771063c19'
NAMESPACE_SHA = '4f8a585c914a34da689ca5dff08fe536d936ab3e1323278d5f56b8e3d261a3ab'
DATED_SQL_SHA1 = '79c883345952e186cb234558bbe5ab3ef0ab42ef'


class AbSiteStatisticsTests(unittest.TestCase):
    def setUp(self):
        self.site_root = FIXTURES / 'normal-site-info'
        self.format_root = FIXTURES / 'normal-site-statistics-format'
        self.snapshots = {
            'site-info': self.site_root / site.SNAPSHOT,
            'site-statistics-format': self.format_root / formatting.OUTPUT,
            'namespace-registry': self.site_root / 'site-info.namespace-registry.tsv',
        }
        self.raw = (self.site_root / 'site-info.01.raw.json').read_bytes()
        self.data = json.loads(self.raw)
        self.request = json.loads((self.site_root / 'site-info.request.json').read_bytes())
        self.config = {key: self.request[key] for key in (
            'wiki', 'date', 'content_language', 'profile', 'namespace_registry_sha256')}
        self.retrieved = json.loads((self.site_root / 'site-info.01.receipt.json').read_bytes())['ended_utc']

    def test_actual_complete_roles_via_stock_builder(self):
        expected = {'site-info': SITE_SHA, 'site-statistics-format': FORMAT_SHA}
        for role, pin in expected.items():
            manifest, artifacts = builder.validated_auxiliary_capture(role, self.snapshots[role], WIKI, DATE)
            self.assertEqual(manifest['output_sha256'], pin)
            self.assertEqual(manifest['namespace_registry_sha256'], NAMESPACE_SHA)
            self.assertEqual(set(artifacts), {path.name for path in self.snapshots[role].parent.iterdir()})
        hashes, captures = builder._validated_auxiliary_state(self.snapshots, WIKI, DATE)
        self.assertEqual(hashes, {**expected, 'namespace-registry': NAMESPACE_SHA})
        manifests, artifact_pins = builder._project_auxiliary_capture_identities(captures)
        self.assertEqual(set(manifests), set(expected))
        self.assertEqual(set(artifact_pins), set(expected))
        manifest = captures['site-info'][0]
        self.assertEqual(manifest['core'], '1890c5f500f06eb212a67a0588cb36fdbe010f61')
        self.assertEqual(manifest['scribunto'], '0d67cf3d21d01c6a1defd4e38848daec1a13fe08')
        self.assertEqual(captures['site-statistics-format'][0]['configuration']['site_info_sha256'], SITE_SHA)
        articles, = [row for row in json.loads(self.snapshots['site-statistics-format'].read_bytes())['values']
                     if row['key'] == 'articles']
        self.assertEqual(articles, {'key': 'articles', 'raw': '0', 'formatted': '0'})

    def test_dated_sql_zero_and_separate_live_users(self):
        payload = (FIXTURES / 'abwiktionary-20261001-site_stats.sql.gz').read_bytes()
        self.assertEqual(hashlib.sha1(payload).hexdigest(), DATED_SQL_SHA1)
        sql = gzip.decompress(payload).decode()
        columns = re.findall(r'^  `(ss_\w+)` ', sql, re.M)
        values, = re.findall(r'INSERT INTO `site_stats` VALUES\s+\(([^)]*)\);', sql)
        dated = dict(zip(columns, values.split(','), strict=True))
        live = self.data['query']['statistics']
        self.assertEqual((dated['ss_good_articles'], live['articles']), ('0', 0))
        self.assertEqual((dated['ss_users'], live['users']), ('651', 652))

    def test_wrong_edition_refused_by_site_and_stock_role_validation(self):
        wrong = copy.deepcopy(self.data)
        wrong['query']['general'].update(wikiid='orwiktionary', lang='or')
        with self.assertRaisesRegex(ValueError, 'edition/language/source mismatch'):
            site.response(wrong, 'orwiktionary', 'or', raw_sha=site.AB_STATISTICS[1], date=DATE)
        for role in ('site-info', 'site-statistics-format'):
            with self.subTest(role=role), self.assertRaisesRegex(ValueError, 'edition/date'):
                builder.validated_auxiliary_capture(role, self.snapshots[role], 'orwiktionary', DATE)

    def test_wrong_raw_hash_and_date_refused(self):
        for raw, date in ((self.raw + b'\n', DATE), (self.raw, '20261101')):
            with self.subTest(date=date), self.assertRaisesRegex(ValueError, 'Unreviewed Abkhazian'):
                site.response(json.loads(raw), WIKI, 'ab', raw_sha=hashlib.sha256(raw).hexdigest(), date=date)

    def test_wrong_namespace_refused_by_site_and_stock_pair_join(self):
        config = {**self.config, 'namespace_registry_sha256': '0' * 64}
        with self.assertRaisesRegex(ValueError, 'Abkhazian statistics namespace registry'):
            site.render(self.data, config, self.retrieved, site.AB_STATISTICS[1])
        with tempfile.TemporaryDirectory() as folder:
            wrong = Path(folder) / 'namespace-registry.tsv'
            wrong.write_bytes(self.snapshots['namespace-registry'].read_bytes() + b'\n')
            with self.assertRaisesRegex(ValueError, 'different namespace registry'):
                builder._validated_auxiliary_state({**self.snapshots, 'namespace-registry': wrong}, WIKI, DATE)

    def test_main_statistics_does_not_grant_figure_defaults(self):
        with self.assertRaisesRegex(ValueError, 'edition/language/source mismatch'):
            site.response(self.data, WIKI, 'ab', site.FIGURE_PROFILE, raw_sha=site.AB_STATISTICS[1], date=DATE)
        self.assertIsNone(site.file_defaults_observation(site.AB_STATISTICS_CORE, WIKI))

    def test_stock_pair_requires_selected_site_info(self):
        with self.assertRaisesRegex(ValueError, 'different selected site-info snapshot'):
            builder._validated_auxiliary_state(
                {key: path for key, path in self.snapshots.items() if key != 'site-info'}, WIKI, DATE)


if __name__ == '__main__':
    unittest.main()
