import gzip
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import sys
import download_wiktionaries as d

class DownloaderTest(unittest.TestCase):
    def test_current_interwiki_capture_preserves_raw_response_and_flags(self):
        response={'query':{'general':{'interwikimagic':True},'interwikimap':[
            {'prefix':'en','local':True,'localinterwiki':True,'url':'https://en.wiktionary.org/wiki/$1','protorel':False,'language':'English'},
            {'prefix':'w','url':'//en.wikipedia.org/wiki/$1','protorel':True},
        ]}}
        raw=json.dumps(response,separators=(',',':')).encode()
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            with patch.object(d.urllib.request,'urlopen',return_value=io.BytesIO(raw)) as fetch:
                path,provenance=d.interwiki_map_snapshot('enwiktionary',root)
            self.assertEqual(fetch.call_args.kwargs['timeout'],30)
            self.assertEqual(d.urllib.parse.parse_qs(d.urllib.parse.urlparse(fetch.call_args.args[0].full_url).query)['siprop'],['general|interwikimap'])
            self.assertEqual(path.read_text().splitlines(),[
                '# interwiki-magic\t1',
                'en\t1\t1\t0\t0\thttps://en.wiktionary.org/wiki/$1\t1',
                'w\t0\t0\t1\t0\t//en.wikipedia.org/wiki/$1\t0',
            ])
            self.assertEqual((path.parent/'interwiki-map.raw.json').read_bytes(),raw)
            self.assertEqual(provenance['raw_sha256'],hashlib.sha256(raw).hexdigest())
            self.assertEqual(provenance['tsv_sha256'],hashlib.sha256(path.read_bytes()).hexdigest())
            self.assertIsNone(provenance['dump_date'])
            with patch.object(d.urllib.request,'urlopen',return_value=io.BytesIO(raw)):
                with self.assertRaisesRegex(ValueError,'already exists'):
                    d.interwiki_map_snapshot('enwiktionary',root)

    def test_current_interwiki_capture_rejects_invalid_and_oversized_response(self):
        for raw in (b'{"query":{"interwikimap":[]}}',
                    b'{"query":{"interwikimap":[{"prefix":"en","url":"x","local":"yes"}]}}',
                    b'x'*(2*1024*1024+1)):
            with self.subTest(raw_size=len(raw)),tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp)
                with patch.object(d.urllib.request,'urlopen',return_value=io.BytesIO(raw)):
                    with self.assertRaises(ValueError): d.interwiki_map_snapshot('enwiktionary',root)
                self.assertFalse((root/'enwiktionary').exists())
    def test_interwiki_metadata_preserves_true_false_missing_and_extra_language_identity(self):
        rows=[{'prefix':'en','url':'https://en.example/$1','language':'English'},
              {'prefix':'extra','url':'https://extra.example/$1','extralanglink':True},
              {'prefix':'empty','url':'https://empty.example/$1','language':''},
              {'prefix':'local','url':'https://local.example/$1','local':True,'localinterwiki':True},
              {'prefix':'w','url':'//w.example/$1','protorel':True,'trans':True}]
        for magic in (True,False,None):
            query={'interwikimap':rows}
            if magic is not None:query['general']={'interwikimagic':magic}
            raw,count=d.render_interwiki_map({'query':query})
            lines=raw.decode().splitlines()
            if magic is None:self.assertFalse(any(line.startswith('# interwiki-magic')for line in lines))
            else:self.assertEqual(lines.pop(0),'# interwiki-magic\t'+str(int(magic)))
            self.assertEqual(count,5)
            self.assertEqual([line.split('\t')[-1]for line in lines],['1','1','0','0','0'])
            self.assertEqual(lines[3],'local\t1\t1\t0\t0\thttps://local.example/$1\t0')
            self.assertEqual(lines[4],'w\t0\t0\t1\t1\t//w.example/$1\t0')

    def test_interwiki_metadata_rejects_malformed_optional_flags_and_language(self):
        for field,values in [('language',[None,True,1,[],{}]),('extralanglink',[None,'1',1,[],{}])]:
            for value in values:
                with self.subTest(field=field,value=value),self.assertRaises(ValueError):
                    d.render_interwiki_map({'query':{'interwikimap':[dict(prefix='en',url='https://e/$1',**{field:value})]}})
        for value in (None,1,'true',[],{}):
            with self.subTest(magic=value),self.assertRaises(ValueError):
                d.render_interwiki_map({'query':{'general':{'interwikimagic':value},'interwikimap':[{'prefix':'en','url':'x'}]}})
        with self.assertRaises(ValueError):d.render_interwiki_map({'query':{'general':True,'interwikimap':[{'prefix':'en','url':'x'}]}})

    def test_retained_auxiliary_interwiki_writer_uses_same_metadata_contract(self):
        import prepare_auxiliary_snapshots as auxiliary
        data={'query':{'general':{'wikiid':'amwiktionary','interwikimagic':True},
                       'interwikimap':[{'prefix':'en','local':True,'language':'English','url':'https://en.wiktionary.org/wiki/$1'}]}}
        raw=json.dumps(data,separators=(',',':')).encode()
        record=dict(wiki='amwiktionary',retrieved_utc='2026-10-01T00:00:00Z',siteinfo_source_url='https://am.wiktionary.org/w/api.php',artifacts={'namespace-siteinfo.raw.json':hashlib.sha256(raw).hexdigest()})
        with tempfile.TemporaryDirectory() as tmp:
            capture=Path(tmp);(capture/'namespace-siteinfo.raw.json').write_bytes(raw)
            self.assertEqual(auxiliary.interwiki(capture,record),1)
            self.assertEqual((capture/'interwiki-map.raw.json').read_bytes(),raw)
            self.assertEqual((capture/'interwiki-map.tsv').read_text(),'# interwiki-magic\t1\nen\t1\t0\t0\t0\thttps://en.wiktionary.org/wiki/$1\t1\n')
            proof=json.loads((capture/'interwiki-map.provenance.json').read_text())
            self.assertEqual(proof['raw_sha256'],hashlib.sha256(raw).hexdigest())
            self.assertEqual(proof['tsv_sha256'],hashlib.sha256((capture/'interwiki-map.tsv').read_bytes()).hexdigest())

    def test_writer_replays_current_interwiki_flags_from_captured_response(self):
        from build_wiktionaries import validate_interwiki_provenance
        query = {'general':{'wikiid':'testwiktionary','interwikimagic':True}, 'interwikimap':[
            {'prefix':'ko', 'language':'한국어', 'local':True, 'url':'https://ko.wiktionary.org/wiki/$1'},
            {'prefix':'commons', 'url':'https://commons.wikimedia.org/wiki/$1'}]}
        response = json.dumps(dict(query=query), ensure_ascii=False).encode()
        now, count = d.render_interwiki_map(dict(query=query))
        legacy = b'ko\t1\t0\t0\t0\thttps://ko.wiktionary.org/wiki/$1\ncommons\t0\t0\t0\t0\thttps://commons.wikimedia.org/wiki/$1\n'
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            tsv = root/'interwiki-map.tsv'
            raw = root/'interwiki-map.raw.json'
            raw.write_bytes(response)
            def select(body, **overrides):
                sha = hashlib.sha256(body).hexdigest()
                tsv.write_bytes(body)
                proof = dict(wiki='testwiktionary', kind='current-siteinfo-interwikimap', rows=count,
                             tsv_bytes=len(body), tsv_sha256=sha, raw_bytes=len(response),
                             raw_sha256=hashlib.sha256(response).hexdigest(), dump_date=None)
                (root/'interwiki-map.provenance.json').write_text(json.dumps(proof | overrides))
                validate_interwiki_provenance(tsv, 'testwiktionary', sha)
            select(now)
            select(legacy)  # Original six-field producer, no global magic or language tag.
            for bad, options in [
                (now.replace(b'magic\t1', b'magic\t0'), {}),
                (now.replace(b'$1\t1\n', b'$1\t0\n'), {}),
                (legacy.replace(b'ko\t1', b'ko\t0'), {}),
                (now, {'rows':float(count)}), (now, {'tsv_bytes':len(now)-1}),
                (now, {'raw_bytes':len(response)+1}),
            ]:
                with self.subTest(options=options, body=bad), self.assertRaises(ValueError):
                    select(bad, **options)
            swapped = response.replace(b'testwiktionary', b'elsewiktionary')
            raw.write_bytes(swapped)
            with self.assertRaisesRegex(ValueError, 'edition'):
                select(now, raw_sha256=hashlib.sha256(swapped).hexdigest())

    def item(self):
        return dict(wiki='testwiktionary',date='20260901',name='test.bz2',url='https://dumps.wikimedia.org/testwiktionary/20260901/test.bz2',size=4,sha1=hashlib.sha1(b'data').hexdigest())
    def test_all_edition_discovery_rejects_an_incomplete_index_before_selecting_a_subset(self):
        # An interrupted index can end immediately after a syntactically valid link.
        first=b'<a href="igwiktionary/20261001/">Igbo</a>'
        second=b'<a href="gvwiktionary/20261001/">Manx</a>'
        def response(data, length=None):
            result=io.BytesIO(data)
            result.headers={} if length is None else {'Content-Length':str(length)}
            return result
        for length in (None,len(first+second)):
            with patch.object(d,'request',return_value=response(first+second,length)):
                self.assertEqual(d.editions(),['gvwiktionary','igwiktionary'])
        with patch.object(d,'request',return_value=response(first,len(first+second))), \
             self.assertRaisesRegex(ValueError,'Incomplete discovery response'):
            d.editions()
        with patch.object(d,'MAX_DISCOVERY_BYTES',len(first)), \
             patch.object(d,'request',return_value=response(first+second)), \
             self.assertRaisesRegex(ValueError,'Oversized discovery response'):
            d.editions()

    def test_empty_index_cannot_replace_an_existing_dictionary_plan(self):
        with tempfile.TemporaryDirectory() as tmp:
            saved=Path(tmp)/'manifest.json'
            original=b'{"requested_editions":["igwiktionary"]}\n'
            saved.write_bytes(original)
            with patch.object(sys,'argv',['download','--output',tmp,'--plan']), \
                 patch.object(d,'fetch',return_value='<html>No dump index</html>'), \
                 patch.object(d,'snapshot',side_effect=AssertionError('unexpected discovery')), \
                 patch.object(d,'download_all',side_effect=AssertionError('unexpected transfer')), \
                 self.assertRaisesRegex(ValueError,'No Wiktionary editions'):
                d.main()
            self.assertEqual(saved.read_bytes(),original)

    def test_output_exists_before_snapshot_discovery(self):
        with tempfile.TemporaryDirectory() as tmp:
            output=Path(tmp)/'new'/'dumps'
            def snapshot(wiki,jobs,requested_date=None):
                self.assertTrue(output.is_dir())
                return [self.item()]
            registry='# wikidict-language-registry-v2\n# content-language\ten\n# mediawiki\nen\tEnglish\ten\n# iso-639-3\neng\tEnglish\teng\n'
            with patch.object(sys,'argv',['download_wiktionaries.py','--out',str(output),'--wikis','testwiktionary','--plan']),patch.object(d,'snapshot',side_effect=snapshot),patch.object(d,'language_registry_snapshot',return_value=('en',registry)):
                d.main()
            manifest=__import__('json').loads((output/'manifest.json').read_text())
            self.assertEqual(manifest['language_registries'][0]['content_language'],'en')
            self.assertTrue((output/'testwiktionary/20260901/language-registry.tsv').is_file())
    def test_language_registry_combines_site_and_iso_aliases(self):
        with tempfile.TemporaryDirectory() as tmp:
            iso=Path(tmp)/'iso.json'
            iso.write_text(__import__('json').dumps({'639-3':[
                {'alpha_3':'nld','alpha_2':'nl','bibliographic':'dut','name':'Dutch','scope':'I','type':'L'},
                {'alpha_3':'aiw','name':'Aari','scope':'I','type':'L'},
            ]}))
            base={'general':{'lang':'nl','linktrail':'/^([a-zäö]+)(.*)$/sDu'},'languages':[
                {'code':'nl','name':'Nederlands'},
                {'code':'en','name':'English'},
            ]}
            localized={'languages':[
                {'code':'nl','name':'Nederlands'},
                {'code':'en','name':'Engels'},
            ]}
            with patch.object(d,'siteinfo',side_effect=[base,localized]):
                content,text=d.language_registry_snapshot('nlwiktionary',iso)
            self.assertEqual(content,'nl')
            self.assertIn('# content-language\tnl\n',text)
            self.assertIn('# link-trail-ranges\t0061-007A,00E4,00F6\n',text)
            self.assertIn('nl\tNederlands\tnl\tDutch\tnld\tdut\n',text)
            self.assertIn('en\tEngels\tEnglish\ten\n',text)
            self.assertIn('aiw\tAari\taiw\n',text)

    def test_language_registry_rejects_inconsistent_siteinfo(self):
        base={'general':{'lang':'en','linktrail':'/^([a-z]+)(.*)$/sD'},'languages':[{'code':'en','name':'English'}]}
        localized={'languages':[{'code':'fr','name':'French'}]}
        with patch.object(d,'siteinfo',side_effect=[base,localized]),patch.object(d,'iso_639_3',return_value=[]):
            with self.assertRaisesRegex(ValueError,'Inconsistent localized'):
                d.language_registry_snapshot('enwiktionary')

    def test_linktrail_registry_canonicalizes_unicode_ranges(self):
        self.assertEqual(
            d.canonical_linktrail_ranges('/^([a-zабвгдеёжзийклмнопрстуфхцчшщъыьэюя]+)(.*)$/sDu'),
            '0061-007A,0430-044F,0451',
        )
        self.assertEqual(
            d.canonical_linktrail_ranges('/^([a-z\\x{0900}-\\x{0963}\\x{0966}-\\x{096F}]+)(.*)$/sDu'),
            '0061-007A,0900-0963,0966-096F',
        )
        self.assertEqual(d.canonical_linktrail_ranges('/^()(.*)$/sD'), '')
        ranges,sequences,guarded=d.canonical_linktrail_metadata("/^((?:c\\'h|c’h|[a-z])+)(.*)$/sDu")
        self.assertEqual(ranges,'0061-007A')
        self.assertEqual(sequences,'0063+0027+0068,0063+2019+0068')
        self.assertEqual(guarded,'')
        ranges,sequences,guarded=d.canonical_linktrail_metadata("/^((?:[a-zàèé]|'(?!'))+)(.*)$/sDu")
        self.assertEqual(ranges,'0061-007A,00E0,00E8-00E9')
        self.assertEqual(sequences,'')
        self.assertEqual(guarded,'0027')
        letters=d.canonical_linktrail_ranges(r'/^(\p{L}+)(.*)$/sDu')
        self.assertIn('0041-005A',letters)
        self.assertIn('0061-007A',letters)
        with self.assertRaisesRegex(ValueError, 'Unsupported MediaWiki linktrail'):
            d.canonical_linktrail_ranges('/^([a-z]+)$/u')
        for unsupported in (
            '/^([^a]+)(.*)$/sDu',
            '/^((?:c.h|[a-z])+)(.*)$/sDu',
            '/^((?:c^h|[a-z])+)(.*)$/sDu',
            '/^((?:c$h|[a-z])+)(.*)$/sDu',
            '/^([a-z]+)(.*)$/isDu',
        ):
            with self.subTest(pattern=unsupported), self.assertRaises(ValueError):
                d.canonical_linktrail_metadata(unsupported)

    def test_single_scalar_alternative_serializes_as_range(self):
        pattern='/^((?:ä|[a-z])+)(.*)$/sDu'
        self.assertEqual(d.canonical_linktrail_metadata(pattern),('0061-007A,00E4','',''))
        base={'general':{'lang':'en','linktrail':pattern},
              'languages':[{'code':'en','name':'English'}]}
        localized={'languages':[{'code':'en','name':'English'}]}
        with patch.object(d,'siteinfo',side_effect=[base,localized]), \
             patch.object(d,'iso_639_3',return_value=[]):
            _,text=d.language_registry_snapshot('enwiktionary')
        self.assertIn('# link-trail-ranges\t0061-007A,00E4\n',text)
        self.assertNotIn('# link-trail-sequences\t',text)

    def test_linktrail_ranges_reject_surrogate_scalars_and_crossings(self):
        for pattern in (
            r'/^([\x{D7FF}-\x{E000}]+)(.*)$/sDu',
            '/^([\ud800]+)(.*)$/sDu',
        ):
            with self.subTest(pattern=repr(pattern)), self.assertRaises(ValueError):
                d.canonical_linktrail_metadata(pattern)

    def test_wiktionary_api_translates_dump_edition_ids(self):
        self.assertEqual(d.wiktionary_api('zh_min_nanwiktionary'),'https://zh-min-nan.wiktionary.org/w/api.php')
        with self.assertRaises(ValueError):
            d.wiktionary_api('../badwiktionary')

    def test_resume_rejects_missing_registry_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            registry={'wiki':'testwiktionary','date':'20260901','name':'language-registry.tsv','content_language':'en','size':1,'sha256':'a'*64}
            (root/'manifest.json').write_text(__import__('json').dumps({'files':[self.item()],'language_registries':[registry]}))
            with patch.object(sys,'argv',['download_wiktionaries.py','--out',str(root),'--resume','--plan']):
                with self.assertRaisesRegex(ValueError,'Missing or unverified language registry'):
                    d.main()

    def test_progress_includes_destination_and_fraction(self):
        item=self.item()
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);folder=root/item['wiki']/item['date'];folder.mkdir(parents=True)
            (folder/(item['name']+'.part')).write_bytes(b'da')
            done,active,state=d.transfer_progress([item],root)
            self.assertEqual(done,2)
            self.assertIn('50.0%',d.progress_line(done,4,folder/item['name']))
            self.assertIn(str(folder/item['name']),d.progress_line(done,4,folder/item['name']))
            self.assertIn(str(root.resolve()),d.discovery_line(1,2,item['wiki'],root))
    def test_queue_has_checksum_and_partial_destination(self):
        queue=d.aria2_queue([self.item()],Path('data/dumps'))
        self.assertIn('out=test.bz2.part',queue)
        self.assertIn('checksum=sha-1='+self.item()['sha1'],queue)
    def test_queue_rejects_option_injection(self):
        item=self.item();item['name']='bad\n  dir=/elsewhere'
        with self.assertRaises(ValueError):d.aria2_queue([item],Path('data'))
    def test_verified_publication_and_bounded_connections(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);item=self.item();folder=root/item['wiki']/item['date'];folder.mkdir(parents=True)
            def run(command, files, root):
                self.assertIn('--continue=true',command);self.assertIn('--split=1',command);self.assertIn('--max-concurrent-downloads=2',command)
                (folder/'test.bz2.part').write_bytes(b'data')
                return 0
            with patch.object(d.shutil,'which',return_value='/usr/bin/aria2c'),patch.object(d,'run_aria2',side_effect=run):d.download_all([item],root,2)
            self.assertEqual((folder/'test.bz2').read_bytes(),b'data')
    def dated_item(self, member):
        item = self.item()
        name = f"{item['wiki']}-{item['date']}-{member}"
        return dict(item, name=name, url=f"{d.BASE}/{item['wiki']}/{item['date']}/{name}")

    def test_mirror_retries_only_incomplete_xml(self):
        first = self.dated_item('pages-meta-current1.xml-p1p2.bz2')
        second = self.dated_item('pages-meta-current2.xml-p3p4.bz2')
        sql = self.dated_item('page.sql.gz')
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / first['wiki'] / first['date']
            folder.mkdir(parents=True)
            batches = []
            def run(command, files, root):
                batches.append(files)
                queue = (root / 'downloads.aria2.txt').read_text()
                if len(batches) == 1:
                    self.assertIn(first['url'], queue)
                    (folder / (first['name'] + '.part')).write_bytes(b'data')
                    return 3
                self.assertEqual(files, [second])
                self.assertIn(second['url'].replace(d.BASE, 'https://dumps.wikimedia.your.org'), queue)
                self.assertIn('checksum=sha-1=' + second['sha1'], queue)
                (folder / (second['name'] + '.part')).write_bytes(b'data')
                return 0
            with patch.object(d.shutil, 'which', return_value='aria2c'), patch.object(d, 'run_aria2', side_effect=run):
                with self.assertRaisesRegex(SystemExit, '1 downloads incomplete'):
                    d.download_all([first, second, sql], root, 1, mirror_fallback=True)
                d.download_all([first, second], root, 1, mirror_fallback=True)
            self.assertEqual(batches, [[first, second, sql], [second]])
            self.assertEqual((folder / second['name']).read_bytes(), b'data')

    def test_mirror_requires_opt_in_and_original_identity(self):
        for member, option in [('pages-meta-current.xml.bz2', 'mirror_fallback'), ('page_props.sql.gz', 'sql_mirror_fallback')]:
            with self.subTest(member=member):
                self.check_original_identity(member, option)

    def check_original_identity(self, member, option):
        for enabled, payload, size in [(False, b'data', 4), (True, b'fake', 4), (True, b'data', 5), (True, b'data', 4)]:
            with self.subTest(enabled=enabled, payload=payload, size=size), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                item = dict(self.dated_item(member), size=size)
                folder = root / item['wiki'] / item['date']
                folder.mkdir(parents=True)
                def run(command, files, root):
                    if (root / 'downloads.aria2.txt').read_text().startswith(d.BASE + '/'):
                        return 3
                    (folder / (item['name'] + '.part')).write_bytes(payload)
                    return 0
                with patch.object(d.shutil, 'which', return_value='aria2c'), patch.object(d, 'run_aria2', side_effect=run) as transfer:
                    if enabled and payload == b'data' and size == 4:
                        d.download_all([item], root, 1, **{option: True})
                        self.assertEqual((folder / item['name']).read_bytes(), payload)
                    else:
                        with self.assertRaises(SystemExit):
                            d.download_all([item], root, 1, **{option: enabled})
                        self.assertFalse((folder / item['name']).exists())
                    self.assertEqual(transfer.call_count, 2 if enabled else 1)

    def test_incomplete_retains_resume_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);item=self.item();folder=root/item['wiki']/item['date'];folder.mkdir(parents=True)
            (folder/'test.bz2.part').write_bytes(b'da');(folder/'test.bz2.part.aria2').write_bytes(b'state')
            with patch.object(d.shutil,'which',return_value='/usr/bin/aria2c'),patch.object(d,'run_aria2',return_value=1):
                with self.assertRaises(SystemExit):d.download_all([item],root,2)
            self.assertTrue((folder/'test.bz2.part.aria2').exists());self.assertFalse((folder/'test.bz2').exists())

