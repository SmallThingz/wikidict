import bz2
from collections import Counter
import hashlib
import io
from pathlib import Path
import tempfile
import unittest
import zipfile

from audit_empty_source_revisions import audit_selection
from source_definition_audit import RevisionMetadataMismatch, SourcePageAudit


def export(edition, bad):
    # Original Afar interface revision: its SHA-1 matches the delivered LF
    # but its declared byte count does not. Other rows are private controls.
    sha = 'aszrtp94kzk3lkzcbjeyq5f0ukvvcvo'
    def page(pid, rid, size, digest):
        return (f'<page><title>MediaWiki:Control{pid}</title><ns>8</ns><id>{pid}</id>'
                f'<revision><id>{rid}</id><model>wikitext</model><format>text/x-wiki</format>'
                f'<text bytes="{size}" sha1="{digest}" xml:space="preserve">#REDIRECT [[Template:All messages]]\n</text>'
                f'<sha1>{digest}</sha1></revision></page>')
    xml = ('<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo>'
           f'<dbname>{edition}</dbname></siteinfo>'+page(589,4834,35 if bad else 36,sha)+
           page(590,4835,36,'0' if bad else sha)+page(591,4836,36,sha)+'</mediawiki>').encode()
    raw = bz2.compress(xml)
    source = dict(path=f'data/inputs/dumps/{edition}/20261001/{edition}-20261001-pages-meta-current.xml.bz2',
                  bytes=len(raw), sha256=hashlib.sha256(raw).hexdigest())
    return xml, raw, dict(edition=edition,status='EXACT_DATED_SOURCE_JOIN_PASS',xml_eof=True,
                          sources=[source],namespace_counts={'8':3},total_pages=3)


class EmptySourceRevisionTests(unittest.TestCase):
    def test_continue_across_pages_and_editions_but_only_credit_authenticated_bytes(self):
        with tempfile.TemporaryDirectory() as td:
            bundle = Path(td)/'inputs.zip'
            a,b,c = [export(edition,bad) for edition,bad in [('aawiktionary',True),('abwiktionary',False),('acwiktionary',True)]]
            c[2]['sources'][0]['sha256'] = '0'*64
            with zipfile.ZipFile(bundle,'w') as z:
                for _,raw,row in (a,b,c):
                    z.writestr(row['sources'][0]['path'],raw)
            results = list(audit_selection(bundle,[r[2] for r in (a,c,b)]))
            self.assertEqual([r['status'] for r in results],['source-mismatch','not-verified','checked'])
            self.assertNotIn('examples',results[1]);self.assertNotIn('xml_sha256',results[1])
            issues = results[0]
            self.assertEqual((issues['pages'],issues['distinct_current_revisions'],issues['mismatched_pages']), (3,3,2))
            self.assertEqual(issues['mismatched_fields'],{'bytes':1,'slot_sha1':1,'revision_sha1':1})
            self.assertEqual((issues['matched_slot_sha1'],issues['matched_revision_sha1']),(2,2))
            self.assertEqual(issues['examples'][0],dict(page_id=589,revision_id=4834,namespace=8,
                             differences={'bytes':{'declared':'35','observed':36}}))
            self.assertEqual(results[-1]['matched_revision_sha1'],3)
            # Neither the ordinary scan nor diagnostic collection can return
            # success on this input. The ordinary scan keeps its fail-fast path.
            with self.assertRaisesRegex(RevisionMetadataMismatch,'page 589, revision 4834'):
                SourcePageAudit().read_member(io.BytesIO(a[0]),'aawiktionary')
            seen = Counter()
            def observe(*args): seen.update([args[3]])
            with self.assertRaisesRegex(RevisionMetadataMismatch,'3 revision metadata fields'):
                SourcePageAudit().read_member(io.BytesIO(a[0]),'aawiktionary',on_revision_mismatch=observe)
            self.assertEqual(dict(seen),issues['mismatched_fields'])
            with self.assertRaisesRegex(ValueError,'standalone source census'):
                SourcePageAudit().read_member(io.BytesIO(a[0]),'aawiktionary',on_revision_mismatch=observe,visit=lambda *a: None)
