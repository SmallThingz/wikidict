"""Authentic retained RW source controls; no live HTTP or native execution."""
import copy
import gzip
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import prepare_figure_metadata as figure
import prepare_site_info as site

FIXTURE = Path(__file__).parent / 'testdata/rw-current-figure-source'
CORE = '254d63631a948d3b0cdc0cb4646fe1e886703410'
DEFAULT_SHA = 'c4d576e7b20e7d62c86724e74e4b3c5c1544b1425229e32178f35e78c2444d65'
NAMESPACE_SHA = '8c3d910d6417b931ac8031f0b8e4a6a770a8d0092b8678c977b57d5c2fa3dda6'
TITLES_SHA = '03ee465b75863f2c59e45cb250d3e8ce3d04f1f0ae9e98ef33befa3540c1ccd4'


class RwandanFigureBindingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.namespace = (FIXTURE/'namespace-registry.tsv').read_bytes()
        cls.titles = (FIXTURE/'file-titles.txt').read_text().splitlines()
        cls.inventory = json.loads((FIXTURE/'inventory.json').read_bytes())
        cls.defaults_raw = gzip.decompress((FIXTURE/'defaults.json.gz').read_bytes())
        cls.defaults = json.loads(cls.defaults_raw)
        cls.config = dict(wiki='rwwiktionary', date='20261001', content_language='rw',
                          namespace_registry_sha256=NAMESPACE_SHA, profile=site.FIGURE_PROFILE)
        groups = list(figure.metadata.title_batches('rwwiktionary', cls.titles, 50, figure_axes=True))
        cls.batches = [dict(requests=names, response=gzip.decompress((FIXTURE/f'batch-{i}.json.gz').read_bytes()).decode())
                       for i, names in enumerate(groups, 1)]
        cls.options = dict(has_batches=True, record_limit=153, profile_kind=figure.FIGURE_PROFILE_V4,
                           allow_compatible_epochs=True, current_file_supplements=True)

    def replay(self, batches=None, *, namespace=None, registration=None, **options):
        batches = self.batches if batches is None else batches
        registration = batches[0]['response'].encode() if registration is None else registration
        return figure.file_records(batches, self.namespace if namespace is None else namespace,
            'rwwiktionary', '20261001', registration, **(self.options | options))

    def test_authentic_defaults_and_namespace_pins(self):
        self.assertEqual(hashlib.sha256(self.defaults_raw).hexdigest(), DEFAULT_SHA)
        self.assertEqual(hashlib.sha256(self.namespace).hexdigest(), NAMESPACE_SHA)
        self.assertEqual(figure.sql_title_digest(self.titles), TITLES_SHA)
        before = copy.deepcopy(self.defaults)
        result = json.loads(site.render(self.defaults, self.config,
            self.defaults['query']['general']['time'], DEFAULT_SHA))
        self.assertEqual(site.figure_thumbnail_width(result['query']), 250)
        self.assertEqual(result['query']['general']['git-hash'], CORE)
        self.assertEqual(result['query']['general']['case'], 'case-sensitive')
        self.assertEqual(site.scribunto_reference(CORE), '950d27e5449c1197a4728ec7984441a2ec9cd0d8')
        self.assertEqual(self.defaults, before)

    def test_defaults_reject_different_scope(self):
        for key, value in (('wiki','fjwiktionary'), ('date','20260901'), ('content_language','fj'),
                           ('namespace_registry_sha256',site.FJ_FIGURE_NAMESPACE), ('profile',site.PROFILE)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                site.render(self.defaults, self.config | {key:value}, '2026-12-01T19:42:20Z', DEFAULT_SHA)
        with self.assertRaises(ValueError):
            site.render(self.defaults, self.config, '2026-12-01T19:42:20Z', site.FJ_FIGURE_DEFAULTS[1])

    def test_site_statistics_bind_the_main_page_independently_of_figure_defaults(self):
        raw = gzip.decompress((FIXTURE / 'general-statistics.json.gz').read_bytes())
        observation = json.loads(raw)
        config = self.config | {'profile': site.PROFILE}
        raw_sha = hashlib.sha256(raw).hexdigest()
        retrieved = observation['query']['general']['time']
        result = json.loads(site.render(observation, config, retrieved, raw_sha))
        self.assertEqual(result['query']['general']['mainpage'], 'Main Page')
        self.assertEqual(result['query']['statistics'], observation['query']['statistics'])
        self.assertNotIn('defaultoptions', result['query'])
        for other, digest in ((self.config, raw_sha), (config, DEFAULT_SHA),
                              (config | {'namespace_registry_sha256': site.FJ_FIGURE_NAMESPACE}, raw_sha)):
            with self.subTest(other=other, digest=digest), self.assertRaises(ValueError):
                site.render(observation, other, retrieved, digest)

    def test_changed_default_facts_are_not_the_captured_response(self):
        for key, value in (('thumbsize',2), ('thumbsize',True)):
            changed = copy.deepcopy(self.defaults);changed['query']['defaultoptions'][key] = value
            raw = figure.encoded(changed)
            with self.subTest(value=value), self.assertRaises(ValueError):
                site.render(changed,self.config,'2026-12-01T19:42:20Z',figure.digest(raw))

    def test_full_dated_inventory_positive(self):
        self.assertEqual(len(self.titles),153)
        figure.require_wmf6_sql_inventory('rwwiktionary', self.inventory, [])
        self.assertEqual(figure.current_sql_file_core('rwwiktionary'),CORE)
        self.assertEqual(set(figure.WMF6_SQL_INVENTORIES['rwwiktionary'].sources),{
            'rwwiktionary-20261001-image.sql.gz','rwwiktionary-20261001-imagelinks.sql.gz',
            'rwwiktionary-20261001-linktarget.sql.gz'})

    def test_dated_inventory_refuses_omission_reordering_source_and_extra_query(self):
        changes = [lambda d:d.update(date='20260901'),lambda d:d.update(wiki='fjwiktionary'),
            lambda d:d.update(namespace_registry_sha256=site.FJ_FIGURE_NAMESPACE),
            lambda d:d.update(dumpstatus_sha256='0'*64),lambda d:d['titles'].pop(),
            lambda d:d['titles'].reverse(),lambda d:d['sources'][0].update(sha256='0'*64)]
        for change in changes:
            altered=copy.deepcopy(self.inventory);change(altered)
            with self.subTest(change=change),self.assertRaisesRegex(ValueError,'exact full dated SQL'):
                figure.require_wmf6_sql_inventory('rwwiktionary',altered,[])
        with self.assertRaisesRegex(ValueError,'exact full dated SQL'):
            figure.require_wmf6_sql_inventory('rwwiktionary',self.inventory,[{'kind':'titles'}])

    def test_authentic_full_replay_preserves_present_missing_and_unsupported(self):
        before=copy.deepcopy(self.batches);result=self.replay()
        rows={row['requested_file']:row for row in result['records']}
        self.assertEqual(len(rows),153);self.assertEqual(set(rows),set(self.titles))
        arrow=rows['Dosiye:2rightarrow.png']
        self.assertEqual((arrow['state'],arrow['original_width'],arrow['original_height']),('eligible',48,48))
        self.assertEqual(arrow['file_sha1'],'d9ed7a1db1a528ea08dc24fd9bfb3961e3333f6c')
        missing=rows['Dosiye:Sterkebak.jpg']
        self.assertEqual((missing['state'],missing['original_width'],missing['original_height']),('missing',0,0))
        self.assertEqual(missing['file_sha1'],'')
        pdf=rows['Dosiye:Wikimania 2022 Vector (2022) Presentation.pdf']
        self.assertEqual((pdf['state'],pdf['mime'],pdf['mediatype']),('unsupported','application/pdf','OFFICE'))
        self.assertEqual(result['core_revision'],CORE)
        self.assertEqual((result['base_batches'],result['observed_batches']),(4,0))
        self.assertEqual(self.batches,before)

    def test_rw_core_is_never_an_alias_for_fj_or_chr(self):
        media=figure.RW_FIGURE_PROFILE['media_extensions']
        for core,wiki in ((CORE,'fjwiktionary'),(CORE,'chrwiktionary'),
                (site.FJ_FIGURE_CORE,'rwwiktionary'),(site.GD_CHR_STATISTICS_CORE,'rwwiktionary'),
                (site.ID_FIGURE_CORE,'rwwiktionary')):
            with self.subTest(core=core,wiki=wiki),self.assertRaises(ValueError):
                figure.figure_profile(core,figure.FIGURE_PROFILE_V4,media,wiki=wiki)
        self.assertFalse(figure.bound_file_core(CORE,site.FJ_FIGURE_CORE,None,wiki='rwwiktionary'))
        self.assertFalse(figure.bound_file_core(CORE,CORE,None,wiki='fjwiktionary'))
        self.assertTrue(figure.bound_file_core(CORE,CORE,None,wiki='rwwiktionary'))

    def test_registration_and_profile_refusals(self):
        for media,profile in ((figure.ID_FIGURE_PROFILE['media_extensions'],figure.FIGURE_PROFILE_V4),
                             (figure.RW_FIGURE_PROFILE['media_extensions'],figure.FIGURE_PROFILE_V3)):
            with self.subTest(profile=profile,media=media),self.assertRaises(ValueError):
                figure.figure_profile(CORE,profile,media,wiki='rwwiktionary')
        with self.assertRaises(ValueError):self.replay(current_file_supplements=False)
        with self.assertRaises(ValueError):self.replay(namespace=self.namespace.replace(b'rwwiktionary',b'fjwiktionary'))

    def test_first_response_and_later_epoch_must_remain_exact(self):
        with self.assertRaisesRegex(ValueError,'first ImageInfo response'):
            self.replay(registration=self.batches[0]['response'].encode()+b'\n')
        changed=copy.deepcopy(self.batches);data=json.loads(changed[1]['response'])
        data['query']['general']['git-hash']=site.FJ_FIGURE_CORE
        changed[1]['response']=json.dumps(data)
        with self.assertRaisesRegex(ValueError,'source version changed'):
            self.replay(changed)

    def test_duplicate_requested_file_refuses(self):
        changed=copy.deepcopy(self.batches);changed[1]['requests'][0]=changed[0]['requests'][0]
        with self.assertRaises(ValueError):self.replay(changed)

    def test_authentic_retained_receipt_rejects_modified_presence_or_geometry(self):
        # Real request, full response, accepted HTTP receipt and namespace.
        # Mutations retain the original trusted artifact hashes.
        bindings=json.loads((FIXTURE/'http-bindings.json').read_bytes())
        for title in ('Dosiye:2rightarrow.png','Dosiye:Sterkebak.jpg'):
            selected=next(row for row in bindings if title in row['titles'])
            with tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp)
                for leaf,ref in selected['artifacts'].items():
                    stored=FIXTURE/ref['fixture'];raw=gzip.decompress(stored.read_bytes()) if ref['fixture'].endswith('.gz') else stored.read_bytes()
                    (root/leaf).write_bytes(raw)
                record={'wiki':'rwwiktionary','date':'20261001','figure_profile':figure.FIGURE_PROFILE_V4,
                    'batch':selected['batch'],'artifacts':{leaf:{k:ref[k] for k in ('size','sha256')} for leaf,ref in selected['artifacts'].items()}}
                path=root/'retained.json';path.write_text(json.dumps(record))
                figure.retained_metadata_batch(path,'rwwiktionary','20261001',self.namespace)
                response=root/selected['response'];data=json.loads(response.read_bytes())
                page=next(row for row in data['query']['pages'] if row['title']==title)
                if 'imageinfo' in page:page['imageinfo'][0]['width']+=1
                else:page['missing']=False
                response.write_text(json.dumps(data))
                with self.assertRaisesRegex(ValueError,'artifact changed'):
                    figure.retained_metadata_batch(path,'rwwiktionary','20261001',self.namespace)


if __name__=='__main__':unittest.main()