class ReviewedRegistryDerivationTest(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name);self.downloads=self.root/'downloads';self.downloads.mkdir()
        self.output=self.root/'derived'
        self.old=('# wikidict-language-registry-v2\n# content-language\tur\n# mediawiki\n'
                  'ur\tUrdu\tur\n# reviewed-alias\tur\tOld reviewed spelling\told-policy\t'+'0'*64+'\n').encode()
        self.row=d.write_language_registry(self.downloads,'testwiktionary','20261001',self.old.decode(),'ur')
        self.source=self.downloads/'testwiktionary/20261001/language-registry.tsv'
        item=dict(wiki='testwiktionary',date='20261001',name='testwiktionary-20261001-pages-meta-current.xml.bz2',
                  url=d.BASE+'/testwiktionary/20261001/testwiktionary-20261001-pages-meta-current.xml.bz2',size=4,sha1='a'*40)
        self.manifest=dict(requested_editions=['testwiktionary'],files=[item],language_registries=[self.row],
                           failures=[],auxiliary_capture_roots={})
        self.manifest_path=self.downloads/'manifest.json';self.manifest_path.write_text(json.dumps(self.manifest)+'\n')
        self.raw=self.manifest_path.read_bytes();self.sha=hashlib.sha256(self.raw).hexdigest()
        self.original_stat=self.source.stat()

    def derive(self, selected=None):
        return d.derive_reviewed_language_registries(self.manifest_path,self.sha,self.downloads,self.output,
                                                   ['testwiktionary'],selected)

    def test_stale_registry_derives_immutable_manifest_and_existing_profile_lineage(self):
        with self.assertRaisesRegex(ValueError,'Stale reviewed'):d.validate_registry_file(self.downloads,self.row)
        path=self.derive();document=json.loads(path.read_bytes())
        selected=d.derived_registry_paths(document,self.downloads)[('testwiktionary','20261001')]
        expected=d.append_reviewed_language_aliases(''.join(line for line in self.old.decode().splitlines(keepends=True)
                                                          if not line.startswith('# reviewed-alias'))).encode()
        self.assertEqual(selected.read_bytes(),expected)
        row=document['language_registries'][0]
        self.assertEqual(d.validate_registry_file(self.downloads,row,document),selected)
        self.assertEqual(document['files'],self.manifest['files'])
        self.assertEqual(self.source.read_bytes(),self.old);self.assertEqual(self.manifest_path.read_bytes(),self.raw)
        self.assertEqual(self.source.stat().st_ino,self.original_stat.st_ino)
        lineage=json.loads(Path(row['derived_registry_lineage']['path']).read_bytes())
        rows=json.loads(Path(row['derived_registry_manifest']['path']).read_bytes())
        self.assertEqual(lineage['status'],'PASS');self.assertTrue(lineage['original_bytes_inodes_preserved'])
        self.assertEqual(lineage['source_row'],self.row);self.assertEqual(lineage['source']['sha256'],self.row['sha256'])
        self.assertEqual(lineage['rows'],row['derived_registry_manifest']);self.assertEqual(rows[0]['sha256'],row['sha256'])
        self.assertEqual(lineage['target']['sha256'],row['sha256'])
        # The maintained resolver consumes only the authenticated derived path;
        # normal namespace and manifest checks remain in force.
        import build_wiktionaries as builder
        namespace=self.downloads/'testwiktionary/20261001/namespace-registry.tsv'
        namespace.write_text('# wikidict-namespace-registry-v1\n# wiki\ttestwiktionary\n# dump-date\t20261001\n# content-language\tur\n0\t\t\tcase-sensitive\t0\t1\t0\t\tmain\tentries\n')
        actual=builder.resolve_edition_snapshot_options(document,{('testwiktionary','20261001'):[]},self.downloads)
        self.assertEqual(actual[('testwiktionary','20261001')]['auxiliary_snapshots']['language-registry'],selected)

    def test_source_authentication_tamper_conflicts_and_lineage_tamper_are_rejected(self):
        with self.assertRaisesRegex(ValueError,'authentication'):d.derive_reviewed_language_registries(
            self.manifest_path,'0'*64,self.downloads,self.output,['testwiktionary'])
        self.assertFalse(self.output.exists())
        self.source.write_bytes(self.old+b'changed')
        with self.assertRaisesRegex(ValueError,'differs from manifest'):self.derive()
        self.source.write_bytes(self.old)
        path=self.derive();document=json.loads(path.read_bytes())
        changed=json.loads(json.dumps(document));changed['language_registries'][0]['sha256']='0'*64
        with self.assertRaisesRegex(ValueError,'lineage or manifest'):d.derived_registry_paths(changed,self.downloads)
        selected=Path(document['language_registries'][0]['derived_registry']);selected.write_bytes(b'conflicting output')
        with self.assertRaisesRegex(ValueError,'Conflicting'):self.derive()
        self.assertEqual(selected.read_bytes(),b'conflicting output')
        self.assertEqual(self.source.read_bytes(),self.old);self.assertEqual(self.manifest_path.read_bytes(),self.raw)

    def test_exact_output_reconciliation_keeps_bytes_inodes_and_revalidates_authority(self):
        path=self.derive();files={str(p.relative_to(self.output)):(p.read_bytes(),p.stat().st_ino)for p in self.output.rglob('*')if p.is_file()}
        self.assertEqual(self.derive(),path)
        self.assertEqual(files,{str(p.relative_to(self.output)):(p.read_bytes(),p.stat().st_ino)for p in self.output.rglob('*')if p.is_file()})
        self.source.write_bytes(self.old.replace(b'Urdu',b'TAMP'))
        with self.assertRaisesRegex(ValueError,'differs from manifest'):self.derive()
        self.assertEqual(files,{str(p.relative_to(self.output)):(p.read_bytes(),p.stat().st_ino)for p in self.output.rglob('*')if p.is_file()})

    def test_explicit_capture_override_is_distinct_and_must_match_size_hash_and_header(self):
        capture=self.root/'captured-registry.tsv';captured=self.old.replace(b'Urdu',b'Captured Urdu')
        capture.write_bytes(captured);source=d._registry_reference(capture,captured)
        with patch.object(sys,'argv',['download_wiktionaries.py','--derive-reviewed-language-aliases',str(self.manifest_path),
                                     '--source-manifest-sha256',self.sha,'--output',str(self.output),
                                     '--source-registry',str(capture),'--source-registry-sha256',source['sha256']]), \
             patch.object(sys,'stderr',io.StringIO()):
            with self.assertRaises(SystemExit):d.main()
        self.assertFalse(self.output.exists())
        wrong=dict(source,sha256='0'*64)
        with self.assertRaisesRegex(ValueError,'descriptor mismatch'):self.derive(wrong)
        with self.assertRaisesRegex(ValueError,'descriptor mismatch'):self.derive(dict(source,bytes=len(captured)+1))
        bad=captured.replace(b'# content-language\tur',b'# content-language\tfr');capture.write_bytes(bad)
        with self.assertRaisesRegex(ValueError,'content language'):self.derive(d._registry_reference(capture,bad))
        capture.write_bytes(captured);path=self.derive(source);doc=json.loads(path.read_bytes())
        row=doc['language_registries'][0];lineage=json.loads(Path(row['derived_registry_lineage']['path']).read_bytes())
        self.assertTrue(lineage['explicit_capture_source']);self.assertEqual(lineage['source'],source)
        self.assertEqual(lineage['original_manifest_row'],self.row)
        self.assertNotEqual(lineage['source_row']['sha256'],self.row['sha256'])
        self.assertEqual(self.source.read_bytes(),self.old);self.assertEqual(capture.read_bytes(),captured)

    def test_maintained_cli_derives_then_resume_plan_uses_authenticated_manifest_without_network(self):
        with patch.object(sys,'argv',['download_wiktionaries.py','--derive-reviewed-language-aliases',str(self.manifest_path),
                                     '--source-manifest-sha256',self.sha,'--output',str(self.output),'--wikis','testwiktionary']), \
             patch.object(d,'snapshot',side_effect=AssertionError('no discovery')), \
             patch.object(d,'download_all',side_effect=AssertionError('no download')),patch('builtins.print'):
            d.main()
        path=self.output/'manifest.json';sha=hashlib.sha256(path.read_bytes()).hexdigest()
        with patch.object(sys,'argv',['download_wiktionaries.py','--resume','--plan','--output',str(self.downloads),
                                     '--input-manifest',str(path),'--input-manifest-sha256',sha,'--wikis','testwiktionary']), \
             patch.object(d,'download_all',side_effect=AssertionError('no download')),patch('builtins.print'):
            d.main()
        self.assertEqual(self.manifest_path.read_bytes(),self.raw)
        with self.assertRaisesRegex(ValueError,'Selected input manifest authentication'):d.load_input_manifest(path,'0'*64,self.downloads)


    def test_captured_resolver_uses_derived_registry_and_preserves_original_capture_guards(self):
        import build_wiktionaries as builder
        import namespace_registry_snapshot as namespace_projection
        from test_build_wiktionaries import write_magic_fixture
        import prepare_magic_words_int as int_magic
        import prepare_magic_words_language as language_magic
        import prepare_magic_words_lst as lst_magic
        root=self.root/'captured';root.mkdir();wiki,date='testwiktionary','20261001'
        item=self.manifest['files'][0]
        namespaces={str(i):dict(id=i,name=name,canonical=name,case='case-sensitive',content=i==0,
                                defaultcontentmodel='wikitext')for i,name in ((0,''),(10,'Template'),(14,'Category'))}
        inventory=[dict(id=row['id'],name=row['name'],case=row['case'])for row in namespaces.values()]
        query=dict(general=dict(wikiid=wiki,lang='ur',server='//test.wiktionary.org'),namespaces=namespaces,namespacealiases=[])
        xml=('<mediawiki><siteinfo><dbname>'+wiki+'</dbname><namespaces>'+''.join(
            '<namespace key="'+str(row['id'])+'" case="'+row['case']+'">'+row['name']+'</namespace>'
            for row in inventory)+'</namespaces></siteinfo></mediawiki>').encode()
        for name,raw in [('dump-siteinfo.xml',xml),('namespace-siteinfo.raw.json',json.dumps(dict(query=query)).encode()),
                         ('pagetable-dumpstatus.raw.json',b'{}'),('language-registry.tsv',self.old)]:
            (root/name).write_bytes(raw)
        sidecar=dict(wiki=wiki,date=date,output_sha256=hashlib.sha256(self.old).hexdigest())
        (root/'language-registry.manifest.json').write_text(json.dumps(sidecar))
        artifacts={name:builder.sha256_file(root/name)for name in ('dump-siteinfo.xml','namespace-siteinfo.raw.json',
                    'pagetable-dumpstatus.raw.json','language-registry.tsv','language-registry.manifest.json')}
        capture=dict(wiki=wiki,date=date,source_xml=item,namespace_mismatches=[],artifacts=artifacts,
                     dump_namespace_inventory=inventory,retrieved_utc='2026-10-18T00:00:00Z',
                     siteinfo_source_url='https://test.wiktionary.org/w/api.php',siteinfo_temporal_scope='synthetic-local-fixture')
        (root/'capture.complete.json').write_text(json.dumps(capture));namespace_projection.build(root)
        magic=write_magic_fixture(self.root/'magic-capture',wiki,date,parser_functions=True,content_language='ur',complete_magic_projection=True)
        int_root=magic.parent.parent/int_magic.DERIVED_DIRECTORY;int_magic.derive_snapshot(magic,int_root)
        language_root=magic.parent.parent/language_magic.DERIVED_DIRECTORY;language_magic.derive_snapshot(int_root,language_root)
        lst_magic.derive_snapshot(language_root,root/lst_magic.DERIVED_DIRECTORY)
        self.manifest['auxiliary_capture_roots']={wiki:'captured'}
        self.manifest_path.write_text(json.dumps(self.manifest)+'\n');self.raw=self.manifest_path.read_bytes();self.sha=hashlib.sha256(self.raw).hexdigest()
        path=self.derive();document=json.loads(path.read_bytes());selected=Path(document['language_registries'][0]['derived_registry'])
        options=builder.resolve_edition_snapshot_options(document,{(wiki,date):[item]},self.downloads,workspace=self.root)
        self.assertEqual(options[(wiki,date)]['auxiliary_snapshots']['language-registry'],selected)
        self.assertEqual((root/'language-registry.tsv').read_bytes(),self.old)
        with self.assertRaisesRegex(ValueError,'differs from pinned inventory'):
            builder.resolve_edition_snapshot_options(document,{(wiki,date):[item]},self.downloads,
                {'language-registry':root/'language-registry.tsv'},workspace=self.root)
        # Selecting the new registry must not exempt original captured artifacts.
        (root/'pagetable-dumpstatus.raw.json').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError,'changed capture artifact'):
            builder.resolve_edition_snapshot_options(document,{(wiki,date):[item]},self.downloads,workspace=self.root)


    def test_multi_edition_resume_authenticates_derivative_once_and_keeps_outputs_unchanged(self):
        other='otherwiktionary'
        other_old=self.old.replace(b'Urdu',b'Second Urdu')
        other_row=d.write_language_registry(self.downloads,other,'20261001',other_old.decode(),'ur')
        item=dict(self.manifest['files'][0],wiki=other,name=other+'-20261001-pages-meta-current.xml.bz2',
                  url=d.BASE+'/'+other+'/20261001/'+other+'-20261001-pages-meta-current.xml.bz2')
        self.manifest['requested_editions'].append(other);self.manifest['files'].append(item)
        self.manifest['language_registries'].append(other_row)
        self.manifest_path.write_text(json.dumps(self.manifest)+'\n')
        self.raw=self.manifest_path.read_bytes();self.sha=hashlib.sha256(self.raw).hexdigest()
        path=d.derive_reviewed_language_registries(self.manifest_path,self.sha,self.downloads,self.output,['testwiktionary',other])
        before={str(p.relative_to(self.output)):(p.read_bytes(),p.stat().st_ino)for p in self.output.rglob('*')if p.is_file()}
        document=json.loads(path.read_bytes());sha=hashlib.sha256(path.read_bytes()).hexdigest()
        with patch.object(sys,'argv',['download_wiktionaries.py','--resume','--plan','--output',str(self.downloads),
                                     '--input-manifest',str(path),'--input-manifest-sha256',sha,
                                     '--wikis','testwiktionary',other]), \
             patch.object(d,'derived_registry_paths',wraps=d.derived_registry_paths) as authenticated, \
             patch.object(d,'_reviewed_registry_plan',wraps=d._reviewed_registry_plan) as plans, \
             patch.object(d,'_validate_registry_file_path',wraps=d._validate_registry_file_path) as files, \
             patch.object(d,'download_all',side_effect=AssertionError('no download')),patch('builtins.print'):
            d.main()
        self.assertEqual(authenticated.call_count,1);self.assertEqual(plans.call_count,1)
        self.assertEqual(files.call_count,2)
        self.assertEqual({call.args[0]for call in files.call_args_list},
                         {Path(row['derived_registry'])for row in document['language_registries']})
        self.assertEqual(before,{str(p.relative_to(self.output)):(p.read_bytes(),p.stat().st_ino)for p in self.output.rglob('*')if p.is_file()})
        self.assertEqual(self.manifest_path.read_bytes(),self.raw);self.assertEqual(self.source.read_bytes(),self.old)
        self.assertEqual((self.downloads/other/'20261001/language-registry.tsv').read_bytes(),other_old)
        # The public API still authenticates lineage; it accepts no trusted map.
        forged=json.loads(json.dumps(document));forged['language_registries'][0]['derived_registry']=str(self.source)
        with self.assertRaisesRegex(ValueError,'lineage or manifest'):
            d.validate_registry_file(self.downloads,forged['language_registries'][0],forged)




