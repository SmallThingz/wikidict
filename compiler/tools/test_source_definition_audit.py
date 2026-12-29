import bz2
from copy import deepcopy
import hashlib
import json
import tempfile
import unittest
from contextlib import ExitStack, closing
from pathlib import Path
from unittest.mock import patch
from xml.etree import ElementTree as ET

import source_definition_audit as source_audit
from source_definition_audit import (SourceDefinitions, compiled_emphasis, compiled_line, definitions,
                                     localized_language_codes, registry_link_trail, simple_line, source_actions_match, source_line)


class CherokeeBodyImageTests(unittest.TestCase):
    def test_exact_original_selection_only(self):
        row = ['chrwiktionary', '20261001', source_audit.CHR_BODY_IMAGE_MEMBER, 366003,
               '10bf199f5a19af31bd1b980e9ab7b5db9e109631']
        def selected(rows):
            return source_audit.chr_body_image_member(dict(edition=row[0], date=row[1], build_inputs=dict(files=rows)))
        self.assertTrue(selected([row]))
        self.assertTrue(selected([row, [*row[:2], 'chrwiktionary-20261001-page.sql.gz', 1, '0'*40]]))
        self.assertFalse(selected([row, row]))
        self.assertFalse(selected([[*row[:-1], '0'*40]]))
        self.assertFalse(selected([[*row[:3], row[3]+1, row[4]]]))

    def test_source_case_binds_revision_bytes_and_file_operation(self):
        case = source_audit.load_chr_body_images(source_audit.CHR_BODY_IMAGE_ORACLE.read_bytes())['☄'].copy()
        raw = '{{-mul-}}\n[[File:comet symbol (fixed width).svg|80px|right|frameless|{{PAGENAME}}]]\n==ᎪᏟᏍᏙᏗ==\n'
        case['raw_sha256'] = hashlib.sha256(raw.encode()).hexdigest()
        source_audit.check_chr_body_image_source(case, case['page'], case['revision'], raw)
        for page, revision, source in ((case['page']+1, case['revision'], raw),
                                       (case['page'], case['revision']+1, raw),
                                       (case['page'], case['revision'], raw+'extra')):
            with self.assertRaisesRegex(ValueError,'source differs'):
                source_audit.check_chr_body_image_source(case, page, revision, source)
        for modified in (raw.replace('80px','81px'), raw.replace('File:comet','File:Comet')):
            with self.assertRaisesRegex(ValueError,'source differs'):
                source_audit.check_chr_body_image_source(dict(case, raw_sha256=hashlib.sha256(modified.encode()).hexdigest()),
                                                        case['page'], case['revision'], modified)

    def test_all_eighteen_native_body_shapes_and_disallowed_owners(self):
        raw = source_audit.CHR_BODY_IMAGE_ORACLE.read_bytes()
        with self.assertRaisesRegex(ValueError, 'differs from reviewed input'):
            source_audit.load_chr_body_images(raw+b'\n')
        cases = source_audit.load_chr_body_images(raw)
        self.assertEqual(len(cases), 18)
        for case in cases.values():
            with self.subTest(title=case['title']):
                span = dict(kind='link', target='File:'+case['file'], image=dict(file=case['file'], width_px=80))
                def body(*blocks):
                    return dict(sections=[dict(title=case['section'], level=case['level'], blocks=blocks)])
                paragraph = dict(kind='paragraph', spans=[span])
                inspect = lambda entry: tuple(source_audit.chr_body_image_counts(entry, case).values())
                for block in (paragraph, dict(kind='container', container=dict(blocks=[paragraph])),
                              dict(kind='paragraph', figure=dict(image_span=span)),
                              dict(kind='paragraph', flow=[dict(kind='inline', spans=[span])]),
                              dict(kind='paragraph', flow=[dict(kind='scope', scope=dict(parts=[
                                   dict(kind='figure', figure=dict(image_span=span))]))])):
                    self.assertEqual(inspect(body(block)), (1,1,1,1))
                link_only = dict(kind='link', target=span['target'])
                self.assertEqual(inspect(dict(body(dict(kind='paragraph', spans=[link_only])),
                                              media=[dict(kind='image', file=case['file'])])), (1,1,0,0))
                for block in (dict(kind='heading', spans=[span]),
                              dict(kind='table', table=dict(rows=[dict(cells=[dict(spans=[span])])])),
                              dict(kind='paragraph', figure=dict(caption=[span], caption_blocks=[paragraph]))):
                    self.assertEqual(inspect(body(block)), (1,0,0,0))
                self.assertEqual(inspect(dict(body(), references=[dict(blocks=[paragraph])])), (1,0,0,0))
                wrong_section = body(paragraph)
                wrong_section['sections'][0]['level'] += 1
                self.assertEqual(inspect(wrong_section), (0,0,0,0))
                duplicated_section = body(paragraph)
                duplicated_section['sections'] *= 2
                self.assertEqual(inspect(duplicated_section), (2,0,0,0))
                self.assertEqual(inspect(body(paragraph, paragraph)), (1,2,2,2))
                for mutation in (dict(target_fragment='part'), dict(target='Different'),
                                 dict(image=dict(file=case['file'], width_px=81)),
                                 dict(image=dict(file='Different', width_px=80))):
                    invalid = deepcopy(paragraph)
                    invalid['spans'][0].update(mutation)
                    self.assertEqual(inspect(body(invalid))[-1], 0)


