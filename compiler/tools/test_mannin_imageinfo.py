from collections import Counter
import copy
import json
from pathlib import Path
import tarfile
import tempfile
import unittest

import prepare_figure_metadata as figure
import prepare_site_info as site


WIKI, DATE = 'gvwiktionary', '20261001'
FIXTURE = Path(__file__).parent / 'testdata/gv-current-figure/first-wmf7.tar.gz'
RAW = 'file-metadata.response-000001-01.raw.json'
DONOR = 'retained-request01.json'
DONOR_SHA = 'eb07ce9cb0085e8d616ec4b78935ea96764b996a84d4a1933fe49e864cecfcba'
RAW_SHA = '17e92f191ee266068b0868b7bd96849404c699ac7722ff3f5aaaa6ced95ff670'


class ManxImageInfoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.root = Path(directory.name).resolve()
        cls.donor = cls.root / DONOR
        with tarfile.open(FIXTURE, 'r:gz') as archive:
            for name in (DONOR, RAW, figure.metadata.NAMESPACE, 'file-metadata.request-000001.json',
                         'file-metadata.response-000001-01.receipt.json'):
                member = archive.getmember(name)
                if not member.isfile() or member.size > figure.MAX_RESPONSE:
                    raise ValueError('Invalid retained Manx test member')
                (cls.root / name).write_bytes(archive.extractfile(member).read())
        cls.raw = (cls.root / RAW).read_bytes()
        cls.doc = json.loads(cls.raw)
        cls.namespace = (cls.root / figure.metadata.NAMESPACE).read_bytes()
        cls.batch = figure.retained_metadata_batch(cls.donor, WIKI, DATE, cls.namespace)

    def project(self, doc=None, *, wiki=WIKI, date=DATE, namespace=None):
        raw = self.raw if doc is None else figure.encoded(doc)
        batch = {**self.batch, 'response': raw.decode()}
        return figure.file_records([batch], self.namespace if namespace is None else namespace,
                                   wiki, date, raw, has_batches=True, record_limit=50,
                                   profile_kind=figure.FIGURE_PROFILE_V4, allow_compatible_epochs=True,
                                   current_file_supplements=True)

    def test_ordinary_donor_and_each_shared_file_fact(self):
        self.assertEqual(figure.digest(self.donor.read_bytes()), DONOR_SHA)
        self.assertEqual(figure.digest(self.raw), RAW_SHA)
        self.assertEqual(figure.select_reuse_batches([self.donor], WIKI, DATE, self.namespace),
                         [{'kind': 'retained-request', 'path': str(self.donor), 'sha256': DONOR_SHA}])
        result = self.project()
        self.assertEqual(result['core_revision'], site.GV_WMF7_FIGURE_CORE)
        profile = result['source_profile']
        sources = {k: v for k, v in profile.items() if k.endswith('_sha256') and k != 'site_raw_sha256'}
        self.assertEqual(len(sources), 28)
        self.assertEqual(figure.digest(json.dumps(sources, sort_keys=True, separators=(',', ':')).encode()),
                         '6a6a2d5d4db509af800993b8d0017e5d384b0fce7b331c3b44c7cbcc30d988f7')
        self.assertEqual(profile['site_raw_sha256'], RAW_SHA)
        self.assertEqual(profile['media_extensions'], {
            item['name']: item['vcs-version'] for item in self.doc['query']['extensions'] if item['type'] == 'media'})
        pages = self.doc['query']['pages']
        self.assertTrue(all(p['ns'] == 6 and p['missing'] is True and p['imagerepository'] == 'shared' for p in pages))
        by_title = {p['title']: p['imageinfo'][0] for p in pages}
        rows = result['records']
        self.assertEqual([r['requested_file'] for r in rows], self.batch['requests'])
        self.assertEqual(len(rows), 50)
        self.assertEqual(len({r['canonical_file'] for r in rows}), 48)
        self.assertEqual(Counter(r['mime'] for r in rows),
                         {'image/svg+xml': 20, 'image/png': 17, 'image/jpeg': 8, 'image/gif': 5})
        for row in rows:
            item = by_title[row['requested_file']]
            self.assertEqual((row['canonical_file'], row['original_width'], row['original_height'],
                              row['mime'], row['mediatype'], row['file_sha1'], row['file_timestamp'], row['state']),
                             (item['canonicaltitle'], item['width'], item['height'], item['mime'],
                              item['mediatype'], item['sha1'], item['timestamp'], 'eligible'))

    def test_projection_refuses_mixed_registration_and_unknown_source(self):
        for profile in ('PDF Handler', 'TimedMediaHandler'):
            altered = copy.deepcopy(self.doc)
            extension = next(x for x in altered['query']['extensions'] if x['name'] == profile)
            extension['vcs-version'] = figure.GV_FIGURE_PROFILE['media_extensions'][profile]
            with self.subTest(profile=profile), self.assertRaisesRegex(ValueError, 'media registration'):
                self.project(altered)
        for field, value in (('generator', 'MediaWiki 1.48.0-wmf.6'), ('thumblimits', {'0':180, '1':250.0, '2':400}),
                             ('git-hash', site.GV_FIGURE_CORE)):
            altered = copy.deepcopy(self.doc)
            altered['query']['general'][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.project(altered)
        for args in ({'date': '20260901'}, {'wiki': 'rwwiktionary'},
                     {'namespace': self.namespace + b'\n'}):
            with self.subTest(args=list(args)), self.assertRaises(ValueError):
                self.project(**args)

    def test_missing_file_and_unknown_states_are_distinct(self):
        # These mutations are controls. Every file in the genuine response exists.
        for kind in ('omitted', 'hidden', 'unknown repository', 'explicit missing'):
            altered = copy.deepcopy(self.doc)
            pages = altered['query']['pages']
            page = next(p for p in pages if p['title'] == 'Coadan:Face-grin.svg')
            if kind == 'omitted':
                pages.remove(page)
            elif kind == 'hidden':
                page['imageinfo'][0]['filehidden'] = True
            else:
                del page['imageinfo']
                if kind == 'explicit missing':
                    page['imagerepository'] = ''
                else:
                    del page['imagerepository']
            with self.subTest(kind=kind):
                if kind == 'explicit missing':
                    rows = self.project(altered)['records']
                    self.assertEqual([(r['requested_file'], r['state']) for r in rows if r['state'] != 'eligible'],
                                     [('Coadan:Face-grin.svg', 'missing')])
                else:
                    with self.assertRaises(ValueError):
                        self.project(altered)

    def test_each_defaults_epoch_binds_only_its_full_dated_plan(self):
        old, new = site.GV_FIGURE_CORE, site.GV_WMF7_FIGURE_CORE
        for core, defaults in ((old, '887ae30e111ad5476f338eb2f2545f4c19d5139f3314f10bc00c68b1cbc219b2'),
                               (new, '2d70ef86c3e95a1f8fbcb560061582a09d6972de40aa35a77001a9d2c5afadfc')):
            other = new if core == old else old
            plan = dict(wiki=WIKI, date=DATE, figure_profile=figure.FIGURE_PROFILE_V4,
                        namespace_registry_sha256=figure.digest(self.namespace), replay_contract=figure.REPLAY_CONTRACT,
                        records_count=215, defaults={site.SNAPSHOT: defaults}, query_inputs=[], observed_batches=0)
            self.assertTrue(figure.current_sql_file_plan(plan, core=core))
            self.assertFalse(figure.current_sql_file_plan(plan, core=other))
            self.assertFalse(figure.bound_file_core(core, other, None, wiki=WIKI))
            for change in ({'wiki': 'fjwiktionary'}, {'records_count': 50}, {'observed_batches': 1},
                           {'date': '20260901'}, {'query_inputs': ['supplement']}):
                with self.subTest(core=core, change=change):
                    self.assertFalse(figure.current_sql_file_plan({**plan, **change}, core=core))

    def test_one_reviewed_batch_is_not_a_complete_edition(self):
        header = dict(schema=figure.RAW_STREAM_SCHEMA, wiki=WIKI,
                      core_revision=site.GV_WMF7_FIGURE_CORE, namespace_registry_sha256=figure.digest(self.namespace),
                      records_count=50, base_batches=1, observed_batches=0)
        partial = self.root / 'partial.raw'
        partial.write_bytes(figure.stream_encoded(header) + figure.stream_encoded(self.batch))
        with self.assertRaisesRegex(ValueError, 'full v6 base stream'):
            figure.figure_stream_document(partial, self.namespace, WIKI, DATE, self.raw,
                                         profile_kind=figure.FIGURE_PROFILE_V4, current_file_supplements=True)
