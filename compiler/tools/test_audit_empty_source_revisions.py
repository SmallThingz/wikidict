import bz2
from collections import Counter
import gzip
import hashlib
import io
from pathlib import Path
import tempfile
import unittest
import zipfile

from audit_empty_source_revisions import audit_selection
from source_redirect_graph import SourceRedirectGraph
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
            actual = hashlib.sha1(b'#REDIRECT [[Template:All messages]]\n').hexdigest()
            witness = dict(slot='aszrtp94kzk3lkzcbjeyq5f0ukvvcvo', revision='aszrtp94kzk3lkzcbjeyq5f0ukvvcvo', observed=actual)
            self.assertEqual(issues['size_disagreements_with_both_hashes_matched'],1)
            self.assertEqual(issues['examples'][0],dict(matching_body_sha1=witness,page_id=589,revision_id=4834,namespace=8,
                             differences={'bytes':{'declared':'35','observed':36}}))
            self.assertEqual(results[-1]['matched_revision_sha1'],3)
            # Neither the ordinary scan nor diagnostic collection can return
            # success on this input. The ordinary scan keeps its fail-fast path.
            with self.assertRaisesRegex(RevisionMetadataMismatch,'page 589, revision 4834'):
                SourcePageAudit().read_member(io.BytesIO(a[0]),'aawiktionary')
            seen = Counter()
            def observe(issue): seen.update([issue['field']])
            with self.assertRaisesRegex(RevisionMetadataMismatch,'3 revision metadata fields'):
                SourcePageAudit().read_member(io.BytesIO(a[0]),'aawiktionary',on_revision_mismatch=observe)
            self.assertEqual(dict(seen),issues['mismatched_fields'])
            with self.assertRaisesRegex(ValueError,'standalone source census'):
                SourcePageAudit().read_member(io.BytesIO(a[0]),'aawiktionary',on_revision_mismatch=observe,visit=lambda *a: None)

    def test_redirect_collection_binds_both_members_and_preserves_body_disagreement(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td)/'selected.zip'
            rows = []
            with zipfile.ZipFile(path, 'w') as out:
                for edition, stale, bad in [('aawiktionary',False,True),('abwiktionary',True,False),('acwiktionary',False,False)]:
                    xml, _, row = export(edition,bad)
                    xml = xml.replace(b'</siteinfo>',b'<namespaces><namespace key="0" case="case-sensitive"/>'
                        b'<namespace key="8" case="first-letter">MediaWiki</namespace></namespaces></siteinfo>')
                    xml = xml.replace(b'<id>589</id>',b'<id>589</id><redirect title="MediaWiki:Control591"/>')
                    xml = bz2.compress(xml)
                    source = row['sources'][0]
                    source.update(bytes=len(xml),sha256=hashlib.sha256(xml).hexdigest())
                    out.writestr(source['path'],xml)
                    sql = gzip.compress(b'CREATE TABLE `redirect` (\n  `rd_from` int,\n  `rd_namespace` int,\n'
                        b'  `rd_title` varbinary(255),\n  `rd_interwiki` varbinary(255),\n  `rd_fragment` varbinary(255)\n);\n'
                        b"INSERT INTO `redirect` VALUES (589,8,'Control591',NULL,'section');\n")
                    sqlpath = source['path'].replace('pages-meta-current.xml.bz2','redirect.sql.gz')
                    out.writestr(sqlpath,sql)
                    row['sources'].append(dict(path=sqlpath,bytes=len(sql),sha256='0'*64 if stale else hashlib.sha256(sql).hexdigest()))
                    rows.append(row)
            bad, stale, clean = list(audit_selection(path,rows,redirects=True))
            self.assertEqual([r['status'] for r in (bad,stale,clean)],['source-mismatch','not-verified','checked'])
            self.assertNotIn('source_redirect_graph',stale)
            self.assertIn('Compressed redirect SQL',stale['error'])
            self.assertEqual(bad['mismatched_pages'],2)
            for r in (bad,clean):
                g = r['source_redirect_graph']
                self.assertEqual((g['destinations'],g['matched_targets'],g['sql_fragment_rows']),({'page':1},1,1))
                self.assertEqual(g['main_destinations'],{})
            self.assertEqual(list(audit_selection(path,[rows[1]]))[0]['status'],'checked')

    def test_trace_shared_paths_cycles_and_case_distinct_targets_without_recursion(self):
        # 1..1600 share terminal 1601. Another page joins the middle;
        # two paths enter a two-node cycle and a self-loop respectively.
        edges = {pid:(0,str(pid+1),'') for pid in range(1,1601)}
        edges.update({1602:(0,'900',''),1603:(0,'1604',''),1604:(0,'1603',''),1605:(0,'1603',''),
                      1606:(0,'1606',''),1607:(0,'1606',''),1608:(0,'Foo',''),
                      1609:(0,'foo',''),1610:(0,'Foo','w'),1611:(-1,'List',''),1612:(0,'1610','')})
        graph = SourceRedirectGraph((pid,ns,title.encode(),iw.encode(),None) for pid,(ns,title,iw) in reversed(edges.items()))
        names = [(0,'','case-sensitive'),(-1,'Special','first-letter')]
        graph.declarations(names)
        graph.declarations(reversed(names))
        with self.assertRaisesRegex(ValueError,'across XML parts'):
            graph.declarations([(0,'','first-letter'),names[1]])
        for pid,(ns,title,iw) in edges.items():
            graph.page(pid,0,str(pid),(iw+':' if iw else '')+('Special:' if ns else '')+title)
        graph.page(1601,0,'1601',None)
        graph.page(2000,0,'Foo',None)
        totals = graph.summary()
        self.assertEqual(totals['destinations'],dict(page=1602,missing=1,interwiki=2,virtual=1,cycle=5))
        self.assertEqual(totals['main_destinations'],totals['destinations'])
        self.assertEqual(totals['distinct_cycles'],2)
        self.assertEqual(totals['acyclic_chain_lengths'][1600],1)
        self.assertEqual(totals['acyclic_chain_lengths'][702],2)
        self.assertEqual(totals['acyclic_chain_lengths'][2],2)

    def test_source_census_cannot_pass_an_unavailable_revision_of_any_model(self):
        import re
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for tag,expected in [
                    ('', 'missing'),
                    ('<text bytes="36" deleted="deleted"/>', 'suppressed'),
                    ('<text bytes="36" location="external"/>', 'external'),
                    ('<text bytes="36"/>', 'stub'),
                    ('<text bytes="0"/>', 'stored')]:
                with self.subTest(tag=tag):
                    xml,_,review = export('aawiktionary',False)
                    # A non-wikitext page, not in the lexical namespace. Its
                    # withheld main slot still counts against whole-source coverage.
                    xml = xml.replace(b'<model>wikitext</model><format>text/x-wiki</format>',
                                      b'<model>css</model><format>text/css</format>',1)
                    xml = re.sub(rb'<text [^>]+>[^<]+</text><sha1>[^<]*</sha1>',tag.encode(),xml,count=1)
                    raw = bz2.compress(xml)
                    source = review['sources'][0]
                    source.update(bytes=len(raw),sha256=hashlib.sha256(raw).hexdigest())
                    member = root/source['path']; member.parent.mkdir(parents=True,exist_ok=True); member.write_bytes(raw)
                    result, = audit_selection(root,[review])
                    ok = expected == 'stored'
                    self.assertEqual(result['status'],'checked' if ok else 'source-unavailable')
                    self.assertIs(result['all_main_bodies_stored'],ok)
                    self.assertEqual(result['main_text_rows'],{'stored':3} if ok else {'stored':2,expected:1})
                    self.assertEqual(result['mismatched_pages'],0)
                    self.assertEqual(result['distinct_current_revisions'],3)

    def test_size_contradiction_requires_two_eligible_matching_digests_on_this_body(self):
        xml = export('aawiktionary',True)[0]
        claim = b'aszrtp94kzk3lkzcbjeyq5f0ukvvcvo'
        for old, new, matched in (
                (b'bytes="35"', b'bytes="35"', True),
                (b'bytes="35"', b'bytes="035"', False),
                (b'sha1="'+claim+b'"', b'sha1="0"', False),
                (b'sha1="'+claim+b'"', b'', False),
                (b'<sha1>'+claim, b'<sha1>0', False),
                (b'<sha1>', b'<sha1 deleted="deleted">', False),
                (b'<sha1>', b'<content><role>aux</role></content><sha1>', False)):
            with self.subTest(old=old,new=new):
                with self.assertRaises(RevisionMetadataMismatch) as error:
                    SourcePageAudit().read_member(io.BytesIO(xml.replace(old,new,1)),'aawiktionary')
                issue = error.exception.issue
                self.assertEqual((issue['page_id'],issue['revision_id'],issue['field']),(589,4834,'bytes'))
                self.assertEqual('matching_body_sha1' in issue,matched)

    def test_hashes_of_redirect_without_final_lf_explain_but_never_approve_delivered_source(self):
        # Exact text, size and digests from Bhojpuri page 807, revision 2992.
        decl='54wsd0sb9zy3v8umrdocr0viysax7at'
        xml=(f'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo>'
             '<dbname>bhwiktionary</dbname></siteinfo><page><title>मीडियाविकि:Accesskey-watchlist</title>'
             '<ns>8</ns><id>807</id><revision><id>2992</id><model>wikitext</model><format>text/x-wiki</format>'
             f'<text bytes="43" sha1="{decl}" xml:space="preserve">#REDIRECT [[Template:Accesskey-watchlist]]\n'
             f'</text><sha1>{decl}</sha1></revision></page></mediawiki>')
        for old,new,expected in [('', '', True),('bytes="43"','bytes="44"',False),
                (f'<sha1>{decl}', '<sha1>0',False),('<sha1>','<sha1 deleted="deleted">',False),
                ('watchlist]]\n','watchlist]] ',False),('<sha1>','<content><role>aux</role></content><sha1>',False)]:
            with self.subTest(old=old), self.assertRaises(RevisionMetadataMismatch) as err:
                SourcePageAudit().read_member(io.BytesIO(xml.replace(old,new,1).encode()),'bhwiktionary')
            issue=err.exception.issue
            self.assertEqual('without_final_lf_sha1' in issue,expected)
            if expected:
                self.assertEqual(issue['observed'],'c221893fa52d1a6802c208f0ab220a0d02a45a83')
                self.assertEqual(issue['without_final_lf_sha1'],dict(slot=decl,revision=decl,
                    observed='2bf8cf8638e36b32f0729459bbf9219589917d35',declared_bytes='43',delivered_bytes=43))
