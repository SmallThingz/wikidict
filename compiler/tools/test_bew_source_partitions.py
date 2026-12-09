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
    def test_three_retained_lookup_owners_one_literal_definition(self):
        publication = manifest([ARCHIVE])
        plan = load_betawi(publication, edition_publication.reviewed_xml_member(publication))
        self.assertEqual((len(plan.titles), plan.expected, plan.definition_count), (1599,1599,1273))
        for change in ('intact','target','owner','alias','sibling','borrow-before'):
            with self.subTest(change=change):
                views = {}
                for entry in records():
                    if entry['title'] == "'acicim":
                        child = next(s for s in entry['sections'] if any(b['kind']=='definition' for b in s['blocks']))
                        if change=='target': next(b for b in child['blocks'] if b['kind']=='definition')['spans'][0]['target']='gangsing'
                        if change=='owner': entry['language_code']='pl'
                        if change=='alias': entry['redirect']={'followed':True}
                        if change=='sibling': entry['sections'].insert(entry['sections'].index(child),dict(title='Other',level=2,blocks=[]))
                        if change=='borrow-before':
                            entry['sections'].remove(child)
                            entry['sections'].insert(0,child)
                    plan.observe(views.setdefault(entry['language'],dict(language=entry['language'])),entry)
                issues=[]
                result=plan.finish(views.values(),issues)
                self.assertEqual(result['matched'], 3 if change=='intact' else 2)
                self.assertEqual(result['direct_definitions'], dict(expected=1273,matched=int(change=='intact')))
                selected=[i for i in issues if i['title']=="'acicim"]
                self.assertEqual(bool(selected),change!='intact')
                self.assertTrue(all(i['source_page']==24 and i['source_revision']==52705 and i['nonwaivable'] for i in selected))
        for rows in ([ARCHIVE[:-1]+['0'*40]], [ARCHIVE,ARCHIVE], []):
            publication=manifest(rows)
            self.assertIsNone(load_betawi(publication, edition_publication.reviewed_xml_member(publication)))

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
                self.assertEqual(result['dated_bew_source_partitions']['matched'],1)
                self.assertEqual(result['dated_bew_source_partitions']['direct_definitions']['matched'],1)
                with mock.patch.object(audit,'cli_query',side_effect=AssertionError('already read')):
                    self.assertEqual(audit.main(),1)
                self.assertEqual(result['dated_bew_source_partitions'],json.loads(report.read_bytes())['dated_bew_source_partitions'])
