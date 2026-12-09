import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import edition_publication
from source_partition_review import load_betawi
from test_verify_presentation import Fixture
import verify_presentation as audit

ROOT = Path(__file__).resolve().parents[2]
EDITION, DATE = 'bewwiktionary', '20261001'
ARCHIVE = [EDITION, DATE, f'{EDITION}-{DATE}-pages-meta-current.xml.bz2',
           985638, '620644544efed6404de42ceae1b9ddec594edc99']
RETAINED = (
    ('compiler/src/encoder/testdata/bew-term/acicim.reader.json','148558a32204fd753dfda8fa544efda73a1fd0c1649f86765ef63ba2e3c44edb'),
    ('compiler/src/encoder/testdata/bew-term/acocol.reader.json','723c09d266d158b9cb1ca92fbb1f92d0ccd1c28ec407d006c68c9c452a0994e3'),
    ('desktop/tests/fixtures/bew-pisany/lookup.expected.json','61dddeca2cd127ef498096682bd9f8f286a4c9e186ca3b932fc2d882a970b554'),
)


def records():
    for path, digest in RETAINED:
        raw = (ROOT/path).read_bytes()
        assert hashlib.sha256(raw).hexdigest() == digest
        entry, = json.loads(raw)['entries']
        yield entry


def manifest(rows):
    return dict(edition=EDITION, date=DATE, build_inputs=dict(files=rows))


