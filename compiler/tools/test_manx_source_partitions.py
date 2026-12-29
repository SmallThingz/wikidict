import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import edition_publication
import manx_source_partitions
import verify_presentation as audit
from test_verify_presentation import Fixture


WIKI, DATE = 'gvwiktionary', '20261001'
XML = [WIKI, DATE, f'{WIKI}-{DATE}-pages-meta-current.xml.bz2', 386891, 'f624470195b8747f3bd499deed8eb619bafc277c']


def publication(*files):
    return dict(edition=WIKI, date=DATE, build_inputs=dict(files=list(files)))


def plans(*files):
    p = publication(*files)
    return manx_source_partitions.load(p, edition_publication.reviewed_xml_member(p))


def sunlight():
    # Controlled presentation of the independently reviewed Vietnamese gloss.
    lex = dict(section=1, kind='Noun', language='Vietnamese', introduction=[], other_blocks=[],
               definitions=[dict(block=0,parent=None,examples=[],quotations=[],notes=[])])
    block = dict(kind='definition', depth=1, list_path='#', spans=[dict(kind='link',text='grian',target='grian')])
    return dict(title='mặt trời', kind='language', language='Vietnamese', language_code='vi',
                sections=[dict(title='Vietnamish',level=2,blocks=[]),dict(title='Ennymockle',level=3,blocks=[block])],
                organization=dict(other_sections=[],lexemes=[lex]))


class ManxPrimarySource(unittest.TestCase):
    def test_single_dated_xml_selects_only_its_lexical_obligations(self):
        sql = [WIKI, DATE, f'{WIKI}-{DATE}-page.sql.gz', 25, '7'*40]
        for files in [(XML,), (sql, XML)]:
            p = plans(*files)
            self.assertEqual([(s.expected,s.definition_count) for s in p], [(206,212),(32,33)])
            self.assertFalse(p[0].titles.keys() & p[1].titles.keys())
            self.assertIsNone(edition_publication.reviewed_page_index(publication(*files)))
        for files in [(), (sql,), (XML,XML), (XML[:-1]+['7'*40],), ([*XML[:3],1,XML[4]],)]:
            self.assertFalse(plans(*files))

    def test_scope_and_content_ownership(self):
        nouns, parts = plans(XML)
        def reason(entry):
            v = {}; parts.observe(v, entry)
            return v.get(parts.view_key, {}).get('mặt trời', [None,'not-reviewed'])[1]
        e = sunlight()
        self.assertIsNone(reason(e))
        self.assertEqual(reason(dict(e,alias={})), 'not-reviewed')
        self.assertEqual(reason(dict(e,language='Welsh')), 'different-heading')
        self.assertEqual(reason(dict(e,language_code='cy')), 'unexpected-owner')
        views=[dict(language='Vietnamese'),dict(language='Welsh')]
        parts.observe(views[0],e);parts.observe(views[1],dict(e,language='Welsh',language_code='cy'))
        issues=[]
        self.assertEqual(parts.finish(views,issues)['matched'],0)
        self.assertEqual({i['reason'] for i in issues if i['title']==e['title']},{'conflicting-owner','unexpected-owner'})
        moved = copy.deepcopy(e)
        moved['sections'].insert(1,dict(title='Other',level=2,blocks=[]))
        moved['organization']['lexemes'][0]['section'] += 1
        self.assertEqual(reason(moved),'different-language-section')
        e['organization']['lexemes'][0]['definitions'][0]['parent']=0
        self.assertEqual(reason(e),'different-sense-owner')
        e=sunlight(); e['sections'][1]['blocks'][0]['spans'][0]['target']='speyr'
        self.assertEqual(reason(e),'different-definitions')
        f = dict(e, title='gobhar', language_code='vi')
        v={}; nouns.observe(v,f)
        self.assertEqual(v[nouns.view_key]['gobhar'][1],'unexpected-owner')

    def test_sealed_intake_and_resume_without_definition_dump(self):
        sql=[WIKI,DATE,f'{WIKI}-{DATE}-page.sql.gz',25,'7'*40]
        with Fixture() as fixture, tempfile.TemporaryDirectory() as tmp:
            fixture.language('Vietnamese',[sunlight()])
            files={p.relative_to(fixture.root).as_posix():dict(size=p.stat().st_size,sha256=audit.file_sha256(p))
                   for p in fixture.root.rglob('*') if p.is_file()}
            seal=fixture.root/'complete.json'
            seal.write_text(json.dumps(dict(publication(XML,sql),status='built',blobs=1,publication_files=files)))
            out=Path(tmp);binary=out/'mock';binary.touch();report=out/'report.json'
            args=['verify_presentation.py','--root',str(fixture.root),'--binary',str(binary),'--report',str(report),
                  '--publication-sha256',audit.file_sha256(seal),'--checkpoint',str(out/'state.sqlite')]
            with mock.patch('sys.argv',args), mock.patch('builtins.print'):
                with mock.patch.object(audit,'cli_query',side_effect=lambda _,__,op,*parts:fixture.query(op,*parts)):
                    self.assertEqual(audit.main(),1)
                actual=json.loads(report.read_bytes())
                self.assertTrue(actual['scan_complete'],actual.get('error'))
                self.assertEqual(actual['dated_gv_word_parts']['matched'],1)
                self.assertEqual(actual['dated_gv_direct_nouns']['matched'],0)
                self.assertNotIn('direct_noun_lists',actual)  # no new raw-XML scan claimed
                with mock.patch.object(audit,'cli_query',side_effect=AssertionError('already read')):
                    self.assertEqual(audit.main(),1)
                after=json.loads(report.read_bytes())
                for name in ('dated_gv_direct_nouns','dated_gv_word_parts'):
                    self.assertEqual(after[name],actual[name])
