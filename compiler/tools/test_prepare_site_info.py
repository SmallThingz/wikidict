import argparse
import copy
import gzip
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qsl, urlsplit

import prepare_site_info as s
import build_wiktionaries as builder
import test_site_info_snapshot as legacy_tests


class SiteInfoCaptureTests(unittest.TestCase):
    def setUp(self):
        work = Path(os.environ.get('WIKIDICT_SITE_INFO_TEST_ROOT', '.tmp/site-info-v2-tests'))
        work.mkdir(parents=True, exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix='case-', dir=work)
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.original = legacy_tests.SiteInfoSnapshotTests.fixture(self)
        self.primary = self.root / 'primary'
        self.primary.mkdir()
        # Hermetic byte fixtures exercise pin validation without network/source downloads.
        pins = {}
        for name in s.SOURCE_PINS:
            raw = ('reviewed fixture ' + name).encode()
            (self.primary / name).write_bytes(raw)
            pins[name] = s.evidence.digest(raw)
        self.pin_patch = patch.object(s, 'SOURCE_PINS', pins)
        self.pin_patch.start()
        self.addCleanup(self.pin_patch.stop)
        self.data = {'batchcomplete': True, 'query': {
            'general': {'wikiid': 'testwiktionary', 'lang': 'en', 'server': '//actual.example',
                        'script': '/w/index.php', 'articlepath': '/wiki/$1', 'git-hash': s.CORE,
                        'time': '2026-10-05T23:00:00Z'},
            'statistics': {'pages': 13332, 'articles': 8530, 'images': 0, 'edits': 60889,
                           'users': 1596, 'activeusers': 14, 'admins': 2, 'jobs': 0}}}

    def args(self, name='new'):
        return argparse.Namespace(wiki='testwiktionary', date='20261001',
            namespace_registry=self.original/'namespace-registry.tsv', primary_sources=self.primary,
            output=self.root/name, delay=0, wall_seconds=30)

    def collect(self, name='new', data=None, transport=None):
        raw = s.evidence.encoded(self.data if data is None else data)
        def get(url, timeout):
            self.assertIn('siprop=general%7Cstatistics', url)
            self.assertGreater(timeout, 0)
            self.assertLessEqual(timeout, 30)
            return 200, {'Content-Type': 'application/json'}, raw
        args = self.args(name)
        result = s.capture(args, transport=transport or get, sleep=lambda _: None)
        return args.output, result

    def rebind(self, root):
        manifest = s.evidence.decode((root/s.MANIFEST).read_bytes())
        manifest['artifacts'] = s.payload(root)
        (root/s.MANIFEST).write_bytes(s.evidence.encoded(manifest))
        (root/s.COMPLETE).write_bytes(s.evidence.encoded({'schema': s.SCHEMA,
            'manifest_sha256': s.evidence.digest((root/s.MANIFEST).read_bytes())}))

    def historical(self, root):
        manifest = s.evidence.decode((root/s.MANIFEST).read_bytes())
        manifest['generator_sha256'] = 'a' * 64
        manifest['dependency_sha256'] = {name: 'b' * 64 for name in s.PRODUCER_DEPENDENCIES}
        (root/s.MANIFEST).write_bytes(s.evidence.encoded(manifest))
        self.rebind(root)
        return s.evidence.decode((root/s.MANIFEST).read_bytes())

    def wmf6_sources(self):
        raw = b'reviewed WMF6 ApiQuerySiteinfo fixture'
        selected = patch.object(s, 'WMF6_SITEINFO_API_SHA256', s.evidence.digest(raw))
        selected.start()
        self.addCleanup(selected.stop)
        (self.primary/'ApiQuerySiteinfo.php').write_bytes(raw)
        self.data['query']['general'].update({
            'git-hash': s.WMF6_SITEINFO_CORE, 'thumblimits': {'0': 180, '1': 250, '2': 400}})
        self.data['query']['defaultoptions'] = {'thumbsize': 1}

    def wmf9_data(self, wiki, language, figure):
        data = copy.deepcopy(self.data)
        general = data['query']['general']
        general.update({'git-hash': '1926376d4a1eb25801d603d6df59268826efd4bb',
                        'generator': 'MediaWiki 1.48.0-wmf.9', 'rtl': False, 'case': 'case-sensitive',
                        'wikiid': wiki, 'lang': language,
                        'server': '//' + urlsplit(s.evidence.wiktionary_api(wiki)).netloc})
        if not figure:
            del data['query']['defaultoptions']
        return data

    def test_wmf9_source_verifies_distinct_editions_and_profile_evidence(self):
        self.wmf6_sources()
        for wiki, language in [('piwiktionary', 'pi'), ('roa_rupwiktionary', 'rup')]:
            for figure in (False, True):
                with self.subTest(wiki=wiki, figure=figure):
                    args = self.args(wiki + str(figure))
                    args.wiki = wiki
                    args.figure_defaults = figure
                    args.namespace_registry = self.root / (wiki + '.tsv')
                    args.namespace_registry.write_text(
                        f'# wikidict-namespace-registry-v1\n# wiki\t{wiki}\n# dump-date\t20261001\n'
                        f'# content-language\t{language}\n')
                    data = self.wmf9_data(wiki, language, figure)
                    raw = s.evidence.encoded(data)
                    result = s.capture(args, transport=lambda *_: (200, {}, raw))
                    self.assertEqual(result['core'], s.WMF9_SITEINFO_CORE)
                    self.assertEqual(result['scribunto'], 'cd605dc74041faedf9658e913a0b9c1d4e0ae39f')
                    snapshot = args.output / s.SNAPSHOT
                    self.assertEqual(result, s.validate_snapshot(snapshot, wiki, args.date, file_defaults=figure))
                    self.assertEqual(json.loads(snapshot.read_bytes())['raw_response_sha256'], s.evidence.digest(raw))
                    if not figure:
                        with self.assertRaisesRegex(ValueError, 'do not contain file defaults'):
                            s.validate_snapshot(snapshot, file_defaults=True)
                    wrong = dict(result, scribunto=s.WMF6_SITEINFO_SCRIBUNTO)
                    (args.output / s.MANIFEST).write_bytes(s.evidence.encoded(wrong))
                    self.rebind(args.output)
                    with self.assertRaisesRegex(ValueError, 'Unreviewed site-info'):
                        s.verify(args.output)

    def test_wmf9_refuses_crossed_observations_and_incomplete_responses(self):
        self.wmf6_sources()
        for field, value in [('generator', 'MediaWiki 1.48.0-wmf.8'), ('server', '//en.wiktionary.org'),
                             ('git-hash', 'f' * 40), ('wikiid', 'enwiktionary'), ('lang', 'en'),
                             ('rtl', 0), ('case', 'unsupported')]:
            with self.subTest(field=field):
                data = self.wmf9_data('piwiktionary', 'pi', False)
                data['query']['general'][field] = value
                with self.assertRaises(ValueError):
                    s.response(data, 'piwiktionary', 'pi', date='20261001', raw_sha='a' * 64)
        for figure in (False, True):
            data = self.wmf9_data('piwiktionary', 'pi', figure)
            with self.assertRaises(ValueError):
                s.response(data, 'piwiktionary', 'pi', s.PROFILE if figure else s.FIGURE_PROFILE,
                           date='20261001', raw_sha='a' * 64)
            del data['query']['statistics']['users']
            with self.assertRaisesRegex(ValueError, 'complete site statistics'):
                s.response(data, 'piwiktionary', 'pi', s.FIGURE_PROFILE if figure else s.PROFILE,
                           date='20261001', raw_sha='a' * 64)

    def test_wmf6_current_bundle_records_actual_core_scribunto_and_defaults(self):
        self.wmf6_sources()
        for figure in (False, True):
            with self.subTest(figure=figure):
                args = self.args('wmf6-' + str(figure))
                args.figure_defaults = figure
                result = s.capture(args, transport=lambda *_: (200, {}, s.evidence.encoded(self.data)))
                self.assertEqual(s.WMF6_SITEINFO_CORE, result['core'])
                self.assertEqual(s.WMF6_SITEINFO_SCRIBUNTO, result['scribunto'])
                self.assertEqual(result, s.verify(args.output))
                if figure:
                    self.assertEqual(250, s.figure_thumbnail_width(self.data['query']))

    def test_wmf6_source_bundle_cannot_be_borrowed_across_core_contexts(self):
        old = (self.primary/'ApiQuerySiteinfo.php').read_bytes()
        self.wmf6_sources()
        new = (self.primary/'ApiQuerySiteinfo.php').read_bytes()
        for index, (core, source) in enumerate(((s.WMF6_SITEINFO_CORE, old), (s.CORE, new))):
            with self.subTest(core=core):
                (self.primary/'ApiQuerySiteinfo.php').write_bytes(source)
                self.data['query']['general']['git-hash'] = core
                args = self.args('mixed-' + str(index))
                with self.assertRaisesRegex(ValueError, 'primary source bundle'):
                    s.capture(args, transport=lambda *_: (200, {}, s.evidence.encoded(self.data)))
                self.assertFalse((args.output/s.COMPLETE).exists())
        (self.primary/'ApiQuerySiteinfo.php').write_bytes(old)
        self.data['query']['general']['git-hash'] = s.CORE
        root, result = self.collect('legacy-after-mixed')
        self.assertEqual(s.SCRIBUNTO, result['scribunto'])
        self.assertEqual(result, s.verify(root))

    def test_wmf6_verify_rechecks_source_bundle_after_receipt_rehash(self):
        old = (self.primary/'ApiQuerySiteinfo.php').read_bytes()
        self.wmf6_sources()
        root, _ = self.collect('wmf6-rebound')
        (root/'site-info.source-ApiQuerySiteinfo.php').write_bytes(old)
        self.rebind(root)
        with self.assertRaisesRegex(ValueError, 'primary source bundle'):
            s.verify(root)

    def test_wmf6_new_core_keeps_complete_response_and_integer_default_rules(self):
        self.wmf6_sources()
        changes = (
            lambda d: d.update(warnings={}),
            lambda d: d.update({'continue': {'sicontinue': 'general'}}),
            lambda d: d['query']['statistics'].pop('admins'),
            lambda d: d['query']['defaultoptions'].update(thumbsize=1.0),
            lambda d: d['query']['general'].update({'git-hash': 'f' * 40}),
        )
        for change in changes:
            data = copy.deepcopy(self.data)
            change(data)
            with self.assertRaises(ValueError):
                s.response(data, 'testwiktionary', 'en', s.FIGURE_PROFILE)

    def test_historical_producer_is_preserved_and_replayed_without_old_code(self):
        root, _ = self.collect()
        expected = self.historical(root)
        before = {path.name: path.read_bytes() for path in root.iterdir()}
        with patch.object(s, 'producer', side_effect=AssertionError('must not execute historical producer')):
            self.assertEqual(expected, s.validate_snapshot(root/s.SNAPSHOT, 'testwiktionary', '20261001'))
            self.assertEqual(set(before), set(s.capture_artifacts(root/s.SNAPSHOT)))
        self.assertEqual(before, {path.name: path.read_bytes() for path in root.iterdir()})

    def test_malformed_recorded_producer_cannot_bypass_current_replay(self):
        root, _ = self.collect()
        good = self.historical(root)
        bad = []
        for value in (None, True, '', 'a' * 63, 'A' * 64, '../producer.py'):
            bad.append({**good, 'generator_sha256': value})
        for value in (None, [], {}, {'other.py': 'b' * 64},
                      {**good['dependency_sha256'], 'extra.py': 'b' * 64},
                      {**good['dependency_sha256'], 'download_wiktionaries.py': True}):
            bad.append({**good, 'dependency_sha256': value})
        for manifest in bad:
            with self.subTest(provenance=manifest.get('dependency_sha256')):
                (root/s.MANIFEST).write_bytes(s.evidence.encoded(manifest))
                self.rebind(root)
                with self.assertRaisesRegex(ValueError, 'producer provenance'):
                    s.verify(root)

    def test_historical_provenance_still_requires_http_query_and_exact_projection(self):
        root, _ = self.collect()
        self.historical(root)
        saved = {path.name: path.read_bytes() for path in root.iterdir()}
        mutations = [('site-info.request.json', lambda value: value['query'].update(siprop='general')),
                     ('site-info.01.receipt.json', lambda value: value.update(status=503)),
                     (s.SNAPSHOT, lambda value: value['query']['statistics'].update(admins=999))]
        for name, mutate in mutations:
            with self.subTest(artifact=name):
                for key, value in saved.items(): (root/key).write_bytes(value)
                value = s.evidence.decode((root/name).read_bytes()); mutate(value)
                (root/name).write_bytes(s.evidence.encoded(value)); self.rebind(root)
                with self.assertRaises(ValueError): s.verify(root)

    def source_refusal(self, name='refused'):
        unknown = copy.deepcopy(self.data)
        unknown['query']['general']['git-hash'] = '1' * 40
        args = self.args(name)
        with self.assertRaisesRegex(ValueError, 'source mismatch'):
            self.collect(name, data=unknown)
        return args.output, unknown

    def test_current_imageinfo_observations_are_bound_to_edition_date_and_exact_bytes(self):
        fixtures = Path(__file__).parent/'testdata/current-imageinfo-defaults'
        for lang in ('de', 'it', 'mnw', 'ru', 'th', 'vi'):
            wiki = lang+'wiktionary'
            raw = gzip.decompress((fixtures/(wiki+'.json.gz')).read_bytes())
            data = s.evidence.decode(raw)
            sha = s.evidence.digest(raw)
            def read(w=wiki, language=lang, profile=s.FIGURE_PROFILE, date='20261001', digest=sha):
                return s.response(data, w, language, profile, date=date, raw_sha=digest)
            with self.subTest(wiki=wiki):
                self.assertEqual(s.figure_thumbnail_width(read()),250)
                for options in ({'w':'srwiktionary'}, {'language':'sr'}, {'profile':s.PROFILE},
                                {'date':'20261002'},{'digest':'0'*64}):
                    with self.assertRaises(ValueError):read(**options)

    def test_mon_file_defaults_require_the_observed_rollout_and_own_returned_options(self):
        fixture = Path(__file__).parent/'testdata/current-imageinfo-defaults/mnwwiktionary.json.gz'
        raw = gzip.decompress(fixture.read_bytes())
        response = s.evidence.decode(raw)
        self.assertEqual(s.scribunto_reference(s.FIGURE_MON_CORE), s.FIGURE_WMF5_SCRIBUNTO)
        self.assertFalse(s.reviewed_source(s.FIGURE_MON_CORE, s.PROFILE, 'mnwwiktionary'))
        for field, changed in (('git-hash', s.FIGURE_WMF5_CORE), ('rtl', True), ('thumbsize', 0)):
            modified = copy.deepcopy(response)
            group = 'defaultoptions' if field == 'thumbsize' else 'general'
            modified['query'][group][field] = changed
            with self.subTest(field=field), self.assertRaises(ValueError):
                s.response(modified, 'mnwwiktionary', 'mnw', s.FIGURE_PROFILE, date='20261001',
                           raw_sha=s.evidence.digest(s.evidence.encoded(modified)))

    def test_csb_current_defaults_require_exact_original_and_figure_role(self):
        fixture = Path(__file__).parent/'testdata/current-imageinfo-defaults/csbwiktionary.json.gz'
        raw = gzip.decompress(fixture.read_bytes())
        self.assertEqual(s.evidence.digest(raw), '862b5a0e908b6fba2236583698a9606c53f692090c0aff1ccbe47a87e26269b7')
        data = s.evidence.decode(raw)
        def read(value=data, wiki='csbwiktionary', language='csb', profile=s.FIGURE_PROFILE,
                 date='20261001', digest=s.evidence.digest(raw)):
            return s.response(value, wiki, language, profile, date=date, raw_sha=digest)
        observed = read()
        self.assertEqual(observed, data['query'])
        self.assertEqual(s.figure_thumbnail_width(observed), 250)
        self.assertEqual(s.scribunto_reference(s.FIGURE_CSB_CORE), s.FIGURE_WMF5_SCRIBUNTO)
        for options in ({'wiki': 'enwiktionary'}, {'language': 'en'}, {'profile': s.PROFILE},
                        {'date': None}, {'date': '20261002'}, {'digest': None},
                        {'digest': s.evidence.digest(raw+b' ')}):
            with self.subTest(options=options), self.assertRaises(ValueError): read(**options)
        for group, key, value in [('general', 'git-hash', s.SEPTEMBER_EN_CORE),
                                   ('general', 'rtl', True), ('defaultoptions', 'thumbsize', 0)]:
            changed = copy.deepcopy(data)
            changed['query'][group][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                read(value=changed, digest=s.evidence.digest(s.evidence.encoded(changed)))

    def test_revalidation_preserves_original_failed_http_and_observation(self):
        root, data = self.source_refusal()
        saved = {p.name: p.read_bytes() for p in root.iterdir()}
        failure_hash = s.evidence.digest(saved['site-info.failure.json'])
        with patch.object(s, 'CORE_PROFILES', (*s.CORE_PROFILES, '1' * 40)), \
                patch.object(s.evidence, 'get_response', side_effect=AssertionError('no HTTP')):
            manifest = s.revalidate(root, failure_hash)
            self.assertEqual(manifest, s.verify(root))
            self.assertEqual(data['query'], s.evidence.decode((root/s.SNAPSHOT).read_bytes())['query'])
            old_receipt = s.evidence.decode(saved['site-info.01.receipt.json'])
            self.assertFalse(old_receipt['accepted'])
            self.assertEqual(old_receipt['ended_utc'], manifest['retrieved_utc'])
            self.assertEqual('1' * 40, manifest['core'])
            self.assertEqual('retained-source-profile-refusal', manifest['revalidation']['kind'])
            for name, raw in saved.items():
                self.assertEqual(raw, (root/name).read_bytes())
            before = {p.name: p.read_bytes() for p in root.iterdir()}
            with self.assertRaises(ValueError): s.revalidate(root, failure_hash)
            self.assertEqual(before, {p.name: p.read_bytes() for p in root.iterdir()})
        with self.assertRaises(ValueError): s.verify(root)

    def test_revalidation_refuses_unreviewed_source_and_changed_failure_without_writes(self):
        root, _ = self.source_refusal()
        saved = {p.name: p.read_bytes() for p in root.iterdir()}
        failure_hash = s.evidence.digest(saved['site-info.failure.json'])
        with self.assertRaisesRegex(ValueError, 'source mismatch'):
            s.revalidate(root, failure_hash)
        with self.assertRaisesRegex(ValueError, 'identity mismatch'):
            s.revalidate(root, '0' * 64)
        self.assertEqual(saved, {p.name: p.read_bytes() for p in root.iterdir()})

    def test_revalidation_requires_original_http_request_identity_and_refusal(self):
        changes = [
            ('site-info.01.receipt.json', lambda d: d.update(status=403)),
            ('site-info.01.receipt.json', lambda d: d.update(accepted=True)),
            ('site-info.01.receipt.json', lambda d: d.update(error='HTTP status 403')),
            ('site-info.01.receipt.json', lambda d: d.update(response_sha256='0' * 64)),
            ('site-info.01.receipt.json', lambda d: d.update(response='../foreign.json')),
            ('site-info.request.json', lambda d: d['query'].update(siprop='general')),
            ('site-info.request.json', lambda d: d.update(content_language='fr')),
            ('site-info.failure.json', lambda d: d.update(error='HTTP status 403')),
        ]
        for index, (name, change) in enumerate(changes):
            with self.subTest(name=name, index=index):
                root, _ = self.source_refusal('bad-'+str(index))
                data = s.evidence.decode((root/name).read_bytes()); change(data)
                (root/name).write_bytes(s.evidence.encoded(data))
                saved = {p.name: p.read_bytes() for p in root.iterdir()}
                failure_hash = s.evidence.digest(saved['site-info.failure.json'])
                with patch.object(s, 'CORE_PROFILES', (*s.CORE_PROFILES, '1' * 40)):
                    with self.assertRaises(ValueError): s.revalidate(root, failure_hash)
                self.assertEqual(saved, {p.name: p.read_bytes() for p in root.iterdir()})

    def test_revalidated_manifest_cannot_rewrite_original_acceptance_or_omit_refusal(self):
        root, _ = self.source_refusal()
        with patch.object(s, 'CORE_PROFILES', (*s.CORE_PROFILES, '1' * 40)):
            s.revalidate(root, s.evidence.digest((root/'site-info.failure.json').read_bytes()))
            saved = {p.name: p.read_bytes() for p in root.iterdir()}
            for key in ('accepted', 'error', 'status'):
                for name, raw in saved.items(): (root/name).write_bytes(raw)
                receipt = s.evidence.decode(saved['site-info.01.receipt.json'])
                receipt[key] = {'accepted': True, 'error': 'HTTP status 503', 'status': 503}[key]
                (root/'site-info.01.receipt.json').write_bytes(s.evidence.encoded(receipt))
                manifest = s.evidence.decode(saved[s.MANIFEST])
                manifest['revalidation']['receipt_sha256'] = s.evidence.digest((root/'site-info.01.receipt.json').read_bytes())
                (root/s.MANIFEST).write_bytes(s.evidence.encoded(manifest)); self.rebind(root)
                with self.assertRaises(ValueError): s.verify(root)
            for name, raw in saved.items(): (root/name).write_bytes(raw)
            (root/'site-info.failure.json').unlink()
            self.rebind(root)
            with self.assertRaises((OSError, ValueError)): s.verify(root)

    def test_retained_992ad_response_keeps_actual_core_and_same_response_default(self):
        raw = (Path(__file__).parent/'testdata/ik-figure-defaults992ad/site-info.01.raw.json').read_bytes()
        self.assertEqual(s.evidence.digest(raw), 'f132be95ae9e9f9e9eac6d1c6f1a1159ced0be17cdbd14ea52f21a1e451fdece')
        data = s.evidence.decode(raw)
        result = s.response(data, 'ikwiktionary', 'ik', s.FIGURE_PROFILE)
        self.assertEqual(result['general']['git-hash'], '992ad5e3679f848254828e823860ba8b3ad3b39b')
        self.assertEqual(s.figure_thumbnail_width(result), 250)
        for wiki, language in [('aswiktionary', 'ik'), ('ikwiktionary', 'as')]:
            with self.assertRaises(ValueError): s.response(data, wiki, language, s.FIGURE_PROFILE)
        changed = copy.deepcopy(data)
        changed['query']['general']['git-hash'] = '0' * 40
        with self.assertRaises(ValueError): s.response(changed, 'ikwiktionary', 'ik', s.FIGURE_PROFILE)

    def test_complete_one_response_and_legacy_evidence_immutable(self):
        before = {p.name: p.read_bytes() for p in self.original.iterdir()}
        root, manifest = self.collect()
        self.assertEqual(s.validate_snapshot(root/s.SNAPSHOT, 'testwiktionary', '20261001'), manifest)
        projection = s.evidence.decode((root/s.SNAPSHOT).read_bytes())
        self.assertEqual(projection['query'], self.data['query'])
        self.assertEqual(projection['schema'], s.HEADER)
        self.assertEqual(projection['query']['statistics']['images'], 0)
        self.assertEqual(manifest['dump_date'], None)
        self.assertEqual(manifest['date'], '20261001')
        self.assertEqual(manifest['temporal_scope'], 'current-api-observation')
        self.assertEqual(before, {p.name: p.read_bytes() for p in self.original.iterdir()})
        self.assertEqual(set(s.capture_artifacts(root/s.SNAPSHOT)), {p.name for p in root.iterdir()})
        with self.assertRaises(FileExistsError): self.collect()

    def test_all_seven_required_zero_allowed_and_invalid_numbers_rejected(self):
        for key in s.FIELDS.values():
            good = copy.deepcopy(self.data); good['query']['statistics'][key] = 0
            s.response(good, 'testwiktionary', 'en')
            for bad in (None, True, -1, 1.5, '1', 2**53):
                data = copy.deepcopy(good); data['query']['statistics'][key] = bad
                with self.subTest(key=key, bad=bad), self.assertRaises(ValueError):
                    s.response(data, 'testwiktionary', 'en')
            del good['query']['statistics'][key]
            with self.assertRaises(ValueError): s.response(good, 'testwiktionary', 'en')

    def test_identity_source_errors_and_continuation_fail_closed(self):
        for key, value in (('wikiid', 'otherwiktionary'), ('lang', 'fr'), ('git-hash', '0'*40),
                           ('server', 'https://bad/path'), ('time', '2026-10-05')):
            data = copy.deepcopy(self.data); data['query']['general'][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                s.response(data, 'testwiktionary', 'en')
        for key in ('error', 'errors', 'warnings', 'continue'):
            with self.subTest(key=key), self.assertRaises(ValueError):
                s.response({**self.data, key: {}}, 'testwiktionary', 'en')
        with self.assertRaises(ValueError): s.evidence.decode(b'{"query":{},"query":{}}')

    def test_retry_evidence_preserved_and_replayed(self):
        replies = iter([(503, {'Retry-After': '1'}, b'temporary failure'),
                        (200, {}, s.evidence.encoded(self.data))])
        root, manifest = self.collect(transport=lambda *_: next(replies))
        self.assertEqual(manifest['accepted_receipt'], 'site-info.02.receipt.json')
        self.assertEqual((root/'site-info.01.raw.json').read_bytes(), b'temporary failure')
        self.assertEqual(s.verify(root), manifest)
        (root/'site-info.01.receipt.json').unlink()
        with self.assertRaises((ValueError, OSError)): s.verify(root)

    def test_failed_unknown_response_cannot_publish(self):
        bad = copy.deepcopy(self.data); del bad['query']['statistics']['admins']
        with self.assertRaises(ValueError): self.collect(data=bad)
        root = self.args().output
        self.assertTrue((root/'site-info.01.raw.json').is_file())
        self.assertTrue((root/'site-info.failure.json').is_file())
        self.assertFalse((root/s.COMPLETE).exists())
        self.assertFalse((root/s.SNAPSHOT).exists())

    def test_rebound_hashes_cannot_bless_changed_raw_projection_or_primary(self):
        root, _ = self.collect()
        rawpath = root/'site-info.01.raw.json'
        data = copy.deepcopy(self.data); data['query']['statistics']['admins'] = 42
        rawpath.write_bytes(s.evidence.encoded(data))
        receipt = s.evidence.decode((root/'site-info.01.receipt.json').read_bytes())
        receipt.update(response_bytes=rawpath.stat().st_size, response_sha256=s.evidence.digest(rawpath.read_bytes()))
        (root/'site-info.01.receipt.json').write_bytes(s.evidence.encoded(receipt))
        self.rebind(root)
        with self.assertRaisesRegex(ValueError, 'projection'): s.verify(root)
        other, _ = self.collect('other')
        (other/'site-info.source-SiteLibrary.php').write_bytes(b'unreviewed source')
        self.rebind(other)
        with self.assertRaisesRegex(ValueError, 'primary source'): s.verify(other)

    def test_symlinks_foreign_namespace_and_unsupported_schema_rejected(self):
        root, _ = self.collect()
        with self.assertRaises(ValueError): s.validate_snapshot(root/s.SNAPSHOT, 'otherwiktionary', '20261001')
        raw = root/'site-info.01.raw.json'; saved = self.root/'saved'; raw.rename(saved); raw.symlink_to(saved)
        with self.assertRaises(ValueError): s.verify(root)
        other, _ = self.collect('other')
        manifest = s.evidence.decode((other/s.MANIFEST).read_bytes()); manifest['schema'] = 'unsupported'
        (other/s.MANIFEST).write_bytes(s.evidence.encoded(manifest))
        with self.assertRaises(ValueError): builder.verified_auxiliary_hashes({'site-info': other/s.SNAPSHOT})

    def test_builder_prefers_versioned_capture_and_pins_complete_evidence_separately(self):
        root, manifest = self.collect('capture/site-info')
        discovered = builder.discover_auxiliary_generation(self.original, 'site-info', ('site-info',), 'testwiktionary', '20261001')
        self.assertEqual(discovered, {'site-info': root/s.SNAPSHOT})
        snapshots = {**discovered, 'namespace-registry': self.original/'namespace-registry.tsv'}
        hashes = builder.verified_auxiliary_hashes(snapshots, 'testwiktionary', '20261001')
        identities, inventories = builder.auxiliary_capture_identities(snapshots)
        self.assertEqual(identities['site-info'], s.evidence.digest((root/s.MANIFEST).read_bytes()))
        capture = json.loads((self.original/'capture.complete.json').read_bytes())
        builder.validate_captured_snapshot('site-info', root/s.SNAPSHOT, capture, [capture['source_xml']], self.original)
        destination = self.root/'pinned'
        pinned = builder.pinned_auxiliary_snapshots(snapshots, hashes, destination, identities, inventories)
        self.assertEqual(pinned['site-info'], destination/'site-info'/s.SNAPSHOT)
        self.assertEqual(builder.verified_auxiliary_hashes(pinned), hashes)
        self.assertEqual(builder.auxiliary_capture_identities(pinned), (identities, inventories))
        self.assertEqual(s.validate_snapshot(pinned['site-info']), manifest)
        self.assertEqual((destination/'namespace-registry.tsv').read_bytes(), (self.original/'namespace-registry.tsv').read_bytes())
        (root/s.COMPLETE).unlink()
        with self.assertRaises((OSError, ValueError)):
            builder.discover_auxiliary_generation(self.original, 'site-info', ('site-info',), 'testwiktionary', '20261001')

    def test_versioned_snapshot_cannot_fall_back_without_manifest(self):
        root, _ = self.collect()
        (root/s.MANIFEST).unlink()
        with self.assertRaisesRegex(ValueError, 'requires its capture manifest'):
            builder.verified_auxiliary_hashes({'site-info': root/s.SNAPSHOT})


    def test_each_reviewed_core_is_preserved_from_its_accepted_api_response(self):
        for number, core in enumerate(s.CORE_PROFILES):
            with self.subTest(core=core):
                data=copy.deepcopy(self.data);data['query']['general']['git-hash']=core
                root,manifest=self.collect('core-'+str(number),data=data)
                self.assertEqual(manifest['core'],core)
                self.assertEqual(s.verify(root)['core'],core)
                projection=s.evidence.decode((root/s.SNAPSHOT).read_bytes())
                self.assertEqual(projection['query']['general']['git-hash'],core)
                self.assertEqual(projection['query']['statistics'],data['query']['statistics'])

    def test_unknown_or_untyped_core_preserves_failed_evidence_without_publication(self):
        for number,core in enumerate(('f'*40,None,[],{})):
            with self.subTest(core=core):
                data=copy.deepcopy(self.data);data['query']['general']['git-hash']=core
                name='unknown-'+str(number)
                with self.assertRaisesRegex(ValueError,'source mismatch'):self.collect(name,data=data)
                root=self.args(name).output
                raw=s.evidence.decode((root/'site-info.01.raw.json').read_bytes())
                self.assertEqual(raw['query']['general']['git-hash'],core)
                receipt=s.evidence.decode((root/'site-info.01.receipt.json').read_bytes())
                self.assertIs(receipt['accepted'],False)
                self.assertTrue((root/'site-info.failure.json').is_file())
                self.assertFalse((root/s.COMPLETE).exists())
                self.assertFalse((root/s.SNAPSHOT).exists())

    def test_supported_manifest_core_substitution_cannot_relabel_observed_revision(self):
        for number,core in enumerate(s.CORE_PROFILES):
            with self.subTest(core=core):
                data=copy.deepcopy(self.data);data['query']['general']['git-hash']=core
                root,manifest=self.collect('mismatch-'+str(number),data=data)
                manifest['core']=next(value for value in s.CORE_PROFILES if value!=core)
                (root/s.MANIFEST).write_bytes(s.evidence.encoded(manifest));self.rebind(root)
                with self.assertRaisesRegex(ValueError,'core differs from API observation'):s.verify(root)

    def test_new_core_does_not_relax_primary_source_pins(self):
        data=copy.deepcopy(self.data);data['query']['general']['git-hash']=s.CORE_PROFILES[1]
        root,_=self.collect(data=data)
        (root/'site-info.source-ApiQuerySiteinfo.php').write_bytes(b'unreviewed counter contract')
        self.rebind(root)
        with self.assertRaisesRegex(ValueError,'primary source'):s.verify(root)


    def test_figure_defaults_use_one_observation_and_preserve_legacy_capture(self):
        old_root, _ = self.collect('old-without-defaults')
        old_bytes = {p.name: p.read_bytes() for p in old_root.iterdir()}
        data = copy.deepcopy(self.data)
        data['query']['general']['thumblimits'] = {'0': 180, '1': 250, '2': 400}
        data['query']['defaultoptions'] = {'thumbsize': 1, 'unrelated': 'retained'}
        args = self.args('figure-defaults'); args.figure_defaults = True
        requests = []
        def get(url, timeout):
            requests.append(url)
            self.assertIn('siprop=general%7Cstatistics%7Cdefaultoptions', url)
            return 200, {}, s.evidence.encoded(data)
        manifest = s.capture(args, transport=get, sleep=lambda _: None)
        self.assertEqual(len(requests), 1)
        self.assertEqual(manifest['profile'], s.FIGURE_PROFILE)
        self.assertEqual(s.verify(args.output), manifest)
        snapshot = s.evidence.decode((args.output/s.SNAPSHOT).read_bytes())
        self.assertEqual(snapshot['query'], data['query'])
        self.assertEqual(s.figure_thumbnail_width(snapshot['query']), 250)
        self.assertEqual(old_bytes, {p.name: p.read_bytes() for p in old_root.iterdir()})


    def test_current_reviewed_core_keeps_observed_figure_defaults_and_source_identity(self):
        for core in ('ead780177c5a02aa63ac6fd3a50977df9719fe63', 'f45897451256aa3799aecc5d7ee320ade22beaec'):
            with self.subTest(core=core):
                data = copy.deepcopy(self.data)
                data['query']['general'].update({'git-hash': core, 'thumblimits': [135, 275, 410]})
                data['query']['defaultoptions'] = {'thumbsize': 2}
                args = self.args('current-figure-defaults-'+core); args.figure_defaults = True
                raw = s.evidence.encoded(data)
                manifest = s.capture(args, transport=lambda *_: (200, {}, raw), sleep=lambda _: None)
                self.assertEqual(manifest['core'], core)
                self.assertEqual(s.verify(args.output), manifest)
                snapshot = s.evidence.decode((args.output/s.SNAPSHOT).read_bytes())
                self.assertEqual(snapshot['query'], data['query'])
                self.assertEqual(s.figure_thumbnail_width(snapshot['query']), 410)
                self.assertEqual((args.output/'site-info.01.raw.json').read_bytes(), raw)
                manifest['core'] = '0470f6c99a6456a366635bf25a517a1f951de6f5'
                (args.output/s.MANIFEST).write_bytes(s.evidence.encoded(manifest)); self.rebind(args.output)
                with self.assertRaisesRegex(ValueError, 'core differs from API observation'):
                    s.verify(args.output)

    def test_figure_default_index_is_remapped_api_index_not_installation_default(self):
        data = copy.deepcopy(self.data)
        data['query']['general']['thumblimits'] = {'2': 410, '0': 135, '1': 275}
        data['query']['defaultoptions'] = {'thumbsize': 2}
        self.assertEqual(s.figure_thumbnail_width(data['query']), 410)
        data['query']['general']['thumblimits'] = [135, 275, 410]
        self.assertEqual(s.figure_thumbnail_width(data['query']), 410)
        for index in (None, False, True, -1, 3, 5, 1.0, '1'):
            data['query']['defaultoptions']['thumbsize'] = index
            with self.subTest(index=index), self.assertRaises(ValueError):
                s.response(data, 'testwiktionary', 'en', s.FIGURE_PROFILE)
        data['query']['defaultoptions']['thumbsize'] = 1
        for limits in ({'1': 180, '4': 250}, {'00': 180}, [], [0], [True], [1.5], [2**32]):
            data['query']['general']['thumblimits'] = limits
            with self.subTest(limits=limits), self.assertRaises(ValueError):
                s.response(data, 'testwiktionary', 'en', s.FIGURE_PROFILE)


    def test_figure_profile_cannot_be_added_by_rebinding_old_query_or_missing_defaults(self):
        root, _ = self.collect('old-query')
        manifest = s.evidence.decode((root/s.MANIFEST).read_bytes())
        manifest['profile'] = s.FIGURE_PROFILE
        (root/s.MANIFEST).write_bytes(s.evidence.encoded(manifest)); self.rebind(root)
        with self.assertRaisesRegex(ValueError, 'Unrequested'): s.verify(root)
        args = self.args('missing-defaults'); args.figure_defaults = True
        with self.assertRaisesRegex(ValueError, 'figure thumbnail default'):
            s.capture(args, transport=lambda *_: (200, {}, s.evidence.encoded(self.data)), sleep=lambda _: None)
        self.assertTrue((args.output/'site-info.01.raw.json').is_file())
        self.assertFalse((args.output/s.COMPLETE).exists())
        self.assertFalse((args.output/s.SNAPSHOT).exists())




class RetainedSeptemberEnglishTests(unittest.TestCase):
    def fixtures(self):
        root = Path(__file__).parent/'testdata/en-september-siteinfo'
        return ((root/'ordinary', s.PROFILE,
                 '83fcd31286d6be77e11d199c5e1615078a1b4c0b2bf3b08b11508c55e103f976'),
                (root/'figure', s.FIGURE_PROFILE,
                 'bdfe398945abd372cdb7d12df74c586c4843f1711786949bc1478889967693d5'))

    def test_retained_observations_require_exact_date_body_profile_and_edition(self):
        for root, profile, expected_sha in self.fixtures():
            with self.subTest(profile=profile):
                raw = (root/'site-info.01.raw.json').read_bytes()
                self.assertEqual(s.evidence.digest(raw), expected_sha)
                data = s.evidence.decode(raw)
                options = dict(date='20260901', raw_sha=expected_sha)
                result = s.response(data, 'enwiktionary', 'en', profile, **options)
                self.assertEqual(result, data['query'])
                self.assertEqual(result['general']['git-hash'], s.SEPTEMBER_EN_CORE)
                self.assertEqual(s.scribunto_reference(s.SEPTEMBER_EN_CORE), s.FIGURE_WMF5_SCRIBUNTO)
                if profile == s.FIGURE_PROFILE:
                    self.assertEqual(s.figure_thumbnail_width(result), 250)
                for changed in (dict(date=None), dict(date='20261001'),
                                dict(raw_sha=s.evidence.digest(raw+b'\n'))):
                    with self.subTest(changed=changed), self.assertRaises(ValueError):
                        s.response(data, 'enwiktionary', 'en', profile, **(options | changed))
                other = s.PROFILE if profile == s.FIGURE_PROFILE else s.FIGURE_PROFILE
                with self.assertRaises(ValueError):
                    s.response(data, 'enwiktionary', 'en', other, **options)
                with self.assertRaises(ValueError):
                    s.response(data, 'dewiktionary', 'de', profile, **options)

    def test_offline_revalidation_preserves_originals_and_current_observation_scope(self):
        work = Path(os.environ.get('WIKIDICT_SITE_INFO_TEST_ROOT', '.tmp/site-info-v2-tests'))
        work.mkdir(parents=True, exist_ok=True)
        for fixture, profile, _ in self.fixtures():
            with self.subTest(profile=profile), tempfile.TemporaryDirectory(prefix='en-september-', dir=work) as temporary:
                root = Path(temporary)
                original = {p.name:p.read_bytes() for p in fixture.iterdir()}
                self.assertEqual(len(original), 8)
                for name, raw in original.items():
                    (root/name).write_bytes(raw)
                with patch.object(s.evidence, 'get_response', side_effect=AssertionError('offline means no HTTP')):
                    manifest = s.revalidate(root, s.evidence.digest(original['site-info.failure.json']))
                    self.assertEqual(s.verify(root), manifest)
                    snapshot = s.validate_snapshot(root/s.SNAPSHOT, 'enwiktionary', '20260901',
                                                   file_defaults=profile == s.FIGURE_PROFILE)
                    self.assertEqual(snapshot, manifest)
                self.assertEqual({name:(root/name).read_bytes() for name in original}, original)
                self.assertIs(s.evidence.decode(original['site-info.01.receipt.json'])['accepted'], False)
                projected = s.evidence.decode((root/s.SNAPSHOT).read_bytes())
                self.assertEqual(projected['query'], s.evidence.decode(original['site-info.01.raw.json'])['query'])
                self.assertEqual(projected['temporal_scope'], 'current-api-observation')
                self.assertEqual(projected['date'], '20260901')
                self.assertNotIn('dump_date', projected)
                self.assertTrue(projected['retrieved_utc'].startswith('2026-11-24T11:01:01.'))
                with self.assertRaises(ValueError):
                    s.validate_snapshot(root/s.SNAPSHOT, 'enwiktionary', '20261001',
                                        file_defaults=profile == s.FIGURE_PROFILE)
                if profile == s.FIGURE_PROFILE:
                    with self.assertRaisesRegex(ValueError, 'scoped to the ImageInfo'):
                        s.validate_snapshot(root/s.SNAPSHOT, 'enwiktionary', '20260901')
                self.assertEqual(set(p.name for p in root.iterdir())-set(original),
                                 {s.SNAPSHOT, s.MANIFEST, s.COMPLETE})


class RetainedKwBfe249Tests(unittest.TestCase):
    def fixture(self):
        return Path(__file__).parent/'testdata/kw-figure-defaults-bfe249'

    def test_actual_kw_response_preserves_core_default_and_refuses_foreign_identity(self):
        raw = (self.fixture()/'site-info.01.raw.json').read_bytes()
        self.assertEqual(s.evidence.digest(raw), '503fe4f9fd0424e0cfe2edad648283876f65f939a6ac62df1a9cf8d88b8a3cfa')
        data = s.evidence.decode(raw)
        result = s.response(data, 'kwwiktionary', 'kw', s.FIGURE_PROFILE)
        self.assertEqual(result['general']['git-hash'], 'bfe24921d500b20f2938fb8fe2a09cf5cac80161')
        self.assertEqual(s.figure_thumbnail_width(result), 250)
        for wiki, language in [('chrwiktionary', 'kw'), ('kwwiktionary', 'chr')]:
            with self.assertRaises(ValueError): s.response(data, wiki, language, s.FIGURE_PROFILE)
        changed = copy.deepcopy(data)
        changed['query']['general']['git-hash'] = '0' * 40
        with self.assertRaises(ValueError): s.response(changed, 'kwwiktionary', 'kw', s.FIGURE_PROFILE)
        changed = copy.deepcopy(data)
        del changed['query']['defaultoptions']
        with self.assertRaises(ValueError): s.response(changed, 'kwwiktionary', 'kw', s.FIGURE_PROFILE)

    def test_actual_kw_offline_revalidation_preserves_all_eight_originals(self):
        work = Path(os.environ.get('WIKIDICT_SITE_INFO_TEST_ROOT', '.tmp/site-info-v2-tests'))
        work.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='kw-', dir=work) as temporary:
            root = Path(temporary)
            original = {p.name:p.read_bytes() for p in self.fixture().iterdir()}
            self.assertEqual(len(original), 8)
            for name, raw in original.items(): (root/name).write_bytes(raw)
            with patch.object(s.evidence, 'get_response', side_effect=AssertionError('offline means no HTTP')):
                manifest = s.revalidate(root, s.evidence.digest(original['site-info.failure.json']))
                self.assertEqual(s.verify(root), manifest)
            self.assertEqual({name:(root/name).read_bytes() for name in original}, original)
            self.assertIs(s.evidence.decode((root/'site-info.01.receipt.json').read_bytes())['accepted'], False)
            self.assertEqual(manifest['wiki'], 'kwwiktionary')
            self.assertEqual(manifest['core'], 'bfe24921d500b20f2938fb8fe2a09cf5cac80161')
            projected = s.evidence.decode((root/s.SNAPSHOT).read_bytes())
            self.assertEqual(projected['query'], s.evidence.decode(original['site-info.01.raw.json'])['query'])
            self.assertEqual(set(p.name for p in root.iterdir())-set(original), {s.SNAPSHOT,s.MANIFEST,s.COMPLETE})



def indonesian_figure_response():
    """Small synthetic default-options operand, not an acquired ID response."""
    return {'batchcomplete': True, 'curtimestamp': '2026-11-28T00:00:00Z', 'query': {
        'general': {'wikiid': 'idwiktionary', 'lang': 'id',
                    'server': '//id.wiktionary.org', 'case': 'case-sensitive', 'rtl': False,
                    'git-hash': s.ID_FIGURE_CORE, 'generator': 'MediaWiki 1.48.0-wmf.6',
                    'time': '2026-11-28T00:00:00Z', 'thumblimits': {'0': 180, '1': 250, '2': 400}},
        'statistics': {name: 1 for name in s.FIELDS.values()},
        'defaultoptions': {'thumbsize': 1}}}


class IndonesianFigureDefaultsTests(unittest.TestCase):
    def setUp(self):
        self.data = indonesian_figure_response()
        self.raw = s.evidence.encoded(self.data)
        self.sha = s.evidence.digest(self.raw)
        # Replace only the acquired-response pin with this explicit synthetic operand.
        selected = patch.object(s, 'ID_FIGURE_DEFAULTS', ('20261001', self.sha))
        selected.start()
        self.addCleanup(selected.stop)

    def read(self, data=None, **options):
        args = dict(wiki='idwiktionary', language='id', profile=s.FIGURE_PROFILE,
                    raw_sha=self.sha, date='20261001')
        return s.response(self.data if data is None else data, **(args | options))

    def test_id_defaults_are_dated_figure_only_not_same_core_gom(self):
        self.assertEqual(s.ID_FIGURE_CORE, '2cc57e980dd9a87e4317e8bc149645123deaaed3')
        self.assertEqual(self.read(), self.data['query'])
        self.assertEqual(s.figure_thumbnail_width(self.read()), 250)
        self.assertFalse(s.reviewed_source(s.ID_FIGURE_CORE, s.PROFILE, 'idwiktionary'))
        self.assertIsNone(s.file_defaults_observation(s.ID_FIGURE_CORE, 'gomwiktionary'))
        for options in ({'profile': s.PROFILE}, {'date': None}, {'date': '20261002'},
                        {'raw_sha': None}, {'raw_sha': s.evidence.digest(self.raw + b'\n')}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                self.read(**options)
        gom = copy.deepcopy(self.data)
        gom['query']['general'].update(wikiid='gomwiktionary', lang='gom',
                                       server='//gom.wiktionary.org')
        with self.assertRaises(ValueError):
            self.read(gom, wiki='gomwiktionary', language='gom')

    def test_id_defaults_context_and_namespace_are_not_digest_only(self):
        for key, value in (('rtl', True), ('case', 'first-letter'),
                           ('server', '//gom.wiktionary.org'), ('lang', 'gom'),
                           ('generator', 'MediaWiki 1.48.0-wmf.5'),
                           ('thumblimits', {'0': 180, '1': 220, '2': 400})):
            changed = copy.deepcopy(self.data)
            changed['query']['general'][key] = value
            with self.subTest(field=key), self.assertRaises(ValueError):
                self.read(changed)
        changed = copy.deepcopy(self.data)
        changed['query']['defaultoptions']['thumbsize'] = 0
        with self.assertRaises(ValueError):
            self.read(changed)
        config = dict(wiki='idwiktionary', content_language='id', date='20261001',
                      profile=s.FIGURE_PROFILE, namespace_registry_sha256=s.ID_FIGURE_NAMESPACE)
        result = s.evidence.decode(s.render(self.data, config, '2026-11-28T00:00:00Z', self.sha))
        self.assertEqual(result['query'], self.data['query'])
        with self.assertRaisesRegex(ValueError, 'namespace registry'):
            s.render(self.data, dict(config, namespace_registry_sha256='0' * 64),
                     '2026-11-28T00:00:00Z', self.sha)

    def test_id_snapshot_router_requires_explicit_file_defaults_role(self):
        # HTTP/source verification is a separate boundary; exercise this router's role check.
        manifest = dict(core=s.ID_FIGURE_CORE, wiki='idwiktionary', date='20261001',
                        profile=s.FIGURE_PROFILE)
        with patch.object(s, 'verify', return_value=manifest):
            path = Path(s.SNAPSHOT)
            self.assertEqual(s.validate_snapshot(path, 'idwiktionary', '20261001',
                                                 file_defaults=True), manifest)
            with self.assertRaisesRegex(ValueError, 'ImageInfo source binding'):
                s.validate_snapshot(path, 'idwiktionary', '20261001')
            for wiki, date in (('gomwiktionary', '20261001'), ('idwiktionary', '20261002')):
                with self.subTest(wiki=wiki, date=date), self.assertRaises(ValueError):
                    s.validate_snapshot(path, wiki, date, file_defaults=True)



class IgboFigureDefaultsTests(unittest.TestCase):
    wiki, date, language = 'igwiktionary', '20261001', 'ig'
    core = 'f74cd9c2a46b176e91f3d374c5860a1cc7942974'
    testdata = Path(__file__).with_name('testdata')
    fixture = testdata / 'ig-current-figure-defaults'

    def setUp(self):
        self.raw = (self.fixture / 'site-info.01.raw.json').read_bytes()
        self.digest = s.evidence.digest(self.raw)
        self.data = s.evidence.decode(self.raw)

    def test_retained_igbo_response_round_trips_as_figure_defaults(self):
        receipt = s.evidence.decode((self.fixture / 'site-info.01.raw.json.http.json').read_bytes())
        self.assertEqual((receipt['status'], receipt['bytes'], receipt['sha256']),
                         (200, len(self.raw), self.digest))
        self.assertEqual(receipt['url'], receipt['final_url'])
        root = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'defaults'
        args = argparse.Namespace(wiki=self.wiki, date=self.date, output=root,
            namespace_registry=self.fixture / 'namespace-registry.tsv',
            primary_sources=self.testdata / 'ab-site-statistics/normal-site-info',
            primary_sources_prefix='site-info.source-', figure_defaults=True, delay=0, wall_seconds=30)

        def retained_transport(url, _timeout):
            expected, requested = urlsplit(receipt['url']), urlsplit(url)
            self.assertEqual((requested.scheme, requested.netloc, requested.path),
                             (expected.scheme, expected.netloc, expected.path))
            self.assertEqual(sorted(parse_qsl(requested.query)), sorted(parse_qsl(expected.query)))
            return receipt['status'], receipt['headers'], self.raw

        manifest = s.capture(args, transport=retained_transport)
        output = root / s.SNAPSHOT
        self.assertEqual(manifest['core'], self.core)
        self.assertEqual(manifest['scribunto'], '950d27e5449c1197a4728ec7984441a2ec9cd0d8')
        self.assertEqual(manifest, s.validate_snapshot(output, self.wiki, self.date, file_defaults=True))
        query = s.evidence.decode(output.read_bytes())['query']
        self.assertEqual(query, self.data['query'])
        self.assertEqual(s.figure_thumbnail_width(query), 250)
        with self.assertRaisesRegex(ValueError, 'scoped to the ImageInfo source binding'):
            s.validate_snapshot(output, self.wiki, self.date)

    def test_f74_defaults_stay_bound_to_edition_profile_and_observation(self):
        with self.assertRaisesRegex(ValueError, 'edition/language/source mismatch'):
            s.response(self.data, self.wiki, self.language, s.PROFILE,
                       raw_sha=self.digest, date=self.date)
        changed = copy.deepcopy(self.data)
        changed['query']['defaultoptions']['thumbsize'] = 0
        with self.assertRaisesRegex(ValueError, 'Unreviewed Igbo Figure defaults observation'):
            s.response(changed, self.wiki, self.language, s.FIGURE_PROFILE,
                       raw_sha=s.evidence.digest(s.evidence.encoded(changed)), date=self.date)
        dv_site = self.testdata / 'dv-site-statistics/site/site-info.01.raw.json'
        dv_raw = dv_site.read_bytes()
        dv_data = s.evidence.decode(dv_raw)
        self.assertEqual(dv_data['query']['general']['git-hash'], self.core)
        dv = s.response(dv_data, 'dvwiktionary', 'dv', s.PROFILE,
                        raw_sha=s.evidence.digest(dv_raw), date=self.date)
        self.assertEqual(dv['statistics']['articles'], 253)
        with self.assertRaisesRegex(ValueError, 'edition/language/source mismatch'):
            s.response(dv_data, 'dvwiktionary', 'dv', s.FIGURE_PROFILE,
                       raw_sha=s.evidence.digest(dv_raw), date=self.date)

    def test_igbo_defaults_refuse_a_different_dated_namespace(self):
        dv_namespace = self.testdata / 'dv-site-statistics/site/site-info.namespace-registry.tsv'
        config = dict(wiki=self.wiki, date=self.date, content_language=self.language,
                      profile=s.FIGURE_PROFILE, namespace_registry_sha256=s.evidence.digest(dv_namespace.read_bytes()))
        with self.assertRaisesRegex(ValueError, 'Unreviewed Igbo Figure defaults namespace registry'):
            s.render(self.data, config, '2026-12-02T06:49:35.416606+00:00', self.digest)


class VietnameseDefaultsBindingTests(unittest.TestCase):
    def test_exact_vi_defaults_keep_edition_profile_and_namespace_bounds(self):
        # The HTTP closure is replayed separately; this fixture tests the API boundary.
        self.assertEqual(s.VI_FIGURE_DEFAULTS, ('20261001',
            'bde89ea61b54962848608e9380434b2717482199182fcf985db2410a26d4ef2e'))
        self.assertEqual(s.VI_FIGURE_NAMESPACE,
            'a574bc96b85652b6df6462f70bf90b142e3c15369e26041f8eb8e04b9bae562d')
        data = {'batchcomplete': True, 'query': {
            'general': {'wikiid': 'viwiktionary', 'lang': 'vi',
                'git-hash': s.VI_FIGURE_CORE, 'server': '//vi.wiktionary.org',
                'case': 'case-sensitive', 'generator': 'MediaWiki 1.48.0-wmf.6',
                'rtl': False, 'time': '2026-11-27T19:50:42Z',
                'thumblimits': {'0': 180, '1': 250, '2': 400}},
            'statistics': {key: 1 for key in s.FIELDS.values()},
            'defaultoptions': {'thumbsize': 1}}}
        raw_sha = s.evidence.digest(s.evidence.encoded(data))
        config = dict(wiki='viwiktionary', date='20261001', content_language='vi',
            namespace_registry_sha256=s.VI_FIGURE_NAMESPACE, profile=s.FIGURE_PROFILE)
        self.assertFalse(s.reviewed_source(s.VI_FIGURE_CORE, s.PROFILE, 'viwiktionary'))
        self.assertIsNone(s.file_defaults_observation(s.VI_FIGURE_CORE, 'frwiktionary'))
        self.assertEqual(s.file_defaults_observation(s.ID_FIGURE_CORE, 'idwiktionary'),
                         s.ID_FIGURE_DEFAULTS)
        with patch.object(s, 'VI_FIGURE_DEFAULTS', ('20261001', raw_sha)):
            result = s.response(data, 'viwiktionary', 'vi', s.FIGURE_PROFILE,
                                raw_sha=raw_sha, date='20261001')
            self.assertEqual(s.figure_thumbnail_width(result), 250)
            self.assertTrue(s.render(data, config, '2026-11-27T19:50:42+00:00', raw_sha))
            for date, digest in (('20260901', raw_sha), ('20261001', '0'*64)):
                with self.subTest(date=date, digest=digest), self.assertRaises(ValueError):
                    s.response(data, 'viwiktionary', 'vi', s.FIGURE_PROFILE,
                               raw_sha=digest, date=date)
            for key, value in (('lang', 'id'), ('server', '//id.wiktionary.org'),
                               ('rtl', True), ('case', 'first-letter'),
                               ('thumblimits', {'0': 180, '1': 300, '2': 400})):
                changed = copy.deepcopy(data)
                changed['query']['general'][key] = value
                with self.subTest(general=key), self.assertRaises(ValueError):
                    s.response(changed, 'viwiktionary', 'vi', s.FIGURE_PROFILE,
                               raw_sha=raw_sha, date='20261001')
            changed = copy.deepcopy(data)
            changed['query']['defaultoptions']['thumbsize'] = 0
            with self.assertRaises(ValueError):
                s.response(changed, 'viwiktionary', 'vi', s.FIGURE_PROFILE,
                           raw_sha=raw_sha, date='20261001')
            for key, value in (('namespace_registry_sha256', s.ID_FIGURE_NAMESPACE),
                               ('profile', s.PROFILE), ('wiki', 'idwiktionary')):
                with self.subTest(config=key), self.assertRaises(ValueError):
                    s.render(data, dict(config, **{key: value}),
                             '2026-11-27T19:50:42+00:00', raw_sha)


class WestFrisianDefaultsTests(unittest.TestCase):
    def test_retained_frisian_response_is_bound_to_the_figure_role(self):
        fixture = Path(__file__).parent / 'testdata/fy-current-figure-defaults'
        raw = (fixture / 'figure-siteinfo.raw.json').read_bytes()
        captured = s.evidence.decode(raw)
        config = {key: captured[key] for key in
                  ('wiki', 'date', 'content_language', 'namespace_registry_sha256', 'profile')}
        self.assertEqual(config['namespace_registry_sha256'],
                         s.evidence.digest((fixture / 'namespace-registry.tsv').read_bytes()))
        response = {'query': captured['query']}
        def render(**changes):
            return s.render(response, {**config, **changes}, captured['retrieved_utc'],
                            captured['raw_response_sha256'])
        self.assertEqual(render(), raw)
        self.assertEqual(s.figure_thumbnail_width(response['query']), 250)
        for key, value in (('wiki', 'viwiktionary'), ('content_language', 'vi'), ('date', '20260901'),
                           ('profile', s.PROFILE), ('namespace_registry_sha256', s.VI_FIGURE_NAMESPACE)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                render(**{key: value})
        with self.assertRaises(ValueError):
            s.render(response, config, captured['retrieved_utc'], s.VI_FIGURE_DEFAULTS[1])
        response['query']['defaultoptions']['thumbsize'] = 0
        with self.assertRaises(ValueError):
            render()


class TigrinyaDefaultsTests(unittest.TestCase):
    def test_dated_namespace_and_figure_response(self):
        fixture = Path(__file__).resolve().parents[1] / 'src/shared/testdata/ti-figure-defaults'
        raw = (fixture / 'figure-siteinfo.raw.json').read_bytes()
        captured = s.evidence.decode(raw)
        config = {key: captured[key] for key in
                  ('wiki', 'date', 'content_language', 'namespace_registry_sha256', 'profile')}
        response = {'query': captured['query']}
        digest = captured['raw_response_sha256']
        self.assertEqual(s.evidence.digest((fixture / 'namespace-registry.tsv').read_bytes()),
                         captured['namespace_registry_sha256'])
        self.assertEqual(s.render(response, config, captured['retrieved_utc'], digest), raw)
        self.assertEqual(s.figure_thumbnail_width(response['query']), 250)
        for key, value in (('wiki', 'fywiktionary'), ('date', '20260901'), ('content_language', 'vi'),
                           ('namespace_registry_sha256', s.FY_FIGURE_NAMESPACE), ('profile', s.PROFILE)):
            with self.subTest(field=key), self.assertRaises(ValueError):
                s.render(response, {**config, key: value}, captured['retrieved_utc'], digest)
        with self.assertRaises(ValueError):
            s.render(response, config, captured['retrieved_utc'], s.FY_FIGURE_DEFAULTS[1])


class FijianDefaultsTests(unittest.TestCase):
    def test_complete_fijian_response_is_scoped_to_dated_figure_defaults(self):
        fixture = Path(__file__).parent / 'testdata/fj-current-figure-defaults/response.json.gz'
        raw = gzip.decompress(fixture.read_bytes())
        data = json.loads(raw)
        digest = s.evidence.digest(raw)
        config = dict(wiki='fjwiktionary', date='20261001', content_language='fj',
                      namespace_registry_sha256=s.FJ_FIGURE_NAMESPACE, profile=s.FIGURE_PROFILE)
        observed = data['query']['general']['time']
        prepared = json.loads(s.render(data, config, observed, digest))
        self.assertEqual(s.figure_thumbnail_width(prepared['query']), 250)
        self.assertEqual(s.scribunto_reference(prepared['query']['general']['git-hash']),
                         '950d27e5449c1197a4728ec7984441a2ec9cd0d8')
        for key, value in (('wiki', 'tiwiktionary'), ('content_language', 'en'), ('date', '20260901'),
                           ('namespace_registry_sha256', s.TI_FIGURE_NAMESPACE), ('profile', s.PROFILE)):
            with self.subTest(field=key), self.assertRaises(ValueError):
                s.render(data, {**config, key: value}, observed, digest)
        with self.assertRaises(ValueError):
            s.render(data, config, observed, s.TI_FIGURE_DEFAULTS[1])


class FijianSiteStatisticsTests(unittest.TestCase):
    def test_dated_primary_response_and_file_defaults_use_independent_captures(self):
        fixture = Path(__file__).parent / 'testdata/fj-current-site-statistics/response.json.gz'
        raw = gzip.decompress(fixture.read_bytes())
        data = json.loads(raw)
        digest = s.evidence.digest(raw)
        config = dict(wiki='fjwiktionary', date='20261001', content_language='fj',
                      namespace_registry_sha256=s.FJ_FIGURE_NAMESPACE, profile=s.PROFILE)
        observed = data['query']['general']['time']
        output = json.loads(s.render(data, config, observed, digest))
        self.assertEqual(output['query'], data['query'])
        self.assertEqual({name: output['query']['statistics'][field] for name, field in s.FIELDS.items()},
                         {'pages': 32195, 'articles': 31358, 'files': 0, 'edits': 178400,
                          'users': 6254, 'activeUsers': 0, 'admins': 1})
        for key, value in (('wiki', 'tiwiktionary'), ('date', '20260901'), ('content_language', 'vi'),
                           ('namespace_registry_sha256', s.TI_FIGURE_NAMESPACE), ('profile', s.FIGURE_PROFILE)):
            with self.subTest(field=key), self.assertRaises(ValueError):
                s.render(data, {**config, key: value}, observed, digest)
        with self.assertRaises(ValueError):
            s.render(data, config, observed, s.FJ_FIGURE_DEFAULTS[1])
        changed = copy.deepcopy(data)
        changed['query']['defaultoptions'] = {'thumbsize': 1}
        with self.assertRaises(ValueError):
            s.render(changed, config, observed, digest)
        stale = copy.deepcopy(data)
        stale['query']['general']['git-hash'] = '0' * 40
        with self.assertRaises(ValueError):
            s.render(stale, config, observed, digest)


class GaelicCherokeeSiteStatisticsTests(unittest.TestCase):
    def test_cherokee_figure_width_comes_from_the_separate_default_options_response(self):
        path = Path(__file__).parent / 'testdata/gd-chr-current-site-statistics/chr-figure.json.gz'
        raw = gzip.decompress(path.read_bytes())
        data, digest = json.loads(raw), s.evidence.digest(raw)
        wiki = 'chrwiktionary'
        config = dict(wiki=wiki, date='20261001', content_language='chr', profile=s.FIGURE_PROFILE,
                      namespace_registry_sha256=s.GD_CHR_SITE_STATISTICS[wiki][2])
        observed = data['query']['general']['time']
        result = json.loads(s.render(data, config, observed, digest))
        self.assertEqual(result['query'], data['query'])
        self.assertEqual(s.figure_thumbnail_width(result['query']), 250)
        for field, value in [('profile', s.PROFILE), ('wiki', 'gdwiktionary'), ('content_language', 'gd'),
                             ('date', '20260901'), ('namespace_registry_sha256', '0'*64)]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                s.render(data, {**config, field: value}, observed, digest)
        with self.assertRaises(ValueError):
            s.render(data, config, observed, s.GD_CHR_SITE_STATISTICS[wiki][1])
        altered = copy.deepcopy(data)
        altered['query']['defaultoptions']['thumbsize'] = 0
        with self.assertRaises(ValueError):
            s.render(altered, config, observed, digest)

    def test_reviewed_statistics_observations(self):
        root = Path(__file__).parent / 'testdata/gd-chr-current-site-statistics'
        for language, counts in [('gd', (13718, 2952)), ('chr', (1301, 328))]:
            with self.subTest(language=language):
                wiki = language + 'wiktionary'
                raw = gzip.decompress((root / (language + '.json.gz')).read_bytes())
                data = json.loads(raw)
                core = data['query']['general']['git-hash']
                self.assertEqual(s.source_pins(core), s.source_pins(s.WMF6_SITEINFO_CORE))
                self.assertEqual(s.scribunto_reference(core), '950d27e5449c1197a4728ec7984441a2ec9cd0d8')
                digest = s.evidence.digest(raw)
                config = dict(wiki=wiki, date='20261001', content_language=language,
                              namespace_registry_sha256=s.GD_CHR_SITE_STATISTICS[wiki][2], profile=s.PROFILE)
                observed = data['query']['general']['time']
                snapshot = json.loads(s.render(data, config, observed, digest))
                self.assertEqual(snapshot['query'], data['query'])
                self.assertEqual(tuple(snapshot['query']['statistics'][k] for k in ('pages', 'articles')), counts)
                for field, value in [('wiki', 'fjwiktionary'), ('date', '20260901'),
                                     ('namespace_registry_sha256', '0'*64), ('profile', s.FIGURE_PROFILE)]:
                    with self.subTest(field=field), self.assertRaises(ValueError):
                        s.render(data, {**config, field: value}, observed, digest)
                with self.assertRaises(ValueError):
                    s.render(data, config, observed, '0'*64)
                changed = copy.deepcopy(data)
                changed['query']['defaultoptions'] = {'thumbsize': 1}
                with self.assertRaises(ValueError):
                    s.render(changed, config, observed, digest)


if __name__ == '__main__':
    unittest.main()