class BetawiPartitions(unittest.TestCase):
    def test_retained_links_survive_but_lack_part_of_speech(self):
        publication = manifest([ARCHIVE])
        plan = load_betawi(publication, edition_publication.reviewed_xml_member(publication))
        self.assertEqual((len(plan.titles), plan.expected, plan.definition_count), (2352,2352,2030))
        views = {}
        for entry in records():
            plan.observe(views.setdefault(entry['language'],dict(language=entry['language'])),entry)
        issues=[]
        result=plan.finish(views.values(),issues)
        self.assertEqual(result['matched'],0)
        self.assertEqual(result['direct_definitions'],dict(expected=2030,matched=0))
        for title,page,revision in (("'acicim",24,52705),("'acocol",25,52706),("pisany",5351,57725)):
            issue,=[x for x in issues if x['title']==title]
            self.assertEqual((issue['reason'],issue['source_page'],issue['source_revision'],issue['nonwaivable']),
                             ('different-lexical-owner',page,revision,True))
        for rows in ([ARCHIVE[:-1]+['0'*40]], [ARCHIVE,ARCHIVE], []):
            publication=manifest(rows)
            self.assertIsNone(load_betawi(publication, edition_publication.reviewed_xml_member(publication)))

    def test_organization_and_visible_sense_must_identify_the_same_block(self):
        publication=manifest([ARCHIVE])
        plan=load_betawi(publication,edition_publication.reviewed_xml_member(publication))
        for change in ('intact','wrong-part','wrong-language','wrong-section','intro','other','wrong-index',
                       'nested','duplicate','extra-sense','wrong-target','wrong-banner','alias','borrow-before'):
            with self.subTest(change=change):
                entry=next(records())
                section=entry['sections'][1]
                block=section['blocks'][2]
                ref=dict(block=2,parent=None,examples=[],quotations=[],notes=[])
                lex=dict(kind='Adjective',language='Amis',section=1,definitions=[ref],introduction=[0,1],other_blocks=[])
                entry['organization']=dict(lexemes=[lex],other_sections=[0])
                if change=='wrong-part': lex['kind']='Noun'
                if change=='wrong-language': lex['language']='Betawi'
                if change=='wrong-section': lex['section']=0
                if change=='intro': lex['introduction'].append(2)
                if change=='other': entry['organization']['other_sections'].append(1)
                if change=='wrong-index': ref['block']=1
                if change=='nested': ref['block_path']=[0]
                if change=='duplicate': lex['definitions'].append(ref.copy())
                if change=='extra-sense': section['blocks'].append(block.copy())
                if change=='wrong-target': block['spans'][0]['target']='gangsing'
                if change=='wrong-banner': entry['sections'].insert(1,dict(title='Other',level=2,blocks=[]))
                if change=='alias': entry['alias']={'followed':True}
                if change=='borrow-before': entry['sections'].reverse()
                view=dict(language='Amis')
                plan.observe(view,entry)
                if change=='alias':
                    self.assertNotIn(plan.view_key,view)
                else:
                    reason=view[plan.view_key]["'acicim"][1]
                    self.assertEqual(reason,None if change=='intact' else 'different-definitions'
                                     if change in ('extra-sense','wrong-target','wrong-banner','borrow-before') else 'different-lexical-owner')

    def test_pisany_requires_its_qualified_polish_form_not_a_table_or_header_link(self):
        publication=manifest([ARCHIVE])
        plan=load_betawi(publication,edition_publication.reviewed_xml_member(publication))
        for change in ('joined','split-fragment','drop-accent','wrong-fragment','hash-in-title','plain-label',
                       'qualifier','no-emphasis','table','other-section'):
            with self.subTest(change=change):
                entry=list(records())[2]
                org=entry['organization']
                lex=dict(kind='Participle',language='Pol',section=1,introduction=[0,1,2],other_blocks=[4,5],
                         definitions=[dict(block=3,examples=[],notes=[],quotations=[])])
                org.update(lexemes=[lex],other_sections=[0])
                spans=entry['sections'][1]['blocks'][3]['spans'];link=spans[-1]
                if change=='split-fragment': link.update(target='pisać',target_fragment='Basa Pol')
                if change=='drop-accent': link['target']='pisac#Basa Pol'
                if change=='wrong-fragment': link['target']='pisać#Basa Amis'
                if change=='hash-in-title': link.update(target='pisać#Basa Pol',target_fragment='Basa Pol')
                if change=='plain-label': link['kind']='text'
                if change=='qualifier': spans[2]['text']='dumanan penyipat deri'
                if change=='no-emphasis': spans[0]['italic']=False
                if change=='table': lex['definitions'][0]['block']=5
                if change=='other-section': org['other_sections'].append(1)
                view=dict(language='Pol');plan.observe(view,entry)
                self.assertEqual(view[plan.view_key]['pisany'][1],None if change in ('joined','split-fragment')
                                 else 'different-lexical-owner' if change in ('table','other-section') else 'different-definitions')

    def test_normal_audit_records_source_obligation_and_reuses_completed_checkpoint(self):
        # Real retained presentation; controlled CLI transport and member files.
        entry=next(records())
        with Fixture() as fixture, tempfile.TemporaryDirectory() as tmp:
            fixture.language(entry['language'],[entry])
            files={p.relative_to(fixture.root).as_posix():dict(size=p.stat().st_size,sha256=audit.file_sha256(p))
                   for p in fixture.root.rglob('*') if p.is_file()}
            publication=dict(manifest([ARCHIVE]),status='built',blobs=1,publication_files=files)
            sealed=fixture.root/'complete.json';sealed.write_text(json.dumps(publication))
            out=Path(tmp);binary=out/'mock';binary.touch();report=out/'report.json'
            args=['verify_presentation.py','--root',str(fixture.root),'--binary',str(binary),'--report',str(report),
                  '--publication-sha256',audit.file_sha256(sealed),'--checkpoint',str(out/'state.sqlite')]
            with mock.patch('sys.argv',args), mock.patch('builtins.print'):
                with mock.patch.object(audit,'cli_query',side_effect=lambda _,__,op,*parts:fixture.query(op,*parts)):
                    self.assertEqual(audit.main(),1)
                result=json.loads(report.read_bytes())
                self.assertTrue(result['scan_complete'])
                self.assertEqual(result['dated_bew_source_partitions']['matched'],0)
                self.assertEqual(result['dated_bew_source_partitions']['direct_definitions']['matched'],0)
                with mock.patch.object(audit,'cli_query',side_effect=AssertionError('already read')):
                    self.assertEqual(audit.main(),1)
                self.assertEqual(result['dated_bew_source_partitions'],json.loads(report.read_bytes())['dated_bew_source_partitions'])
