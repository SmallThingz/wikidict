import gzip
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from verify_edition_terminal import PublicationSeeds, check_compact_reading_margins, choose_startup_language, confirm_table_boundaries, copy_indexed_page, copy_members, copy_publication, exercise, library_selection_keys, main, reading_body, reveal_witness, source_witness_visible, visible_body_witness
from verify_reader_ux import CheckFailure, DOWN, ENTER, ReaderPty


def write_intake_control(root, files, **coverage):
    root.mkdir()
    members = {}
    for name, data in [('languages.tsv', b'heading\n'), ('aliases.wikblb', b'intake control')]:
        (root / name).write_bytes(data)
        members[name] = dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
    manifest = dict(status='built', blobs=1, edition=files[0][0], date=files[0][1],
                    build_inputs=dict(files=files), publication_files=members, **coverage)
    raw = json.dumps(manifest).encode()
    (root / 'complete.json').write_bytes(raw)
    return hashlib.sha256(raw).hexdigest()


class EditionTerminalTests(unittest.TestCase):
    def test_wikibase_publication_pair_is_checked_before_reader_staging(self):
        entities, terms = 'wikibase-entities', 'wikibase-entity-terms'
        outputs, manifests, inventories = ('auxiliary_snapshot_sha256', 'auxiliary_capture_sha256',
                                           'auxiliary_capture_artifact_sha256')
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / 'original'
            write_intake_control(root, [['testwiktionary', '20261001', 'dump.xml.bz2', 10, 'a'*40]])
            doc = json.loads((root / 'complete.json').read_text())
            def stage(label, pins):
                doc['build_inputs'] = dict(files=doc['build_inputs']['files'], **pins)
                raw = json.dumps(doc).encode()
                (root / 'complete.json').write_bytes(raw)
                return copy_publication(root, base / label, hashlib.sha256(raw).hexdigest())
            selected = {outputs: {entities:'1'*64, terms:'2'*64}, manifests: {entities:'3'*64, terms:'4'*64},
                        inventories: {entities:'5'*64, terms:'5'*64}}
            doc[outputs] = selected[outputs]
            stage('paired', selected)
            doc[outputs] = {**selected[outputs], terms:'6'*64}
            with self.assertRaisesRegex(CheckFailure, 'Published Wikibase output differs'):
                stage('wrong-outputs', selected)
            self.assertFalse((base / 'wrong-outputs').exists())
            del doc[outputs]
            stage('one-role', {key:{terms:table[terms]} for key, table in selected.items()})
            stage('legacy', {outputs:selected[outputs]})
            for label, key, table in [('different', inventories, {entities:'5'*64, terms:'6'*64}),
                                      ('incomplete', manifests, {entities:'3'*64}),
                                      ('missing-output', outputs, {terms:'2'*64}),
                                      ('invalid', inventories, {entities:None, terms:None})]:
                with self.subTest(label=label):
                    with self.assertRaisesRegex(CheckFailure, 'Wikibase'):
                        stage(label, {**selected, key:table})
                    self.assertFalse((base / label).exists())

    def test_auxiliary_capture_tables_must_describe_the_same_selected_roles(self):
        data = Path(__file__).parent/'testdata'
        selected = json.loads((data/'ab-site-statistics/normal-site-info/site-info.manifest.json').read_bytes())
        foreign = json.loads((data/'dv-site-statistics/site/site-info.manifest.json').read_bytes())
        role, key = 'site-info', 'auxiliary_snapshot_sha256'
        output = selected['output_sha256']
        self.assertNotEqual(output, foreign['output_sha256'])
        captures, artifacts = 'auxiliary_capture_sha256', 'auxiliary_capture_artifact_sha256'
        pins = {key:{role:output, 'namespace-registry':selected['namespace_registry_sha256']},
                captures:{role:'a'*64}, artifacts:{role:'b'*64}}
        rows = [[selected['wiki'],selected['date'],'source.xml.bz2',1,'a'*40]]
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp); root = base/'source'
            write_intake_control(root, rows)
            doc = json.loads((root/'complete.json').read_bytes())
            def stage(label, recipe, published):
                doc['build_inputs'] = dict(files=rows, **recipe)
                doc[key] = published
                raw = json.dumps(doc).encode()
                (root/'complete.json').write_bytes(raw)
                copy_publication(root,base/label,hashlib.sha256(raw).hexdigest())
            # Some hashed inputs have no external capture. They are not missing proofs.
            stage('matched',pins,pins[key])
            stage('old',{key:pins[key]},pins[key])
            for label, recipe, published in [
                    ('crossed',pins,{**pins[key],role:foreign['output_sha256']}),
                    ('legacy-crossed',{key:pins[key]}, {**pins[key],role:foreign['output_sha256']}),
                    ('unselected',{**pins,key:{}},{}),
                    ('missing-manifest',{**pins,captures:{}},pins[key]),
                    ('missing-inventory',{**pins,artifacts:{}},pins[key]),
                    ('invalid-pin',{**pins,artifacts:{role:True}},pins[key]),
                    ('no-table',{key:pins[key],captures:pins[captures]},pins[key])]:
                with self.subTest(label=label):
                    with self.assertRaisesRegex(CheckFailure,'[Aa]uxiliary'):
                        stage(label,recipe,published)
                    self.assertFalse((base/label).exists())

    def test_reader_staging_binds_the_expansion_clock_without_coercion(self):
        capture = Path(__file__).parent/'testdata/ms-february/capture.json'
        epoch = json.loads(capture.read_bytes())['input']['now_unix']
        self.assertEqual(epoch, 1791731560)
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base/'publication'
            write_intake_control(root, [['mswiktionary','20261001','source.xml.bz2',10,'a'*40]])
            manifest = root/'complete.json'
            doc = json.loads(manifest.read_bytes())
            clock = root/'.build-now-unix.json'
            def stage(label, token, published):
                data = token.encode() + b'\n'
                clock.write_bytes(data)
                doc['publication_files'][clock.name] = dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
                if published is None:
                    doc.pop('now_unix', None)  # unset in the Writer's complete.json
                else:
                    doc['now_unix'] = published
                raw = json.dumps(doc).encode()
                manifest.write_bytes(raw)
                copy_publication(root, base/label, hashlib.sha256(raw).hexdigest())
            for index, (token, published) in enumerate([
                    (str(epoch), epoch + 86400), (str(epoch), None), ('null', epoch),
                    ('1', True), ('true', 1), ('1.0', 1), ('0', 0),
                    (str(1<<63), 1<<63), (str(2**53), 2**53+1)]):
                label = 'wrong-'+str(index)
                with self.subTest(token=token, published=published), self.assertRaisesRegex(CheckFailure, '[Bb]uild time'):
                    stage(label, token, published)
                self.assertFalse((base/label).exists())
            for token, published in [('null', None), (str(epoch), epoch), (str(2**63-1), 2**63-1)]:
                stage('ok-'+token, token, published)

    def test_sealed_routing_inputs_reject_a_different_edition_before_staging(self):
        fixtures = Path(__file__).resolve().parents[1] / 'src/encoder/testdata'
        def pins(case):
            return {name: hashlib.sha256((fixtures / case / (name+'.tsv')).read_bytes()).hexdigest()
                    for name in ('interwiki-map', 'namespace-registry')}
        sr, el = pins('sr-ji-mul210'), pins('el-lekani-hash-border')
        self.assertNotEqual(sr['interwiki-map'], el['interwiki-map'])
        self.assertNotEqual(sr['namespace-registry'], el['namespace-registry'])
        inter, aux = 'interwiki_map_sha256', 'auxiliary_snapshot_sha256'
        imap, amap = '.interwiki-map.sha256', '.auxiliary-snapshots.sha256.json'
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / 'publication'
            write_intake_control(root, [['srwiktionary','20261001','source.xml.bz2',10,'a'*40]])
            doc = json.loads((root/'complete.json').read_bytes())
            def stage(label, routing, outer, inner):
                selected = lambda v: {inter:v['interwiki-map'], aux:{'namespace-registry':v['namespace-registry']}}
                doc.update(selected(outer))
                doc['build_inputs'].update(selected(inner))
                for name, data in [(imap,(routing['interwiki-map']+'\n').encode()),
                                   (amap,json.dumps(selected(routing)[aux], indent=2).encode())]:
                    (root/name).write_bytes(data)
                    doc['publication_files'][name] = dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
                raw = json.dumps(doc).encode()
                (root/'complete.json').write_bytes(raw)
                copy_publication(root, base/label, hashlib.sha256(raw).hexdigest())
            stage('matched', sr, sr, sr)
            for field in sr:
                foreign = {**sr, field:el[field]}
                for side, args in [('sidecar',(foreign,sr,sr)), ('manifest',(sr,foreign,sr)), ('inputs',(sr,sr,foreign))]:
                    with self.subTest(field=field, side=side):
                        label = side+'-'+field
                        with self.assertRaisesRegex(CheckFailure, 'routing input'):
                            stage(label, *args)
                        self.assertFalse((base/label).exists())

    def test_source_bound_reader_does_not_accept_foreign_dated_sql_as_a_local_alias(self):
        from download_wiktionaries import JOBS, files_from_status
        fixture = Path(__file__).parent/'testdata/ig-selected-figure-png'
        jobs = json.loads(gzip.decompress((fixture/'dumpstatus.json.gz').read_bytes()))['jobs']
        items = files_from_status('igwiktionary','20261001',JOBS,jobs)
        rows = [[r[k] for k in ('wiki','date','name','size','sha1')] for r in items]
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            def verify(label, filename):
                selected = [[w,d,filename if n.endswith('-image.sql.gz') else n,size,h] for w,d,n,size,h in rows]
                source = base/(label+'-input')
                digest = write_intake_control(source,selected)
                pin = hashlib.sha256(json.dumps(sorted(selected),separators=(',',':')).encode()).hexdigest()
                copy_publication(source,base/label,digest,source_inventory_sha256=pin)
            for label,name in [('real','igwiktionary-20261001-image.sql.gz'),('legacy','archive-image.sql.gz')]:
                verify(label,name)
            with self.assertRaisesRegex(CheckFailure, 'filename differs'):
                verify('foreign','commonswiki-20261001-image.sql.gz')
            self.assertFalse((base/'foreign').exists())

    def test_reader_intake_cannot_ignore_a_present_unlisted_writer_identity_file(self):
        from download_wiktionaries import JOBS
        data=Path(__file__).parent/'testdata'
        jobs=json.loads(gzip.decompress((data/'ig-selected-figure-png/dumpstatus.json.gz').read_bytes()))['jobs']
        rows=[['igwiktionary','20261001',name,info['size'],info['sha1']]
              for job in JOBS for name,info in jobs[job]['files'].items()]
        pin='1603effcd13949f409166e15220dc3c472797a9d24eb2fadb97407def7c11020'
        with tempfile.TemporaryDirectory() as tmp:
            base=Path(tmp); root=base/'generation'
            seal=write_intake_control(root,rows)
            (root/'.dict-cache').mkdir()
            (root/'.dict-cache'/'.build-inputs.json').write_text('cached scratch, not an edition record')
            copy_publication(root,base/'legacy',seal,source_inventory_sha256=pin)
            for name in ('.build-inputs.json','.build-now-unix.json','.auxiliary-snapshots.sha256.json',
                         '.interwiki-map.sha256','.native-tool-roles.json.gz'):
                with self.subTest(name=name):
                    sidecar=root/name;sidecar.write_bytes(b'not declared')
                    with self.assertRaisesRegex(CheckFailure,'Unlisted Writer identity file'):
                        copy_publication(root,base/'omitted',seal,source_inventory_sha256=pin)
                    self.assertFalse((base/'omitted').exists())
                    sidecar.unlink()

    def test_source_bound_reader_requires_matching_compact_role_details(self):
        from edition_publication import _inventory_digest
        envelope, detail = '.build-inputs.json', '.native-tool-roles.json.gz'
        rows = [['testwiktionary', '20261001', 'source.xml.bz2', 10, 'a'*40]]
        pin = _inventory_digest(rows)
        # A controlled compact envelope with a real, locally retained source.
        lua = Path(__file__).parent/'testdata/hsb-figure242/modules/5847.lua'
        source = dict(size=lua.stat().st_size, sha256=hashlib.sha256(lua.read_bytes()).hexdigest())
        role = dict(source=source, source_paths=[lua.name], source_payload_files={lua.name: source})
        decoded = json.dumps({'compiler':role}).encode()
        encoded = gzip.compress(decoded, mtime=0)
        def descriptor(data):
            return dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
        ref = dict(version=1, member=detail, **descriptor(encoded), decoded_size=len(decoded),
                   decoded_sha256=hashlib.sha256(decoded).hexdigest())
        summary = {'compiler':dict(source=source)}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp); root = base/'edition'
            write_intake_control(root,rows)
            doc = json.loads((root/'complete.json').read_bytes())
            def stage(label, reference=ref, compact=summary, *, member=True, saved=True, content=encoded):
                files = doc['publication_files']
                inputs = doc['build_inputs'] = dict(files=rows, native_tool_roles=compact)
                if reference is not None:
                    inputs['native_tool_roles_details'] = reference
                for name, data in ((envelope,json.dumps(inputs).encode() if saved else None),
                                   (detail,content if member else None)):
                    if data is None:
                        files.pop(name,None); (root/name).unlink(missing_ok=True)
                    else:
                        files[name] = descriptor(data); (root/name).write_bytes(data)
                raw = json.dumps(doc).encode()
                (root/'complete.json').write_bytes(raw)
                copy_publication(root,base/label,descriptor(raw)['sha256'],source_inventory_sha256=pin)
            for label, kwargs in [
                    ('wrong-summary',dict(compact={'compiler':dict(source={**source,'size':True})})),
                    ('no-reference',dict(reference=None)), ('no-detail',dict(member=False)),
                    ('no-envelope',dict(saved=False)), ('crossed',dict(content=gzip.compress(b'{}',mtime=0))),
                    ('wrong-decoded',dict(reference={**ref,'decoded_sha256':'0'*64})),
                    ('wrong-length',dict(reference={**ref,'decoded_size':len(decoded)-1})),
                    ('wrong-version',dict(reference={**ref,'version':True}))]:
                with self.subTest(label=label):
                    with self.assertRaisesRegex(CheckFailure,'[Nn]ative role detail'):
                        stage(label,**kwargs)
                    self.assertFalse((base/label).exists())
            stage('compact')
            stage('inline',reference=None,member=False,compact={'compiler':role})

    def test_source_bound_reader_rejects_a_different_execution_recipe(self):
        from download_wiktionaries import JOBS
        data=Path(__file__).parent/'testdata'
        jobs=json.loads(gzip.decompress((data/'ig-selected-figure-png/dumpstatus.json.gz').read_bytes()))['jobs']
        rows=[['igwiktionary','20261001',name,info['size'],info['sha1']]
              for job in JOBS for name,info in jobs[job]['files'].items()]
        pin='1603effcd13949f409166e15220dc3c472797a9d24eb2fadb97407def7c11020'
        recipe=dict(expansion_timeout_ms=1000,shard_pages=64,python_tooling={'mtime_ns':2**53,'ordered':['a','b']})
        with tempfile.TemporaryDirectory() as tmp:
            base=Path(tmp);root=base/'edition';name='.build-inputs.json'
            write_intake_control(root,rows)
            manifest=json.loads((root/'complete.json').read_bytes())
            manifest['build_inputs'].update(recipe)
            def stage(label,options):
                raw=json.dumps({'files':rows[::-1],**options}).encode()
                (root/name).write_bytes(raw)
                manifest['publication_files'][name]=dict(size=len(raw),sha256=hashlib.sha256(raw).hexdigest())
                body=json.dumps(manifest).encode()
                (root/'complete.json').write_bytes(body)
                copy_publication(root,base/label,hashlib.sha256(body).hexdigest(),source_inventory_sha256=pin)
            stage('valid',recipe)
            for label,options in [('timeout',dict(recipe,expansion_timeout_ms=2000)),
                    ('omitted',{k:v for k,v in recipe.items() if k!='shard_pages'}),
                    ('extra',dict(recipe,retained_runtime_source=None)),
                    ('role-order',dict(recipe,python_tooling={'mtime_ns':2**53,'ordered':['b','a']})),
                    ('stamp',dict(recipe,python_tooling={'mtime_ns':2**53+1,'ordered':['a','b']})),
                    ('float',dict(recipe,shard_pages=64.0)),
                    ('boolean',dict(recipe,shard_pages=True))]:
                with self.subTest(label=label),self.assertRaisesRegex(CheckFailure,'execution recipe'):
                    stage(label,options)
                self.assertFalse((base/label).exists())

    def test_saved_routing_envelope_cannot_swap_the_manx_namespace_registry_or_interwiki_map(self):
        from download_wiktionaries import JOBS
        data = Path(__file__).parent/'testdata'
        digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
        jobs = json.loads(gzip.decompress((data/'gv-current-figure/dumpstatus.json.gz').read_bytes()))['jobs']
        rows = [['gvwiktionary','20261001',name,info['size'],info['sha1']]
                for job in JOBS for name,info in jobs[job]['files'].items()]
        pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0'
        ns = digest(data/'gv-current-figure/namespace-registry.tsv')
        lang = digest(data/'gv-bitw/language-registry.tsv')
        interwiki = digest(data/'gv-regional-plurals/interwiki-map.tsv')
        routing = dict(interwiki_map_sha256=interwiki,
                       auxiliary_snapshot_sha256={'namespace-registry':ns, 'language-registry':lang})
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base/'selected'
            write_intake_control(root,rows)
            doc = json.loads((root/'complete.json').read_bytes())
            def stage(label, published, stored):
                key = '.build-inputs.json'
                raw = json.dumps(dict(files=rows,**stored)).encode()
                (root/key).write_bytes(raw)
                doc['publication_files'][key] = dict(size=len(raw),sha256=hashlib.sha256(raw).hexdigest())
                doc['build_inputs'] = dict(files=rows,**published)
                manifest = json.dumps(doc).encode()
                (root/'complete.json').write_bytes(manifest)
                copy_publication(root,base/label,hashlib.sha256(manifest).hexdigest(),source_inventory_sha256=pin)
            stage('matching',routing,routing)
            stage('without-map',dict(interwiki_map_sha256=None),dict(interwiki_map_sha256=None))
            crossed = dict(routing,auxiliary_snapshot_sha256={'language-registry':lang,
                    'namespace-registry':digest(data/'ig-current-figure-defaults/namespace-registry.tsv')})
            other_map = digest(data.parent.parent/'src/encoder/testdata/el-lekani-hash-border/interwiki-map.tsv')
            for label, stored in [('other-registry',crossed),('other-map',dict(routing,interwiki_map_sha256=other_map)),
                                  ('lost-role',dict(routing,auxiliary_snapshot_sha256={'namespace-registry':ns})),
                                  ('missing-pins',{})]:
                with self.subTest(label=label), self.assertRaisesRegex(CheckFailure,'routing input'):
                    stage(label,routing,stored)
                self.assertFalse((base/label).exists())

            for n, invalid in enumerate([{'interwiki_map_sha256':0}, {'auxiliary_snapshot_sha256':[]},
                                         {'auxiliary_snapshot_sha256':{'namespace-registry':'not a digest'}}]):
                with self.subTest(invalid=invalid), self.assertRaisesRegex(CheckFailure,'routing input'):
                    stage('invalid-'+str(n),invalid,invalid)
            with self.assertRaisesRegex(CheckFailure,'routing input'):
                stage('absent-is-not-null',{},dict(interwiki_map_sha256=None))

    def test_source_bound_reader_rejects_resealed_build_envelope_with_other_sql_inputs(self):
        from download_wiktionaries import JOBS
        archive = Path(__file__).parent/'testdata/gv-current-figure/dumpstatus.json.gz'
        jobs = json.loads(gzip.decompress(archive.read_bytes()))['jobs']
        rows = [['gvwiktionary','20261001',name,info['size'],info['sha1']]
                for job in JOBS for name,info in jobs[job]['files'].items()]
        pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0'
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base/'source'
            write_intake_control(root,rows)
            doc = json.loads((root/'complete.json').read_bytes())
            name = '.build-inputs.json'
            identity = dict(source='1'*64, zig_sha256='2'*64)
            doc['build_inputs'].update(identity)
            def stage(label, stored, **changes):
                raw = json.dumps({**identity,'files':stored,**changes},sort_keys=True).encode()
                (root/name).write_bytes(raw)
                doc['publication_files'][name] = dict(size=len(raw),sha256=hashlib.sha256(raw).hexdigest())
                manifest = json.dumps(doc).encode()
                (root/'complete.json').write_bytes(manifest)
                copy_publication(root,base/label,hashlib.sha256(manifest).hexdigest(),source_inventory_sha256=pin)
            stage('reordered',rows[::-1])
            prop = next(row for row in rows if row[2].endswith('-page_props.sql.gz'))
            for label, altered in [('different-sql', [r if r is not prop else [*r[:4],'f'*40] for r in rows]),
                                   ('missing-sql',[r for r in rows if r is not prop])]:
                with self.subTest(label=label):
                    with self.assertRaisesRegex(CheckFailure, 'source inventory'):
                        stage(label,altered)
                    self.assertFalse((base/label).exists())

            for field in identity:
                with self.subTest(field=field):
                    with self.assertRaisesRegex(CheckFailure, 'compiler identity'):
                        stage('different-'+field, rows, **{field:'f'*64})
                    self.assertFalse((base/('different-'+field)).exists())

    def test_batch_rejects_other_source_inventory_before_staging_the_pinned_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / 'edition'
            files = [['testwiktionary', '20261001', 'dump.xml.bz2', 10, 'a' * 40]]
            pin = hashlib.sha256(json.dumps(files, separators=(',', ':')).encode()).hexdigest()
            digest = write_intake_control(root, files)
            cases = base / 'cases.tsv'
            cases.write_text('output_directory\towner_heading\texact_title\tvisible_definition_witness\tselected_complete_sha256\tsource_inventory_sha256\n'
                             + ''.join(f'{root}\tOwner\tTitle\tWitness\t{digest}\t{source}\n' for source in ('0' * 64, pin)))
            reader = Mock(side_effect=CheckFailure('Reached the Reader boundary'))
            with patch('verify_edition_terminal.copy_members', wraps=copy_members) as stage, \
                 patch('verify_edition_terminal.screen_projection', return_value=(None, reader)):
                self.assertEqual(main(['--binary', __file__, '--cases', str(cases), '--report', str(base / 'reports')]), 1)
            stage.assert_called_once()
            reader.assert_called_once()
            ledger = next((base / 'reports').glob('*/results.jsonl'))
            first, second = [json.loads(Path(json.loads(line)['report']).read_text()) for line in ledger.read_text().splitlines()]
            self.assertIn('differs from discovery', first['error'])
            self.assertNotIn('source_inventory_sha256', first)
            self.assertEqual((second['error'], second['complete_sha256'], second['source_inventory_sha256']),
                             ('Reached the Reader boundary', digest, pin))

    def test_terminal_rejects_short_generation_with_actual_manx_discovery_inventory(self):
        from download_wiktionaries import JOBS
        fixture = Path(__file__).parent / 'testdata/gv-current-figure/dumpstatus.json.gz'
        jobs = json.loads(gzip.decompress(fixture.read_bytes()))['jobs']
        files = [['gvwiktionary', '20261001', name, info['size'], info['sha1']]
                 for job in JOBS for name, info in jobs[job]['files'].items()]
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / 'edition'
            write_intake_control(root, files, input_pages=1559)
            reader = Mock()
            with patch('verify_edition_terminal.copy_members') as stage, \
                 patch('verify_edition_terminal.screen_projection', return_value=(None, reader)):
                self.assertEqual(main(['--binary', __file__, '--root', str(root), '--language', 'Welsh', '--entry', 'car',
                                       '--witness', 'control', '--source-inventory-sha256',
                                       'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0',
                                       '--report', str(base / 'reports')]), 1)
            stage.assert_not_called()
            reader.assert_not_called()
            report = json.loads(next((base / 'reports').glob('*/result.json')).read_text())
            self.assertIn('expected 1560, got 1559', report['error'])
            self.assertNotIn('source_inventory_sha256', report)

    def test_empty_search_waits_for_scan_completion_before_inspecting_message(self):
        reader = Mock()
        reader.query.return_value = 'wikidict-no-match-5400b4b7'
        reader.page_is.return_value = True
        reader.screen.display = ['', 'search / 74011 words / 0/0', '  Searching... 5%  /  0 matches']
        def check_frames(keys, predicate, label):
            self.assertFalse(predicate())
            reader.screen.display[2] = ''
            self.assertTrue(predicate())
            raise CheckFailure('observed completed scan')
        reader.action.side_effect = check_frames
        with self.assertRaisesRegex(CheckFailure, 'observed completed scan'):
            exercise(reader, 'inglise', 'Albania', 'Helifail (Ameerika)', None, [])

    def test_empty_state_defects_allow_entry_navigation_to_be_checked(self):
        for messages in (0, 2):
            with self.subTest(messages=messages):
                reader = Mock()
                reader.text.return_value = 'No matching words.\n' * messages
                reader.header.return_value = ('search', 1, 0, 0)
                reader.screen.display = ['', 'search / 1 words / 0/0']
                reader.action.side_effect = [None, CheckFailure('entry navigation failed')]
                findings = []
                with self.assertRaisesRegex(CheckFailure, 'entry navigation failed'):
                    exercise(reader, 'japonais', '薬指', 'Annulaire', None, findings)
                self.assertEqual(findings, [f'Expected one empty-search message, found {messages}',
                                            "Expected word count label '1 word', found '1 words'"])
                reader.snapshot.assert_called_once_with('empty')
                self.assertEqual(reader.action.call_args.args[-1], 'recovered search')

    def test_transcript_compression_preserves_control_bytes_and_original_format(self):
        with tempfile.TemporaryDirectory() as tmp:
            reader = ReaderPty.__new__(ReaderPty)
            reader.output = Path(tmp)
            reader.raw = bytearray(b'\x1b[?1049h\x1b[2J\xff\x00' + 'ᑐᖁᓂᖅ'.encode() + b'\x1b[?1049l')
            plain = reader.write_transcript()
            self.assertEqual(plain.name, 'terminal.ansi')
            reader.compress_transcript = True
            compressed = reader.write_transcript()
            self.assertEqual(compressed.name, 'terminal.ansi.gz')
            self.assertEqual(gzip.decompress(compressed.read_bytes()), plain.read_bytes())
            self.assertEqual(plain.read_bytes(), reader.raw)

    def test_source_witness_requires_the_rendered_directional_mark(self):
        self.assertEqual(visible_body_witness('ᓄᖅᑲᖓᔪᑦ\u200e'), r'ᓄᖅᑲᖓᔪᑦ\u{200e}')
        self.assertEqual(visible_body_witness(' A\tB\nC\u2028D\u200dE '), 'A B C\\u{2028}D\u200dE')

    def test_indexed_page_uses_the_successful_writer_selection_and_only_reader_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            case = parent / 'page-0000'
            source = case / 'data'
            (source / 'languages').mkdir(parents=True)
            (source / 'languages.tsv').write_text('heading\nEnglish\n')
            blob = source / 'languages' / ('a' * 64 + '.wikblb')
            blob.write_bytes(b'original page')
            (source / '.dict-cache').mkdir()
            (source / '.dict-cache' / 'borrowed').write_text('do not copy')
            coverage = source / 'page-coverage.json'
            coverage.write_text(json.dumps(dict(version=1, start_page=12, index_byte_offset=831, pages_seen=1, requested_limit=1)))
            receipt = case / 'ordinary-output-result.json'
            page = dict(schema='wikidict.ordinary-indexed-output.v1', name=case.name, ordinal=12, index_byte_offset=831,
                        complete=True, error_name=None, index_row_sha256='f' * 64)
            receipt.write_text(json.dumps(page))
            work = parent / 'work'
            result = copy_indexed_page(case, work)
            self.assertEqual(set(result['reader_files']), {'languages.tsv', 'languages/' + blob.name})
            self.assertEqual(result['reader_files']['languages/' + blob.name]['sha256'], hashlib.sha256(blob.read_bytes()).hexdigest())
            self.assertFalse((work / 'complete.json').exists())
            self.assertFalse((work / '.dict-cache').exists())
            for changed in [dict(complete=False), dict(error_name='UncompiledPresentation'), dict(ordinal=13), dict(index_byte_offset=17)]:
                with self.subTest(changed=changed):
                    receipt.write_text(json.dumps(page | changed))
                    with self.assertRaises(CheckFailure):
                        copy_indexed_page(case, parent / 'refused')
                    self.assertFalse((parent / 'refused').exists())
            receipt.write_text(json.dumps(page))
            blob.unlink()
            blob.symlink_to(receipt)
            with self.assertRaisesRegex(CheckFailure, 'Invalid file'):
                copy_indexed_page(case, parent / 'bad-member')

    def test_terminal_reader_checks_claimed_edition_coverage_before_staging(self):
        class ReachedStaging(Exception):
            pass

        with tempfile.TemporaryDirectory() as tmp:
            source, destination = Path(tmp) / 'edition', Path(tmp) / 'stage'
            source.mkdir()
            catalog = b'heading\n'
            (source / 'languages.tsv').write_bytes(catalog)
            page = dict(version=1, start_page=0, requested_limit=None, index_byte_offset=0,
                        expected_input_pages=2, pages_seen=2,
                        page_index_identity=dict(device_major=0, device_minor=1, inode=2, size=40, mtime_ns=1))
            counts = dict(input_rows=2, compile_only_rows=2, source_unavailable_rows=0, dispatched_rows=0,
                          expanded_pages=0, fallback_pages=0, duplicate_rows=0)
            template = dict(id=10, name='Template', kind=None, **counts)
            def admit(pages, rows, totals, extra=None):
                files = {'languages.tsv':dict(size=len(catalog),sha256=hashlib.sha256(catalog).hexdigest())}
                for name, obj in {'page-coverage.json':pages, 'namespace-coverage.json':dict(version=1,namespaces=rows),
                                  **(extra or {})}.items():
                    raw = json.dumps(obj).encode()
                    (source / name).write_bytes(raw)
                    files[name] = dict(size=len(raw), sha256=hashlib.sha256(raw).hexdigest())
                manifest = json.dumps(dict(status='empty', blobs=0, edition='testwiktionary', date='20261001',
                    input_pages=2, page_coverage_report='page-coverage.json', namespace_coverage_report='namespace-coverage.json',
                    namespace_coverage_totals=totals, publication_files=files)).encode()
                (source / 'complete.json').write_bytes(manifest)
                copy_publication(source, destination, hashlib.sha256(manifest).hexdigest(), expected_status='empty', reader_stage=True)

            with patch('verify_edition_terminal.copy_members', side_effect=ReachedStaging) as stage:
                with self.assertRaises(ReachedStaging):
                    admit(page, [template], counts)
                stage.assert_called_once()
                stage.reset_mock()
                for pages, rows, totals, extra, error in [
                    (dict(page, start_page=1, requested_limit=1), [template], counts, None, 'Page selection mismatch'),
                    (dict(page, pages_seen=1), [template], counts, None, 'Incomplete page coverage'),
                    (page, [dict(template, compile_only_rows=1)], counts, None, 'Incomplete namespace coverage'),
                    (page, [template], dict(counts, input_rows=3), None, 'Namespace totals differ'),
                    (page, [template], counts, {'reviewed-nonlexical.json':{}}, 'Unexpected reviewed publication'),
                ]:
                    with self.subTest(error=error), self.assertRaisesRegex(CheckFailure, error):
                        admit(pages, rows, totals, extra)
                stage.assert_not_called()
            self.assertFalse(destination.exists())

    def test_marked_terminal_publication_is_rejected_before_staging(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / 'edition'
            source.mkdir()
            catalog = b'heading\n'
            (source / 'languages.tsv').write_bytes(catalog)
            manifest = json.dumps({'status': 'empty', 'publication_files': {'languages.tsv': {
                'size': len(catalog), 'sha256': hashlib.sha256(catalog).hexdigest()}}}).encode()
            (source / 'complete.json').write_bytes(manifest)
            (source / '.incomplete').symlink_to('absent')
            destination = Path(tmp) / 'stage'
            with patch('verify_edition_terminal.copy_members') as stage:
                with self.assertRaisesRegex(CheckFailure, 'Unfinished publication'):
                    copy_publication(source, destination, hashlib.sha256(manifest).hexdigest(), expected_status='empty')
                stage.assert_not_called()
            self.assertFalse(destination.exists())

    def test_terminal_marker_appearing_during_verification_withholds_completion(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / 'edition'
            destination = Path(tmp) / 'stage'
            source.mkdir()
            destination.mkdir()
            catalog = b'heading\n'
            (source / 'languages.tsv').write_bytes(catalog)
            manifest = json.dumps({'status': 'empty', 'publication_files': {'languages.tsv': {
                'size': len(catalog), 'sha256': hashlib.sha256(catalog).hexdigest()}}}).encode()
            (source / 'complete.json').write_bytes(manifest)
            marker = source / '.incomplete'
            # Introduce the writer's marker between the two boundary checks.
            with patch('verify_edition_terminal.copy_members', side_effect=lambda *a, **kw: marker.touch()) as members:
                with self.assertRaisesRegex(CheckFailure, 'Unfinished publication'):
                    copy_publication(source, destination, hashlib.sha256(manifest).hexdigest(), expected_status='empty')
                members.assert_called_once()
            self.assertFalse((destination / 'complete.json').exists())

    def test_terminal_withholds_completion_if_an_alternate_appears_during_verification(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / 'edition'
            destination = Path(tmp) / 'stage'
            source.mkdir()
            destination.mkdir()
            files = {}
            for name, data in [('languages.tsv', b'heading\n'), ('aliases.wikblb', b'fixture')]:
                (source / name).write_bytes(data)
                files[name] = dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
            raw = json.dumps(dict(status='built', blobs=1, publication_files=files)).encode()
            (source / 'complete.json').write_bytes(raw)
            alternate = source / 'aliases.wikblb.xz'
            with patch('verify_edition_terminal.copy_members', side_effect=lambda *a, **kw: alternate.touch()) as stage:
                with self.assertRaisesRegex(CheckFailure, 'Unlisted dictionary representation'):
                    copy_publication(source, destination, hashlib.sha256(raw).hexdigest())
                stage.assert_called_once()
            self.assertFalse((destination / 'complete.json').exists())

    def test_terminal_refuses_unfinished_compression_before_or_during_copy(self):
        for declared, during_copy, name in [
                (False, False, 'fallback-pages.jsonl.gz.part'),
                (False, True, 'languages/candidate.wikblb.xz.part'),
                (True, False, 'languages/candidate.wikblb.xz.part')]:
            with self.subTest(name=name, declared=declared, during_copy=during_copy), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / 'edition'
                (root / 'languages').mkdir(parents=True)
                destination = Path(tmp) / 'stage'
                destination.mkdir()
                catalog = b'heading\n'
                (root / 'languages.tsv').write_bytes(catalog)
                files = {'languages.tsv': dict(size=len(catalog), sha256=hashlib.sha256(catalog).hexdigest())}
                partial = root / name
                payload = b'unfinished'
                if declared:
                    files[name] = dict(size=len(payload), sha256=hashlib.sha256(payload).hexdigest())
                raw = json.dumps(dict(status='empty', blobs=0, publication_files=files)).encode()
                (root / 'complete.json').write_bytes(raw)
                if not during_copy:
                    partial.write_bytes(payload)
                with patch('verify_edition_terminal.copy_members', side_effect=lambda *a, **kw: partial.write_bytes(payload)) as stage:
                    with self.assertRaisesRegex(CheckFailure, 'Unfinished publication compression'):
                        copy_publication(root, destination, hashlib.sha256(raw).hexdigest(), expected_status='empty')
                    self.assertEqual(stage.call_count, int(during_copy))
                self.assertFalse((destination / 'complete.json').exists())
                self.assertEqual(partial.read_bytes(), payload)

    def test_terminal_requires_a_regular_manifest_before_staging(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            raw = json.dumps(dict(status='empty', publication_files={})).encode()
            (root / 'selected-manifest').write_bytes(raw)
            (root / 'complete.json').symlink_to('selected-manifest')
            destination = Path(tmp) / 'stage'
            with patch('verify_edition_terminal.copy_members') as stage:
                with self.assertRaisesRegex(CheckFailure, 'Expected regular publication file: complete.json'):
                    copy_publication(root, destination, hashlib.sha256(raw).hexdigest(), expected_status='empty')
                stage.assert_not_called()
            self.assertFalse(destination.exists())

    def test_legacy_empty_manifest_cannot_stage_a_declared_dictionary_member(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            member = root / 'aliases.wikblb'
            member.touch()
            files = {member.name: {'size': 0, 'sha256': hashlib.sha256(b'').hexdigest()}}
            raw = json.dumps(dict(status='empty', publication_files=files)).encode()
            (root / 'complete.json').write_bytes(raw)
            destination = Path(tmp) / 'stage'
            with patch('verify_edition_terminal.copy_members') as stage:
                with self.assertRaisesRegex(CheckFailure, 'Empty publication declares a dictionary member'):
                    copy_publication(root, destination, hashlib.sha256(raw).hexdigest(), expected_status='empty')
                stage.assert_not_called()
            self.assertFalse(destination.exists())

    def test_whole_edition_cannot_opt_out_of_member_digest_verification(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            source = parent / 'edition'
            source.mkdir()
            (source / 'languages.tsv').write_text('heading\nEnglish\n')
            (source / 'complete.json').write_text(json.dumps({'status': 'built', 'publication_files': {'languages.tsv': None}}))
            with self.assertRaisesRegex(CheckFailure, 'size and digest'):
                copy_publication(source, parent / 'stage')
            self.assertFalse((parent / 'stage').exists())

    def test_library_route_uses_only_keys_offered_by_the_rendered_chooser(self):
        names = [f'Heading {i}' for i in range(138)]
        display = [''] * 30
        display[5:25] = names[:20]
        display[-2] = 'PgUp/PgDn page  Home/End'
        self.assertEqual(library_selection_keys(display, names, names[137]), b'\x1b[F' + ENTER)
        self.assertEqual(library_selection_keys(display, names, names[40]), b'\x1b[H' + b'\x1b[6~' * 2 + ENTER)
        self.assertEqual(library_selection_keys(display, names, names[117]), b'\x1b[F\x1b[5~' + ENTER)
        display[5] = 'truncated…'
        self.assertEqual(library_selection_keys(display, names, names[2]), b'\x1b[H' + DOWN * 2 + ENTER)
        display[-2] = 'Use arrows'
        self.assertEqual(library_selection_keys(display, names, names[2]), DOWN * 2 + ENTER)

    def test_chooser_rejects_an_oversized_catalog_before_sending_a_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            root,reader = Path(tmp),Mock()
            with (root/'languages.tsv').open('wb') as catalog:
                catalog.truncate(16 * 1024 * 1024 + 1)
            with self.assertRaisesRegex(CheckFailure,'language catalog'):
                choose_startup_language(reader,root,'A')
            self.assertEqual(reader.mock_calls,[])

    def test_implicit_startup_selects_the_requested_catalog_heading(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            catalog = root / 'languages.tsv'
            catalog.write_text('heading\nAymar aru\nUnclassified\nruso\n')
            reader = Mock()
            reader.screen.display = ['', 'Library']
            reader.text.return_value = 'Installed dictionaries'
            reader.wait.side_effect = lambda ready, label: self.assertTrue(ready(), label)

            def choose(keys, ready, label):
                self.assertEqual(keys, DOWN * 2 + ENTER)
                reader.screen.display = ['  dict.     ruso / language', '']
                reader.page_is.return_value = True
                self.assertTrue(ready(), label)

            reader.action.side_effect = choose
            choose_startup_language(reader, root, 'ruso')
            reader.action.assert_called_once()
            reader.snapshot.assert_called_once_with('language-chooser')
            with self.assertRaisesRegex(CheckFailure, 'missing from the catalog'):
                choose_startup_language(reader, root, 'English')

    def test_terminal_chooser_keeps_non_lf_separators_in_one_catalog_heading(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            heading = '\ufeffPol\u2028A\rB'
            (root / 'languages.tsv').write_bytes(('heading\n' + heading + '\n').encode())
            reader = Mock()
            reader.screen.display = [' ' * 12 + heading + ' / language']
            reader.page_is.return_value = True
            reader.wait.side_effect = lambda ready, label: self.assertTrue(ready(), label)
            choose_startup_language(reader, root, heading)
            reader.action.assert_not_called()
            with self.assertRaisesRegex(CheckFailure, 'missing from the catalog'):
                choose_startup_language(reader, root, 'B')

    def test_batch_preserves_stale_generation_failure_and_runs_next_case(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            source = parent / 'published'
            source.mkdir()
            catalog = b'heading\nOwner\n'
            (source / 'languages.tsv').write_bytes(catalog)
            manifest = json.dumps({'status': 'built', 'publication_files': {'languages.tsv': {
                'size': len(catalog), 'sha256': hashlib.sha256(catalog).hexdigest()}}}).encode()
            (source / 'complete.json').write_bytes(manifest)
            digest = hashlib.sha256(manifest).hexdigest()
            binary = parent / 'reader'
            binary.write_bytes(b'test double')
            selections = parent / 'entries.tsv'
            selections.write_text('output_directory\towner_heading\texact_title\tvisible_definition_witness\tselected_complete_sha256\tredirect_target\n'
                                  f'{source}\tOwner\tA\tFirst\t{"0" * 64}\t\n'
                                  f'{source}\tOwner\tB\tSecond\t{digest}\tDestination\n')
            factory = Mock(return_value=Mock(checks=['checked'], snapshots=[]))
            with patch('verify_edition_terminal.screen_projection', return_value=(None, factory)), \
                    patch('verify_edition_terminal.exercise') as exercise:
                self.assertEqual(main(['--binary', str(binary), '--cases', str(selections),
                                       '--report', str(parent / 'reports')]), 1)
            exercise.assert_called_once_with(factory.return_value, 'Owner', 'B', 'Second', 'Destination', [])
            self.assertEqual(factory.call_args.kwargs['kind'], 'language')
            ledger = next((parent / 'reports').glob('*/results.jsonl'))
            first, second = [json.loads(line) for line in ledger.read_text().splitlines()]
            self.assertEqual([first['passed'], second['passed']], [False, True])
            self.assertIn('manifest has changed', json.loads(Path(first['report']).read_text())['error'])
            self.assertEqual(json.loads(Path(second['report']).read_text())['complete_sha256'], digest)

    def test_failed_native_review_closes_reader_and_preserves_publication(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            source = parent / 'source'
            source.mkdir()
            data = b'heading\nOwner\n'
            (source / 'languages.tsv').write_bytes(data)
            (source / 'complete.json').write_text(json.dumps({'status': 'built', 'publication_files': {
                'languages.tsv': {'size': len(data), 'sha256': hashlib.sha256(data).hexdigest()}}}))
            before = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in source.iterdir()}
            binary = parent / 'reader'
            binary.write_bytes(b'not executed')
            events = []

            class FailedReader:
                def __init__(self, binary, root, width, rows, output, timeout, budget_end, projection, **kwargs):
                    self.screen = SimpleNamespace(close=lambda: events.append('projection closed'))
                    self.checks, self.snapshots = ['original check'], []
                    self.private_root = root
                    (root / 'languages.tsv').write_bytes(b'private state changed')
                    self.width, self.rows, self.timeout = width, rows, timeout

                def wait(self, predicate, label):
                    events.append((self.timeout, label))

                def snapshot(self, label):
                    events.append(label)

                def close(self):
                    events.append('reader closed')

            def fail(reader, language, entry, witness, redirect_target, findings):
                self.assertIsNone(redirect_target)
                findings.append('empty-search label repeated')
                self.assertEqual((reader.width, reader.rows, reader.timeout), (90, 30, 5))
                self.assertNotEqual(reader.private_root, source)
                raise CheckFailure('body witness missing')

            with patch('verify_edition_terminal.screen_projection', return_value=(None, FailedReader)), \
                    patch('verify_edition_terminal.exercise', side_effect=fail):
                result = main(['--binary', str(binary), '--root', str(source), '--language', 'Owner',
                               '--entry', 'Title', '--witness', 'body', '--report', str(parent / 'reports'),
                               '--screen-projection', 'libvterm'])
            self.assertEqual(result, 1)
            self.assertEqual(events, [(45, 'opened edition'), 'failure-before-close', 'reader closed', 'projection closed'])
            report = json.loads(next((parent / 'reports').glob('*/result.json')).read_text())
            self.assertFalse(report['passed'])
            self.assertEqual(report['errors'], ['empty-search label repeated', 'body witness missing'])
            self.assertEqual(report['error'], '\n'.join(report['errors']))
            self.assertEqual(report['checks'], ['original check'])
            self.assertEqual(before, {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in source.iterdir()})

    def test_supplemental_row_uses_the_collection_without_a_language_owner(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            root = parent / 'edition'
            root.mkdir()
            binary = parent / 'reader'
            binary.write_bytes(b'test double')
            cases = parent / 'cases.tsv'
            cases.write_text('output_directory\towner_heading\texact_title\tvisible_definition_witness\tselected_complete_sha256\tkind\n'
                             f'{root}\t\tAppendix\tBody\t{"a" * 64}\tsupplemental\n')
            factory = Mock(return_value=Mock(checks=[], snapshots=[]))
            with patch('verify_edition_terminal.copy_publication', return_value='a' * 64), \
                    patch('verify_edition_terminal.screen_projection', return_value=(None, factory)), \
                    patch('verify_edition_terminal.exercise') as exercise:
                self.assertEqual(main(['--binary', str(binary), '--cases', str(cases), '--report', str(parent / 'out')]), 0)
            self.assertEqual(factory.call_args.kwargs, {'language': None, 'kind': 'supplemental'})
            exercise.assert_called_once_with(factory.return_value, 'supplemental', 'Appendix', 'Body', None, [])
            result = json.loads(next((parent / 'out').glob('*/*/result.json')).read_text())
            self.assertIsNone(result['language'])
            self.assertEqual(result['kind'], 'supplemental')

    def test_only_verified_publication_members_enter_the_writable_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            source = parent / 'source'
            source.mkdir()
            (source / '.dict-state').mkdir()
            (source / '.dict-state/history.json').write_text('original')
            data = b'heading\nRuna Simi\n'
            catalog = source / 'languages.tsv'
            catalog.write_bytes(data)
            manifest = {'status': 'built', 'publication_files': {
                'languages.tsv': {'size': len(data), 'sha256': hashlib.sha256(data).hexdigest()}}}
            (source / 'complete.json').write_text(json.dumps(manifest))
            dest = parent / 'workspace'
            previous_mask = os.umask(0o022)
            try:
                copy_publication(source, dest)
            finally:
                os.umask(previous_mask)
            self.assertEqual(dest.stat().st_mode & 0o777, 0o700)
            self.assertFalse((dest / '.dict-state').exists())
            (dest / 'languages.tsv').write_bytes(b'changed')
            self.assertEqual(catalog.read_bytes(), data)
            self.assertEqual((source / '.dict-state/history.json').read_text(), 'original')
            catalog.write_bytes(b'x' * len(data))
            with self.assertRaisesRegex(CheckFailure, 'member differs'):
                copy_publication(source, parent / 'bad')

    def test_terminal_authenticates_producer_report_without_staging_it(self):
        for name in ('fallback-pages.jsonl', 'fallback-pages.jsonl.gz'):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                parent = Path(tmp)
                source = parent / 'publication'
                source.mkdir()
                original = b'{"namespace":0,"title":"word","reasons":["missing_template"]}\n'
                logical = dict(size=len(original), sha256=hashlib.sha256(original).hexdigest())
                if name.endswith('.gz'):
                    original = gzip.compress(original, mtime=0)
                members = {'languages.tsv': b'heading\nEnglish\n', name: original}
                for key, data in members.items():
                    (source / key).write_bytes(data)
                manifest = {'status': 'built', 'edition': 'enwiktionary', 'date': '20261001', 'fallback_report': name, 'fallback_pages': 1,
                            'publication_files': {k: {'size': len(v), 'sha256': hashlib.sha256(v).hexdigest()}
                                                  for k, v in members.items()}}
                if name.endswith('.gz'):
                    manifest['fallback_report_decoded'] = logical
                (source / 'complete.json').write_text(json.dumps(manifest))
                seeds = PublicationSeeds()
                self.addCleanup(seeds.close)
                with patch('verify_edition_terminal.os.dup', side_effect=OSError('no spare file descriptors')):
                    copy_publication(source, parent / 'uncached', seeds=seeds, reader_stage=True)
                    self.assertFalse(seeds.members)
                for index, retained in enumerate((None, seeds, seeds)):
                    stage = parent / f'stage-{index}'
                    copy_publication(source, stage, seeds=retained, reader_stage=True)
                    self.assertEqual({entry.name for entry in stage.iterdir()}, {'languages.tsv', 'complete.json'})
                    self.assertEqual((stage / 'complete.json').read_bytes(), (source / 'complete.json').read_bytes())
                copy_publication(source, parent / 'complete-copy')
                self.assertEqual((parent / 'complete-copy' / name).read_bytes(), original)
                if name.endswith('.gz'):
                    changed,error = b'X' + original[1:], 'Invalid compressed fallback report'
                else:
                    changed,error = original.replace(b'"word"', b'"Word"'), 'Decoded fallback report differs'
                self.assertNotEqual(changed,original)
                (source / name).write_bytes(changed)
                for index, retained in enumerate((None, seeds)):
                    with self.assertRaisesRegex(CheckFailure,error):
                        copy_publication(source, parent / f'changed-{index}', seeds=retained, reader_stage=True)

    def test_authenticated_seed_rechecks_source_and_keeps_each_case_writable(self):
        def copy_fd(source, target):
            target.write(os.pread(source.fileno(), os.fstat(source.fileno()).st_size, 0))
            target.flush()
            target.seek(0)
            return True

        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / 'edition'
            source.mkdir()
            member = source / 'languages.tsv'
            data = b'x' * (1024 * 1024 + 1)
            member.write_bytes(data)
            manifest = {'status': 'built', 'publication_files': {'languages.tsv': {
                'size': len(data), 'sha256': hashlib.sha256(data).hexdigest()}}}
            (source / 'complete.json').write_text(json.dumps(manifest))
            seeds = PublicationSeeds()
            self.addCleanup(seeds.close)
            with patch('verify_edition_terminal.clone_file', side_effect=copy_fd), \
                    patch('verify_edition_terminal.hashlib.file_digest', wraps=hashlib.file_digest) as digest:
                copy_publication(source, work / 'first', seeds=seeds)
                (work / 'first/languages.tsv').write_bytes(b'own case data')
                copy_publication(source, work / 'second', seeds=seeds)
                self.assertEqual(digest.call_count, 1)
                self.assertEqual((work / 'second/languages.tsv').read_bytes(), data)
                stamp = member.stat()
                member.write_bytes(b'y' + data[1:])
                os.utime(member, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                with self.assertRaisesRegex(CheckFailure, 'member differs'):
                    copy_publication(source, work / 'corrupt', seeds=seeds)
                member.unlink()
                with self.assertRaisesRegex(CheckFailure, 'Invalid file'):
                    copy_publication(source, work / 'missing', seeds=seeds)
                member.write_bytes(data)
                copy_publication(source, work / 'restored', seeds=seeds)
                self.assertEqual(digest.call_count, 3)
            with patch('verify_edition_terminal.clone_file', return_value=False), \
                    patch('verify_edition_terminal.hashlib.file_digest', wraps=hashlib.file_digest) as digest:
                copy_publication(source, work / 'ordinary', seeds=seeds)
                digest.assert_called_once()
                self.assertEqual((work / 'ordinary/languages.tsv').read_bytes(), data)

    def test_first_copy_across_devices_seeds_later_independent_reader_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / 'edition'
            source.mkdir()
            original = source / 'languages.tsv'
            payload = b'a' * (1024 * 1024)
            original.write_bytes(payload)
            member = {'size': len(payload), 'sha256': hashlib.sha256(payload).hexdigest()}
            (source / 'complete.json').write_text(json.dumps({
                'status': 'built', 'publication_files': {'languages.tsv': member}}))

            def local_clone(src, dst):
                if os.path.samestat(os.fstat(src.fileno()), original.stat()):
                    return False  # The publication is on a different device from the reports.
                dst.write(os.pread(src.fileno(), len(payload), 0))
                dst.flush()
                dst.seek(0)
                return True

            seeds = PublicationSeeds()
            self.addCleanup(seeds.close)
            with patch('verify_edition_terminal.clone_file', side_effect=local_clone), \
                 patch('verify_edition_terminal.hashlib.file_digest', wraps=hashlib.file_digest) as digest:
                copy_publication(source, work / 'first', seeds=seeds)
                (work / 'first/languages.tsv').write_bytes(b'first reader state')
                copy_publication(source, work / 'second', seeds=seeds)
                self.assertEqual((work / 'second/languages.tsv').read_bytes(), payload)
                self.assertEqual(original.read_bytes(), payload)
                digest.assert_called_once()

    def test_copying_a_verified_empty_catalog_requires_explicit_empty_status(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / 'original'
            source.mkdir()
            catalog = b'heading\n'
            (source / 'languages.tsv').write_bytes(catalog)
            (source / 'complete.json').write_text(json.dumps({'status': 'empty', 'publication_files': {
                'languages.tsv': {'size': len(catalog), 'sha256': hashlib.sha256(catalog).hexdigest()}}}))
            with self.assertRaisesRegex(CheckFailure, 'manifest status'):
                copy_publication(source, work / 'entry-review')
            copy_publication(source, work / 'empty-review', expected_status='empty')
            self.assertEqual((work / 'empty-review/languages.tsv').read_bytes(), catalog)

    def test_long_entries_reach_the_last_page_and_a_middle_page_past_64(self):
        class Pages:
            width = 45
            position = 0
            page_downs = 0

            def text(self):
                return str(self.position)

            def entry_focused(self):
                return True

            def action(self, key, predicate, _label):
                if key == b'\x1b[5~':
                    self.position = max(0, self.position - 1)
                else:
                    self.position = {b'\x1b[F': 95, b'\x1b[H': 0}[key]
                assert predicate()

            def send(self, key):
                assert key == b'\x1b[6~'
                self.page_downs += 1
                self.position = min(95, self.position + 1)
                return self.position

            def wait(self, predicate, _label, *, after):
                assert self.position == after and predicate()

        pages = Pages()
        with patch('verify_edition_terminal.reading_body', return_value='text'), \
             patch('verify_edition_terminal.source_witness_visible', side_effect=lambda r, w, h: r.text() == w):
            for wanted in ('95', '94', '74'):
                pages.position = 0
                reveal_witness(pages, wanted, 'title')
                self.assertEqual(wanted, pages.text())
                if wanted == '94':
                    self.assertEqual(pages.page_downs, 0)
            with self.assertRaisesRegex(CheckFailure, 'Source witness missing'):
                reveal_witness(pages, 'absent', 'title')

    def test_split_witness_uses_reading_pane_cells_even_with_a_divider_in_the_match_title(self):
        heading = 'chosen / owner'
        for width, start in ((90, 30), (80, 26), (120, 36)):
            def split_row(body):
                # A wide glyph occupies two cells and the combining mark shares one.
                sidebar = [' ', ' ', '界', '', 'e\u0301', '│', *'sidebar witness']
                row = sidebar + [' '] * (start - 1 - len(sidebar)) + ['│', ' ', ' ', *body]
                return row + [' '] * (width - len(row))

            blank = [' '] * width
            rows = [blank] * 6 + [split_row(heading), split_row('actual │ definition')] + [blank] * 2
            display = [''.join(row) for row in rows]
            grid = [[{'text': text} for text in row] for row in rows]
            native = SimpleNamespace(display=display, cell_rows=lambda: grid)
            pyte = SimpleNamespace(display=display, buffer=[[SimpleNamespace(data=text) for text in row] for row in rows])
            for projection, screen in (('native', native), ('pyte', pyte)):
                with self.subTest(width=width, projection=projection):
                    reader = SimpleNamespace(width=width, rows=len(rows), screen=screen)
                    self.assertFalse(source_witness_visible(reader, 'sidebar witness', heading))
                    self.assertEqual(reading_body(reader, heading), 'actual │ definition')
                    self.assertTrue(source_witness_visible(reader, 'actual │ definition', heading))

    def test_compact_reading_body_keeps_literal_dividers(self):
        lines = [''] * 6 + ['first scrolled definition line', 'second line', 'part one │ part two'] + [''] * 2
        reader = SimpleNamespace(width=45, screen=SimpleNamespace(display=lines))
        self.assertEqual(reading_body(reader, 'chosen / owner'), 'first scrolled definition line second line part one │ part two')

    def test_complete_table_verifies_wraps_in_their_original_rows_and_columns(self):
        lines = ['  │ Gen │ σημ │ σημ │', '  │     │ αία │ αιώ │', '  │     │  ς  │  ν  │',
                 '  │ Acc │ σημ │ σημ │', '  │     │ αία │ αίε │', '  │     │     │  ς  │']
        display = [''] * 6 + lines + [''] * 2
        rows = [[{'text': char} for char in line.ljust(45)] for line in display]
        reader = SimpleNamespace(width=45, screen=SimpleNamespace(display=display, cell_rows=lambda: rows))
        expected = [['Gen', 'σημαίας', 'σημαιών'], ['Acc', 'σημαία', 'σημαίες']]
        reader.expected_table = expected
        self.assertTrue(source_witness_visible(reader, 'σημαιών', 'σημαία / griego'))
        for wrong in (expected[::-1], expected[:1], expected + expected, [expected[0], expected[1][::-1]],
                      [['Gen', 'σημαίας', 'σημαίων'], expected[1]]):
            reader.expected_table = wrong
            self.assertFalse(source_witness_visible(reader, 'σημαιών', 'σημαία / griego'))
        reader.expected_table = expected
        rows[7][8]['text'] = ' '
        self.assertFalse(source_witness_visible(reader, 'σημαιών', 'σημαία / griego'))

    def test_complete_table_does_not_join_distinct_short_rows_or_drop_spaces(self):
        def check(left, right, table):
            lines = [f'  │ {a:^8} │ {b:^8} │' for a, b in zip(left, right)]
            display = [''] * 6 + lines + [''] * 2
            rows = [[{'text': char} for char in line.ljust(45)] for line in display]
            reader = SimpleNamespace(width=45, expected_table=table,
                                     screen=SimpleNamespace(display=display, cell_rows=lambda: rows))
            return source_witness_visible(reader, table[0][0], 'T / L')

        self.assertFalse(check('ABEF', 'CDGH', [['AB', 'CD'], ['EF', 'GH']]))
        self.assertFalse(check(['New', 'York'], ['U', 'S'], [['New York', 'US']]))
        self.assertFalse(check(['A  B'], ['C'], [['A B', 'C']]))
        self.assertTrue(check(['A  B'], ['C'], [['A  B', 'C']]))
        self.assertTrue(check(['New York', 'City'], ['USA', ''], [['New York City', 'USA']]))

    def test_complete_table_checks_merged_rows_inside_and_outside_the_viewport(self):
        def row(text):
            return [{'text': c} for c in text.ljust(45)]

        grid = [row('  │ A │ B │'), row('  │ C │ D │')]
        merged = row('  │ extra │')
        reader = SimpleNamespace(width=45, expected_table=[['A', 'B'], ['C', 'D']],
                                 screen=SimpleNamespace(), entry_focused=lambda: True, snapshot=lambda label: None)
        for surrounding in ([merged, *grid], [*grid, merged]):
            reader.screen.cell_rows = lambda: [row('')] * 6 + surrounding + [row('')] * 2
            self.assertFalse(source_witness_visible(reader, 'A', 'Title / Heading'))

        for outside in (row('  Following text'), merged):
            body = [row('Previous text'), *grid, outside]
            reader.position = 1
            reader.screen.cell_rows = lambda: [row('')] * 6 + body[reader.position:reader.position + 2] + [row('')] * 2
            reader.action = lambda direction, predicate, label: setattr(
                reader, 'position', reader.position + (1 if direction == DOWN else -1))
            if outside == merged:
                with self.assertRaisesRegex(CheckFailure, 'Additional table row'):
                    confirm_table_boundaries(reader)
            else:
                confirm_table_boundaries(reader)
                self.assertEqual(reader.position, 1)

    def test_table_scroll_continues_across_identical_frames(self):
        class Pages:
            position = 0
            width = 45
            expected_table = [['key', 'value']]

            def text(self):
                return ['heading', 'a', 'target', 'x', 'x', 'x', 'x', 'end'][self.position]

            def action(self, key, predicate, label):
                if key in (b'\x1b[F', b'\x1b[H'):
                    self.position = 7 if key == b'\x1b[F' else 0
                else:
                    self.position = max(0, self.position - (1 if key == b'\x1b[A' else 2))

            def entry_focused(self):
                return True

        reader = Pages()
        with patch('verify_edition_terminal.reading_body', return_value='heading'), \
             patch('verify_edition_terminal.source_witness_visible', side_effect=lambda r, w, h: r.text() == w), \
             patch('verify_edition_terminal.visible_table_groups', return_value=[True]):
            reveal_witness(reader, 'target', 'heading')
            self.assertEqual(reader.position, 2)

    def test_wrapped_definition_beside_table_uses_only_its_own_physical_column(self):
        lines = [''] * 6 + [
            'sidebar'.ljust(29) + '│ chosen / owner  │a │b│',
            'private'.ljust(29) + '│ first words     │no│c│',
            'match'.ljust(29) + '│ next words      │so│d│',
            'elsewhere'.ljust(29) + '│ unrelated column │o│d│',
        ] + [''] * 2
        cells = [[{'text': char} for char in line] for line in lines]
        reader = SimpleNamespace(width=90, screen=SimpleNamespace(display=lines, cell_rows=lambda: cells))
        self.assertTrue(source_witness_visible(reader, 'first words next words', 'chosen / owner'))
        for witness in ('next words unrelated column', 'private match', 'chosen / owner first words'):
            self.assertFalse(source_witness_visible(reader, witness, 'chosen / owner'))

    def test_wrapped_source_words_inside_one_bordered_cell(self):
        def row(left, right=''):
            return 'sidebar'.ljust(29) + f'│   │ {left:21} │ {right:12} │'

        lines = [''] * 6 + [row('Parto supra di la', 'first'), row('kapitelo di kolono,', 'second'),
                            row('qua havas', 'third'), row('next section'), row(''),
                            row('another entry')] + [''] * 2
        cells = [[{'text': c} for c in line] for line in lines]
        reader = SimpleNamespace(width=90, screen=SimpleNamespace(display=lines, cell_rows=lambda: cells))
        self.assertTrue(source_witness_visible(reader, 'Parto supra di la kapitelo di kolono, qua havas', 'abako / Ido'))
        for wrong in ('di la second', 'first kapitelo', 'third next section', 'havas next section',
                      'section another entry', 'sidebar Parto', 'kapitelo supra di'):
            self.assertFalse(source_witness_visible(reader, wrong, 'abako / Ido'))

    def test_full_width_glyph_wrap_only_rejoins_at_the_pane_edge(self):
        def cells(text):
            row = []
            for char in text:
                width = 2 if ord(char) > 127 else 1
                row.append({'text': char, 'width': width})
                if width == 2:
                    row.append({'text': '', 'width': 0})
            return row + [{'text': ' ', 'width': 1}] * (45 - len(row))

        rows = [cells('')] * 6 + [cells('  Adam / 英文'), cells('  ' + '甲' * 20),
                                  cells('  乙丙'), cells('  丁戊')] + [cells('')] * 2
        display = [''.join(c['text'] for c in row) for row in rows]
        reader = SimpleNamespace(width=45, screen=SimpleNamespace(display=display, cell_rows=lambda: rows))
        self.assertTrue(source_witness_visible(reader, '甲甲乙丙', 'Adam / 英文'))
        for hidden in ('乙丙丁戊', '甲甲丙乙', 'Adam / 英文'):
            self.assertFalse(source_witness_visible(reader, hidden, 'Adam / 英文'))

    def test_narrow_definition_and_wide_glyphs_stay_inside_the_reading_pane(self):
        rows = [[' '] * 45 for _ in range(24)]
        rows[5][0], rows[22][-1] = 'H', 'F'  # Header and footer span the full terminal.
        rows[15][41:43] = ['語', '']

        def check(error=None):
            native = SimpleNamespace(cell_rows=lambda: [[{'text': c} for c in row] for row in rows])
            pyte = SimpleNamespace(buffer=[[SimpleNamespace(data=c) for c in row] for row in rows])
            for screen in (native, pyte):
                reader = SimpleNamespace(screen=screen, rows=24, width=45)
                if error is None:
                    check_compact_reading_margins(reader)
                else:
                    with self.assertRaisesRegex(CheckFailure, error):
                        check_compact_reading_margins(reader)

        check()
        rows[16][0] = '။'
        check('row 17, column 1')
        rows[16][0] = ' '
        rows[15][41:44] = [' ', '語', '']
        check('row 16, column 44')
