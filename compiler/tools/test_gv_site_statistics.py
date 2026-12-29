"""Replay the Manx statistics pair and keep the separate Figure observation scoped."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import shutil
import tarfile
import tempfile
import unittest

import build_wiktionaries as builder
import prepare_site_info as site
import prepare_site_statistics_format as formatting


FIXTURES = Path(__file__).with_name('testdata')
SHARED = FIXTURES / 'ab-site-statistics'
FIGURE = FIXTURES / 'gv-current-figure'
WIKI = 'gvwiktionary'
DATE = '20261001'
SITE = 'd56a6a822d015b4dd8c53f564a0fe594c5f2a2474ed792f200c8d30cb6baa1a8'
FORMAT = 'dd236e06745dd10d0e9a49b10b2121ef1de58b0380e8ab1fb34fda88cb700ff0'
NAMESPACE = '0108c61ae876d73ab9ae01a63e448f83441eb9ed595b536c038726dae00bd464'
RAW = '5e617ab0ddf0a6a13e089fab51062e7b7844aebca57a138411074b6b8a3b6e3d'


class ManxSiteStatisticsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        with tarfile.open(FIXTURES / 'gv-site-statistics.tar.xz') as archive:
            for member in archive:
                if not member.isfile() or member.size > 128 * 1024:
                    raise ValueError('Unexpected statistics fixture member')
                archive.extract(member, cls.root, filter='data')

        capture = cls.root / 'statistics01'
        formats = cls.root / 'format01'
        cls.site_path = capture / site.SNAPSHOT
        cls.format_path = formats / formatting.OUTPUT
        cls.namespace = capture / 'site-info.namespace-registry.tsv'

        # These archived source and helper bytes are shared by both captures.
        # Both normal validators hash every restored member against its manifest.
        for leaf in ('ApiQuerySiteinfo.php', 'SiteLibrary.php', 'mw.site.lua'):
            name = 'site-info.source-' + leaf
            shutil.copyfile(SHARED / 'normal-site-info' / name, capture / name)
        for name in ('capture-evidence-helper.py', 'capture-producer.py',
                     'date-numbering-helper.py', 'profile-producer.py'):
            shutil.copyfile(SHARED / 'normal-site-statistics-format' / name, formats / name)
        shutil.copyfile(FIGURE / 'namespace-registry.tsv', cls.namespace)
        shutil.copyfile(cls.site_path, formats / 'original-site-info.json')

        cls.roles = {'site-info': cls.site_path, 'site-statistics-format': cls.format_path,
                     'namespace-registry': cls.namespace}
        cls.snapshot = json.loads(cls.site_path.read_bytes())
        cls.raw = (capture / 'site-info.01.raw.json').read_bytes()
        cls.data = json.loads(cls.raw)

    def test_stock_builder_and_formatted_homepage_count(self):
        hashes, captures = builder._validated_auxiliary_state(self.roles, WIKI, DATE)
        self.assertEqual(hashes, {'site-info': SITE, 'site-statistics-format': FORMAT,
                                  'namespace-registry': NAMESPACE})
        self.assertEqual(captures['site-statistics-format'][0]['configuration']['site_info_sha256'], SITE)
        self.assertEqual(self.snapshot['query']['general']['mainpage'], 'Ard-ghuillag')
        formatted = json.loads(self.format_path.read_bytes())['values']
        self.assertEqual([v for v in formatted if v['key'] == 'articles'],
                         [{'key': 'articles', 'raw': '607', 'formatted': '607'}])
        self.assertEqual(len(formatted), 7)
        without_site = {k: v for k, v in self.roles.items() if k != 'site-info'}
        with self.assertRaisesRegex(ValueError, 'different selected site-info'):
            builder._validated_auxiliary_state(without_site, WIKI, DATE)

    def test_capture_revisions_and_dated_article_count(self):
        manifest = site.validate_snapshot(self.site_path, WIKI, DATE)
        self.assertEqual(hashlib.sha256(self.raw).hexdigest(), RAW)
        self.assertEqual(manifest['core'], '0ca27e58618afe45066256427f91569185fcb1b4')
        self.assertEqual(manifest['scribunto'], '0d67cf3d21d01c6a1defd4e38848daec1a13fe08')
        self.assertEqual(self.snapshot['temporal_scope'], 'current-api-observation')

        excerpt = json.loads((self.root / 'site_stats-row.json').read_bytes())
        self.assertEqual(excerpt['source'], 'gvwiktionary-20261001-site_stats.sql.gz')
        self.assertEqual(excerpt['bytes'], 846)
        self.assertEqual(excerpt['sha256'], '37e552d8687770febda44783b68d7401d85b1e81a8fe840ed035832a2b83068d')
        row = dict(zip(excerpt['columns'], excerpt['row'], strict=True))
        self.assertEqual(row['ss_good_articles'], self.data['query']['statistics']['articles'])
        self.assertEqual(row['ss_good_articles'], 607)

    def test_revision_edition_date_and_observation_refusals(self):
        args = dict(wiki=WIKI, language='gv', date=DATE, raw_sha=RAW)
        for change in ({'date': '20261101'}, {'wiki': 'gawiktionary'}, {'language': 'ga'},
                       {'raw_sha': hashlib.sha256(self.raw + b'\n').hexdigest()}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                site.response(self.data, **{**args, **change})
        for revision in ('f' * 40, site.GV_FIGURE_CORE):
            other = deepcopy(self.data)
            other['query']['general']['git-hash'] = revision
            with self.subTest(revision=revision), self.assertRaises(ValueError):
                site.response(other, **args)

    def test_namespace_cross_attempt(self):
        other = SHARED / 'normal-site-info' / 'site-info.namespace-registry.tsv'
        config = {k: self.snapshot[k] for k in ('wiki', 'date', 'content_language', 'profile')}
        config['namespace_registry_sha256'] = hashlib.sha256(other.read_bytes()).hexdigest()
        with self.assertRaisesRegex(ValueError, 'namespace registry'):
            site.render(self.data, config, self.snapshot['retrieved_utc'], RAW)
        with self.assertRaisesRegex(ValueError, 'different edition or date'):
            builder._validated_auxiliary_state({**self.roles, 'namespace-registry': other}, WIKI, DATE)
        with tempfile.TemporaryDirectory() as temp:
            changed = Path(temp) / 'namespace-registry.tsv'
            changed.write_bytes(self.namespace.read_bytes() + b'\n')
            with self.assertRaisesRegex(ValueError, 'different namespace registry'):
                builder._validated_auxiliary_state({**self.roles, 'namespace-registry': changed}, WIKI, DATE)

    def test_manx_figure_uses_its_own_observation(self):
        figure = json.loads((FIGURE / 'figure-siteinfo.raw.json').read_bytes())
        observed = {'query': figure['query']}
        pin = figure['raw_response_sha256']
        result = site.response(observed, WIKI, 'gv', site.FIGURE_PROFILE, raw_sha=pin, date=DATE)
        self.assertEqual(site.figure_thumbnail_width(result), 250)
        with self.assertRaises(ValueError):
            site.response(self.data, WIKI, 'gv', site.FIGURE_PROFILE, raw_sha=RAW, date=DATE)
        with self.assertRaises(ValueError):
            site.response(observed, WIKI, 'gv', site.PROFILE, raw_sha=pin, date=DATE)
        with self.assertRaisesRegex(ValueError, 'file defaults'):
            site.validate_snapshot(self.site_path, WIKI, DATE, file_defaults=True)


if __name__ == '__main__':
    unittest.main()