class SourceDefinitionTests(unittest.TestCase):


    def test_empty_publication_audits_selected_xml_without_inventing_a_language_catalog(self):
        from audit_checkpoint import AuditCheckpoint
        with tempfile.TemporaryDirectory() as td, ExitStack() as stack:
            root=Path(td)/'empty';root.mkdir()
            name='piwiktionary-20261001-pages-meta-current.xml.bz2'
            # Private test selection, not the archived Pali dump.
            raw=bz2.compress(b'<mediawiki><page><title>Main Page</title><ns>0</ns><id>1</id>'
                             b'<revision><id>7</id><text>Welcome.</text></revision></page></mediawiki>')
            dump=Path(td)/name;dump.write_bytes(raw)
            sha=hashlib.sha1(raw).hexdigest()
            manifest=dict(edition='piwiktionary',date='20261001',status='empty',blobs=0,publication_files={},
                          build_inputs=dict(files=[['piwiktionary','20261001',name,len(raw),sha]]))
            (root/'complete.json').write_text(json.dumps(manifest))
            cp=AuditCheckpoint(stack,Path(td)/'audit.sqlite',{'test':'catalogless'});cp.guard=lambda:None
            expected=dict(name=name,bytes=len(raw),sha1=sha,sha256=hashlib.sha256(raw).hexdigest())
            with closing(SourceDefinitions('',root,[dump],checkpoint=cp)) as audit:
                self.assertEqual(audit.namespace_rows,{'0':1})
                self.assertEqual(audit.single_empty_xml,expected)
            with patch('source_definition_audit.bz2.BZ2File',side_effect=AssertionError('XML replayed')), \
                 closing(SourceDefinitions('',root,[dump],checkpoint=cp)) as resumed:
                self.assertEqual(resumed.single_empty_xml,expected)
            self.assertFalse((root/'languages.tsv').exists())
            (root/'aliases.wikblb').touch()
            with self.assertRaisesRegex(ValueError,'Empty publication contains'):
                SourceDefinitions('',root,[dump])
            (root/'aliases.wikblb').unlink()
            (root/'languages.tsv').write_text('heading\n')
            with self.assertRaisesRegex(ValueError,'unlisted language catalog'):
                SourceDefinitions('',root,[dump])
            (root/'languages.tsv').unlink()
            (root/'.incomplete').touch()
            with self.assertRaisesRegex(ValueError,'Unfinished publication'):
                SourceDefinitions('',root,[dump])
            (root/'.incomplete').unlink()
            for bad in (None,dict(expected,bytes=True),dict(expected,name='other.xml.bz2'),dict(expected,sha256='bad')):
                cp.put('single_empty_xml',bad)
                with self.assertRaisesRegex(ValueError,'Invalid source checkpoint empty XML archive'):
                    SourceDefinitions('',root,[dump],checkpoint=cp)
            manifest['publication_files']['languages.tsv']={}
            (root/'complete.json').write_text(json.dumps(manifest))
            with self.assertRaises(FileNotFoundError):
                SourceDefinitions('',root,[dump])
            manifest['publication_files'].clear()
            manifest['status']='built'
            (root/'complete.json').write_text(json.dumps(manifest))
            with self.assertRaises(FileNotFoundError):
                SourceDefinitions('',root,[dump])

    def test_manx_noun_source_compares_the_entire_owned_sense_list(self):
        # One original article and edited negative controls. This small test
        # member is not the original snapshot; simulate its pin only below.
        raw = '{{=vi=}}\n{{-noun-}}\n{{pn}}\n# [[ushag]], [[eean]]'
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\nUnclassified\n')
            name = 'gvwiktionary-20261001-pages-meta-current.xml.bz2'
            pages = [('chim',raw),('bröd','{{=sv=}}\n{{-noun-}}\n{{pn}} {{n}}\n# [[arran]]')]
            pages.append(('nước', "{{=vi=}}\n{{-noun-}}\n{{pn}}\n# [[ushtey]], [[soo]]\n# [[çheer]] ''(ashoon)''"))
            for i, bad in enumerate((raw.replace('{{=vi=}}','{{=unknown=}}'), raw+'\n{{-syn-}}',
                                     raw+'\n# {{generated}}',raw.replace('\n','\u2028'),
                                     raw.replace('{{pn}}','{{pn|another}}'),raw.replace('[[eean]]','[[open'))):
                pages.append((f'other{i}',bad))
            doc = ET.Element('mediawiki',xmlns='http://www.mediawiki.org/xml/export-0.11/',version='0.11')
            ET.SubElement(ET.SubElement(doc,'siteinfo'),'dbname').text = 'gvwiktionary'
            for i,(title,src) in enumerate(pages,1):
                page = ET.SubElement(doc,'page')
                for key,val in [('id',str(i)),('title',title),('ns','0')]:
                    ET.SubElement(page,key).text = val
                rev = ET.SubElement(page,'revision')
                for key,val in [('id',str(100+i)),('model','wikitext'),('format','text/x-wiki'),('text',src)]:
                    ET.SubElement(rev,key).text = val
            dump = root/name
            data = bz2.compress(ET.tostring(doc))
            dump.write_bytes(data)
            sha = hashlib.sha1(data).hexdigest()
            row = ['gvwiktionary','20261001',name,len(data),sha]
            (root/'complete.json').write_text(json.dumps(dict(edition=row[0],date=row[1],build_inputs=dict(files=[row]))))
            with closing(SourceDefinitions(':memory:',root,[dump])) as other:
                self.assertEqual(other.report()['eligible'],0)
            with patch('source_definition_audit.MANX_NOUN_XML_SHA1',sha), closing(SourceDefinitions(':memory:',root,[dump])) as audit:
                report = audit.report()
                self.assertEqual([(x['title'],x['page'],x['revision'],x['line']) for x in report['examples']],
                                 [('chim','1','101',4),('bröd','2','102',4),('nước','3','103',4),('nước','3','103',5)])
                spans = [dict(kind='link',text='ushag',target='ushag'),dict(kind='text',text=', '),
                         dict(kind='link',text='eean',target='eean')]
                sense = dict(kind='definition',list_path='#',spans=spans)
                def observe(code,blocks):
                    audit.observe(dict(title='chim',language='Vietnamese',language_code=code,kind='language',
                                       sections=[dict(blocks=blocks)]))
                    return audit.report()['matched']
                for code,blocks in [('sv',[sense]), ('vi',[sense,sense]), ('vi',[dict(sense,list_path='##')]),
                                    ('vi',[dict(sense,spans=[*spans[:2],dict(spans[2],target='ushag')])])]:
                    self.assertEqual(observe(code,blocks),0)
                self.assertEqual(observe('vi',[sense]),1)
                a = dict(sense,spans=[dict(kind='link',text='ushtey',target='ushtey'),spans[1],
                                       dict(kind='link',text='soo',target='soo')])
                b = dict(sense,spans=[dict(kind='link',text='çheer',target='çheer'),dict(kind='text',text=' '),
                                       dict(kind='text',text='(ashoon)',italic=True)])
                for defs,matched in [([a,a],1),([b,b],1),([b,a],1),([a,b],3)]:
                    audit.observe(dict(title='nước',language='Vietnamese',language_code='vi',kind='language',
                                       sections=[dict(blocks=defs)]))
                    self.assertEqual(audit.report()['matched'],matched)
                receipt = dict(xml_sha1=sha,pages=3,definitions=4,organized_pages=0,other_language_pages=1,exclusive_sense_roles=True,language_section_roots=True,
                               table_sha256='54cf5f8613760423cb23555253fa2e7be265aee28599367061162b6a101746a0')
                self.assertEqual(audit.report()['direct_noun_lists'],receipt)
                org = dict(lexemes=[dict(kind='Noun',language='Vietnamese',section=1,
                                         introduction=[0],definitions=[dict(block=1),dict(block=2)])],other_sections=[])
                head = dict(kind='paragraph',spans=[dict(kind='text',text='nước',bold=True)])
                root_heading = dict(title='Vietnamish',level=2,blocks=[])
                entry = dict(title='nước',language='Vietnamese',language_code='vi',kind='language',
                             sections=[root_heading,dict(title='Ennymockle',level=3,blocks=[head,a,b])])
                for refs in ([dict(block=2),dict(block=1)], [dict(block=1),dict(block=2,parent=0)],
                             [dict(block=True),dict(block=2)], [dict(block=1,block_path=[0]),dict(block=2)],
                             *([dict(block=1,**{role:[2]}),dict(block=2)] for role in ('quotations','examples','notes'))):
                    audit.observe(dict(entry,organization=dict(org,lexemes=[dict(org['lexemes'][0],definitions=refs)])))
                    self.assertEqual(audit.report()['direct_noun_lists'],receipt)
                for change in [dict(introduction=[]),dict(introduction=[False]),dict(introduction=[1]),
                               dict(introduction_paths=[[0]]),dict(other_blocks=[0]),dict(other_blocks=[2])]:
                    audit.observe(dict(entry,organization=dict(org,lexemes=[dict(org['lexemes'][0],**change)])))
                    self.assertEqual(audit.report()['direct_noun_lists'],receipt)
                for spans in [[dict(kind='text',text='nước')], [dict(kind='link',text='nước',bold=True,target='nước')],
                              [dict(kind='text',text='nước',bold=True,font_scale=0)],
                              [*head['spans'],dict(kind='text',text=' ')]]:
                    bad = dict(entry['sections'][1],blocks=[dict(head,spans=spans),a,b])
                    audit.observe(dict(entry,organization=org,sections=[root_heading,bad]))
                    self.assertEqual(audit.report()['direct_noun_lists'],receipt)
                pos = entry['sections'][1]
                for prefix in ([],[dict(root_heading,title='Bascish')],[root_heading,root_heading],
                               [root_heading,dict(root_heading,level=1)]):
                    lex = dict(org['lexemes'][0],section=len(prefix))
                    audit.observe(dict(entry,sections=[*prefix,pos],organization=dict(org,lexemes=[lex])))
                    self.assertEqual(audit.report()['direct_noun_lists'],receipt)
                audit.observe(dict(entry,organization=org))
                self.assertEqual(audit.report()['direct_noun_lists'],dict(receipt,organized_pages=1))
                # Reading the right source does not authorize *also* filing
                # its single-owner article in another language collection.
                audit.observe(dict(entry,kind='supplemental',language='Swedish',language_code='sv'))
                self.assertEqual(audit.report()['direct_noun_lists']['organized_pages'],1)
                audit.observe(dict(entry,language='Swedish',language_code='sv'))
                self.assertEqual(audit.report()['direct_noun_lists']['organized_pages'],0)
                audit.observe(dict(entry,organization=org))
                self.assertEqual(audit.report()['direct_noun_lists'],dict(receipt,other_language_pages=2))



    def test_distinct_xml_page_ids_span_all_selected_current_members(self):
        from audit_checkpoint import AuditCheckpoint

        current = '<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
        site = '<siteinfo><dbname>gvwiktionary</dbname></siteinfo>'
        def page(ns, title, ident, revision):
            field = '' if ident is None else f'<id>{ident}</id>'
            return (f'<page><title>{title}</title><ns>{ns}</ns>{field}'
                    f'<revision><id>{revision}</id><text/></revision></page>')
        word = page(0, 'karr', 2499, 13092)
        template = page(10, 'Clowan:Sitesupportpage', 17, 31)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            def read(parts, checkpoint=None):
                rows, dumps = [], []
                for i, (header, pages) in enumerate(parts,1):
                    payload = bz2.compress((header+site+pages+'</mediawiki>').encode())
                    path = root/f'gvwiktionary-20261001-pages-meta-current{i}.xml.bz2'
                    path.write_bytes(payload)
                    rows.append(['gvwiktionary','20261001',path.name,len(payload),hashlib.sha1(payload).hexdigest()])
                    dumps.append(path)
                (root/'complete.json').write_text(json.dumps(dict(edition='gvwiktionary',date='20261001',build_inputs=dict(files=rows))))
                return SourceDefinitions(':memory:',root,dumps,checkpoint=checkpoint)

            for parts in [[(current,word+word)], [(current,word),(current,page(10,'Other','02499',31))]]:
                with self.subTest(parts=parts), self.assertRaisesRegex(ValueError,'Duplicate XML page ID 2499'):
                    with closing(read(parts)):
                        pass
            for ident in (None,'0',str(1<<64)):
                with self.subTest(ident=ident), self.assertRaisesRegex(ValueError,'XML page ID'):
                    with closing(read([(current,page(10,'Other',ident,31))])):
                        pass
            # Unranged legacy fragments can contribute a row without proving a page ID.
            parts = [(current,word+template),(current,page(10,'Far',(1<<64)-1,200)),
                     ('<mediawiki>',page(10,'Partial',None,100))]
            with ExitStack() as stack:
                cp = AuditCheckpoint(stack,root/'progress.sqlite',{'case':'distinct XML IDs'})
                cp.guard = lambda:None
                with closing(read(parts,cp)) as selected:
                    self.assertEqual((selected.namespace_rows,selected.xml_distinct_page_id_rows),({'0':1,'10':3},3))
                    self.assertIsNone(selected.xml_page_ids_index_sha256)
                with patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('XML replayed')):
                    with closing(read(parts,cp)) as resumed:
                        self.assertEqual(resumed.xml_distinct_page_id_rows,3)
                    for bad in (True,-1,5):
                        cp.put('xml_distinct_page_id_rows',bad)
                        with self.assertRaisesRegex(ValueError,'checkpoint XML distinct page ID'):
                            read(parts,cp)

    def test_unpaired_current_revision_ids_cannot_be_shared_across_selected_parts(self):
        with tempfile.TemporaryDirectory() as td:
            root=Path(td)
            (root/'languages.tsv').write_bytes(b'heading\n')
            wiki,date='gvwiktionary','20261001'
            for second,collision in [('02203',True),('2245',False)]:
                dumps=[]; files=[]
                for i,(pid,rev,ns) in enumerate([(17,'2203',10),(59,second,0)],1):
                    name=f'{wiki}-{date}-pages-meta-current{i}.xml.bz2'
                    xml=(f'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
                         f'<page><title>P{pid}</title><ns>{ns}</ns><id>{pid}</id><revision><id>{rev}</id><text/></revision></page></mediawiki>')
                    raw=bz2.compress(xml.encode()); path=root/name; path.write_bytes(raw); dumps.append(path)
                    files.append([wiki,date,name,len(raw),hashlib.sha1(raw).hexdigest()])
                (root/'complete.json').write_text(json.dumps(dict(edition=wiki,date=date,build_inputs={'files':files})))
                if collision:
                    with self.assertRaisesRegex(ValueError,'Duplicate XML current revision ID 2203'):
                        with closing(SourceDefinitions(':memory:',root,dumps)): pass
                else:
                    with closing(SourceDefinitions(':memory:',root,list(reversed(dumps)))) as checked:
                        self.assertEqual(checked.namespace_rows,{'0':1,'10':1})

    def test_each_xml_members_internal_database_must_match_its_selected_edition(self):
        zh = (Path(__file__).with_name('testdata')/'category-tree-siteinfo-element/dump-siteinfo.xml').read_bytes()
        self.assertEqual(hashlib.sha256(zh).hexdigest(),'c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07')
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            for edition, second in [('zhwiktionary',zh), ('itwiktionary',zh),
                                    ('zhwiktionary',zh.replace(b'zhwiktionary</dbname>',b'zhwiktionary</dbname><dbname>zhwiktionary</dbname>'))]:
                with self.subTest(edition=edition, duplicate=second!=zh):
                    members, dumps = [], []
                    for i,xml in enumerate((zh.replace(b'zhwiktionary</dbname>',edition.encode()+b'</dbname>'),second),1):
                        path = root/f'{edition}-20261001-pages-meta-current{i}.xml-p{i}p{i}.bz2'
                        data = bz2.compress(xml)
                        path.write_bytes(data)
                        members.append([edition,'20261001',path.name,len(data),hashlib.sha1(data).hexdigest()])
                        dumps.append(path)
                    (root/'complete.json').write_text(json.dumps(dict(edition=edition,date='20261001',build_inputs=dict(files=members))))
                    if edition=='zhwiktionary' and second==zh:
                        with closing(SourceDefinitions('',root,dumps)) as selected:
                            self.assertEqual(selected.inputs,{p.name:m[-1] for p,m in zip(dumps,members)})
                    else:
                        with self.assertRaisesRegex(ValueError,'XML site database'), closing(SourceDefinitions('',root,dumps)):
                            pass

    def test_xml_only_current_pages_cannot_borrow_a_revision_owner_or_skip_its_identity(self):
        header = (Path(__file__).with_name('testdata')/'category-tree-siteinfo-element/dump-siteinfo.xml').read_bytes()
        self.assertEqual(hashlib.sha256(header).hexdigest(),'c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07')
        # Reuse the actual dated Chinese page/revision coordinates. Mutations
        # are private parser controls, not the original article or its output.
        fields = (Path(__file__).with_name('testdata')/'zh-kanakan159/page.index-row.tsv').read_text().split('\t')
        title,pid,rid = fields[3],fields[5],fields[6]
        self.assertEqual((title,pid,rid),('kanakan','1500005','9816799'))
        identity = f'<id>{rid}</id>'
        def rev(body):
            return '<revision>'+body+'</revision>'
        slot = '<model>wikitext</model><format>text/x-wiki</format><text deleted="deleted"/>'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/'languages.tsv').write_text('heading\n')
            dump = root/'zhwiktionary-20261001-pages-meta-current.xml.bz2'
            def check(body,ns=0):
                page = f'<page xmlns:x="urn:extension"><title>{title}</title><ns>{ns}</ns><id>{pid}</id>{body}</page>'
                payload = bz2.compress(header.replace(b'</mediawiki>',page.encode()+b'</mediawiki>'))
                dump.write_bytes(payload)
                member = ['zhwiktionary','20261001',dump.name,len(payload),hashlib.sha1(payload).hexdigest()]
                (root/'complete.json').write_text(json.dumps(dict(edition=member[0],date=member[1],build_inputs=dict(files=[member]))))
                with closing(SourceDefinitions(':memory:',root,[dump])) as result:
                    return result.source_availability,result.xml_indexed_revision_rows
            for body in [rev(identity+slot)*2, '<x:revision>'+identity+'</x:revision>'+rev(identity+slot),
                         rev('<contributor>'+identity+'</contributor>'+slot), rev('<x:id>'+rid+'</x:id>'+slot),
                         rev(identity+identity+slot), rev('<id>0</id>'+slot), rev('<id>18446744073709551616</id>'+slot)]:
                with self.subTest(body=body), self.assertRaisesRegex(ValueError,'XML revision ID'):
                    check(body)
            with self.assertRaisesRegex(ValueError,'XML revision ID'):
                check('',10)
            # A valid withheld revision is still a page; its source is not
            # stored, and unpaired IDs are not reported as producer matches.
            self.assertEqual(check(rev(identity+'<contributor><id>42</id></contributor>'+slot)),({'0':[0,1]},None))

    def test_current_export_requires_an_owned_database_before_crediting_even_an_empty_member(self):
        data = Path(__file__).with_name('testdata')/'category-tree-siteinfo-element'
        header = (data/'dump-siteinfo.xml').read_bytes()
        self.assertEqual(hashlib.sha256(header).hexdigest(),'c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07')
        db = b'<dbname>zhwiktionary</dbname>'
        self.assertEqual(header.count(db),1)
        first, last = header.index(b'<siteinfo>'), header.index(b'</siteinfo>')+len(b'</siteinfo>')
        no_site = header[:first]+header[last:]
        page = b'<page><title>Test</title><ns>0</ns><id>1</id><revision><id>2</id><text/></revision></page>'
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            path = root/'zhwiktionary-20261001-pages-meta-current.xml.bz2'
            def read(xml):
                compressed = bz2.compress(xml)
                path.write_bytes(compressed)
                member = ['zhwiktionary','20261001',path.name,len(compressed),hashlib.sha1(compressed).hexdigest()]
                (root/'complete.json').write_text(json.dumps(dict(edition=member[0],date=member[1],build_inputs=dict(files=[member]))))
                with closing(SourceDefinitions('',root,[path])) as selected:
                    return selected.namespace_rows
            self.assertEqual(read(header),{})
            for bad in (no_site, header.replace(db,b''), header.replace(db,b'<extra>'+db+b'</extra>'),
                        header.replace(db,b'<dbname xmlns="urn:foreign">zhwiktionary</dbname>'),
                        header[:first]+page+header[first:]):
                with self.subTest(xml=bad[:64]), self.assertRaisesRegex(ValueError,'XML site database'):
                    read(bad)
            with self.assertRaisesRegex(ValueError,'MediaWiki export root'):
                read(header.replace(b'<mediawiki ',b'<archive ').replace(b'</mediawiki>',b'</archive>'))

    def test_whole_export_redirect_census_requires_owned_unambiguous_page_fields(self):
        data = Path(__file__).with_name('testdata')
        header = (data/'category-tree-siteinfo-element/dump-siteinfo.xml').read_bytes()
        self.assertEqual(hashlib.sha256(header).hexdigest(),'c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07')
        # Use a real indexed identity, not a claim that this original word is
        # a redirect. Only the XML header and identity are dated source bytes.
        row = (data/'zh-kanakan159/page.index-row.tsv').read_text().split('\t')
        title, pid, rid = row[3],row[5],row[6]
        self.assertEqual((title,pid,rid),('kanakan','1500005','9816799'))
        page = (f'<page xmlns:x="urn:extension"><ns>0</ns><title>{title}</title><id>{pid}</id>'
                f'<redirect title="Destination"/><revision><id>{rid}</id><text/></revision></page>')
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            dump = root/'zhwiktionary-20261001-pages-meta-current.xml.bz2'
            def inspect(body):
                raw = bz2.compress(header.replace(b'</mediawiki>',body.encode()+b'</mediawiki>'))
                dump.write_bytes(raw)
                member = ['zhwiktionary','20261001',dump.name,len(raw),hashlib.sha1(raw).hexdigest()]
                (root/'complete.json').write_text(json.dumps(dict(edition=member[0],date=member[1],
                                                                  build_inputs=dict(files=[member]))))
                with closing(SourceDefinitions('',root,[dump],track_main_redirects=True)) as s:
                    return s.namespace_rows,s.redirect_rows,s.main_redirect_target(title)
            self.assertEqual(inspect(page.replace('<ns>', '<x:note>metadata</x:note><ns>')),
                             ({'0':1},{'0':1},'Destination'))
            for tag in ('page','ns','title','id','redirect'):
                altered = page.replace('<'+tag, '<x:'+tag, 1).replace('</'+tag+'>', '</x:'+tag+'>', 1)
                with self.subTest(foreign=tag), self.assertRaisesRegex(ValueError,'XML page'):
                    inspect(altered)
            for duplicate in ('<title>shadow</title>','<ns>4</ns>',f'<id>{pid}</id>'):
                with self.subTest(duplicate=duplicate), self.assertRaisesRegex(ValueError,'XML page'):
                    inspect(page.replace('<revision>',duplicate+'<revision>'))
            with self.assertRaisesRegex(ValueError,'XML page'):
                inspect(page.replace(title+'</title>',title+'<x:note/>shadow</title>'))

    def test_selected_xml_shard_owns_its_export_page_ids(self):
        # Actual Chinese index identity and selected member name; XML envelopes
        # and compressed hashes here belong to the test, not the original dump.
        data = Path(__file__).with_name('testdata')
        capture = data/'category-tree-siteinfo-element'
        member = json.loads((capture/'capture.complete.json').read_bytes())['source_xml']
        index = (data/'zh-kanakan159/page.index-row.tsv').read_text().split('\t')
        title, page_id, revision_id = index[3], index[5], index[6]
        self.assertEqual((title,page_id,revision_id), ('kanakan','1500005','9816799'))
        low, high = 3000001, 3541108
        self.assertTrue(member['name'].endswith(f'.xml-p{low}p{high}.bz2'))
        def page(ids, rev=revision_id):
            return (f'<page><ns>0</ns><title>{title}</title>{ids}<revision>'
                    f'<id>{rev}</id><text/></revision></page>').encode()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            def select(first, second):
                paths, rows = [], []
                for name, pages in [(member['name'].replace(f'p{low}p{high}',f'p{page_id}p{page_id}'), first),
                                    (member['name'], second)]:
                    template = (capture/'dump-siteinfo.xml').read_bytes()
                    xml = template.replace(b'</mediawiki>', pages+b'</mediawiki>')
                    raw = bz2.compress(xml)
                    path = root/name
                    path.write_bytes(raw)
                    paths.append(path)
                    rows.append([member['wiki'],member['date'],name,len(raw),hashlib.sha1(raw).hexdigest()])
                (root/'complete.json').write_text(json.dumps(dict(edition=member['wiki'],date=member['date'],
                                                                  build_inputs=dict(files=rows))))
                with closing(SourceDefinitions('',root,paths)) as selected:
                    return selected.namespace_rows
            real_id = page(f'<id>{page_id}</id>')
            self.assertEqual(select(real_id,b''),{'0':1})
            self.assertEqual(select(b'',page(f'<id>{low}</id>')+page(f'<id>{high}</id>',int(revision_id)+1)),{'0':2})
            with self.assertRaisesRegex(ValueError,'Duplicate XML current revision ID'):
                select(b'',page(f'<id>{low}</id>')+page(f'<id>{high}</id>'))
            for ids in [f'<id>{page_id}</id>', '', f'<id>{high+1}</id>', f'<id>{low-1}</id>',
                        f'<id>{low}</id><id>{high}</id>', f'<id xmlns="urn:other">{low}</id>',
                        f'<id>{low}<extra/></id>', f'<id xmlns="urn:other">{high}</id><id>{low}</id>',
                        f'<contributor><id>{low}</id></contributor>']:
                with self.subTest(ids=ids), self.assertRaisesRegex(ValueError,'XML page ID'):
                    select(b'',page(ids))
            with self.assertRaisesRegex(ValueError,'XML page ID'):
                select(b'',page(f'<id>{low}</id>').replace(b'<page>',b'<f:page xmlns:f="urn:other">').replace(b'</page>',b'</f:page>'))

    def test_complete_export_size_is_checked_before_crediting_a_stored_definition(self):
        root_tag = '<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
        source = '==English==\n# A small tree.\nCafé & tea.'
        body = source.replace('&','&amp;')
        count = len(source.encode('utf-8'))
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\nEnglish\n')
            dump = root/'wiki-date-pages-meta-current.xml.bz2'
            for declared, payload, expect in [(count,body,True), (count,body[:-1],False),
                                              (len(source),body,False), (0,body,False)]:
                with self.subTest(declared=declared, payload=payload):
                    xml = (root_tag + '<siteinfo><dbname>wiki</dbname></siteinfo><page><title>Café</title><ns>0</ns><id>17</id><revision><id>42</id>'
                           '<model>wikitext</model><format>text/x-wiki</format>'
                           f'<text xml:space="preserve" bytes="{declared}">{payload}</text>'
                           '</revision></page></mediawiki>')
                    data = bz2.compress(xml.encode())
                    dump.write_bytes(data)
                    member = ['wiki','date',dump.name,len(data),hashlib.sha1(data).hexdigest()]
                    (root/'complete.json').write_text(json.dumps(dict(edition='wiki',date='date',build_inputs=dict(files=[member]))))
                    if expect:
                        with closing(SourceDefinitions('',root,[dump])) as selected:
                            self.assertEqual(selected.report()['eligible'],1)
                            self.assertEqual(selected.source_availability,{'0':[1,0]})
                    else:
                        with self.assertRaisesRegex(ValueError, "revision size.*Café"), closing(SourceDefinitions('',root,[dump])):
                            pass

    def test_stored_revision_digest_binds_equal_length_manx_definitions(self):
        # Copied checksum, not a recomputation of the expected answer: actual
        # 20261001 gv export, karr page 2499 revision 13092, selected XML SHA-1
        # f624470195b8747f3bd499deed8eb619bafc277c. Only the envelopes are modeled.
        raw = (Path(__file__).with_name('testdata')/'gv-karr-noun'/'karr.wikitext').read_bytes()
        self.assertEqual(len(raw),271)
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'4e1cb8a8297f1024ce09e9b5fb958b5ad9adee5bddec72c2a69a89ae82bc94f8')
        hash_tag = '<sha1>jc868y4b01k5xbud94tc1em9nz0rm6q</sha1>'
        changed = raw.decode().replace('# [[cairt]]','# [[ciart]]')
        self.assertNotEqual(raw,changed.encode())
        self.assertEqual(len(raw),len(changed.encode()))
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            dump = root/'gvwiktionary-20261001-pages-meta-current.xml.bz2'
            def inspect(source, hashes, extra='', attributes='bytes="271" xml:space="preserve"', checkpoint=None):
                doc = ('<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
                       '<siteinfo><dbname>gvwiktionary</dbname></siteinfo><page><ns>0</ns><id>2499</id>'
                       '<title>karr</title><revision><id>13092</id><model>wikitext</model><format>text/x-wiki</format>'
                       f'<text {attributes}>{source}</text>{extra}{hashes}</revision></page></mediawiki>')
                data = bz2.compress(doc.encode())
                dump.write_bytes(data)
                member = ['gvwiktionary','20261001',dump.name,len(data),hashlib.sha1(data).hexdigest()]
                (root/'complete.json').write_text(json.dumps(dict(edition=member[0],date=member[1],build_inputs=dict(files=[member]))))
                with closing(SourceDefinitions('',root,[dump],checkpoint=checkpoint)) as audit:
                    return audit.matched_revision_sha1_rows
            with self.assertRaisesRegex(ValueError,'revision SHA-1.*karr'):
                inspect(changed,hash_tag)
            self.assertEqual(inspect(raw.decode(),hash_tag),1)
            for hashes in [hash_tag+hash_tag,'<sha1>!</sha1>','<sha1><other/></sha1>']:
                with self.subTest(hashes=hashes), self.assertRaisesRegex(ValueError,'revision SHA-1'):
                    inspect(raw.decode(),hashes)
            # Missing/suppressed/secondary digests or content are not a match,
            # nor an instruction to hash an empty string in place of a hidden slot.
            for hashes in ['', '<sha1 deleted="deleted"/>', '<extra>'+hash_tag+'</extra>',
                           '<sha1 xmlns="urn:else">wrong</sha1>']:
                self.assertEqual(inspect(changed,hashes),0)
            self.assertEqual(inspect(changed,hash_tag,extra='<content><role>aux</role></content>'),0)
            self.assertEqual(inspect('',hash_tag,attributes='bytes="271" deleted="deleted"'),0)

            self.assertEqual(inspect('Café &amp; tea','<sha1>3jqj2q5l6q02du0s0nj9ryhpisqpmyw</sha1>',
                                     attributes='bytes="11" xml:space="preserve"'),1)
            self.assertEqual(inspect('','<sha1>phoiac9h4m842xq45sp7s6u21eteeq1</sha1>',
                                     attributes='bytes="0" xml:space="preserve"'),1)
            from audit_checkpoint import AuditCheckpoint
            with ExitStack() as resources:
                cp=AuditCheckpoint(resources,root/'scan.sqlite',{'case':'single-main checksum'})
                cp.guard=lambda:None
                self.assertEqual(inspect(raw.decode(),hash_tag,checkpoint=cp),1)
            with ExitStack() as resources:
                cp=AuditCheckpoint(resources,root/'scan.sqlite',{'case':'single-main checksum'})
                resources.enter_context(patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('XML replayed')))
                with closing(SourceDefinitions('',root,[dump],checkpoint=cp)) as resumed:
                    self.assertEqual(resumed.matched_revision_sha1_rows,1)
                for invalid in (None,True,2):
                    cp.put('matched_revision_sha1_rows',invalid)
                    with self.assertRaisesRegex(ValueError,'checkpoint XML revision checksum count'):
                        SourceDefinitions('',root,[dump],checkpoint=cp)

    def test_streamed_physical_main_text_across_chunks_is_not_a_secondary_or_metadata_rule(self):
        from io import BytesIO
        from source_definition_audit import source_page_events
        ns = 'http://www.mediawiki.org/xml/export-0.11/'
        xml = (f'<mediawiki xmlns="{ns}" version="0.11"><siteinfo/><page><title>A\r\nB</title>'
               '<revision><content><text>side\rslot</text></content>'
               '<text xml:space="preserve">é\r\n&#10;&amp;amp;\rZ&#13;</text></revision></page></mediawiki>').encode()
        class Chunked(BytesIO):
            def read(self,n):
                return super().read(min(n,step))
        for step in (1,2,3,7,64,65536):
            with self.subTest(step=step):
                events = list(source_page_events(Chunked(xml)))
                self.assertIs(events[0][1],events[-1][1])
                root = events[-1][1]
                main = root.find('{*}page/{*}revision/{*}text')
                self.assertEqual(main.text,'é\r\n\n&amp;\rZ\r')
                self.assertEqual(main.get('{http://www.w3.org/XML/1998/namespace}space'),'preserve')
                self.assertEqual(root.findtext('{*}page/{*}title'),'A\nB')
                self.assertEqual(root.findtext('.//{*}content/{*}text'),'side\nslot')
        for bad in (b'<!--discard-->',b'<i/>',b'<?note opaque?>',b'<![CDATA[x]]>'):
            with self.subTest(bad=bad), self.assertRaisesRegex(ValueError,'raw XML main text'):
                list(source_page_events(BytesIO(xml.replace(b'&amp;amp;',bad))))

    def test_selected_xml_checks_physical_main_line_endings_without_rewriting_metadata(self):
        # Literal CR/CRLF and character references yield different article
        # bytes. Metadata still follows XML 1.0 normalization rules.
        encoded = 'x\r\ny\rz&#13;&#10;&amp;amp;é'.encode()
        logical = 'x\r\ny\rz\r\n&amp;é'.encode()
        physical_sha1 = '4h7bg71s70edftqu1kdzgtwwf1ny55a'
        normalized_sha1 = '6p905269h4fixetg403rzrvd933ma1j'
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            dump = root/'wiki-date-pages-meta-current.xml.bz2'
            def inspect(claim,size,model=b'wikitext'):
                header = (b'<mediawiki version="0.11" xmlns="http://www.mediawiki.org/xml/export-0.11/">'
                          b'<siteinfo><dbname>wiki</dbname></siteinfo><page><ns>0</ns><id>2</id><title>T\r\nQ</title>'
                          b'<revision><id>3</id><model>'+model+b'</model><format>text/x-wiki</format>'
                          + f'<text bytes="{size}" sha1="{claim}" xml:space="preserve">'.encode())
                data=bz2.compress(header+encoded+b'</text><sha1>'+claim.encode()+b'</sha1></revision></page></mediawiki>')
                dump.write_bytes(data)
                member=['wiki','date',dump.name,len(data),hashlib.sha1(data).hexdigest()]
                (root/'complete.json').write_text(json.dumps(dict(edition='wiki',date='date',build_inputs=dict(files=[member]))))
                with closing(SourceDefinitions('',root,[dump])) as audit:
                    return audit.matched_main_text_sha1_rows,audit.matched_revision_sha1_rows
            self.assertEqual(inspect(physical_sha1,len(logical)),(1,1))
            self.assertEqual(inspect(physical_sha1,len(logical),b'css'),(1,0))
            with self.assertRaisesRegex(ValueError,'revision size'):
                inspect(physical_sha1,len(encoded),b'css')
            normalized = 'x\ny\nz\r\n&amp;é'.encode()
            with self.assertRaisesRegex(ValueError,'revision size'):
                inspect(normalized_sha1,len(normalized))
            with self.assertRaisesRegex(ValueError,'main text SHA-1') as mismatch:
                inspect(normalized_sha1,len(logical))
            self.assertIn(repr('T\nQ'),str(mismatch.exception))

    def test_main_slot_checksum_is_not_the_aggregate_revision_hash(self):
        # Literal input digests; an aggregate revision hash is not a slot hash.
        digest = '3jqj2q5l6q02du0s0nj9ryhpisqpmyw'  # UTF-8 Café & tea
        empty = 'phoiac9h4m842xq45sp7s6u21eteeq1'
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            dump = root/'wiki-date-pages-meta-current.xml.bz2'
            def inspect(attrs, body='Café &amp; tea', extra='', model='css', version='0.11', cp=None):
                doc = (f'<mediawiki xmlns="http://www.mediawiki.org/xml/export-{version}/" version="{version}">'
                       '<siteinfo><dbname>wiki</dbname></siteinfo><page><ns>0</ns><id>1</id><title>T</title>'
                       f'<revision><id>2</id><model>{model}</model><format>text/x-wiki</format>'
                       f'<text {attrs}>{body}</text>{extra}</revision></page></mediawiki>')
                data = bz2.compress(doc.encode())
                dump.write_bytes(data)
                member = ['wiki','date',dump.name,len(data),hashlib.sha1(data).hexdigest()]
                (root/'complete.json').write_text(json.dumps(dict(edition='wiki',date='date',build_inputs=dict(files=[member]))))
                with closing(SourceDefinitions('',root,[dump],checkpoint=cp)) as audit:
                    return audit.matched_main_text_sha1_rows, audit.matched_revision_sha1_rows
            # Even a valid sole-revision digest cannot repair a wrong slot.
            sole = f'<sha1>{digest}</sha1>'
            for bad in (empty,'!',digest.upper()):
                with self.subTest(bad=bad), self.assertRaisesRegex(ValueError,'main text SHA-1.*T'):
                    inspect(f'bytes="11" xml:space="preserve" sha1="{bad}"',extra=sole,model='wikitext')
            self.assertEqual(inspect(f'bytes="11" xml:space="preserve" sha1="{digest}"',extra=sole,model='wikitext'),(1,1))
            auxiliary = f'<content><role>aux</role><text sha1="{empty}"/></content><sha1>unrelated</sha1>'
            self.assertEqual(inspect(f'sha1="{digest}"', extra=auxiliary),(1,0))
            self.assertEqual(inspect(f'bytes="0" sha1="{empty}"',body=''),(1,0))
            for attrs in ('','sha1=""','deleted="deleted" sha1="bad"','location="external" sha1="bad"'):
                self.assertEqual(inspect(attrs,extra=auxiliary),(0,0))
            self.assertEqual(inspect('sha1="bad"',version='0.10'),(0,0))
            from audit_checkpoint import AuditCheckpoint
            with ExitStack() as resources:
                cp = AuditCheckpoint(resources,root/'scan.sqlite',{'case':'slot sha1'})
                cp.guard = lambda:None
                self.assertEqual(inspect(f'sha1="{digest}"',cp=cp),(1,0))
            with ExitStack() as resources:
                cp = AuditCheckpoint(resources,root/'scan.sqlite',{'case':'slot sha1'})
                resources.enter_context(patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('XML replayed')))
                with closing(SourceDefinitions('',root,[dump],checkpoint=cp)) as resumed:
                    self.assertEqual(resumed.matched_main_text_sha1_rows,1)
                for bad in (None,True,-1,2):
                    cp.put('matched_main_text_sha1_rows',bad)
                    with self.assertRaisesRegex(ValueError,'checkpoint XML main text checksum'):
                        SourceDefinitions('',root,[dump],checkpoint=cp)

    def test_definition_evidence_uses_one_stored_main_wikitext_revision(self):
        body = '<text>==English==\n# A small tree.</text>'
        model = '<model>wikitext</model><format>text/x-wiki</format>'
        def revision(payload):
            return '<revision><id>42</id>'+payload+'</revision>'
        cases = [
            ('Current',revision(model+body)), ('Legacy',revision(body)),
            ('Side',revision(model+'<content>'+body+'</content>')),
            ('Remote',revision(model+body.replace('<text>', '<text location="tt:42">'))),
            ('Two revisions',revision(model+body)+revision(model+body)),
            ('Two texts',revision(model+body+body)),
            ('Foreign text',revision(model+body.replace('<text>', '<text xmlns="urn:other">'))),
            ('Nested text',revision(model+body.replace('</text>', '<child/></text>'))),
            ('Other model',revision(model.replace('wikitext','css')+body)),
            ('Other format',revision(model.replace('text/x-wiki','application/json')+body)),
            ('Two models',revision(model+'<model>css</model>'+body)),
            ('Two formats',revision(model+'<format>application/json</format>'+body)),
        ]
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\nEnglish\n')
            xml = '<mediawiki xmlns="urn:mw">'+''.join(f'<page><title>{name}</title><ns>0</ns><id>{i}</id>{rev}</page>'
                    for i,(name,rev) in enumerate(cases,1))+'</mediawiki>'
            dump = root/'wiki-date-pages-meta-current.xml.bz2'
            data = bz2.compress(xml.encode())
            dump.write_bytes(data)
            member = ['wiki','date',dump.name,len(data),hashlib.sha1(data).hexdigest()]
            (root/'complete.json').write_text(json.dumps(dict(edition='wiki',date='date',build_inputs=dict(files=[member]))))
            with closing(SourceDefinitions('',root,[dump])) as selected:
                result = selected.report()
                self.assertEqual(result['namespace_rows'],{'0':len(cases)})
                self.assertEqual([(r['title'],r['revision']) for r in result['examples']],
                                 [('Current','42'),('Legacy','42')])
                self.assertEqual(result['eligible'],2)
                for title,_ in cases:
                    selected.observe(dict(kind='language',title=title,language='English',sections=[
                        dict(blocks=[dict(kind='definition',list_path='#',spans=[dict(kind='text',text='A small tree.')])])]))
                self.assertEqual(selected.report()['matched'],2)

    def test_zhuang_definitions_preserve_literal_dots(self):
        body = '==Cuengh==\n# .\n# ...\n# [[]]\n# {{unexpanded}}'
        # A template elsewhere can change section ownership.
        self.assertEqual(list(definitions(body, 'Dwzgoz', {'Cuengh'})), [])
        literal_body = body.removesuffix('\n# {{unexpanded}}')
        expected = list(definitions(literal_body, 'Dwzgoz', {'Cuengh'}))
        self.assertEqual(expected, [('Cuengh', 2, '#', '.', (), None),
                                    ('Cuengh', 3, '#', '...', (), None)])
        for text in ('.', '...'):
            self.assertEqual(compiled_line([dict(kind='text', text=text)]), (text, ()))
        self.assertNotEqual(compiled_line([dict(kind='text', text='…')]), ('...', ()))
        for outside in ('', '  ', '..', '----', '[[]]', '{{template}}'):
            self.assertIsNone(source_line(outside, 'Dwzgoz'))

    def test_main_namespace_case_controls_the_jiawu_link_in_the_dump(self):
        self.assertIsNone(simple_line('[[e\u0301]]', 'é', case_sensitive_titles=True))
        self.assertIsNone(simple_line('[[Jiawu]]', 'Jiawu', case_sensitive_titles=True))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dump = root / 'wiki-date-pages-meta-current.xml.bz2'
            (root / 'languages.tsv').write_text('heading\nGun\n')
            for ns_case, eligible in [('case-sensitive', 1), ('first-letter', 0), ('', 0)]:
                with self.subTest(ns_case=ns_case):
                    xml = ET.fromstring('<mediawiki xmlns="urn:test"><siteinfo><namespaces>'
                                        f'<namespace key="0" case="{ns_case}"/></namespaces></siteinfo>'
                                        '<page><title>Jiawu</title><ns>0</ns><id>42</id><revision><id>15750</id>'
                                        "<text>==Gun==\n# '''Jiawu''' yin [[jiawu]] .\n# [[Jiawu]]</text>"
                                        '</revision></page></mediawiki>')
                    data = bz2.compress(ET.tostring(xml))
                    dump.write_bytes(data)
                    member = ['wiki', 'date', dump.name, len(data), hashlib.sha1(data).hexdigest()]
                    (root / 'complete.json').write_text(json.dumps(dict(edition='wiki', date='date', build_inputs=dict(files=[member]))))
                    with closing(SourceDefinitions('', root, [dump])) as audit:
                        self.assertEqual(audit.report()['eligible'], eligible)
                        if eligible:
                            spans = [dict(kind='text', text='Jiawu', bold=True), dict(kind='text', text=' yin '),
                                     dict(kind='link', text='jiawu', target='Jiawu'), dict(kind='text', text=' .')]
                            entry = dict(kind='language', title='Jiawu', language='Gun',
                                         sections=[dict(blocks=[dict(kind='definition', list_path='#', spans=spans)])])
                            audit.observe(entry)
                            self.assertEqual(audit.report()['matched'], 0)
                            spans[2]['target'] = 'jiawu'
                            audit.observe(entry)
                            self.assertEqual(audit.report()['matched'], 1)

    def test_hindi_link_trail_stops_at_the_source_boundary(self):
        rule = registry_link_trail(b'# link-trail-ranges\t002D,0061-007A,0900-0963,0966-A8E0,A8FF\n')
        mark = '\u200e'
        text, expected = simple_line(f'[[کوشک]]{mark} (kušk), [[قصر{mark}]] (qasr)।', 'کاخ', rule)
        self.assertEqual(text, f'کوشک{mark} (kušk), قصر{mark} (qasr)।')
        self.assertEqual(expected, ((0, 5, 'کوشک', 4), (14, 18, f'قصر{mark}')))
        fragments = ((0, 4, 'کوشک'), (4, 5, 'کوشک'), expected[1])
        self.assertTrue(source_actions_match(expected, fragments))
        self.assertTrue(source_actions_match(expected, ((0, 5, 'کوشک'), expected[1])))
        for incorrect in (fragments[:1] + fragments[2:], ((0, 1, 'کوشک'), (1, 5, 'کوشک'), expected[1]),
                          fragments[:2] + ((14, 18, 'قصر'),), fragments[:1] + ((4, 5, 'قصر'), expected[1])):
            self.assertFalse(source_actions_match(expected, incorrect))
        _, adjacent = simple_line('[[cat]]s[[cat]]', 'word', rule)
        self.assertTrue(source_actions_match(adjacent, ((0, 4, 'cat'), (4, 7, 'cat'))))
        self.assertFalse(source_actions_match(adjacent, ((0, 7, 'cat'),)))
        self.assertIsNone(source_line("[[cat]]''s''", 'word', rule))

    def test_registry_trails_reject_invalid_ranges_and_respect_empty_rules(self):
        for value in ('007A-0061', '0070,0070', 'D7FF-E000', '110000', '0020-', '0042,'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                registry_link_trail(('# link-trail-ranges\t' + value).encode())
        disabled = registry_link_trail(b'# link-trail-ranges\t\n')
        self.assertEqual(simple_line('[[cat]]s', 'word', disabled), ('cats', ((0, 3, 'cat'),)))

    def test_guarded_apostrophe_and_longest_sequence_keep_their_source_actions(self):
        guarded = registry_link_trail(b'# link-trail-ranges\t0061-007A\n# link-trail-not-double\t0027')
        _, expected = simple_line("[[cat]]'s", 'word', guarded)
        self.assertFalse(source_actions_match(expected, ((0, 3, 'cat'),)))
        self.assertTrue(source_actions_match(expected, ((0, 5, 'cat'),)))
        self.assertIsNone(guarded.match("''s"))
        sequence = registry_link_trail(b'# link-trail-ranges\t0061-007A\n# link-trail-sequences\t0063+0027,0063+0027+0048')
        self.assertEqual(simple_line("[[mot]]c'H!", 'word', sequence), ("motc'H!", ((0, 6, 'mot', 3),)))
        for declaration in ('sequences\t0063', 'not-double\t0027,0027', 'ranges\t0061\n# link-trail-ranges\t0062'):
            with self.subTest(declaration=declaration), self.assertRaises(ValueError):
                registry_link_trail(('# link-trail-' + declaration).encode())

    def test_source_boundaries(self):
        text = '==English==\n===Noun===\n# [[cat|cats]]\n#: Example\n## subsense\n# [[self]]\n==Unknown==\n# stray meaning'
        self.assertEqual(list(definitions(text, 'self', {'English'})), [
            ('English', 3, '#', 'cats', ((0, 4, 'cat'),), None),
            ('English', 5, '##', 'subsense', (), None),
        ])
        for prefix in ('{{header}}', '<nowiki>', '{|', '__TOC__'):
            self.assertEqual(list(definitions(prefix + '\n' + text, 'self', {'English'})), [])
        self.assertEqual(list(definitions(text + '\n# ________________', 'self', {'English'})),
                         list(definitions(text, 'self', {'English'})))

    def test_link_to_exact_language_as_the_entire_heading(self):
        source = '==[[አማርኛ]]==\n===[[ስም]]===\n#የመጽሐፍ ሉክ አንዱ ጎን'
        owners = {'አማርኛ', 'እንግሊዝኛ'}
        self.assertEqual(list(definitions(source, 'ገጽ', owners)), [
            ('አማርኛ', 3, '#', 'የመጽሐፍ ሉክ አንዱ ጎን', (), None)])
        for link in ('[[Other]]', '[[Other|እንግሊዝኛ]]', '[[እንግሊዝኛ#Meaning]]',
                     '[[:እንግሊዝኛ]]', '[[Category:እንግሊዝኛ]]', '[[እንግሊዝኛ]]extra'):
            with self.subTest(link=link):
                following = f'\n=={link}==\n#ድምርት'
                self.assertEqual(list(definitions(source + following, 'ገጽ', owners)),
                                 list(definitions(source, 'ገጽ', owners)))

    def test_standalone_editor_comment_keeps_original_definition_line_and_owner(self):
        source = '==Englisc==\n<!--note: the sense "one year of age" is an adjective-->\n==Polisc==\n#[[híe]] ([[wíflic]])'
        self.assertEqual(list(definitions(source, 'one', {'Englisc', 'Polisc'})), [
            ('Polisc', 4, '#', 'híe (wíflic)', ((0, 3, 'híe'), (5, 11, 'wíflic')), None)])
        for markup in ('<!--open', '<!--two\nlines-->', '<!--outer<!--inner-->end-->',
                       '<nowiki>\n<!--literal-->\n</nowiki>', 'text<!--inline-->', '<!--a--b-->',
                       '<!--{{header}}-->', '<!--[[target]]-->', '<!--one\u2028two-->'):
            with self.subTest(markup=markup):
                self.assertEqual(list(definitions(markup + '\n' + source, 'one', {'Polisc'})), [])

    def test_inuktitut_canonical_spelling_and_conflicting_claims(self):
        registry = Path(__file__).parent / 'testdata' / 'iu-category-banner' / 'registry.tsv'
        raw = registry.read_bytes()
        label = 'ᐃᓄᒃᑎᑐᑦ / inuktitut'
        names = localized_language_codes(raw)
        self.assertEqual(names[label], 'iu')
        self.assertNotIn('ᐃᓄᒃᑎᑐᑦ', names)

        # A repeated claim by the original owner cannot clear a conflict.
        for codes in (('ike-cans', 'iu'), ('iu', 'ike-cans')):
            directives = ''.join(f'# reviewed-alias\t{code}\t{label}\trole\tdigest\n'
                                 for code in codes)
            self.assertNotIn(label, localized_language_codes(raw + directives.encode()))

    def test_registry_owners_and_trails_use_literal_lf_records(self):
        for separator in ('\u2028', '\u0085'):
            with self.subTest(separator=separator):
                owner = 'Pol' + separator + 'Other'
                raw = ('# wikidict-language-registry-v2\n# mediawiki\n'
                       'pl\t' + owner + '\n# comment' + separator + '# link-trail-ranges\t0058\n').encode()
                self.assertEqual(localized_language_codes(raw), {owner: 'pl'})
                self.assertIsNone(registry_link_trail(raw))
                rule = registry_link_trail(raw + b'# link-trail-ranges\t0061-007A\n')
                self.assertIsNotNone(rule.fullmatch('az'))
                self.assertIsNone(rule.fullmatch('X'))

    def test_localized_name_requires_one_owner_across_registry_sections(self):
        header = '# wikidict-language-registry-v2\n# mediawiki\n'
        raw = header + 'aa\tOne\taa\nfr\tfrançais\tFrench\n# iso-639-3\nzz\tTwo\tOne\n'
        self.assertEqual(localized_language_codes(raw.encode()), {'français': 'fr'})

    def test_initial_capital_must_be_listed_and_unambiguous_with_its_primary_name(self):
        raw = ('# wikidict-language-registry-v2\n# mediawiki\n'
               'sv\tsvenska\tSvenska\tSwedish\nfi\tfinska\n'
               'en\tengelska\tEngelska\nde\ttyska\tTyska\n'
               '# iso-639-3\nxx\tEngelska\nyy\ttyska\n').encode()
        self.assertEqual(localized_language_codes(raw),
                         {'svenska': 'sv', 'Svenska': 'sv', 'finska': 'fi', 'engelska': 'en'})

    def test_local_heading_promotes_only_an_existing_unambiguous_name(self):
        raw = ('# wikidict-language-registry-v2\n# mediawiki\n'
               'xh\tዞሳኛ\tXhosa\tIsiXhosa\nko\tኮሪያኛ\tKorean\n'
               '# local-heading\txh\tXhosa\n# local-heading\txh\tInvented\n'
               '# local-heading\tko\tKorean\n# local-alias\txh\tKorean\n'
               '# local-alias\txh\tIsiXhosa\n'
               '# reviewed-alias\txh\tReviewed only\trole\tdigest\n'
               '# local-heading\txh\tReviewed only\n').encode()
        self.assertEqual(localized_language_codes(raw), {'ዞሳኛ': 'xh', 'ኮሪያኛ': 'ko', 'Xhosa': 'xh'})

    def test_definition_audit_uses_the_same_literal_catalogue_and_lines_as_the_compiler(self):
        owner = 'Pol\u2028Other'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dump = root/'wiki-date-pages-meta-current.xml.bz2'
            xml = ET.fromstring('<mediawiki><page><title>word</title><ns>0</ns><id>1</id>'
                                '<revision><id>2</id><text/></revision></page></mediawiki>')
            xml.find('.//text').text = (
                '==Pol==\n# Wrong owner\n==' + owner + '==\n# Actual sense\n'
                'paragraph\u0085# Not a numbered line\n# Last sense')
            raw = bz2.compress(ET.tostring(xml))
            dump.write_bytes(raw)
            member = ['wiki', 'date', dump.name, len(raw), hashlib.sha1(raw).hexdigest()]
            (root/'complete.json').write_text(json.dumps(dict(edition='wiki', date='date', build_inputs=dict(files=[member]))))
            catalog = root/'languages.tsv'
            catalog.write_bytes(('heading\n' + owner + '\n').encode())
            with closing(SourceDefinitions('', root, [dump])) as audit:
                rows = audit.db.execute('SELECT owner,line,text FROM sense ORDER BY line').fetchall()
                self.assertEqual(rows, [(owner, 4, 'Actual sense'), (owner, 6, 'Last sense')])
                blocks = [dict(kind='definition', list_path='#', spans=[dict(kind='text', text=text)])
                          for text in ('Actual sense', 'Last sense')]
                entry = dict(kind='language', title='word', sections=[dict(blocks=blocks)])
                audit.observe(dict(entry, language='Pol'))
                self.assertEqual(audit.report()['matched'], 0)
                audit.observe(dict(entry, language=owner))
                self.assertEqual(audit.report()['matched'], 2)
            for malformed in (b'heading\r\nPol\n', b'heading\nPol\nPol\n', b'heading\n\xff\n'):
                catalog.write_bytes(malformed)
                with self.subTest(malformed=malformed), self.assertRaises(ValueError):
                    SourceDefinitions('', root, [dump])

    def test_source_index_keeps_order_and_origin_across_insert_batches(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            dump = root / 'wiki-date-pages-meta-current.xml.bz2'
            xml = ET.Element('mediawiki')
            for number, body in enumerate(('{{ignored}}', '==French==\n' + '# sense\n' * 257,
                                           '==French==\n# final'), 1):
                page = ET.SubElement(xml, 'page')
                ET.SubElement(page, 'title').text = str(number)
                ET.SubElement(page, 'ns').text = '0'
                ET.SubElement(page, 'id').text = str(number)
                revision = ET.SubElement(page, 'revision')
                ET.SubElement(revision, 'id').text = str(number + 4)
                ET.SubElement(revision, 'text').text = body
            compressed = bz2.compress(ET.tostring(xml))
            dump.write_bytes(compressed)
            member = ['wiki', 'date', dump.name, len(compressed), hashlib.sha1(compressed).hexdigest()]
            (root / 'complete.json').write_text(json.dumps(dict(edition='wiki', date='date', build_inputs=dict(files=[member]))))
            (root / 'languages.tsv').write_text('heading\nFrench\n')
            with closing(SourceDefinitions('', root, [dump])) as audit:
                rows = audit.db.execute('SELECT page,revision,line FROM sense ORDER BY rowid').fetchall()
                audit.db.execute('UPDATE sense SET matched=1 WHERE page=? AND line=?', ('2', 50))
                report = audit.report()
                examples = report['examples']
                rest = list(audit.unmatched_locations(after_examples=len(examples)))
                self.assertEqual(len(examples), 32)
                self.assertEqual(len(examples) + len(rest), report['unmatched'])
                self.assertEqual([(r['page'], r['revision'], r['line']) for r in examples + rest],
                                 [row for row in rows if row != ('2', '6', 50)])
                self.assertEqual(rest[-1], dict(title='3', owner='French', page='3', revision='7', line=2))
            self.assertEqual(rows, [('2', '6', n) for n in range(2, 259)] + [('3', '7', 2)])

    def test_links_bind_each_visible_range_with_its_own_destination(self):
        expected = simple_line('A [[猫|cat]] or [[mačka|cat]].', 'other')
        self.assertEqual(expected, ('A cat or cat.', ((2, 5, '猫'), (9, 12, 'mačka'))))
        spans = [dict(kind='text', text='  A '), dict(kind='link', text='cat', target='猫'),
                 dict(kind='text', text=' or '), dict(kind='link', text='cat', target='mačka'), dict(kind='text', text='. ')]
        self.assertEqual(compiled_line(spans), expected)
        spans[1], spans[3] = spans[3], spans[1]
        self.assertNotEqual(compiled_line(spans), expected)
        for source in ('A [[cat]]s.', '[[other]], [[cat]]', '[[cat]] and [[broken', "[[cat|''cat'']]", '[[cat#part]]'):
            self.assertIsNone(simple_line(source, 'other'))

    def test_haf_definition_keeps_the_authored_destination_section(self):
        source = '[[hav]], [[haf#Kernewek|haf]]'
        expected = ('hav, haf', ((0, 3, 'hav'), (5, 8, 'haf#Kernewek')))
        self.assertEqual(simple_line(source, 'haf'), expected)
        prefix = [dict(kind='link', text='hav', target='hav'), dict(kind='text', text=', ')]
        link = dict(kind='link', text='haf', target='haf')
        for fields in (dict(target='haf#Kernewek'), dict(target_fragment='Kernewek')):
            self.assertEqual(compiled_line(prefix + [link | fields]), expected)
        for fields in ({}, dict(target_fragment=''), dict(target_fragment='Kembrek'),
                       dict(target='Kernewek', target_fragment='haf')):
            self.assertNotEqual(compiled_line(prefix + [link | fields]), expected)
        self.assertNotEqual(compiled_line([link | dict(target_fragment='')]), simple_line('[[haf]]', 'other'))
        for unsupported in ('[[#Kernewek|haf]]', '[[haf#|haf]]', '[[haf#a#b|haf]]', '[[haf|haf]]'):
            self.assertIsNone(simple_line(unsupported, 'haf'))

    def test_an_exact_urdu_definition_is_not_a_visible_witness_at_zero_font_size(self):
        # Compare the real authored line with its independent retained Reader
        # record, not the template-bearing page as a whole source-audit case.
        data = Path(__file__).resolve().parents[1]/'src/encoder/testdata/ur-lexical66'
        raw, response = ((data/name).read_bytes() for name in ('page.raw.wikitext', 'reader.json'))
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'95833d1d5018cd4f9e1de02a60134ad99f275788d6b755906eea2f155bf0dd22')
        self.assertEqual(hashlib.sha256(response).hexdigest(),'a99ee2d1c43f04f545fac689c32efc86b78e1dd1dddc783f152739c4def7cb85')
        entry, = json.loads(response)['entries']
        line, = [s[2:] for s in raw.decode().split('\n') if s.startswith('# ')]
        block, = [b for s in entry['sections'] for b in s['blocks'] if b['kind']=='definition']
        span, = block['spans']
        witness = simple_line(line,entry['title'])
        self.assertEqual(witness,(line,()))
        self.assertEqual(compiled_line([span]),witness)
        for basis in ('context','normal_body','css_px'):
            with self.subTest(basis=basis):
                self.assertIsNone(compiled_line([dict(span,font_scale=0,font_scale_basis=basis)]))
        # One invisible word is enough: an adjacent visible run can't witness it.
        first, space, rest = span['text'].partition(' ')
        self.assertIsNone(compiled_line([dict(span,text=first,font_scale=0),dict(span,text=space+rest)]))
        self.assertEqual(compiled_line([dict(span,text='',font_scale=0),span]),witness)

    def test_clipped_semantics_are_not_simple_definition_witnesses(self):
        plain = dict(kind='text', text='meaning')
        self.assertEqual(compiled_line([plain]), simple_line('meaning', 'word'))
        clipped = dict(kind='text', text='', clipped_absolute=dict(children=[dict(kind='text', text='also spoken')]))
        self.assertIsNone(compiled_line([plain, clipped]))

    def test_literal_apostrophes_preserve_text_and_link_positions(self):
        text = "Liquidu trasparente chì si trova in a natura e ch'hè necissariu par a vita."
        self.assertEqual(simple_line(text, 'acqua'), (text, ()))
        self.assertEqual(simple_line("l'[[eau]]", 'mot'), ("l'eau", ((2, 5, 'eau'),)))
        # The target is an opaque page title, while the visible label is prose.
        self.assertEqual(simple_line("[[O''Neill|O'Neill]]", 'surname'),
                         ("O'Neill", ((0, 7, "O''Neill"),)))
        for marked in ("a ''word''", "'''bold'''", "[[word|''label'']]", "unclosed ''word"):
            self.assertIsNone(simple_line(marked, 'other'))

    def test_whitespace_inside_a_link_label_remains_part_of_the_action(self):
        source = '[[ഖചിതം| ചിത്രഖചിതമായ]] [[ആഭരണം]]'
        spans = [dict(kind='text', text='  '), dict(kind='link', target='ഖചിതം', text=' ചിത്രഖചിതമായ'),
                 dict(kind='text', text=' '), dict(kind='link', target='ആഭരണം', text='ആഭരണം'),
                 dict(kind='text', text='   ')]
        self.assertEqual(compiled_line(spans), simple_line(source, 'cameo'))
        spans[1]['text'] = spans[1]['text'].lstrip()
        spans[0]['text'] += ' '
        self.assertNotEqual(compiled_line(spans), simple_line(source, 'cameo'))
        source = "''[[word|word ]]''"
        spans = [dict(kind='link', target='word', text='word ', italic=True), dict(kind='text', text='   ')]
        self.assertEqual((*compiled_line(spans), compiled_emphasis(spans)), source_line(source, 'other'))

    def test_numbered_bare_url_must_be_an_external_link_to_its_own_text(self):
        url = 'https://tuludictionary.in/dictionary/cgi-bin/web/frame.html'
        expected = simple_line(url, 'word')
        self.assertEqual(compiled_line([dict(kind='external_link', text=url, target=url)]), expected)
        self.assertNotEqual(compiled_line([dict(kind='text', text=url)]), expected)
        self.assertNotEqual(compiled_line([dict(kind='link', text=url, target=url)]), expected)
        self.assertIsNone(compiled_line([dict(kind='external_link', text=url, target=url + '/elsewhere')]))

    def test_prose_before_an_external_url_preserves_its_action_range(self):
        url = 'https://en.wikipedia.org/wiki/Jasminum_angustifolium'
        prefix = 'Wild Jasmine.'  # Tulu ಎದ್ರೋಳಿ, page 910, revision 3963.
        source = prefix + url
        spans = [dict(kind='text', text=prefix), dict(kind='external_link', text=url, target=url)]
        self.assertEqual(simple_line(source, 'ಎದ್ರೋಳಿ'), compiled_line(spans))
        self.assertNotEqual(simple_line(source, 'ಎದ್ರೋಳಿ'), compiled_line([dict(kind='text', text=source)]))
        self.assertIsNone(compiled_line([spans[0], dict(spans[1], target='https://example.org')]))
        self.assertEqual(source_line("''wild'' " + url, 'word')[2], (0, 4, 'italic'))
        self.assertEqual(source_line("''" + url + "''", 'word')[2], (0, len(url), 'italic'))
        for unsupported in ('word' + url, url + '?query=yes', url + '.', url + ' ' + url,
                            "Wild ht''tp''s://example.org"):
            self.assertIsNone(source_line(unsupported, 'word'))

    def test_labeled_citation_checks_visible_unicode_range_and_original_url(self):
        # Amharic edition, ǀeeki p5032/r21605, under its separate references heading.
        url = 'https://open.uct.ac.za/server/api/core/bitstreams/eff77f15-54d4-4053-a2b2-f65e91cb9256/content'
        before, label, after = 'Ouma Geelmeid “', 'Ouma Geelmeind ke kxʼu ǁxaǁxa Nǀuu', '” Centre for African Language Diversity (2016)'
        original = f'{before}[{url} {label}]{after}'
        expected = (before + label + after, ((len(before), len(before) + len(label), url, 'external'),))
        self.assertEqual(simple_line(original, 'ǀeeki'), expected)
        spans = [dict(kind='text', text=before), dict(kind='external_link', text=label, target=url),
                 dict(kind='text', text=after)]
        self.assertEqual(compiled_line(spans), expected)
        for change in (dict(kind='text'), dict(target=url + '/other'), dict(text=label[:-1]), dict(trail='x')):
            self.assertNotEqual(compiled_line([spans[0], {**spans[1], **change}, spans[2]]), expected)
        for unsupported in (f'[{url}]', f'[{url}  ]', f'[{url} [[inside]]]', f'[[outside]] [{url} label]',
                            f'[{url} label] [{url} other]', f"[{url} ''styled'']", f"''[{url} label]''"):
            self.assertIsNone(source_line(unsupported, 'ǀeeki'))

    def test_emphasis_uses_visible_unicode_offsets_and_preserves_link_targets(self):
        self.assertEqual(source_line("[[këmbë|këmbë]] (''skaj'')", 'foot'),
                         ('këmbë (skaj)', ((0, 5, 'këmbë'),), (7, 11, 'italic')))
        self.assertEqual(source_line("'''[[حاسد]]''' کی جمع", 'حساد'),
                         ('حاسد کی جمع', ((0, 4, 'حاسد'),), (0, 4, 'bold')))
        for invalid in ("[[cat|''cat'']]", "''a'''", "''a'' and '''b''", "'''''x'''", "''''x''''", "''' '''"):
            self.assertIsNone(source_line(invalid, 'other'))
        spans = [dict(text='  a '), dict(text='猫', italic=True), dict(text='s', italic=True), dict(text='! ')]
        self.assertEqual(compiled_emphasis(spans), (2, 4, 'italic'))
        self.assertEqual(compiled_emphasis([*spans, dict(text='another run', italic=True)]),
                         ((2, 4, 'italic'), (6, 17, 'italic')))
        spans[2]['bold'] = True
        self.assertIsNone(compiled_emphasis(spans))

    def test_nested_gun_emphasis_keeps_the_outer_style_on_both_sides(self):
        source = "''yé sọ hẹ '''osé lẹ''' ji''."
        spans = [dict(kind='text', text='yé sọ hẹ ', italic=True),
                 dict(kind='text', text='osé lẹ', italic=True, bold=True),
                 dict(kind='text', text=' ji', italic=True), dict(kind='text', text='.')]
        expected = ('yé sọ hẹ osé lẹ ji.', (), ((0, 9, 'italic'), (9, 15, 'bold-italic'), (15, 18, 'italic')))
        self.assertEqual(source_line(source, 'osé lẹ'), expected)
        self.assertEqual((*compiled_line(spans), compiled_emphasis(spans)), expected)
        for index in range(3):
            damaged = list(spans)
            damaged[index] = damaged[index] | {'italic': False}
            self.assertNotEqual((*compiled_line(damaged), compiled_emphasis(damaged)), expected)
        for outside in (source.replace('osé lẹ', '[[osé lẹ]]'), source.replace(" ji''", " ji'''"),
                        source.replace('yé sọ hẹ ', ' ')):
            self.assertIsNone(source_line(outside, 'osé lẹ'))

    def test_disjoint_gun_emphasis_keeps_the_link_and_every_styled_occurrence(self):
        source = "[[sunnu]] wẹ '''sunnusi''' kavi '''sun'si'''."
        spans = [dict(kind='link', text='sunnu', target='sunnu'), dict(kind='text', text=' wẹ '),
                 dict(kind='text', text='sunnusi', bold=True), dict(kind='text', text=' kavi '),
                 dict(kind='text', text="sun'si", bold=True), dict(kind='text', text='.')]
        expected = source_line(source, 'other')
        self.assertEqual(expected, ("sunnu wẹ sunnusi kavi sun'si.", ((0, 5, 'sunnu'),),
                                    ((9, 16, 'bold'), (22, 28, 'bold'))))
        self.assertEqual((*compiled_line(spans), compiled_emphasis(spans)), expected)
        for index in (2, 4):
            damaged = list(spans)
            damaged[index] = {**spans[index], 'bold': False}
            self.assertNotEqual((*compiled_line(damaged), compiled_emphasis(damaged)), expected)
        damaged = [{**spans[0], 'target': 'other'}, *spans[1:]]
        self.assertNotEqual((*compiled_line(damaged), compiled_emphasis(damaged)), expected)
        self.assertIsNone(source_line("''one'' [[word|''two'']]", 'other'))
        self.assertIsNone(source_line("''one'' and '''another ''inside'''''", 'other'))

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            dump = root / 'wiki-date-pages-meta-current.xml.bz2'
            xml = ET.fromstring('<mediawiki><page><title>other</title><ns>0</ns><id>1</id>'
                                '<revision><id>2</id><text/></revision></page></mediawiki>')
            xml.find('.//text').text = '== French ==\n# ' + source
            dump.write_bytes(bz2.compress(ET.tostring(xml)))
            member = ['wiki', 'date', dump.name, dump.stat().st_size, hashlib.sha1(dump.read_bytes()).hexdigest()]
            (root / 'complete.json').write_text(json.dumps(dict(edition='wiki', date='date', build_inputs=dict(files=[member]))))
            (root / 'languages.tsv').write_text('heading\nFrench\n')
            row = dict(kind='definition', list_path='#', spans=damaged)
            entry = dict(kind='language', title='other', language='French', sections=[dict(blocks=[row])])
            with closing(SourceDefinitions('', root, [dump])) as audit:
                audit.observe(entry)
                self.assertEqual((audit.report()['eligible'], audit.report()['matched']), (1, 0))
                row['spans'] = spans
                audit.observe(entry)
                self.assertEqual(audit.report()['matched'], 1)

    def test_gun_combined_emphasis_requires_both_styles_over_the_same_text(self):
        text = 'Awusọhia Yọnnu de tọn'
        source = "Awusọhia '''''Yọnnu''''' de tọn"
        expected = (9, 14, 'bold-italic')
        self.assertEqual(source_line(source, 'yọnnu'), (text, (), expected))
        spans = [dict(text='Awusọhia '), dict(text='Yọ', bold=True, italic=True),
                 dict(text='nnu', bold=True, italic=True), dict(text=' de tọn')]
        self.assertEqual(compiled_emphasis(spans), expected)
        for removed in ('bold', 'italic'):
            damaged = [s | {removed: False} for s in spans]
            self.assertNotEqual(compiled_emphasis(damaged), expected)
            self.assertIsNone(compiled_emphasis([*spans[:2], damaged[2], spans[3]]))
        self.assertEqual(source_line("'''''[[oyìn|Oyìn]]''''' asi", 'oyìnvu'),
                         ('Oyìn asi', ((0, 4, 'oyìn'),), (0, 4, 'bold-italic')))

    def test_real_dump_hash_owner_definition_actions_and_order(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            dump = root / 'wiki-date-pages-meta-current1.xml-p1p3.bz2'
            xml = ET.fromstring('<mediawiki><page><title>word</title><id>1</id><ns>0</ns>'
                                '<revision><id>2</id><text/></revision></page></mediawiki>')
            xml.find('page/revision/text').text = "==French==\n# first\n# [[second]]\n# first\n# prose\n# ''[[chat]]''\n## kitten\n##: example\n##* quotation\n### young kitten\n# [[chat]]s"
            dump.write_bytes(bz2.compress(ET.tostring(xml)))
            checksum = hashlib.sha1(dump.read_bytes()).hexdigest()
            member = ['wiki', 'date', dump.name, dump.stat().st_size, checksum]
            manifest = dict(edition='wiki', date='date', build_inputs=dict(files=[member]))
            (root / 'complete.json').write_text(json.dumps(manifest))
            (root / 'languages.tsv').write_text('heading\nFrench\n')
            with self.assertRaisesRegex(ValueError, 'exactly once'):
                SourceDefinitions('', root, [dump, dump])

            # The caller supplies the matching part once. A contradictory
            # descriptor must not be discarded while indexing this generation.
            for extra in (member, [*member[:4], '0' * 40], ['other', *member[1:]],
                          [member[0], 'another-date', *member[2:]]):
                with self.subTest(extra=extra):
                    manifest['build_inputs']['files'] = [extra, member]
                    (root/'complete.json').write_text(json.dumps(manifest))
                    with self.assertRaisesRegex(ValueError, 'XML dump member'):
                        SourceDefinitions('', root, [dump])
            manifest['build_inputs']['files'] = [member]
            (root/'complete.json').write_text(json.dumps(manifest))

            def block(kind, display, span_kind='text', **fields):
                return dict(kind=kind, list_path='#', spans=[dict(kind=span_kind, text=display, **fields)])

            blocks = [block('definition', 'first'), block('definition', 'second', 'link', target='second'),
                      block('example', 'first'), block('definition', 'prose', 'external_link', target='elsewhere'),
                      block('definition', 'prose', inline_action_group={'spans': [dict(kind='link', text='hidden', target='wrong')]}),
                      block('definition', 'chat', 'link', target='chat', bold=True),
                      block('definition', 'kitten'), block('definition', 'young kitten')]
            with patch('source_definition_audit.hash', side_effect=lambda t: 0 if t == 'absent' else 1, create=True), \
                    closing(SourceDefinitions('', root, [dump])) as audit:
                statements = []
                audit.db.set_trace_callback(statements.append)
                record = dict(kind='language', title='absent', language='French', sections=[dict(blocks=blocks)])
                audit.observe(record)
                self.assertEqual(statements, [])
                audit.observe(dict(record, title='collision'))
                self.assertEqual(len(statements), 1)
                self.assertIn('SELECT rowid', statements[0])
                self.assertEqual(audit.report()['matched'], 0)
                audit.observe(dict(record, title='word'))
                self.assertEqual(audit.report()['matched'], 2)
            with closing(SourceDefinitions('', root, [dump])) as audit:
                self.assertTrue(audit.has_definitions)
                record = dict(kind='language', title='word', language='English', sections=[dict(blocks=blocks)])
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 0)
                record['language'] = 'French'
                audit.observe(record)
                report = audit.report()
                self.assertEqual((report['eligible'], report['matched']), (7, 2))
                self.assertEqual([row['line'] for row in report['examples']], [4, 5, 6, 7, 10])
                self.assertEqual(report['examples'][2]['emphasis'], [0, 4, 'italic'])
                self.assertEqual([row['list_path'] for row in report['examples'][-2:]], ['##', '###'])
            with closing(SourceDefinitions('', root, [dump])) as audit:
                # Plain source prose must not match either a spurious style or
                # a combination outside the supported single-emphasis shape.
                first = blocks[0]['spans'][0]
                first.update(bold=True)
                blocks[1]['spans'][0].update(bold=True, italic=True)
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 0)
                first.update(bold=False)
                blocks[1]['spans'][0].update(bold=False, italic=False)
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 2)
            registry = root / 'language-registry.tsv'
            registry.write_text('# wikidict-language-registry-v2\n# link-trail-ranges\t0061-007A\n# mediawiki\nfr\tFrench\tFrançais\n')
            manifest['build_inputs']['auxiliary_snapshot_sha256'] = {
                'language-registry': hashlib.sha256(registry.read_bytes()).hexdigest()}
            (root / 'complete.json').write_text(json.dumps(manifest))
            (root / 'languages.tsv').write_text('heading\nUnclassified\n')
            with closing(SourceDefinitions('', root, [dump], registry)) as audit:
                record['language_code'] = 'en'
                audit.observe(record)
                self.assertEqual((audit.report()['eligible'], audit.report()['matched']), (8, 0))
                self.assertIsNone(audit.report()['matched_example'])
                record.update(language='Français', language_code='fr')
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 2)
                self.assertEqual(audit.report()['matched_example'], dict(exact_title='word', owner_heading='Français',
                                 visible_definition_witness='first', page='1', revision='2', line=2))
                blocks[-3]['spans'][0].update(bold=False, italic=True)
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 3)
                blocks[-2]['list_path'], blocks[-1]['list_path'] = '##', '###'
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 5)
                plural = block('definition', 'chat', 'link', target='chat')
                plural['spans'].append(dict(kind='text', text='s'))
                blocks.append(plural)
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 5)
                plural['spans'][1].update(kind='link', target='chat')
                audit.observe(record)
                self.assertEqual(audit.report()['matched'], 6)
            registry.write_text(registry.read_text() + '\n')
            with closing(SourceDefinitions('', root, [dump])) as audit:
                self.assertFalse(audit.has_definitions)
                self.assertEqual(audit.report()['dump_sha1'], {dump.name: checksum})
            with self.assertRaisesRegex(ValueError, 'registry differs'):
                SourceDefinitions('', root, [dump], registry)
            member[-1] = '0' * 40
            (root / 'complete.json').write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, 'SHA-1 differs'):
                SourceDefinitions('', root, [dump])