class FigureOfficialSourceSelectionTests(unittest.TestCase):
    def test_dated_plan_fetches_only_requested_status(self):
        status = gzip.decompress((Path(__file__).parent /
            'testdata/gv-current-figure/dumpstatus.json.gz').read_bytes()).decode()
        with tempfile.TemporaryDirectory() as tmp:
            argv = ['download_wiktionaries.py', '--out', tmp, '--wikis', 'gvwiktionary',
                    '--date', '20261001', '--plan']
            with (patch.object(sys, 'argv', argv), patch.object(d, 'fetch', return_value=status) as fetch,
                  patch.object(d, 'language_registry_snapshot', return_value=('gv', 'registry'))):
                d.main()
            fetch.assert_called_once_with(f'{d.BASE}/gvwiktionary/20261001/dumpstatus.json')
            manifest = json.loads((Path(tmp) / 'manifest.json').read_text())
            self.assertEqual({row['date'] for row in manifest['files']}, {'20261001'})

        for invalid in ('{"jobs":{}}', status.replace('20261001', '20261020')):
            with patch.object(d, 'fetch', return_value=invalid) as fetch:
                with self.assertRaises(ValueError):
                    d.snapshot('gvwiktionary', d.JOBS, '20261001')
                fetch.assert_called_once_with(f'{d.BASE}/gvwiktionary/20261001/dumpstatus.json')

    def test_date_rejects_invalid_calendar_and_conflicting_modes(self):
        for args in (['20260229'], ['20261001', '--resume'], ['20261001', '--interwiki-map-only'],
                     ['20261001', '--derive-reviewed-language-aliases', 'manifest.json']):
            with (self.subTest(args=args), patch.object(sys, 'argv', ['download', '--date', *args]),
                  patch.object(sys, 'stderr', io.StringIO()) as stderr, self.assertRaises(SystemExit)):
                d.main()
            self.assertIn('--date', stderr.getvalue())


    def test_retained_generation_job_inventories_select_the_actual_members(self):
        base = Path(__file__).parent / 'testdata'
        for folder, wiki, xml_sha in [
                ('gv-current-figure', 'gvwiktionary', 'f624470195b8747f3bd499deed8eb619bafc277c'),
                ('ig-selected-figure-png', 'igwiktionary', '6594377ad4508fb2156743483b017af5c1b1cf4b')]:
            with self.subTest(wiki=wiki):
                root = base / folder
                status = gzip.decompress((root / 'dumpstatus.json.gz').read_bytes()).decode()
                with patch.object(d, 'fetch', side_effect=['href="20261099/ href="20261001/', status]) as fetch:
                    selected = d.snapshot(wiki, d.JOBS)
                self.assertEqual(fetch.call_args.args, (f'{d.BASE}/{wiki}/20261001/dumpstatus.json',))
                self.assertEqual(len(selected), 10)
                xml, = [item for item in selected if item['name'].endswith('.xml.bz2')]
                self.assertEqual(xml['sha1'], xml_sha)
                companions = [item for item in selected if (root / item['name']).is_file()]
                self.assertEqual(len(companions), 3)
                for item in companions:
                    payload = root / item['name']
                    self.assertEqual(payload.stat().st_size, item['size'])
                    self.assertEqual(d.digest(payload), item['sha1'])

    def test_done_job_without_files_cannot_select_a_partial_generation(self):
        status = gzip.decompress((Path(__file__).parent /
            'testdata/ig-selected-figure-png/dumpstatus.json.gz').read_bytes()).decode()
        newer = json.loads(status.replace('20261001','20261020'))
        for missing in ('metacurrentdump','imagelinkstable'):
            with self.subTest(job=missing):
                jobs = {**newer['jobs'], missing:{'status':'done','files':{}}}
                listing = 'href="20261020/ href="20261001/'
                with patch.object(d, 'fetch', side_effect=[listing, json.dumps({'jobs':jobs}), status]):
                    selected = d.snapshot('igwiktionary', d.JOBS)
                self.assertEqual({row['date'] for row in selected}, {'20261001'})
                self.assertEqual(len(selected), 10)
                with patch.object(d, 'fetch', side_effect=['href="20261020/', json.dumps({'jobs':jobs})]):
                    with self.assertRaisesRegex(ValueError, 'No complete snapshot'):
                        d.snapshot('igwiktionary', d.JOBS)

    def test_discovery_rejects_a_different_member_url_or_reused_filename(self):
        raw = gzip.decompress((Path(__file__).parent /
            'testdata/gv-current-figure/dumpstatus.json.gz').read_bytes())
        for failure, message in [('url','Unexpected dump URL'), ('duplicate','Duplicate selected'),
                                 ('size','Invalid checksum or size')]:
            with self.subTest(failure=failure):
                jobs = json.loads(raw)['jobs']
                xml, = jobs['metacurrentdump']['files'].values()
                if failure == 'url':
                    companion, = jobs['pagetable']['files'].values()
                    xml['url'] = companion['url']
                elif failure == 'size':
                    xml['size'] = True
                else:
                    jobs['imagelinkstable']['files'] = jobs['imagetable']['files']
                with patch.object(d, 'fetch', side_effect=['href="20261001/', json.dumps({'jobs':jobs})]):
                    with self.assertRaisesRegex(ValueError, message):
                        d.snapshot('gvwiktionary', d.JOBS)

    def test_normal_snapshot_includes_image_and_imagelinks_from_one_complete_date(self):
        wiki, date = 'rwwiktionary', '20261001'
        inventory = Path(__file__).parent / 'testdata/rw-current-figure-source/inventory.json'
        raw = json.loads(inventory.read_bytes())['dumpstatus_raw']
        with patch.object(d, 'fetch', side_effect=['href="20261001/', raw]):
            rows = d.snapshot(wiki, d.JOBS)
        self.assertEqual(len(rows), 10)
        self.assertEqual({row['date'] for row in rows}, {date})
        names = {row['name'] for row in rows}
        self.assertTrue({f'{wiki}-{date}-image.sql.gz', f'{wiki}-{date}-imagelinks.sql.gz'} <= names)

    def test_completed_job_cannot_substitute_another_source_from_the_same_generation(self):
        wiki, date = 'rwwiktionary', '20261001'
        inventory = Path(__file__).parent / 'testdata/rw-current-figure-source/inventory.json'
        raw = json.loads(inventory.read_bytes())['dumpstatus_raw']
        jobs = json.loads(raw)['jobs']
        for role, donor in [('metacurrentdump','articlesdump'), ('metacurrentdump','xmlstubsdump'),
                            ('imagelinkstable','iwlinkstable'), ('pagepropstable','pagetable')]:
            with self.subTest(role=role, donor=donor):
                changed = {**jobs, role:jobs[donor]}
                with self.assertRaisesRegex(ValueError, f'Unexpected member for {role}'):
                    d.files_from_status(wiki, date, [role], changed)

    def test_full_namespace_xml_role_accepts_numbered_page_ranges(self):
        wiki, date = 'testwiktionary', '20261001'
        names = [f'{wiki}-{date}-pages-meta-current{n}.xml-p{first}p{last}.bz2'
                 for n, first, last in [(1,1,999), (2,1000,1999)]]
        files = {name:dict(url=f'/{wiki}/{date}/{name}', size=24, sha1='a'*40) for name in names}
        jobs = {'metacurrentdump':dict(status='done', files=files)}
        self.assertEqual([row['name'] for row in d.files_from_status(wiki,date,['metacurrentdump'],jobs)],names)

    def test_missing_official_image_job_is_not_fabricated(self):
        wiki='viwiktionary';date='20261001'
        jobs={job:{'status':'done','files':{}}for job in d.JOBS if job!='imagetable'}
        with patch.object(d,'fetch',side_effect=['href="'+date+'/',json.dumps({'jobs':jobs})]),self.assertRaisesRegex(ValueError,'No complete snapshot'):
            d.snapshot(wiki,d.JOBS)


