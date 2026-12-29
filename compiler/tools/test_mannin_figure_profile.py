import copy
import gzip
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import prepare_figure_metadata as figure
import prepare_site_info as site


FIXTURE = Path(__file__).parent / 'testdata/gv-current-figure'
WIKI, DATE = 'gvwiktionary', '20261001'
CORE = '6f6f13ea53ad573e23fd4b1bad51773039f18b5a'
OBSERVED = '2026-12-02T17:45:58.299349+00:00'
MAP = 'Coadan:IsleOfMan SheadingsAndParishes-en.svg'
LOGO = 'Coadan:Wikipedia-logo-v2-gv.png'


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


class ManxFigureDefaultsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.raw = gzip.decompress((FIXTURE / 'defaults.json.gz').read_bytes())
        cls.namespace = (FIXTURE / 'namespace-registry.tsv').read_bytes()
        cls.config = dict(wiki=WIKI, date=DATE, content_language='gv',
                          namespace_registry_sha256=digest(cls.namespace),
                          profile=site.FIGURE_PROFILE)

    def test_original_observation_renders_the_manx_width_and_identity(self):
        prepared = site.render(json.loads(self.raw), self.config, OBSERVED, digest(self.raw))
        self.assertEqual(digest(prepared),
                         '887ae30e111ad5476f338eb2f2545f4c19d5139f3314f10bc00c68b1cbc219b2')
        query = json.loads(prepared)['query']
        self.assertEqual(query['general']['git-hash'], CORE)
        self.assertEqual(query['general']['thumblimits'], {'0': 180, '1': 250, '2': 400})
        self.assertEqual(site.figure_thumbnail_width(query), 250)
        self.assertEqual(site.file_defaults_observation(CORE, WIKI), (DATE, digest(self.raw)))
        self.assertEqual(site.scribunto_reference(CORE), '950d27e5449c1197a4728ec7984441a2ec9cd0d8')

    def test_crossed_or_changed_defaults_refuse(self):
        control = json.loads(self.raw)
        for field, value, message in (
            ('wiki', 'fjwiktionary', 'edition/language/source mismatch'),
            ('date', '20260901', 'Manx Figure defaults'),
            ('profile', site.PROFILE, 'edition/language/source mismatch'),
            ('namespace_registry_sha256', site.FJ_FIGURE_NAMESPACE, 'Manx Figure namespace'),
        ):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, message):
                site.render(control, {**self.config, field: value}, OBSERVED, digest(self.raw))
        changed = copy.deepcopy(control)
        changed['query']['general']['thumblimits']['1'] = 220
        with self.assertRaisesRegex(ValueError, 'Manx Figure defaults'):
            site.render(changed, self.config, OBSERVED, digest(json.dumps(changed).encode()))

    def test_wmf7_defaults_keep_the_original_time_and_complete_observation(self):
        raw = gzip.decompress((FIXTURE / 'defaults-wmf7.json.gz').read_bytes())
        self.assertEqual(digest(raw), '9cc87dd57bf591f3a19c217cd72b6ecf69b65fb09af57d6556f93b1eb456d688')
        observed = '2026-12-05T18:19:02.880655+00:00'
        prepared = site.render(json.loads(raw), self.config, observed, digest(raw))
        self.assertEqual(digest(prepared), '2d70ef86c3e95a1f8fbcb560061582a09d6972de40aa35a77001a9d2c5afadfc')
        result = json.loads(prepared)
        self.assertEqual(result['retrieved_utc'], observed)
        self.assertEqual(result['temporal_scope'], 'current-api-observation')
        self.assertEqual(result['query'], json.loads(raw)['query'])
        self.assertEqual(site.figure_thumbnail_width(result['query']), 250)
        core = result['query']['general']['git-hash']
        self.assertEqual(site.file_defaults_observation(core, WIKI), (DATE, digest(raw)))
        self.assertFalse(site.reviewed_source(core, site.PROFILE, WIKI))
        self.assertEqual(site.scribunto_reference(core), '0d67cf3d21d01c6a1defd4e38848daec1a13fe08')
        self.assertEqual(site.source_pins(core), site.source_pins(CORE))

    def test_wmf7_defaults_refuse_crossed_source_and_role(self):
        raw = gzip.decompress((FIXTURE / 'defaults-wmf7.json.gz').read_bytes())
        data = json.loads(raw)
        for key, value in (
            ('wiki', 'rwwiktionary'), ('content_language', 'ga'),
            ('date', '20260901'), ('profile', site.PROFILE),
            ('namespace_registry_sha256', site.FJ_FIGURE_NAMESPACE),
        ):
            with self.subTest(key=key), self.assertRaises(ValueError):
                site.render(data, {**self.config, key: value}, OBSERVED, digest(raw))
        for body, other_raw in ((data, self.raw), (json.loads(self.raw), raw)):
            with self.subTest(sha=digest(other_raw)), self.assertRaises(ValueError):
                site.render(body, self.config, OBSERVED, digest(other_raw))
        invalid = copy.deepcopy(data)
        invalid['query']['general']['git-hash'] = []
        with self.assertRaises(ValueError):
            site.render(invalid, self.config, OBSERVED, digest(raw))
        # Exercise the parsed option type independently of the outer raw digest.
        invalid = copy.deepcopy(data)
        invalid['query']['defaultoptions']['thumbsize'] = True
        with self.assertRaises(ValueError):
            site.render(invalid, self.config, OBSERVED, digest(raw))


class ManxFigureRosterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.namespace = (FIXTURE / 'namespace-registry.tsv').read_bytes()
        cls.raw_path = FIXTURE / 'figure-sizing.raw.json'
        batches = figure.stream_values(cls.raw_path, figure.RAW_STREAM_SCHEMA, allow_encoded=True)
        try:
            next(batches)
            cls.site_raw = next(batches)['response'].encode()
        finally:
            batches.close()

    def test_official_sql_replays_complete_namespace_six_title_set(self):
        status = gzip.decompress((FIXTURE / 'dumpstatus.json.gz').read_bytes())
        inventory = figure.source_inventory(
            self.namespace, WIKI, DATE, status, sorted(FIXTURE.glob('*.sql.gz')))
        figure.require_wmf6_sql_inventory(WIKI, inventory, [])
        self.assertEqual(len(inventory['titles']), 215)
        self.assertIn(MAP, inventory['titles'])
        self.assertIn(LOGO, inventory['titles'])
        reordered = inventory['titles'].copy()
        reordered[:2] = reversed(reordered[:2])
        for changed, queries in (
            ({**inventory, 'titles': inventory['titles'][:-1]}, []),
            ({**inventory, 'titles': reordered}, []),
            ({**inventory, 'namespace_registry_sha256': site.FJ_FIGURE_NAMESPACE}, []),
            (inventory, [{'file': MAP}]),
        ):
            with self.assertRaisesRegex(ValueError, 'exact full dated SQL title inventory'):
                figure.require_wmf6_sql_inventory(WIKI, changed, queries)

    def replay(self, path):
        return figure.figure_stream_document(path, self.namespace, WIKI, DATE, self.site_raw,
                                             profile_kind=figure.FIGURE_PROFILE_V4,
                                             current_file_supplements=True)

    def test_current_http_batches_replay_both_mannin_files_and_exact_boundaries(self):
        result = self.replay(self.raw_path)
        self.assertEqual((result['core_revision'], result['base_batches'],
                          result['observed_batches'], result['records_count']), (CORE, 5, 0, 215))
        profile = result['source_profile']
        registration = profile['media_extensions']
        self.assertEqual(set(registration), {'3D', 'PDF Handler', 'PagedTiffHandler', 'TimedMediaHandler'})
        self.assertEqual(profile['wmf_initialise_sha256'],
                         '9ba55e2a460262a584c37c5399372d9de3a7b0e12e1731313bcd9846ff8f0800')
        rows = {row['requested_file']: row for row in result['records']}
        for name, expected in (
            (MAP, ('image/svg+xml', 1200, 1100, 'd0b469a406a7bddd33f6d594b3d967a3424cd501')),
            (LOGO, ('image/png', 135, 155, '280bd526dcb1e3a74b9f23666dc9c3a87e356421')),
        ):
            with self.subTest(file=name):
                row = rows[name]
                self.assertEqual((row['canonical_file'], row['state']), (name, 'eligible'))
                self.assertEqual(tuple(row[field] for field in
                                       ('mime', 'original_width', 'original_height', 'file_sha1')), expected)
        self.assertEqual(sum(row['state'] == 'eligible' for row in rows.values()), 211)
        self.assertCountEqual([row['mime'] for row in rows.values() if row['state'] == 'unsupported'],
                              ['application/pdf', 'video/webm', 'video/webm', 'video/webm'])
        for wiki, kind, extensions in (
            ('fjwiktionary', figure.FIGURE_PROFILE_V4, registration),
            (WIKI, figure.FIGURE_PROFILE_V3, registration),
            (WIKI, figure.FIGURE_PROFILE_V4, {k: v for k, v in registration.items() if k != '3D'}),
        ):
            with self.subTest(wiki=wiki, profile=kind, extensions=len(extensions)):
                with self.assertRaisesRegex(ValueError, 'Unreviewed WMF6 Figure handler or media registration'):
                    figure.figure_profile(CORE, kind, extensions, wiki=wiki)
        self.assertEqual(figure.figure_profile(site.FJ_FIGURE_CORE, figure.FIGURE_PROFILE_V4,
                                               registration, wiki='fjwiktionary'), figure.FJ_FIGURE_PROFILE)

    def test_stream_with_missing_title_is_refused_before_reprojection(self):
        header, batches = self.raw_path.read_bytes().split(b'\n', 1)
        declared = json.loads(header)
        declared['records_count'] -= 1
        with tempfile.TemporaryDirectory() as tmp:
            partial = Path(tmp) / self.raw_path.name
            partial.write_bytes(figure.stream_encoded(declared) + batches)
            with self.assertRaisesRegex(ValueError, 'full v6 base stream'):
                self.replay(partial)


if __name__ == '__main__':
    unittest.main()
