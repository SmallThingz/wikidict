import contextlib
import copy
import gzip
import io
import json
import shutil
import sys
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
import urllib.parse

import prepare_wikibase_entities as entities

MON_OST_SHA256 = 'dfb51645e2243adc2fd4171d0e8294403b935984d5767c3270460c029566dd5e'


def entity(entity_id, **fields):
    kind = {'L': 'lexeme', 'Q': 'item', 'P': 'property'}[entity_id[0]]
    value = dict(pageid=1, ns=146 if kind == 'lexeme' else 0, title=entity_id,
                 lastrevid=100, modified='2026-10-05T09:00:00Z', id=entity_id,
                 type=kind, claims={}, labels={}, descriptions={}, aliases={}, sitelinks={})
    if kind == 'lexeme':
        value.update(lemmas={'ar': {'language': 'ar', 'value': 'كتب'}},
                     language='Q13955', lexicalCategory='Q24905', forms=[], senses=[])
    value.update(fields)
    return value


def claim(target, rank='normal'):
    return dict(rank=rank, mainsnak=dict(snaktype='value', datatype='wikibase-lexeme' if target[0] == 'L' else 'wikibase-item',
        datavalue=dict(type='wikibase-entityid', value={'id': target})), qualifiers={})


class WikibaseCaptureTests(unittest.TestCase):
    wiki = 'arwiktionary'
    date = '20261001'

    def prepare(self, root, ids=('L1',)):
        root.mkdir()
        raw = entities.document({'query': {'general': {'wikiid': self.wiki, 'lang': 'ar'}}})
        (root / 'namespace-siteinfo.raw.json').write_bytes(raw)
        (root / 'capture.complete.json').write_bytes(entities.document(dict(wiki=self.wiki, date=self.date,
            artifacts={'namespace-siteinfo.raw.json': entities.digest(raw)})))
        seeds = root / 'seeds.json'
        seeds.write_bytes(entities.document(dict(schema='wikidict-wikibase-seeds-v1',
            wiki=self.wiki, date=self.date, reason='Pinned fixture literal entity IDs', ids=list(ids))))
        return seeds

    def data(self):
        return {
            'L1': entity('L1', claims={'P5920': [claim('L2')], 'P9295': [claim('Q3')],
                                      'P5186': [claim('Q999')]},
                forms=[{'id': 'L1-F1', 'representations': {'ar': {'language': 'ar', 'value': 'كتابة'}},
                        'grammaticalFeatures': ['Q1350145'], 'claims': {}}]),
            'L2': entity('L2', lemmas={'ar': {'language': 'ar', 'value': 'ك ت ب'}},
                         claims={'P5920': [claim('L888')]}),
            'Q3': entity('Q3', labels={'mul': {'language': 'mul', 'value': 'shared'},
                                      'en': {'language': 'en', 'value': 'English label'}},
                         descriptions={'en': {'language': 'en', 'value': 'English description'}}),
        }

    def fetcher(self, data=None, transform=None):
        records = data if data is not None else self.data()
        calls = []
        def fetch(url):
            params = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
            ids = params['ids'][0].split('|')
            mode = 'terms' if 'languages' in params else 'full'
            calls.append((mode, ids))
            values = {}
            for requested in ids:
                full = copy.deepcopy(records.get(requested))
                if full is None:
                    values[requested] = {'id': requested, 'missing': True}
                    continue
                if full['id'] != requested:
                    full['redirects'] = {'from': requested, 'to': full['id']}
                if mode == 'terms':
                    result = {key: full[key] for key in ('id', 'lastrevid', 'modified', 'redirects') if key in full}
                    for field in ('labels', 'descriptions'):
                        selected = next((full.get(field, {}).get(lang) for lang in ('ar', 'mul', 'en')
                                         if full.get(field, {}).get(lang)), None)
                        result[field] = {'ar': dict(selected, **{'for-language': 'ar'})} if selected else {}
                    full = result
                values[requested] = full
            result = {'success': 1, 'entities': values}
            if transform:
                result = transform(result, mode, ids)
            raw = entities.document(result)
            return raw, dict(source_url=url, response_url=url, status=200,
                started_utc='2026-10-05T09:01:00+00:00', retrieved_utc='2026-10-05T09:01:01+00:00',
                raw_bytes=len(raw), raw_sha256=entities.digest(raw))
        fetch.calls = calls
        return fetch

    def capture(self, root, ids=('L1',), fetcher=None):
        seeds = self.prepare(root, ids)
        with contextlib.redirect_stdout(io.StringIO()):
            result = entities.capture_snapshot(root, self.wiki, self.date, seeds, fetcher=fetcher or self.fetcher())
        return result, seeds

    def rebind(self, root, name, raw):
        path = root / name
        path.chmod(0o644)
        path.write_bytes(raw)
        for snapshot in entities.NAMES:
            p = root / (snapshot + '.manifest.json')
            manifest = json.loads(p.read_bytes())
            manifest['artifacts'][name] = entities.digest(raw)
            if name == snapshot + '.tsv':
                manifest.update(output_sha256=entities.digest(raw), output_bytes=len(raw))
            p.chmod(0o644)
            p.write_bytes(entities.document(manifest))

    def test_selected_roles_require_one_replayed_capture_even_for_equal_output(self):
        import build_wiktionaries as build
        full, terms = entities.NAMES
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for name, revision in [('original', 100), ('later', 101)]:
                data = self.data()
                data['Q3']['lastrevid'] = revision
                self.capture(root / name, fetcher=self.fetcher(data))
            shutil.copytree(root / 'original', root / 'same')

            def select(a, b):
                return {role: root / name / entities.DIRECTORY / (role + '.tsv')
                        for role, name in [(full, a), (terms, b)]}
            original = select('original', 'original')
            mixed = select('original', 'later')
            for role in entities.NAMES:
                self.assertEqual(original[role].read_bytes(), select('later', 'later')[role].read_bytes())
            for verify in (build.verified_auxiliary_hashes, build.auxiliary_capture_identities):
                with self.subTest(boundary=verify.__name__):
                    expected = verify(original, self.wiki, self.date)
                    self.assertEqual(verify(select('original', 'same'), self.wiki, self.date), expected)
                    verify({terms: mixed[terms]}, self.wiki, self.date)
                    with self.assertRaisesRegex(ValueError, 'different Wikibase captures'):
                        verify(mixed, self.wiki, self.date)

    def test_wikibase_role_language_matches_selected_native_namespace_catalog(self):
        import build_wiktionaries as build
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.capture(root / 'source')
            registry = root / 'namespace-registry.tsv'
            header = f'# wikidict-namespace-registry-v1\n# wiki\t{self.wiki}\n# dump-date\t{self.date}\n'
            for role in entities.NAMES:
                selected = {'namespace-registry': registry,
                            role: root / 'source' / entities.DIRECTORY / (role + '.tsv')}
                with self.subTest(role=role):
                    for lang in ('ar', 'en'):
                        registry.write_text(header + '# content-language\t' + lang + '\n'
                                            '0\t\t\tcase-sensitive\t0\t1\t0\t\tmain\tentries\n')
                        if lang == 'ar':
                            self.assertIn(role, build.verified_auxiliary_hashes(selected, self.wiki, self.date))
                        else:
                            with self.assertRaisesRegex(ValueError, 'Wikibase.*language.*namespace registry'):
                                build.verified_auxiliary_hashes(selected, self.wiki, self.date)

    def test_both_packed_role_outputs_and_packed_companion_are_replayed(self):
        import build_wiktionaries as build
        with tempfile.TemporaryDirectory() as temp:
            workspace=Path(temp)
            (manifest,_),_ = self.capture(workspace/'source')
            capture=workspace/'source'/entities.DIRECTORY
            for role in entities.NAMES:
                sidecar=capture/(role+'.manifest.json')
                # Only pad this test's private, originally sealed manifest.
                sidecar.chmod(0o644)
                with sidecar.open('ab') as out:
                    out.write(b' '*(64*1024))
                sidecar.chmod(0o444)
                self.assertGreater(sidecar.stat().st_size,64*1024)
            declarations={}
            journal=[]
            for name, digest in manifest['artifacts'].items():
                plain=capture/name
                raw=plain.read_bytes()
                self.assertEqual(digest,entities.digest(raw))
                packed=plain.with_name(plain.name+'.gz')
                # Concatenated members form one exact role/evidence byte stream.
                split=len(raw)//2
                packed.write_bytes(gzip.compress(raw[:split],mtime=0)+gzip.compress(raw[split:],mtime=0))
                plain.unlink()
                if name.endswith('.tsv'):
                    declarations[plain.stem]=dict(path=str(packed.relative_to(workspace)),codec='gzip',
                                                   bytes=len(raw),sha256=digest)
                else:
                    journal.append(dict(path=str(packed.relative_to(workspace)),original=str(plain.relative_to(workspace)),
                                        raw_bytes=len(raw),raw_sha256=digest))
            storage={}
            snapshots,_=build.materialize_snapshot_selection(workspace,workspace/'stage',declarations,None,
                iter(journal),figure_raw_storage=storage)
            self.assertEqual(set(storage['wikibase']),set(manifest['artifacts']))
            for role, path in snapshots.items():
                self.assertTrue(path.samefile(workspace/declarations[role]['path']))
            evidence=snapshots['wikibase-entities'].parent/'wikibase-request-000001.raw.json.gz'
            self.assertTrue(evidence.is_file())
            self.assertFalse(evidence.with_suffix('').exists())
            entities._VALIDATED_REPLAY_KEYS.clear()
            logical,captures=build._validated_auxiliary_state(snapshots,self.wiki,self.date)
            self.assertEqual(logical,{role:rec['sha256'] for role,rec in declarations.items()})
            for role, (record, inventory, _) in captures.items():
                self.assertEqual(inventory[snapshots[role].name],logical[role])
                for name, (physical, stamp, wanted_size, wanted_sha) in storage['wikibase'].items():
                    proof=record['_wikibase_storage'][name]
                    self.assertEqual(proof['name'],physical.name)
                    self.assertEqual(proof['size'],physical.stat().st_size)
                    self.assertEqual(proof['logical_size'],wanted_size)
                    self.assertEqual(proof['logical_sha256'],wanted_sha)
                    self.assertEqual(proof['sha256'],entities.digest(physical.read_bytes()))
                    self.assertEqual(stamp,build._figure_replay_identity(physical))
            (workspace/'pin').mkdir()
            pinned=build.pinned_auxiliary_snapshots(snapshots,logical,workspace/'pin')
            for role, path in pinned.items():
                self.assertEqual(path.read_bytes(),snapshots[role].read_bytes())
            self.assertEqual(pinned['wikibase-entities'].with_name(evidence.name).read_bytes(),evidence.read_bytes())
            self.assertFalse((workspace/'pin'/evidence.stem).exists())

            primary=snapshots['wikibase-entities']
            for path in (primary,evidence):
                old=path.read_bytes()
                for data in (old[:-1],old[:-8]+bytes([old[-8]^1])+old[-7:],old+b'trail'):
                    path.write_bytes(data)
                    entities._VALIDATED_REPLAY_KEYS.clear()
                    with self.assertRaises((ValueError,OSError,EOFError)):
                        build._validated_auxiliary_state(snapshots,self.wiki,self.date)
                path.write_bytes(old)
            duplicate=evidence.with_suffix('')
            duplicate.write_bytes(gzip.decompress(evidence.read_bytes()))
            with self.assertRaisesRegex(ValueError,'Multiple Wikibase capture artifact providers'):
                build._validated_auxiliary_state(snapshots,self.wiki,self.date)
            duplicate.unlink()
            forged={**declarations,'wikibase-entities':{**declarations['wikibase-entities'],'bytes':1}}
            with self.assertRaisesRegex(ValueError,'Stored Wikibase role identity differs'):
                build.materialize_snapshot_selection(workspace,workspace/'forged',forged,None,
                    iter(journal),figure_raw_storage={})

    def test_complete_lexeme_payload_and_only_proven_one_hop_dependencies(self):
        with tempfile.TemporaryDirectory() as tmp:
            fetch = self.fetcher()
            (manifest, created), _ = self.capture(Path(tmp) / 'capture', fetcher=fetch)
            self.assertTrue(created)
            self.assertEqual(manifest['seed_count'], 1)
            self.assertEqual(manifest['entity_count'], 3)
            self.assertEqual(fetch.calls, [('full', ['L1']), ('full', ['L2', 'Q3']), ('terms', ['Q3'])])
            root = Path(tmp) / 'capture' / entities.DIRECTORY
            rows = [line.split('\t') for line in (root / 'wikibase-entities.tsv').read_text().splitlines() if not line.startswith('#')]
            payload = json.loads(next(row[3] for row in rows if row[0] == 'L1'))
            self.assertEqual(payload['schemaVersion'], 2)
            self.assertEqual(payload['forms'][0]['representations']['ar']['value'], 'كتابة')
            self.assertEqual(payload['forms'][0]['claims'], {})
            self.assertEqual(payload['claims']['P5920'][0]['qualifiers'], {})
            self.assertNotIn('labels', payload)
            self.assertNotIn('lastrevid', payload)
            self.assertNotIn('forms', json.loads(next(row[3] for row in rows if row[0] == 'L2')))
            term_rows = [line.split('\t') for line in (root / 'wikibase-entity-terms.tsv').read_text().splitlines() if not line.startswith('#')]
            terms = json.loads(next(row[3] for row in term_rows if row[0] == 'Q3'))
            self.assertEqual(terms['label'], {'value': 'shared', 'language': 'mul'})
            self.assertEqual(terms['description'], {'value': 'English description', 'language': 'en'})
            self.assertNotIn('for-language', terms['label'])
            self.assertEqual(entities.validate_snapshot(root), manifest)

    def test_explicit_missing_and_verified_redirect_are_distinct_from_uncaptured(self):
        with tempfile.TemporaryDirectory() as tmp:
            data = {'L1': entity('L9')}
            (manifest, _), _ = self.capture(Path(tmp) / 'capture', ('L1', 'L404'), self.fetcher(data))
            self.assertEqual(manifest['missing_count'], 1)
            text = (Path(tmp) / 'capture' / entities.DIRECTORY / 'wikibase-entities.tsv').read_text()
            self.assertIn('L1\tE\tL9\t', text)
            self.assertIn('L404\tM\t\t\n', text)
            self.assertNotIn('L999\t', text)

    def test_reuse_and_verification_are_offline_and_immutable(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            (manifest, _), seeds = self.capture(root)
            output = root / entities.DIRECTORY
            before = {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in output.iterdir()}
            fetch = Mock(side_effect=AssertionError('No API on reuse'))
            self.assertEqual(entities.capture_snapshot(root, self.wiki, self.date, seeds, fetcher=fetch), (manifest, False))
            self.assertEqual(entities.validate_snapshot(output), manifest)
            self.assertEqual(set(entities.capture_artifacts(output)), set(before))
            self.assertEqual(before, {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in output.iterdir()})
            fetch.assert_not_called()
            self.assertEqual(manifest['temporal_scope'], 'current-at-retrieval')
            self.assertNotEqual(manifest['retrieved_utc'][:10].replace('-', ''), manifest['date'])

    def test_missing_entity_cannot_hide_revision_or_payload_in_either_input(self):
        # A captured M row is a positive assertion of absence. It must not
        # erase a real label, sitelink, inflection or observed revision.
        for mode in ('full', 'terms'):
            def decode(**fields):
                row = dict(id='Q397', missing=True, **fields)
                return entities.response_records(entities.document({'success':1, 'entities':{'Q397':row}}),
                                                 ['Q397'], mode)
            self.assertEqual(decode(pageid=-1, ns=0, title='Q397'), {'Q397':None})
            for conflict in (dict(pageid=42), dict(lastrevid=100), dict(modified='2026-10-05T09:00:00Z'),
                             dict(sitelinks={'thwiki':{'title':'A'}}), dict(descriptions={'th':{'value':'x'}}),
                             dict(aliases={'th':[]}), dict(forms=[{'id':'L1-F1'}]),
                             dict(senses=[{'id':'L1-S1'}]), dict(datatype='string')):
                with self.subTest(mode=mode, conflict=conflict), self.assertRaisesRegex(ValueError, 'missing entity'):
                    decode(**conflict)
            for missing in (0, 1, 1.0, None, False, 'yes'):
                raw = entities.document({'success':1, 'entities':{'Q397':{'id':'Q397', 'missing':missing}}})
                with self.subTest(mode=mode, marker=repr(missing)), self.assertRaisesRegex(ValueError, 'missing entity'):
                    entities.response_records(raw, ['Q397'], mode)

    def test_offline_replay_does_not_lose_or_invent_terms_at_the_same_revision(self):
        # Only the authenticated response pair and dependency list are consumed
        # by replay(). No provider call, capture, directory or projection file.
        direct = {'language':'ar', 'value':'اسم'}
        full = entity('Q3', labels={'ar':direct, 'en':{'language':'en', 'value':'name'}})
        def replay(terms):
            blobs = dict.fromkeys(entities.BASE_ARTIFACTS, b'')
            blobs['wikibase-dependencies.json'] = b'[]'
            requests = []
            for i, (mode, row) in enumerate((('full', full), ('terms', terms)), 1):
                ids = ['Q3']
                url = entities.query_url(ids, mode, 'ar')
                raw = entities.document({'success':1, 'entities':{'Q3':row}})
                stem = f'wikibase-request-{i:06d}'
                request, response = stem+'.request.json', stem+'.raw.json'
                blobs[response] = raw
                blobs[request] = entities.document(dict(source_url=url, response_url=url, status=200,
                    started_utc='2026-10-05T09:01:00+00:00', retrieved_utc='2026-10-05T09:01:01+00:00',
                    raw_bytes=len(raw), raw_sha256=entities.digest(raw)))
                requests.append(dict(ids=ids, mode=mode, request=request, response=response))
            return entities.replay(blobs, requests, ids, 'ar')[1]['Q3']

        response = {k:full[k] for k in ('id','lastrevid','modified')}
        response['labels'] = {'ar':direct}
        self.assertEqual(replay(response), {'label':direct, 'description':None})
        for case in (dict(labels={}), dict(labels={'ar':{'language':'ar','value':'different'}}),
                     dict(descriptions={'ar':direct})):
            changed = {**response, **case}
            with self.subTest(case=case):
                for verify in (replay, lambda reply: entities.resolved_terms(full, reply, 'ar')):
                    with self.assertRaisesRegex(ValueError, 'full entity'):
                        verify(changed)
        # No invented local fallback: the repository can return a fallback or
        # no match when other languages, but no direct content-language term, exist.
        del full['labels']['ar']
        fallback = full['labels']['en']
        self.assertEqual(replay({**response,'labels':{'ar':{**fallback,'for-language':'ar'}}})['label'],fallback)
        self.assertIsNone(replay({**response,'labels':{}})['label'])

    def test_alias_and_direct_target_must_agree_on_the_canonical_entity(self):
        # The full replies come from separate requests. Each carries its own
        # valid receipt and exact redirect evidence; neither alone detects drift.
        first = entity('Q30')
        for target in (None, entity('Q31'), first):
            with self.subTest(target=target and target['id']), tempfile.TemporaryDirectory() as temp:
                root = Path(temp) / 'capture'
                fetch = self.fetcher({'Q20':first, 'Q30':target})
                with patch.object(entities, 'BATCH_SIZE', 1):
                    if target is first:
                        (manifest, _), _ = self.capture(root, ('Q20', 'Q30'), fetch)
                        self.assertEqual(manifest, entities.validate_snapshot(root / entities.DIRECTORY))
                    else:
                        with self.assertRaisesRegex(ValueError, 'canonical target Q30'):
                            self.capture(root, ('Q20', 'Q30'), fetch)
                        self.assertFalse(any((root / entities.DIRECTORY).glob('*.manifest.json')))
                self.assertEqual(fetch.calls, [('full', ['Q20']), ('full', ['Q30'])])

    def test_aliases_must_project_identical_default_terms_at_the_same_revision(self):
        # Either fallback could be returned individually. Only their joint
        # use for the same revision, wiki and content language is contradictory.
        a = {'language':'en', 'value':'name'}
        b = {'language':'mul', 'value':'shared'}
        full = entity('Q30', labels={'en':a, 'mul':b}, descriptions={'en':a, 'mul':b})
        for field, alternate in (('labels',a), ('descriptions',a), ('labels',None), ('labels',b)):
            def alter(result, mode, ids):
                if mode == 'terms' and 'Q20' in ids:
                    result['entities']['Q20'][field] = {'ar':alternate} if alternate else {}
                return result
            with self.subTest(field=field, alternate=alternate), tempfile.TemporaryDirectory() as temp:
                root = Path(temp) / 'capture'
                fetch = self.fetcher({'Q10':full, 'Q20':full}, alter)
                if alternate == b:
                    # Two aliases are sufficient: no extra request for Q30.
                    (manifest, _), _ = self.capture(root, ('Q10', 'Q20'), fetch)
                    rows = (root / entities.DIRECTORY / 'wikibase-entity-terms.tsv').read_text().splitlines()
                    observed = [(key, status, canonical, json.loads(payload))
                                for key, status, canonical, payload in
                                (row.split('\t', 3) for row in rows if not row.startswith('#'))]
                    self.assertEqual(observed, [(key, 'E', 'Q30', {'label':b, 'description':b})
                                                for key in ('Q10', 'Q20')])
                    self.assertEqual(manifest['entity_count'], 2)
                else:
                    with self.assertRaisesRegex(ValueError, 'resolved terms for .*Q30'):
                        self.capture(root, ('Q10', 'Q20'), fetch)
                    self.assertFalse(any((root / entities.DIRECTORY).glob('*.manifest.json')))
                self.assertEqual(fetch.calls, [('full',['Q10','Q20']), ('terms',['Q10','Q20'])])

    def test_reuse_rejects_conflicting_alias_terms_even_when_both_projections_are_sealed(self):
        import build_wiktionaries as build
        full = entity('Q30', labels={lang:{'language':lang, 'value':lang} for lang in ('mul','en')})
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / 'capture'
            (manifest, _), _ = self.capture(source, ('Q10','Q20'), self.fetcher({'Q10':full,'Q20':full}))
            root = source / entities.DIRECTORY
            request, = (r for r in manifest['requests'] if r['mode'] == 'terms')
            response = entities.parse_json((root / request['response']).read_bytes())
            label = {'value':'en', 'language':'en'}
            response['entities']['Q20']['labels']['ar'] = {**label, 'for-language':'ar'}
            changed = entities.document(response)
            self.rebind(root, request['response'], changed)
            receipt = entities.parse_json((root / request['request']).read_bytes())
            self.rebind(root, request['request'], entities.document({**receipt, 'raw_bytes':len(changed),
                                                                      'raw_sha256':entities.digest(changed)}))
            name = 'wikibase-entity-terms.tsv'
            lines = (root / name).read_text().splitlines(keepends=True)
            self.assertTrue(lines[-1].startswith('Q20\tE\tQ30\t'))
            lines[-1] = 'Q20\tE\tQ30\t' + entities.compact({'label':label, 'description':None}) + '\n'
            self.rebind(root, name, ''.join(lines).encode())
            snapshots = {role:root/(role + '.tsv') for role in entities.NAMES}
            with self.assertRaisesRegex(ValueError, 'resolved terms for .*Q30'):
                build._validated_auxiliary_state(snapshots, self.wiki, self.date)

    def test_partial_missing_or_error_response_does_not_publish(self):
        cases = (
            lambda result, mode, ids: {'success': 1, 'entities': {}},
            lambda result, mode, ids: dict(result, warnings={'unexpected': 'partial'}),
            lambda result, mode, ids: dict(result, error={'code': 'maxlag'}),
        )
        for transform in cases:
            with self.subTest(transform=transform), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / 'capture'
                seeds = self.prepare(root)
                with self.assertRaises(ValueError), contextlib.redirect_stdout(io.StringIO()):
                    entities.capture_snapshot(root, self.wiki, self.date, seeds, fetcher=self.fetcher(transform=transform))
                partial = root / entities.DIRECTORY
                self.assertFalse((partial / 'wikibase-entities.manifest.json').exists())
                self.assertTrue((partial / 'wikibase-request-000001.raw.json').is_file())
                with self.assertRaises(ValueError):
                    entities.validate_snapshot(partial)

    def test_default_terms_revision_drift_is_rejected(self):
        def drift(result, mode, ids):
            if mode == 'terms':
                result['entities']['Q3']['lastrevid'] += 1
            return result
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(ValueError, 'changed'):
                self.capture(Path(tmp) / 'capture', fetcher=self.fetcher(transform=drift))

    def test_redirect_without_proof_and_duplicate_json_keys_are_rejected(self):
        raw = entities.document({'success': 1, 'entities': {'L1': entity('L9')}})
        with self.assertRaisesRegex(ValueError, 'redirect'):
            entities.response_records(raw, ['L1'], 'full')
        with self.assertRaisesRegex(ValueError, 'Duplicate'):
            entities.parse_json(b'{"entities":{},"entities":{}}')
        with self.assertRaises(ValueError):
            entities.parse_json(b'{"x":NaN}')

    def test_snapshot_tampering_is_rejected_even_after_hashes_are_rebound(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.capture(Path(tmp) / 'capture')
            root = Path(tmp) / 'capture' / entities.DIRECTORY
            name = 'wikibase-entities.tsv'
            self.rebind(root, name, (root / name).read_bytes().replace('كتابة'.encode(), 'غير'.encode()))
            with self.assertRaisesRegex(ValueError, 'replay'):
                entities.validate_snapshot(root)

    def test_missing_provenance_or_pair_manifest_is_rejected(self):
        for name in ('wikibase-request-000001.raw.json', 'wikibase-entity-terms.manifest.json'):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                self.capture(Path(tmp) / 'capture')
                root = Path(tmp) / 'capture' / entities.DIRECTORY
                (root / name).unlink()
                with self.assertRaises(ValueError):
                    entities.validate_snapshot(root)

    def test_foreign_identity_wrong_profile_and_unsafe_artifact_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.capture(Path(tmp) / 'capture')
            root = Path(tmp) / 'capture' / entities.DIRECTORY
            with self.assertRaises(ValueError):
                entities.validate_snapshot(root, 'dewiktionary', self.date)
            p = root / 'wikibase-entities.manifest.json'
            record = json.loads(p.read_bytes())
            record['profile'] = 'guessed-profile'
            p.chmod(0o644)
            p.write_bytes(entities.document(record))
            with self.assertRaises(ValueError):
                entities.validate_snapshot(root)

    def test_mon_sitelink_seed_reaches_unfiltered_full_entity_request(self):
        class StopBeforeFetch(Exception):
            pass

        wiki, date = 'mnwwiktionary', self.date
        ids = ['Q2417210', 'Q35505', 'Q37178', 'Q669623']
        proof = dict(schema='wikidict-wikibase-sitelink-seeds-v1', wiki=wiki, date=date,
                     reason='Mon ost typed sitelink requests', requests=[
                         dict(entity_id=value, site='mnwwiki') for value in ids])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw = entities.document({'query': {'general': {'wikiid': wiki, 'lang': 'mnw'}}})
            (root / 'namespace-siteinfo.raw.json').write_bytes(raw)
            (root / 'capture.complete.json').write_bytes(entities.document(dict(wiki=wiki, date=date,
                artifacts={'namespace-siteinfo.raw.json': entities.digest(raw)})))
            seeds = root / 'seeds.json'
            seed_raw = entities.document(proof)
            seeds.write_bytes(seed_raw)
            fetch = Mock(side_effect=StopBeforeFetch)
            with self.assertRaises(StopBeforeFetch):
                entities.capture_snapshot(root, wiki, date, seeds, fetcher=fetch)
            fetch.assert_called_once()
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(fetch.call_args.args[0]).query)
            self.assertEqual(query['ids'], ['|'.join(ids)])
            self.assertIn('sitelinks', query['props'][0].split('|'))
            self.assertNotIn('sitefilter', query)
            self.assertEqual((root / entities.DIRECTORY / 'wikibase-seeds.json').read_bytes(), seed_raw)
            self.assertFalse(list((root / entities.DIRECTORY).glob('*.manifest.json')))

    def test_typed_sitelink_seed_validation_and_replay(self):
        proof = dict(schema='wikidict-wikibase-sitelink-seeds-v1', wiki=self.wiki, date=self.date,
                     reason='Keep both exact sites in the seed evidence',
                     requests=[dict(entity_id='Q3', site=site) for site in ('arwiki', 'arwiktionary')])
        self.assertEqual(entities.seed_ids(proof, self.wiki, self.date), ['Q3'])
        for requests in ([], [{'entity_id': 'Q3', 'site': 'mnw wiki'}],
                         [{'entity_id': 'Q3', 'site': 'mnw?'}],
                         [{'entity_id': 'Q3', 'site': 'x' * 65}],
                         [{'entity_id': 'bad', 'site': 'mnwwiki'}],
                         proof['requests'] * 2, proof['requests'][::-1]):
            with self.subTest(requests=requests), self.assertRaisesRegex(ValueError, 'sitelink seed'):
                entities.seed_ids(dict(proof, requests=requests), self.wiki, self.date)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            seeds = self.prepare(root)
            raw = entities.document(proof)
            seeds.write_bytes(raw)
            fetch = self.fetcher()
            with contextlib.redirect_stdout(io.StringIO()):
                manifest, created = entities.capture_snapshot(root, self.wiki, self.date, seeds, fetcher=fetch)
            self.assertTrue(created)
            self.assertEqual(fetch.calls, [('full', ['Q3']), ('terms', ['Q3'])])
            snapshot = root / entities.DIRECTORY
            self.assertEqual(manifest['artifacts']['wikibase-seeds.json'], entities.digest(raw))
            with patch.object(entities, '_VALIDATED_REPLAY_KEYS', set()):
                self.assertEqual(entities.validate_snapshot(snapshot, self.wiki, self.date), manifest)

    @staticmethod
    def mon_lookup():
        return Path(__file__).resolve().parents[1] / 'src/encoder/testdata/mnw-ost-pos/reader115.json'

    def test_offline_seed_cli_uses_owned_mon_lookup_and_never_fetches(self):
        lookup = self.mon_lookup()
        evidence = lookup.read_bytes()
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / 'seed.json'
            args = ['prepare_wikibase_entities.py', '--lookup-json', str(lookup), '--lookup-sha256',
                    MON_OST_SHA256, '--wiki', 'mnwwiktionary', '--date', self.date,
                    '--output', str(output)]
            with patch.object(sys, 'argv', args), patch.object(entities, 'fetch_response') as fetch, \
                    patch.object(entities, 'capture_snapshot') as capture, contextlib.redirect_stdout(io.StringIO()):
                entities.main()
                with self.assertRaises(FileExistsError):
                    entities.main()
            fetch.assert_not_called()
            capture.assert_not_called()
            proof = entities.parse_json(output.read_bytes())
            self.assertEqual(proof['source_lookup'], dict(sha256=entities.digest(evidence), bytes=len(evidence), query='ost'))
            ids = ['Q2417210', 'Q35505', 'Q37178', 'Q669623']
            self.assertEqual(proof['requests'], [dict(entity_id=value, site='mnwwiki') for value in ids])
            self.assertEqual(entities.seed_ids(proof, 'mnwwiktionary', self.date), ids)

    def test_lookup_seed_rederives_before_capture_and_on_sealed_replay(self):
        wiki, date = 'mnwwiktionary', self.date
        lookup = self.mon_lookup()
        proof = entities.sitelink_seed_from_lookup(lookup, MON_OST_SHA256, wiki, date)
        ids = entities.seed_ids(proof, wiki, date)
        wrong_site = copy.deepcopy(proof)
        wrong_site['requests'][0]['site'] = 'mnwwiktionary'
        explicit = dict(schema='wikidict-wikibase-seeds-v1', wiki=wiki, date=date,
                        reason='Independent explicit IDs', ids=ids)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw = entities.document({'query': {'general': {'wikiid': wiki, 'lang': 'mnw'}}})
            (root / 'namespace-siteinfo.raw.json').write_bytes(raw)
            (root / 'capture.complete.json').write_bytes(entities.document(dict(wiki=wiki, date=date,
                artifacts={'namespace-siteinfo.raw.json': entities.digest(raw)})))
            seeds = root / 'seed.json'
            def capture(path=None, fetcher=None):
                return entities.capture_snapshot(root, wiki, date, seeds, fetcher=fetcher, seed_lookup_path=path)
            for seed, path, error in ((proof, None, 'requires its original'),
                                      (wrong_site, lookup, 'differ from native lookup'),
                                      (explicit, lookup, 'Unexpected native lookup')):
                seeds.write_bytes(entities.document(seed))
                fetch = Mock(side_effect=AssertionError('invalid seed reached fetch'))
                with self.subTest(error=error), self.assertRaisesRegex(ValueError, error):
                    capture(path, fetch)
                fetch.assert_not_called()
                self.assertFalse((root / entities.DIRECTORY).exists())

            seeds.write_bytes(entities.document(proof))
            # Transport fixtures exercise sealing/replay only, not Mon sitelink answers.
            fetch = self.fetcher({entity_id: entity(entity_id) for entity_id in ids})
            with contextlib.redirect_stdout(io.StringIO()):
                manifest, created = capture(lookup, fetch)
            self.assertTrue(created)
            self.assertEqual(fetch.calls, [('full', ids)])
            snapshot = root / entities.DIRECTORY
            member = entities.SEED_LOOKUP_ARTIFACT
            self.assertEqual(manifest['artifacts'][member], MON_OST_SHA256)
            self.assertEqual((snapshot / member).read_bytes(), lookup.read_bytes())
            self.assertEqual(entities.capture_artifacts(snapshot)[member], MON_OST_SHA256)
            with patch.object(entities, '_VALIDATED_REPLAY_KEYS', set()):
                self.assertEqual(capture(fetcher=Mock(side_effect=AssertionError('reuse fetched'))), (manifest, False))

            for name, replacement, error in (
                    ('site', wrong_site, 'differ from native lookup'),
                    ('type', explicit, 'Unexpected native lookup'),
                    ('query', dict(proof, source_lookup=dict(proof['source_lookup'], query='other')),
                     'differ from native lookup'),
                    ('missing', None, 'requires its original')):
                bad = root / name
                shutil.copytree(snapshot, bad)
                if replacement is not None:
                    self.rebind(bad, 'wikibase-seeds.json', entities.document(replacement))
                else:
                    (bad / member).unlink()
                    for provider in entities.NAMES:
                        manifest_path = bad / (provider + '.manifest.json')
                        manifest_path.chmod(0o644)
                        row = entities.parse_json(manifest_path.read_bytes())
                        del row['artifacts'][member]
                        manifest_path.write_bytes(entities.document(row))
                with self.subTest(case=name), self.assertRaisesRegex(ValueError, error):
                    entities.validate_snapshot(bad, wiki, date)

            bad = root / 'lookup-changed'
            shutil.copytree(snapshot, bad)
            self.rebind(bad, member, lookup.read_bytes().replace(b'mnwwiki', b'badwiki'))
            with self.assertRaisesRegex(ValueError, 'SHA-256 differs'):
                entities.validate_snapshot(bad, wiki, date)

    def test_offline_seed_refuses_bad_lookup_and_deduplicates_marked_spans(self):
        evidence = self.mon_lookup().read_bytes()
        with tempfile.TemporaryDirectory() as tmp:
            lookup = Path(tmp) / 'lookup.json'
            def derive(raw, expected=None):
                lookup.write_bytes(raw)
                return entities.sitelink_seed_from_lookup(lookup, expected or entities.digest(raw),
                                                          'mnwwiktionary', self.date)

            with self.assertRaisesRegex(ValueError, 'SHA-256 differs'):
                derive(evidence + b' ', entities.digest(evidence))
            with self.assertRaisesRegex(ValueError, 'Duplicate JSON key'):
                derive(evidence.replace(b'"operation": "lookup"', b'"operation": "lookup", "operation": "lookup"', 1))
            for patch_fields in (dict(operation='search'), dict(schema='web.reader.v1'),
                                 dict(total_matches=True), dict(query='other'), dict(has_more=True),
                                 dict(audit_reused={}), dict(matches=[{}]), dict(entries=[{}, {}])):
                invalid = dict(entities.parse_json(evidence), **patch_fields)
                with self.subTest(fields=patch_fields), self.assertRaisesRegex(ValueError, 'native lookup|Native lookup'):
                    derive(entities.document(invalid))
            report = entities.parse_json(evidence)
            spans = next(block['spans'] for section in report['entries'][0]['sections']
                         for block in section['blocks'] if any('scribunto-error' in span['classes']
                                                             for span in block.get('spans', [])))
            diagnostic = next(span for span in spans if 'scribunto-error' in span['classes'])
            spans.extend([diagnostic.copy(), dict(diagnostic, classes='error',
                                                   text=diagnostic['text'].replace('mnwwiki', 'otherwiki'))])
            self.assertEqual(derive(entities.document(report))['requests'], derive(evidence)['requests'])
            for span in spans:
                span['classes'] = 'error'
            with self.assertRaisesRegex(ValueError, 'no marked sitelink'):
                derive(entities.document(report))
            diagnostic.update(classes='error scribunto-error',
                              text='Lua error in Module:test: Wikibase entity snapshot missing entity=Q1')
            with self.assertRaisesRegex(ValueError, 'no marked sitelink'):
                derive(entities.document(report))

    def test_seed_schema_counts_and_closure_bound_are_enforced(self):
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(entities, 'MAX_ENTITIES', 2), self.assertRaisesRegex(ValueError, 'closure'):
                self.capture(Path(tmp) / 'capture')
        with self.assertRaises(ValueError):
            entities.seed_ids({'schema': 'wikidict-wikibase-seeds-v1', 'wiki': self.wiki,
                'date': self.date, 'reason': 'literal', 'ids': ['L1', 'L1']}, self.wiki, self.date)
        with self.assertRaises(ValueError):
            entities.valid_id('l1')

    def test_literal_seed_dump_is_bound_to_namespace_capture(self):
        source = dict(wiki=self.wiki, date=self.date, name='dump.xml.bz2',
                      url='https://dumps.wikimedia.org/example', size=123, sha1='a' * 40)
        proof = dict(schema='wikidict-arabic-wikibase-direct-seed-audit-v1', dump=source,
            dump_sha1_verified=True, mainspace_entity_ids=['L1'], mainspace_entity_count=1,
            mainspace_invocation_count=1, all_namespace_proofs=[dict(namespace_id=0,
                source_sha256='b' * 64, page_id='1', revision_id='2', entity_id='L1',
                argument='L1', invocation='{{صندوق معلومات فعل|L1}}')])
        self.assertEqual(entities.validate_seed_source(proof, {'source_xml': source}, self.wiki, self.date), ['L1'])
        changed = dict(source, sha1='c' * 40)
        with self.assertRaisesRegex(ValueError, 'source differs'):
            entities.validate_seed_source(proof, {'source_xml': changed}, self.wiki, self.date)

    def test_changed_request_query_and_conflicting_alias_revisions_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.capture(Path(tmp) / 'capture')
            root = Path(tmp) / 'capture' / entities.DIRECTORY
            name = 'wikibase-request-000001.request.json'
            receipt = json.loads((root / name).read_bytes())
            receipt['source_url'] += '&languages=en'
            self.rebind(root, name, entities.document(receipt))
            with self.assertRaisesRegex(ValueError, 'URL'):
                entities.validate_snapshot(root)
        with tempfile.TemporaryDirectory() as tmp:
            data = {'L1': entity('L9'), 'L2': entity('L9', lastrevid=101)}
            with self.assertRaisesRegex(ValueError, 'Conflicting revisions'):
                self.capture(Path(tmp) / 'capture', ('L1', 'L2'), self.fetcher(data))

    def test_nonclosure_claim_rows_must_be_consumable_by_the_native_provider(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            for i, statements in enumerate([{'statement':'not a list'}, [False], [{'rank':'normal'}, 1]]):
                data = self.data()
                # Not a seed or one of the properties walked for dependency closure.
                data['Q3']['claims']['P31'] = statements
                root = base / str(i)
                with self.subTest(statements=statements):
                    with self.assertRaisesRegex(ValueError, 'Q3.*P31'):
                        self.capture(root, fetcher=self.fetcher(data))
                    self.assertFalse((root / entities.DIRECTORY / (entities.NAMES[0]+'.manifest.json')).exists())
            data = self.data()
            data['Q3']['claims'] = {'P31':[claim('Q1')], 'P279':[]}
            self.capture(base / 'good', fetcher=self.fetcher(data))
            rows = (base / 'good' / entities.DIRECTORY / 'wikibase-entities.tsv').read_text().splitlines()
            payload = json.loads(next(row for row in rows if row.startswith('Q3\tE\t')).split('\t')[3])
            self.assertEqual(payload['claims'], data['Q3']['claims'])

    def test_projected_entity_container_shapes_match_the_native_row_contract(self):
        def read(fields):
            raw = entities.document({'success':1, 'entities':{'Q3':entity('Q3', **fields)}})
            return entities.derived_entity(entities.response_records(raw, ['Q3'], 'full')['Q3'])
        for field, wrong in [('lemmas', ['word']), ('representations', 'form'), ('glosses', True),
                             ('grammaticalFeatures', {'id':'Q3'}), ('senses', 'sense'), ('forms', None)]:
            with self.subTest(field=field):
                with self.assertRaisesRegex(ValueError, field):
                    read({field:wrong})
                # Empty API containers are elided by the maintained projection.
                self.assertNotIn(field, read({field:[]}))
                self.assertNotIn(field, read({field:{}}))

    def test_resolved_term_language_tags_fit_native_provider_without_changing_values(self):
        full = self.data()['Q3']
        for field in ('language', 'source-language'):
            for code in ('pt_BR', 'en ', 'é'):
                with self.subTest(field=field, code=code):
                    term = dict(value='unmodified é', language='en')
                    term[field] = code
                    response = {'labels':{'ar':term}}
                    with self.assertRaisesRegex(ValueError, 'Invalid resolved.*language'):
                        entities.resolved_terms(full, response, 'ar')
        term = {'value':'原文\u0301', 'language':'zh-Hant','source-language':'zh-Hans'}
        result = entities.resolved_terms(full, {'labels':{'ar':term}}, 'ar')
        self.assertEqual(result, {'label':term, 'description':None})

        def wrong_source(result, mode, ids):
            if mode == 'terms' and 'Q3' in ids:
                result['entities']['Q3']['labels']['ar']['source-language'] = 'en_US'
            return result
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'source'
            with self.assertRaisesRegex(ValueError, 'Invalid resolved term source-language'):
                self.capture(root, fetcher=self.fetcher(transform=wrong_source))
            self.assertFalse((root / entities.DIRECTORY / (entities.NAMES[1]+'.manifest.json')).exists())

    def test_full_entity_sitelink_cannot_supply_another_sites_title(self):
        def full(links):
            raw=entities.document(dict(success=1, entities={'Q1':entity('Q1',sitelinks=links)}))
            return entities.response_records(raw,['Q1'],'full')['Q1']
        # Names are data, not identifiers to strip, case-fold or normalize.
        title='\ufeffFiancée e\u0301'
        for link in ({'site':'frwiki','title':title,'badges':[]},{'title':title}):
            self.assertEqual(full({'frwiki':link})['sitelinks']['frwiki'],link)
        for links in ([],{}):
            self.assertEqual(full(links)['sitelinks'],links)
        for links in ({'zhwiki':{'site':'enwiki','title':'A'}},{'zhwiki':{'site':None,'title':'A'}},
                      {'zhwiki':{'site':'zhwiki'}},{'zhwiki':{'title':42}},{'zhwiki':{'title':''}},
                      {'zhwiki':[]},{'':{'title':'A'}}):
            with self.subTest(links=links), self.assertRaisesRegex(ValueError,'Invalid entity sitelink'):
                full(links)

    def test_rehashed_full_response_and_matching_projection_cannot_cross_sitelinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)/'capture'
            links={'zhwiki':{'site':'zhwiki','title':'甲'},'enwiki':{'site':'enwiki','title':'A'}}
            (manifest,_),_=self.capture(root,('Q1',),self.fetcher({'Q1':entity('Q1',sitelinks=links)}))
            folder=root/entities.DIRECTORY
            self.assertEqual(entities.validate_snapshot(folder),manifest)
            row=manifest['requests'][0]
            response=(folder/row['response']).read_bytes()
            original=b'"site": "zhwiki"'
            self.assertEqual(response.count(original),1)
            crossed=response.replace(original,b'"site": "enwiki"')
            receipt=json.loads((folder/row['request']).read_bytes())
            receipt.update(raw_sha256=entities.digest(crossed),raw_bytes=len(crossed))
            self.rebind(folder,row['response'],crossed)
            self.rebind(folder,row['request'],entities.document(receipt))
            name='wikibase-entities.tsv'
            projection=(folder/name).read_bytes()
            self.assertEqual(projection.count(b'"site":"zhwiki"'),1)
            self.rebind(folder,name,projection.replace(b'"site":"zhwiki"',b'"site":"enwiki"'))
            with self.assertRaisesRegex(ValueError,'Invalid entity sitelink for Q1'):
                entities.validate_snapshot(folder)

    def test_unknown_entity_type_invalid_revision_and_oversize_are_rejected(self):
        full = entity('L1')
        for field, value in (('type', 'item'), ('lastrevid', 0), ('modified', 'yesterday')):
            invalid = dict(full, **{field: value})
            with self.subTest(field=field), self.assertRaises(ValueError):
                entities.response_records(entities.document({'success': 1, 'entities': {'L1': invalid}}), ['L1'], 'full')
        with patch.object(entities, 'MAX_ENTITY_BYTES', 16), self.assertRaises(ValueError):
            entities.response_records(entities.document({'success': 1, 'entities': {'L1': full}}), ['L1'], 'full')



    def test_projection_rows_preserve_unicode_member_and_requested_order(self):
        records = {'Q2': {'id': 'Q9', 'label': 'caf\u00e9', 'ordered': {'z': 1, 'a': 2}},
                   'Q3': None, 'Q1': {'id': 'Q1', 'label': '\u6f22'}}
        terms = {'Q1': {'label': {'value': '\u6f22'}}, 'Q2': {'label': None}}
        bodies = (
            'Q1\tE\tQ1\t{"id":"Q1","label":"\u6f22","schemaVersion":2}\n'
            'Q2\tE\tQ9\t{"id":"Q9","label":"caf\u00e9","ordered":{"z":1,"a":2},"schemaVersion":2}\n'
            'Q3\tM\t\t\n',
            'Q1\tE\tQ1\t{"label":{"value":"\u6f22"}}\n'
            'Q2\tE\tQ9\t{"label":null}\n'
            'Q3\tM\t\t\n')
        outputs = entities.render_outputs(records, terms, self.wiki, self.date, 'ar')
        for name, body in zip(entities.NAMES, bodies):
            header = ('# wikidict-' + name + '-v1\n# wiki=arwiktionary\n# date=20261001\n'
                      '# content-language=ar\n# repository=https://www.wikidata.org\n'
                      '# profile=' + entities.PROFILES[name] + '\n')
            expected = (header + body).encode()
            with self.subTest(name=name):
                self.assertEqual(outputs[name + '.tsv'], expected)
                self.assertEqual(entities.projection_identity(io.BytesIO(expected),
                    entities.projection_rows(name, records, terms, self.wiki, self.date, 'ar')),
                    (entities.digest(expected), len(expected)))

    def test_projection_identity_rejects_mismatch_truncation_and_trailing_bytes(self):
        rows = ['header\n', 'caf\u00e9\n', '\u6f22\n']
        raw = ''.join(rows).encode()
        for changed in (raw.replace(b'header', b'Header'), raw[:-1], raw + b'\n'):
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, 'exact offline replay'):
                entities.projection_identity(io.BytesIO(changed), iter(rows))
        with patch.object(entities, 'MAX_OUTPUT_BYTES', len(raw) - 1):
            with self.assertRaisesRegex(ValueError, 'output bound'):
                entities.projection_identity(io.BytesIO(raw), iter(rows))
        with patch.object(entities, 'MAX_OUTPUT_BYTES', len(raw)):
            self.assertEqual(entities.projection_identity(io.BytesIO(raw), iter(rows)), (entities.digest(raw), len(raw)))

    def test_cold_validation_streams_projection_and_checks_manifest_accounting(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            (manifest, _), _ = self.capture(root)
            folder = root / entities.DIRECTORY
            entities._VALIDATED_REPLAY_KEYS.clear()
            with patch.object(entities, 'render_outputs', side_effect=AssertionError('whole projection allocated')):
                self.assertEqual(entities.validate_snapshot(folder), manifest)
            for field, value, message in (('output_sha256', '0' * 64, 'exact offline replay'),
                                          ('output_bytes', manifest['output_bytes'] + 1, 'exact offline replay'),
                                          ('seed_count', manifest['seed_count'] + 1, 'accounting')):
                originals = {}
                for name in entities.NAMES:
                    path = folder / (name + '.manifest.json')
                    originals[path] = path.read_bytes()
                    record = json.loads(originals[path])
                    record[field] = value
                    path.chmod(0o644)
                    path.write_bytes(entities.document(record))
                try:
                    entities._VALIDATED_REPLAY_KEYS.clear()
                    with self.subTest(field=field), self.assertRaisesRegex(ValueError, message):
                        entities.validate_snapshot(folder)
                    self.assertFalse(entities._VALIDATED_REPLAY_KEYS)
                finally:
                    for path, raw in originals.items():
                        path.write_bytes(raw)

    def test_verified_replay_reuses_exact_bytes_but_returns_fresh_manifests(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            self.capture(root)
            folder = root / entities.DIRECTORY
            entities._VALIDATED_REPLAY_KEYS.clear()
            with patch.object(entities, 'replay', wraps=entities.replay) as replay:
                first = entities.validate_snapshot(folder / 'wikibase-entities.tsv', self.wiki, self.date)
                original = copy.deepcopy(first)
                first['artifacts'].clear()
                first['content_language'] = 'caller mutation'
                second = entities.validate_snapshot(folder / 'wikibase-entities.tsv', self.wiki, self.date)
                other = entities.validate_snapshot(folder / 'wikibase-entity-terms.tsv', self.wiki, self.date)
                self.assertEqual(second, original)
                self.assertEqual(other['name'], 'wikibase-entity-terms')
                self.assertEqual(replay.call_count, 1)

    def test_verified_replay_still_reads_and_hashes_every_bound_artifact(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            self.capture(root)
            folder = root / entities.DIRECTORY
            manifest = entities.validate_snapshot(folder)
            raw_path = folder / next(name for name in manifest['artifacts']
                                     if name.endswith('.raw.json') and name.startswith('wikibase-request-'))
            raw_path.chmod(0o644)
            raw_path.write_bytes(raw_path.read_bytes() + b' ')
            with self.assertRaisesRegex(ValueError, 'Changed entity capture artifact'):
                entities.validate_snapshot(folder)

    def test_rebound_raw_response_cannot_reuse_an_older_replay(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            self.capture(root)
            folder = root / entities.DIRECTORY
            manifest = entities.validate_snapshot(folder)
            row = next(row for row in manifest['requests'] if row['mode'] == 'full')
            raw = json.loads((folder / row['response']).read_bytes())
            raw['entities']['L1']['lemmas']['ar']['value'] = 'changed lemma'
            changed = entities.document(raw)
            self.rebind(folder, row['response'], changed)
            request = json.loads((folder / row['request']).read_bytes())
            request.update(raw_sha256=entities.digest(changed), raw_bytes=len(changed))
            self.rebind(folder, row['request'], entities.document(request))
            with patch.object(entities, 'replay', wraps=entities.replay) as replay:
                with self.assertRaisesRegex(ValueError, 'Entity projection differs from exact offline replay'):
                    entities.validate_snapshot(folder)
                self.assertEqual(replay.call_count, 1)

    def test_rebound_projection_and_paired_manifest_cannot_reuse_replay(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            self.capture(root)
            folder = root / entities.DIRECTORY
            entities.validate_snapshot(folder)
            name = 'wikibase-entity-terms.tsv'
            self.rebind(folder, name, (folder / name).read_bytes() + b'forged\t{}\n')
            with self.assertRaisesRegex(ValueError, 'Entity projection differs from exact offline replay'):
                entities.validate_snapshot(folder / 'wikibase-entities.tsv')

    def test_reused_capture_keeps_identity_and_symlink_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            self.capture(root)
            folder = root / entities.DIRECTORY
            manifest = entities.validate_snapshot(folder)
            with self.assertRaisesRegex(ValueError, 'edition/date mismatch'):
                entities.validate_snapshot(folder, 'enwiktionary', self.date)
            raw_path = folder / next(name for name in manifest['artifacts']
                                     if name.endswith('.raw.json') and name.startswith('wikibase-request-'))
            copied = root / 'same-bytes.json'
            copied.write_bytes(raw_path.read_bytes())
            raw_path.chmod(0o644)
            raw_path.unlink()
            raw_path.symlink_to(copied.resolve())
            with self.assertRaisesRegex(ValueError, 'Missing, unsafe or oversized'):
                entities.validate_snapshot(folder)

    def test_verified_replay_respects_changed_entity_bounds(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            self.capture(root)
            folder = root / entities.DIRECTORY
            entities.validate_snapshot(folder)
            for bound in ('MAX_ENTITIES', 'MAX_ENTITY_BYTES'):
                with self.subTest(bound=bound), patch.object(entities, bound, 1):
                    with self.assertRaises(ValueError):
                        entities.validate_snapshot(folder)


    def test_regular_returns_exact_bytes_at_bound_and_with_large_permitted_limit(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'artifact'
            large = bytes(range(256)) * 8192 + b'last bytes'
            for payload, limit in ((b'', 0), (b'abc', 3), (large, len(large)), (b'tiny', entities.MAX_OUTPUT_BYTES)):
                with self.subTest(bytes=len(payload), limit=limit):
                    path.write_bytes(payload)
                    self.assertEqual(entities.regular(path, limit), payload)
            path.write_bytes(b'abcd')
            with self.assertRaisesRegex(ValueError, 'Missing, unsafe or oversized'):
                entities.regular(path, 3)

    def test_regular_rejects_cap_plus_one_growth_after_size_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'artifact';path.write_bytes(b'abc')
            original_open = Path.open
            grew = False
            def open_with_growth(selected, *args, **kwargs):
                nonlocal grew
                if selected == path and args and args[0] == 'rb' and not grew:
                    grew = True
                    with original_open(path, 'ab') as stream:stream.write(b'd')
                return original_open(selected, *args, **kwargs)
            with patch.object(Path, 'open', open_with_growth):
                with self.assertRaisesRegex(ValueError, 'Oversized capture artifact'):
                    entities.regular(path, 3)
            self.assertTrue(grew)
            self.assertEqual(path.read_bytes(), b'abcd')

    def test_new_validator_identity_replays_old_capture_without_rewriting_generator(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            (manifest, _), seeds = self.capture(root)
            output = root / entities.DIRECTORY
            before = {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in output.iterdir()}
            generator = manifest['generator_sha256']
            changed_validator = '0' * 64 if generator != '0' * 64 else '1' * 64
            fetch = Mock(side_effect=AssertionError('No API on validator change'))
            with patch.object(entities, 'PRODUCER_SHA256', changed_validator), patch.object(entities, 'replay', wraps=entities.replay) as replay:
                entities._VALIDATED_REPLAY_KEYS.clear()
                try:
                    self.assertEqual(entities.validate_snapshot(output), manifest)
                    self.assertEqual(entities.capture_snapshot(root, self.wiki, self.date, seeds, fetcher=fetch), (manifest, False))
                    self.assertEqual(replay.call_count, 1)
                    self.assertEqual(manifest['generator_sha256'], generator)
                    self.assertNotEqual(generator, changed_validator)
                finally:entities._VALIDATED_REPLAY_KEYS.clear()
            fetch.assert_not_called()
            self.assertEqual(before, {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in output.iterdir()})

    def test_streamed_inventory_does_not_materialize_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            (manifest, _), _ = self.capture(root)
            folder = root / entities.DIRECTORY
            with patch.object(entities, 'regular', side_effect=AssertionError('inventory materialized an artifact')):
                inventory = entities._ReplayArtifacts(folder, manifest['artifacts'])
            self.assertEqual(set(inventory), set(manifest['artifacts']))
            self.assertEqual(inventory['wikibase-seeds.json'], (folder / 'wikibase-seeds.json').read_bytes())

    def test_cold_and_warm_validation_never_materialize_tsv_and_warm_only_loads_manifests(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            (manifest, _), _ = self.capture(root)
            folder = root / entities.DIRECTORY
            entities._VALIDATED_REPLAY_KEYS.clear()
            original_regular = entities.regular
            phase = 'cold'
            materialized = {'cold': [], 'warm': []}
            def bounded_regular(path, *args, **kwargs):
                name = Path(path).name
                self.assertFalse(name.endswith('.tsv'), 'TSV materialized in ' + phase)
                if phase == 'warm':
                    self.assertIn(name, {key + '.manifest.json' for key in entities.NAMES})
                materialized[phase].append(name)
                return original_regular(path, *args, **kwargs)
            with patch.object(entities, 'regular', bounded_regular), \
                    patch.object(entities, 'render_outputs', side_effect=AssertionError('whole projection materialized')), \
                    patch.object(entities, 'replay', wraps=entities.replay) as replay:
                self.assertEqual(entities.validate_snapshot(folder), manifest)
                self.assertEqual(replay.call_count, 1)
                phase = 'warm'
                self.assertEqual(entities.validate_snapshot(folder), manifest)
                self.assertEqual(replay.call_count, 1)
            self.assertIn('wikibase-request-000001.raw.json', materialized['cold'])
            self.assertEqual(sorted(materialized['warm']), sorted(key + '.manifest.json' for key in entities.NAMES))

    def test_lazy_inventory_unknown_names_are_rejected_before_io(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            (manifest, _), _ = self.capture(root)
            inventory = entities._ReplayArtifacts(root / entities.DIRECTORY, manifest['artifacts'])
            with patch.object(entities, 'regular', side_effect=AssertionError('unknown artifact read')), \
                    patch.object(Path, 'open', side_effect=AssertionError('unknown artifact opened')), \
                    patch.object(Path, 'stat', side_effect=AssertionError('unknown artifact inspected')):
                for name in ('wikibase-absent.raw.json', 'wikibase-absent.tsv', '../outside.json'):
                    with self.subTest(name=name), self.assertRaises(KeyError):
                        inventory[name]
                    with self.subTest(projection=name), self.assertRaises(KeyError):
                        inventory.projection(name, iter(()))

    def test_raw_and_projection_changes_after_inventory_are_rejected(self):
        for name in ('wikibase-request-000001.raw.json', 'wikibase-entities.tsv'):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / 'capture'
                self.capture(root)
                folder = root / entities.DIRECTORY
                entities._VALIDATED_REPLAY_KEYS.clear()
                original_init = entities._ReplayArtifacts.__init__
                changed = []
                def inventory_then_change(instance, selected, artifacts):
                    original_init(instance, selected, artifacts)
                    path = selected / name
                    path.chmod(0o644)
                    with path.open('ab') as stream:
                        stream.write(b' ')
                    changed.append(name)
                with patch.object(entities._ReplayArtifacts, '__init__', inventory_then_change):
                    with self.assertRaisesRegex(ValueError, 'Changed entity capture artifact|exact offline replay'):
                        entities.validate_snapshot(folder)
                self.assertEqual(changed, [name])
                self.assertFalse(entities._VALIDATED_REPLAY_KEYS)

    def test_resealed_malformed_truncated_and_extra_raw_json_still_replays(self):
        for mode in ('duplicate-key', 'malformed', 'truncated', 'extra-json'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / 'capture'
                (manifest, _), _ = self.capture(root)
                folder = root / entities.DIRECTORY
                row = manifest['requests'][0]
                original = (folder / row['response']).read_bytes()
                changed = {
                    'duplicate-key': b'{"success":1,"success":1,"entities":{}}',
                    'malformed': b'{"entities":',
                    'truncated': original[:-2],
                    'extra-json': original + b'{}',
                }[mode]
                self.rebind(folder, row['response'], changed)
                receipt = json.loads((folder / row['request']).read_bytes())
                receipt.update(raw_sha256=entities.digest(changed), raw_bytes=len(changed))
                self.rebind(folder, row['request'], entities.document(receipt))
                entities._VALIDATED_REPLAY_KEYS.clear()
                with patch.object(entities, 'replay', wraps=entities.replay) as replay:
                    with self.assertRaisesRegex(ValueError, 'Duplicate JSON key|Invalid capture JSON'):
                        entities.validate_snapshot(folder)
                    self.assertEqual(replay.call_count, 1)
                self.assertFalse(entities._VALIDATED_REPLAY_KEYS)

    def test_resealed_projection_truncation_and_extra_bytes_are_rejected(self):
        for name in (key + '.tsv' for key in entities.NAMES):
            for mode in ('truncated', 'extra'):
                with self.subTest(name=name, mode=mode), tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / 'capture'
                    self.capture(root)
                    folder = root / entities.DIRECTORY
                    raw = (folder / name).read_bytes()
                    self.rebind(folder, name, raw[:-1] if mode == 'truncated' else raw + b'\n')
                    entities._VALIDATED_REPLAY_KEYS.clear()
                    with self.assertRaisesRegex(ValueError, 'exact offline replay'):
                        entities.validate_snapshot(folder)
                    self.assertFalse(entities._VALIDATED_REPLAY_KEYS)

    def test_replay_retains_payloads_and_streams_only_full_projection_decodes(self):
        with tempfile.TemporaryDirectory() as tmp:
            (manifest, _), _ = self.capture(Path(tmp) / 'capture')
            folder = Path(tmp) / 'capture' / entities.DIRECTORY
            blobs = entities._ReplayArtifacts(folder, manifest['artifacts'])
            records, terms, dependencies = entities.replay(blobs, manifest['requests'], ['L1'], 'ar')
            self.assertEqual(dependencies, entities.dependency_rows(self.data(), ['L1']))
            for requested, record in records.items():
                self.assertIsInstance(record, entities._ReplayEntity)
                self.assertIsInstance(record.payload, bytes)
                self.assertEqual(entities.parse_json(record.payload), self.data()[requested])
                self.assertFalse(hasattr(record, 'claims'))
            class KeyOnlyRecords(dict):
                def items(self):
                    raise AssertionError('bulk decoded item sorting')
            selected = KeyOnlyRecords(records)
            with patch.object(entities._ReplayEntity, 'materialize', side_effect=AssertionError('terms decoded full entity')):
                raw = ''.join(entities.projection_rows(entities.NAMES[1], selected, terms, self.wiki, self.date, 'ar')).encode()
                self.assertEqual(raw, (folder / 'wikibase-entity-terms.tsv').read_bytes())
            reads = []
            original = entities._ReplayEntity.materialize
            def materialize(record):
                reads.append(record.canonical)
                return original(record)
            with patch.object(entities._ReplayEntity, 'materialize', materialize):
                raw = ''.join(entities.projection_rows(entities.NAMES[0], selected, terms, self.wiki, self.date, 'ar')).encode()
                self.assertEqual(raw, (folder / 'wikibase-entities.tsv').read_bytes())
            self.assertEqual(reads, ['L1', 'L2', 'Q3'])

    def test_replay_alias_structural_equality_keeps_numeric_and_member_order_semantics(self):
        with tempfile.TemporaryDirectory() as tmp:
            first = entity('L9')
            first['numeric'] = 1
            second = dict(reversed(list(first.items())))
            second['numeric'] = 1.0
            fetch = self.fetcher({'L1': first, 'L2': second})
            def reordered(url):
                raw, receipt = fetch(url)
                value = json.loads(raw)
                if 'languages=' not in url:
                    value['entities']['L1'] = dict(reversed(list(value['entities']['L1'].items())))
                raw = json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode()
                receipt.update(raw_sha256=entities.digest(raw), raw_bytes=len(raw))
                return raw, receipt
            (manifest, _), _ = self.capture(Path(tmp) / 'capture', ('L1', 'L2'), reordered)
            folder = Path(tmp) / 'capture' / entities.DIRECTORY
            entities._VALIDATED_REPLAY_KEYS.clear()
            self.assertEqual(entities.validate_snapshot(folder), manifest)
            rows = [line.split('\t', 3) for line in (folder / 'wikibase-entities.tsv').read_text().splitlines() if not line.startswith('#')]
            self.assertIs(type(json.loads(rows[0][3])['numeric']), int)
            self.assertIs(type(json.loads(rows[1][3])['numeric']), float)
            self.assertNotEqual(rows[0][3], rows[1][3])

    def test_response_retention_reuses_the_existing_size_checked_encoding(self):
        raw = entities.document(dict(success=1, entities={'L1': self.data()['L1']}))
        calls = []
        original = entities.compact
        def compact(value):
            calls.append(value)
            return original(value)
        with patch.object(entities, 'compact', compact):
            records = entities.response_records(raw, ['L1'], 'full', retain=lambda key, value, payload:
                entities._ReplayEntity(key, value, payload, {'L1'}, 'ar'))
        self.assertEqual(len(calls), 1)
        self.assertEqual(entities.parse_json(records['L1'].payload), self.data()['L1'])


if __name__ == '__main__':
    unittest.main()