class SavedDiscoveryTests(unittest.TestCase):
    def test_saved_inventory_binds_wikimedia_sql_filenames_to_the_selected_edition(self):
        root = Path(__file__).parent/'testdata/ig-selected-figure-png'
        jobs = json.loads(gzip.decompress((root/'dumpstatus.json.gz').read_bytes()))['jobs']
        wiki, date = 'igwiktionary', '20261001'
        files = d.files_from_status(wiki,date,d.JOBS,jobs)
        def select(items):
            return d.select_manifest_files(dict(files=items,requested_editions=[wiki],
                source_inventory_sha256={wiki:d.source_inventory_sha256(items)}), [wiki])
        self.assertEqual(select(files),files)
        for role, project in [('image','commonswiki'),('linktarget','enwikibooks'),('imagelinks','zh-min-nanwiktionary')]:
            name = f'{wiki}-{date}-{role}.sql.gz'
            item = next(r for r in files if r['name']==name)
            raw = (root/name).read_bytes()
            self.assertEqual((len(raw),hashlib.sha1(raw).hexdigest()),(item['size'],item['sha1']))
            foreign = name.replace(wiki+'-',project+'-',1)
            crossed = dict(item,name=foreign,url=item['url'].removesuffix(name)+foreign)
            with self.subTest(role=role), self.assertRaisesRegex(ValueError,'filename differs'):
                select([crossed if r is item else r for r in files])

    def plan(self, root, xml_only=False, wiki='igwiktionary'):
        source = {'igwiktionary':'ig-selected-figure-png', 'gvwiktionary':'gv-current-figure'}[wiki]
        status = gzip.decompress((Path(__file__).parent /
            'testdata' / source / 'dumpstatus.json.gz').read_bytes()).decode()
        args = ['download_wiktionaries.py','--output',str(root),'--wikis',wiki,wiki,'--plan']
        if xml_only:
            args.append('--xml-only')
        code, language = ('ig','Igbo') if wiki == 'igwiktionary' else ('gv','Manx')
        registry = f'# wikidict-language-registry-v2\n# content-language\t{code}\n{code}\t{language}\t{code}\n'
        with patch.object(sys, 'argv', args), patch.object(d, 'fetch', side_effect=['href="20261001/',status]), \
             patch.object(d, 'language_registry_snapshot', return_value=(code,d.append_reviewed_language_aliases(registry))), \
             patch.object(d, 'download_all', side_effect=AssertionError('unexpected transfer')), patch('builtins.print'):
            d.main()
        return json.loads((root / 'manifest.json').read_bytes())

    def test_resume_preserves_the_discovered_jobs_even_with_a_recomputed_file_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            full = self.plan(root)
            xml = self.plan(root / 'xml', xml_only=True)
            for plan in (full, xml):
                self.assertEqual(d.select_manifest_files(plan), plan['files'])
            def repin(plan, rows):
                return dict(plan, files=rows, source_inventory_sha256={'igwiktionary': d.source_inventory_sha256(rows)})
            def resume(plan):
                (root / 'manifest.json').write_text(json.dumps(plan))
                with patch.object(sys, 'argv', ['download','--resume','--output',tmp,'--plan']), \
                     patch.object(d, 'fetch', side_effect=AssertionError('unexpected discovery')), \
                     patch.object(d, 'download_all', side_effect=AssertionError('unexpected transfer')):
                    d.main()
            for row in full['files']:
                with self.subTest(omitted=row['name']), self.assertRaisesRegex(ValueError, 'Missing dump job.*igwiktionary'):
                    resume(repin(full, [other for other in full['files'] if other != row]))
            with self.assertRaisesRegex(ValueError, 'Unexpected dump member'):
                resume(repin(xml, full['files']))
            self.assertEqual(set(full['dump_jobs']), set(d.JOBS))
            self.assertEqual(xml['dump_jobs'], ['metacurrentdump'])
            # Independent edition selection does not acquire or require the omitted role elsewhere.
            gv = self.plan(root / 'gv', wiki='gvwiktionary')
            combined = dict(full, requested_editions=['igwiktionary','gvwiktionary'], files=xml['files']+gv['files'],
                            source_inventory_sha256=xml['source_inventory_sha256']|gv['source_inventory_sha256'])
            self.assertEqual(d.select_manifest_files(combined, ['gvwiktionary']), gv['files'])
            with self.assertRaisesRegex(ValueError, 'Missing dump job.*igwiktionary'):
                d.select_manifest_files(combined)
            for invalid in (None, 'all', [], [['metacurrentdump']], ['pagetable'], ['metacurrentdump']*2,
                            ['metacurrentdump','unknown']):
                with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, 'Invalid dump job selection'):
                    d.select_manifest_files(dict(full, dump_jobs=invalid))
            legacy = repin(full, xml['files'])
            del legacy['dump_jobs']
            self.assertEqual(d.select_manifest_files(legacy), xml['files'])

    def test_resume_plan_needs_one_declared_registry_for_each_selected_dump_generation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            ig=self.plan(root)
            gv=self.plan(root,wiki='gvwiktionary')
            items=ig['files']+gv['files']
            hashes=ig['source_inventory_sha256']|gv['source_inventory_sha256']
            self.assertEqual(d.selected_registry_rows({'files':items},items),[])  # legacy, no registry claim
            first,second=ig['language_registries'][0],gv['language_registries'][0]
            # The stale generation carries *all the right registry bytes*. A
            # per-file checksum cannot establish that it serves the selected XML.
            old=dict(first,date='20260901')
            stale=root/old['wiki']/old['date']/old['name'];stale.parent.mkdir()
            stale.write_bytes((root/first['wiki']/first['date']/first['name']).read_bytes())
            for rows,subset,expected in [
                    ([first,second],[],2), ([second],[],None), ([first,first,second],[],None),
                    ([old,second],[],None), ([first,old,second],[],None),
                    ([old,second],['gvwiktionary'],1), ([],[],None)]:
                with self.subTest(rows=[(r['wiki'],r['date']) for r in rows],subset=subset):
                    manifest=dict(requested_editions=sorted(hashes),files=items,source_inventory_sha256=hashes,language_registries=rows)
                    (root/'manifest.json').write_text(json.dumps(manifest))
                    args=['download_wiktionaries.py','--output',str(root),'--resume','--plan']
                    if subset:args+=['--wikis',*subset]
                    with patch.object(sys,'argv',args), patch.object(d,'fetch',side_effect=AssertionError('network')), \
                         patch.object(d,'download_all',side_effect=AssertionError('transfer')), patch('builtins.print'), \
                         patch.object(d,'_validate_registry_file_path',wraps=d._validate_registry_file_path) as read:
                        if expected is None:
                            with self.assertRaisesRegex(ValueError,'registry inventory'): d.main()
                            read.assert_not_called()
                        else:
                            d.main()
                            self.assertEqual(read.call_count,expected)

    def test_resume_plan_rejects_lost_or_changed_members_before_acquisition(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            original = self.plan(root)
            rows = original['files']
            self.assertEqual(len(rows), 10)
            self.assertEqual(original['source_inventory_sha256']['igwiktionary'],
                             '1603effcd13949f409166e15220dc3c472797a9d24eb2fadb97407def7c11020')
            for label, subset in [
                    ('lost XML', [r for r in rows if not r['name'].endswith('.xml.bz2')]),
                    ('lost SQL', [r for r in rows if not r['name'].endswith('-imagelinks.sql.gz')]),
                    ('changed checksum', [dict(rows[0],sha1='0'*40), *rows[1:]]),
                    ('changed length', [dict(rows[0],size=rows[0]['size']+1), *rows[1:]])]:
                with self.subTest(label=label):
                    (root / 'manifest.json').write_text(json.dumps(dict(original, files=subset)))
                    with patch.object(sys, 'argv', ['download_wiktionaries.py','--output',tmp,'--resume','--plan']), \
                         patch.object(d, 'fetch', side_effect=AssertionError('unexpected rediscovery')), \
                         patch.object(d, 'download_all', side_effect=AssertionError('unexpected transfer')), \
                         self.assertRaisesRegex(ValueError, 'source inventory.*igwiktionary'):
                        d.main()
            self.assertEqual(d.select_manifest_files(dict(original, files=rows[::-1])), rows[::-1])

    def test_saved_edition_hash_cannot_join_two_dates_into_one_snapshot(self):
        # Actual dumpstatus rows, not another download. A companion relabeled
        # for a second date is an explicit negative, not a September artifact.
        wiki,date='gvwiktionary','20261001'
        folder=Path(__file__).with_name('testdata')
        def load(wiki,fixture):
            jobs=json.loads(gzip.decompress((folder/fixture/'dumpstatus.json.gz').read_bytes()))['jobs']
            return d.files_from_status(wiki,date,d.JOBS,jobs)
        rows=load(wiki,'gv-current-figure')
        other=load('igwiktionary','ig-selected-figure-png')
        self.assertEqual(d.source_inventory_sha256(rows),'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0')
        companion,=(item for item in rows if item['name'].endswith('-page.sql.gz'))
        def redated(item):
            return dict(item,date='20260901',name=item['name'].replace(date,'20260901'),
                        url=item['url'].replace(date,'20260901'))
        for crossed in ([redated(companion) if item is companion else item for item in rows],
                        [*rows,*map(redated,rows)]):
            hashes={wiki:d.source_inventory_sha256(crossed),'igwiktionary':d.source_inventory_sha256(other)}
            saved=dict(files=[*crossed,*other],requested_editions=list(hashes),source_inventory_sha256=hashes)
            for wanted in (None,[wiki]):
                with self.assertRaisesRegex(ValueError,'Mixed snapshot dates for gvwiktionary'):
                    d.select_manifest_files(saved,wanted)
            self.assertEqual(d.select_manifest_files(saved,['igwiktionary']),other)
            # File-only historical input remains a list of generations, not a
            # claim that the two dates are a single discovered edition snapshot.
            self.assertEqual(d.select_manifest_files(dict(files=crossed)),crossed)
        separate=[*rows,*map(redated,other)]
        self.assertEqual(d.select_manifest_files(dict(files=separate,source_inventory_sha256={
            wiki:d.source_inventory_sha256(rows),'igwiktionary':d.source_inventory_sha256(separate[len(rows):])})),separate)

    def test_one_damaged_edition_allows_an_independent_verified_subset(self):
        with tempfile.TemporaryDirectory() as tmp:
            ig = self.plan(Path(tmp) / 'ig')
            gv = self.plan(Path(tmp) / 'gv', wiki='gvwiktionary')
        hashes = ig['source_inventory_sha256'] | gv['source_inventory_sha256']
        self.assertEqual(hashes['gvwiktionary'], 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0')
        damaged = dict(requested_editions=sorted(hashes), files=ig['files'][1:] + gv['files'], source_inventory_sha256=hashes)
        self.assertEqual(d.select_manifest_files(damaged, ['gvwiktionary']), gv['files'])
        for requested in (None, ['igwiktionary']):
            with self.assertRaisesRegex(ValueError, 'inventory differs for igwiktionary'):
                d.select_manifest_files(damaged, requested)

    def test_xml_only_selection_remains_complete_without_sql(self):
        with tempfile.TemporaryDirectory() as tmp:
            manifest = self.plan(Path(tmp), xml_only=True)
            rows = d.select_manifest_files(manifest)
            self.assertEqual(manifest['source_inventory_sha256']['igwiktionary'],
                             '3524f326e14569874f27c5e3b0927fd3fe40da8ebb8ce0868ac150ed9953a8e0')
            self.assertEqual([(r['name'],r['sha1']) for r in rows],
                             [('igwiktionary-20261001-pages-meta-current.xml.bz2','6594377ad4508fb2156743483b017af5c1b1cf4b')])
            self.assertEqual(d.select_manifest_files({'files':rows}), rows)

    def test_offline_payload_check_reads_retained_sql_without_staging_missing_members(self):
        data=Path(__file__).parent/'testdata'
        sources=[('gvwiktionary','gv-current-figure','27317010adfaee2635170159ef60c5f158ae47ae8bdba56f3630d9133c80d0a6'),
                 ('igwiktionary','ig-selected-figure-png','88a013b337637e69be817052a2bda0e95d356e60f07997ffe837fef95cd80fca')]
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            args=['download','--resume','--plan','--output',tmp,'--wikis',*(wiki for wiki,_,_ in sources)]
            files=[]
            for wiki,folder,pin in sources:
                status=data/folder/'dumpstatus.json.gz'
                files+=d.files_from_status(wiki,'20261001',d.JOBS,json.loads(gzip.decompress(status.read_bytes()))['jobs'])
                args+=['--check-dumpstatus',str(status),pin,'--check-input-directory',str(status.parent)]
            saved=root/'manifest.json'
            saved.write_text(json.dumps({'files':files}))
            with patch.object(sys,'argv',args),patch.object(d,'download_all',side_effect=AssertionError('not a transfer')), \
                 patch('builtins.print') as printed,self.assertRaises(SystemExit) as incomplete:
                d.main()
            result=str(incomplete.exception)
            for wiki,total in [('gvwiktionary',50101),('igwiktionary',128794)]:
                self.assertIn(f'{wiki}/20261001: 3/10 input files verified ({total} bytes)',result)
                self.assertIn(wiki+'-20261001-pages-meta-current.xml.bz2: missing',result)
            self.assertEqual(result.count(': missing'),14)
            printed.assert_not_called()
            self.assertEqual(list(root.iterdir()),[saved])

    def test_offline_payload_check_distinguishes_good_corrupt_incomplete_and_linked_inputs(self):
        wiki,date='igwiktionary','20261001'
        name=f'{wiki}-{date}-pages-meta-current.xml.bz2'
        original=b'controlled compressed-byte identity'
        row=dict(wiki=wiki,date=date,name=name,url=f'{d.BASE}/{wiki}/{date}/{name}',
                 size=len(original),sha1=hashlib.sha1(original).hexdigest())
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); directory=root/'selected'; directory.mkdir()
            payload=directory/name; payload.write_bytes(original)
            (root/'manifest.json').write_text(json.dumps({'files':[row]}))
            status=root/'status.json'
            status.write_text(json.dumps({'jobs':{'metacurrentdump':{'status':'done','files':{name:row}}}}))
            args=['download','--resume','--plan','--xml-only','--output',tmp,'--wikis',wiki,
                  '--check-dumpstatus',str(status),hashlib.sha256(status.read_bytes()).hexdigest(),
                  '--check-input-directory',str(directory)]
            with patch.object(sys,'argv',args),patch.object(d,'download_all',side_effect=AssertionError('not a transfer')):
                with patch('builtins.print') as success:
                    d.main()
                success.assert_any_call(f'{wiki}/{date}: 1/1 input files verified ({len(original)} bytes)')
                for why,changed in [('SHA-1 mismatch',b'X'+original[1:]),('size mismatch',original[:-1])]:
                    payload.write_bytes(changed)
                    with self.assertRaisesRegex(SystemExit,why):
                        d.main()
                    self.assertEqual(payload.read_bytes(),changed)
                partial=directory/(name+'.part');payload.rename(partial)
                partial.write_bytes(original)
                with self.assertRaisesRegex(SystemExit,': missing'):
                    d.main()
                payload.symlink_to(partial)
                with self.assertRaisesRegex(SystemExit,'regular file'):
                    d.main()
                self.assertTrue(payload.is_symlink())
                self.assertEqual(partial.read_bytes(),original)

    def test_one_offline_resume_checks_every_selected_edition_against_its_own_status(self):
        data = Path(__file__).parent/'testdata'
        witnesses = [('gvwiktionary', data/'gv-current-figure/dumpstatus.json.gz',
                      '27317010adfaee2635170159ef60c5f158ae47ae8bdba56f3630d9133c80d0a6'),
                     ('igwiktionary', data/'ig-selected-figure-png/dumpstatus.json.gz',
                      '88a013b337637e69be817052a2bda0e95d356e60f07997ffe837fef95cd80fca')]
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            ig=self.plan(root)
            gv=self.plan(root,wiki='gvwiktionary')
            pins=ig['source_inventory_sha256']|gv['source_inventory_sha256']
            manifest=dict(ig,files=ig['files']+gv['files'],source_inventory_sha256=pins,
                          requested_editions=list(pins),language_registries=ig['language_registries']+gv['language_registries'])
            path=root/'manifest.json'
            path.write_text(json.dumps(manifest))
            def run(wikis, proofs):
                argv=['download','--output',tmp,'--resume','--plan','--wikis',*wikis]
                for _,file,digest in proofs:
                    argv.extend(['--check-dumpstatus',str(file),digest])
                with patch.object(sys,'argv',argv), patch.object(d,'fetch',side_effect=AssertionError('unexpected network')), \
                     patch.object(d,'download_all',side_effect=AssertionError('unexpected transfer')):
                    d.main()
            wikis=[w for w,_,_ in witnesses]
            before=path.read_bytes()
            with patch('builtins.print') as output:
                run(wikis,witnesses)
                self.assertEqual([call.args[0] for call in output.call_args_list],
                                 ['20 files in saved manifest',*[f'{w} source_inventory_sha256={pins[w]}' for w in wikis]])
            self.assertEqual(path.read_bytes(),before)
            for label,selected,proofs,error in [('short',wikis,witnesses[:1],SystemExit),
                    ('duplicate',[wikis[0]]*2,witnesses,SystemExit),('crossed',wikis,witnesses[::-1],ValueError),
                    ('corrupt-second',wikis,[witnesses[0],(*witnesses[1][:2],'0'*64)],ValueError)]:
                with self.subTest(label=label), patch('sys.stderr',new_callable=io.StringIO), \
                     patch('builtins.print') as output, self.assertRaises(error):
                    run(selected,proofs)
                output.assert_not_called()
            # Wrong SQL with a recomputed file-list digest still looks internally consistent.
            for row in manifest['files']:
                if row['wiki']==wikis[1] and row['name'].endswith('-redirect.sql.gz'):
                    row['sha1']='0'*40
            pins[wikis[1]]=d.source_inventory_sha256([r for r in manifest['files'] if r['wiki']==wikis[1]])
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError,'original dump status for igwiktionary'),patch('builtins.print') as output:
                run(wikis,witnesses)
            output.assert_not_called()

    def test_legacy_plan_is_checked_offline_against_an_independent_dated_status(self):
        status = Path(__file__).parent / 'testdata/ig-selected-figure-png/dumpstatus.json.gz'
        raw_sha = '88a013b337637e69be817052a2bda0e95d356e60f07997ffe837fef95cd80fca'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plan = self.plan(root)
            del plan['source_inventory_sha256'], plan['dump_jobs']
            saved = root / 'manifest.json'
            original = json.dumps(plan).encode()
            saved.write_bytes(original)
            argv = ['download','--resume','--plan','--output',tmp,'--wikis','igwiktionary',
                    '--check-dumpstatus',str(status),raw_sha]
            with patch.object(sys,'argv',argv), patch.object(d,'fetch',side_effect=AssertionError('unexpected network')), \
                 patch.object(d,'download_all',side_effect=AssertionError('unexpected transfer')), patch('builtins.print') as output:
                d.main()
                output.assert_any_call('igwiktionary source_inventory_sha256=1603effcd13949f409166e15220dc3c472797a9d24eb2fadb97407def7c11020')
                self.assertEqual(saved.read_bytes(),original)
                del plan['files'][1]
                damaged = json.dumps(plan).encode()
                saved.write_bytes(damaged)
                with self.assertRaisesRegex(ValueError,'manifest differs from the original dump status'):
                    d.main()
                self.assertEqual(saved.read_bytes(),damaged)
            with self.assertRaisesRegex(ValueError,'SHA-256 differs'):
                d.check_saved_status(plan['files'],d.JOBS,status,'0'*64)

    def test_kinyarwanda_status_in_the_retained_source_record(self):
        root = Path(__file__).parent / 'testdata/rw-current-figure-source'
        binding = next(row for row in json.loads((root/'source-bindings.json').read_bytes()) if row['leaf']=='inventory.json')
        original = (root/'inventory.json').read_bytes()
        self.assertEqual([len(original),hashlib.sha256(original).hexdigest()],binding['stored_pin'])
        inventory = json.loads(original)
        raw = inventory['dumpstatus_raw'].encode()
        # SHA-256 of the original HTTP body in the maintained WMF6 SQL inventory.
        status_pin = '8849670c6b3adeae4637e308b203ff91b26a45ae4e14dec82629ff608de04577'
        files = d.files_from_status('rwwiktionary','20261001',d.JOBS,json.loads(raw)['jobs'])
        by_name = {row['name']:row for row in files}
        self.assertEqual(len(by_name),10)
        for original in inventory['sources']:
            selected = by_name[original['name']]
            self.assertEqual((selected['size'], selected['sha1']), (original['size'], original['sha1']))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'dumpstatus.json'
            path.write_bytes(raw)
            self.assertEqual(d.check_saved_status(files, d.JOBS, path, status_pin),
                             '14709c647738885493c357922e865cdcfc2df5300f0bfe1ccc9c01aa62729b1d')
            with self.assertRaisesRegex(ValueError,'manifest differs'):
                d.check_saved_status(files, d.JOBS[:1], path, status_pin)


class ManifestSelectionTest(unittest.TestCase):
    def test_complete_current_xml_and_its_parts_are_alternatives(self):
        from edition_publication import verify_source_inventory
        from index_original_dump import ordered_parts

        wiki, date = 'rwwiktionary', '20261001'
        data = Path(__file__).parent / 'testdata'
        raw = json.loads((data/'rw-current-figure-source/inventory.json').read_bytes())['dumpstatus_raw']
        self.assertEqual(hashlib.sha256(raw.encode()).hexdigest(),
                         '8849670c6b3adeae4637e308b203ff91b26a45ae4e14dec82629ff608de04577')
        jobs = json.loads(raw)['jobs']
        whole, = d.files_from_status(wiki,date,('metacurrentdump',),jobs)
        zh = json.loads((data/'category-tree-siteinfo-element/capture.complete.json').read_bytes())['source_xml']

        def fresh(items):
            job = {'status':'done','files':{x['name']:x for x in items}}
            return d.files_from_status(wiki,date,('metacurrentdump',),{'metacurrentdump':job})
        def saved(items):
            return d.select_manifest_files(dict(files=items,source_inventory_sha256={wiki:d.source_inventory_sha256(items)}))
        def publication(items):
            rows = [[x[k] for k in ('wiki','date','name','size','sha1')] for x in items]
            verify_source_inventory(dict(edition=wiki,date=date,build_inputs=dict(files=rows)),d.source_inventory_sha256(items))
        def renamed(suffix):
            name = whole['name'].removesuffix('.xml.bz2') + suffix
            return dict(whole,name=name,url=whole['url'].rsplit('/',1)[0]+'/'+name)

        # The complete member and the split naming form are genuine; mixed
        # selections below are metadata counterexamples, not new corpus files.
        part = renamed('1.xml.bz2')
        ranged = renamed(zh['name'].split('-pages-meta-current')[1])
        for read in (fresh,saved,publication,ordered_parts):
            with self.subTest(read=read.__name__):
                read([whole])
                read([ranged,renamed('1.xml-p1p2999999.bz2')])
                read([part,renamed('2.xml.bz2')])
                for left,right in ((whole,part),(whole,ranged),(whole,renamed('.xml-p1p9.bz2')),(part,ranged)):
                    for items in ([left,right],[right,left]):
                        with self.subTest(names=[i['name'] for i in items]), self.assertRaisesRegex(ValueError,'XML.*partition'):
                            read(items)

    def test_xml_parts_cannot_share_a_page_before_transfer_or_from_a_saved_selection(self):
        source = json.loads((Path(__file__).parent/'testdata/category-tree-siteinfo-element/capture.complete.json').read_bytes())['source_xml']
        wiki,date = source['wiki'],source['date']
        def part(span, owner=wiki):
            name = source['name'].replace(wiki,owner).replace('p3000001p3541108',span)
            return dict(source,wiki=owner,name=name,url=f'{d.BASE}/{owner}/{date}/{name}')
        def fresh(items):
            status={'metacurrentdump':{'status':'done','files':{x['name']: x for x in items}}}
            return d.files_from_status(wiki,date,('metacurrentdump',),status)
        def saved(items, wanted=None):
            by_owner={x['wiki'] for x in items}
            pins={owner:d.source_inventory_sha256([x for x in items if x['wiki']==owner]) for owner in by_owner}
            return d.select_manifest_files(dict(files=items,requested_editions=sorted(by_owner),source_inventory_sha256=pins),wanted)
        before = part('p10p3000000')
        for read in (fresh,saved):
            with self.subTest(read=read.__name__):
                self.assertEqual({r['name'] for r in read([source,before])},{source['name'],before['name']})
                for span in ('p10p3000001','p3200000p3200000','p4000000p3900000'):
                    with self.subTest(span=span), self.assertRaisesRegex(ValueError,'XML page ranges'):
                        read([source,part(span)])
        # Page IDs belong to a wiki. A second edition may use the same range;
        # an explicitly unselected damaged edition does not poison this one.
        other = part('p3000001p3541108','itwiktionary')
        self.assertEqual(saved([source,other]),[source,other])
        self.assertEqual(saved([other,source,part('p3000000p3000001')],['itwiktionary']),[other])


    @staticmethod
    def file(wiki):
        return dict(wiki=wiki,date='20261001',name=wiki+'-20261001-pages-meta-current.xml.bz2',url='https://dumps.wikimedia.org/'+wiki+'/20261001/'+wiki+'-20261001-pages-meta-current.xml.bz2',size=4,sha1='a'*40)
    def test_all_fails_on_discovery_failure_and_missing_inventory(self):
        files=[self.file('enwiktionary')]
        with self.assertRaisesRegex(ValueError,'Incomplete edition discovery'):
            d.select_manifest_files(dict(files=files,failures=['frwiktionary: unavailable']))
        with self.assertRaisesRegex(ValueError,'Unknown editions'):
            d.select_manifest_files(dict(files=files,requested_editions=['enwiktionary','frwiktionary']))
    def test_explicit_subset_does_not_download_unrequested_editions(self):
        en=self.file('enwiktionary');fr=self.file('frwiktionary')
        self.assertEqual(d.select_manifest_files(dict(files=[en,fr]),['enwiktionary']),[en])
        self.assertEqual(d.select_manifest_files(dict(files=[en],requested_editions=['enwiktionary','frwiktionary'],failures=['frwiktionary: unavailable']),['enwiktionary']),[en])
        with self.assertRaisesRegex(ValueError,'Selected edition discovery failed'):
            d.select_manifest_files(dict(files=[en],failures=['enwiktionary: unavailable']),['enwiktionary'])
    def test_empty_and_undeclared_manifests_are_not_success(self):
        with self.assertRaises(ValueError):d.select_manifest_files(dict(files=[]))
        with self.assertRaisesRegex(ValueError,'undeclared'):
            d.select_manifest_files(dict(files=[self.file('enwiktionary')],requested_editions=['frwiktionary']))
    def test_selected_generation_and_member_identity_before_work(self):
        entry = self.file('itwiktionary')
        def select(entries, wanted=None):
            return d.select_manifest_files(dict(files=entries), wanted)
        for date in ('20260229', '20261301', '00000229'):
            invalid = {key:value.replace('20261001', date) if isinstance(value, str) else value
                       for key, value in entry.items()}
            with self.subTest(date=date), self.assertRaisesRegex(ValueError, 'snapshot identity'):
                select([invalid])
        for before, after in [('itwiktionary','frwiktionary'), ('20261001','20260901')]:
            name = entry['name'].replace(before, after)
            wrong = dict(entry, name=name, url=entry['url'].rsplit('/', 1)[0] + '/' + name)
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'filename.*generation'):
                select([wrong])
        for second in (entry, dict(entry, sha1='b' * 40)):
            with self.assertRaisesRegex(ValueError, 'Duplicate selected dump member'):
                select([entry, second])
        other = self.file('frwiktionary')
        self.assertEqual(select([other, other, entry], ['itwiktionary']), [entry])
        leap = {key:value.replace('20261001','20240229') if isinstance(value, str) else value
                for key, value in entry.items()}
        self.assertEqual(select([leap, other]), [leap, other])

    def test_required_jobs_include_page_table_for_category_tree(self):
        self.assertIn('pagetable',d.JOBS)


if __name__ == '__main__':
    unittest.main()
