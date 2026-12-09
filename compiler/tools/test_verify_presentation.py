import bz2
import errno
import gzip
import io
import json
import hashlib
import os
import sqlite3
import subprocess
import sys
from pathlib import Path
import tempfile
import unittest
from contextlib import ExitStack, closing, contextmanager
from unittest import mock

import verify_presentation as audit


class PublicationSourceInventoryTests(unittest.TestCase):
    def test_whole_xml_count_is_not_a_producer_index(self):
        p = audit.edition_publication
        for code, n, size, sha1, sql_size, sql_sha1 in (
                ('ik',606,155688,'a65e804514b93b99207d8a7b170c16d53a6f5237',18012,'bc952468778b7688f5e82e3d59250433cea6a5ff'),
                ('bew',10410,985638,'620644544efed6404de42ceae1b9ddec594edc99',265933,'3cb539d225618edb6165a04e456490eb12adabff')):
            wiki,date = code+'wiktionary','20261001'
            prefix = wiki+'-'+date+'-'
            row = [wiki,date,prefix+'pages-meta-current.xml.bz2',size,sha1]
            sql = [wiki,date,prefix+'page.sql.gz',sql_size,sql_sha1]
            def verify(rows, claims):
                manifest = dict(edition=wiki,date=date,build_inputs=dict(files=rows),**claims)
                return p.verify_source_inventory(manifest,p._inventory_digest(rows))
            for rows in ([row], [sql,row]):
                with self.subTest(edition=wiki, rows=len(rows)):
                    self.assertIsNone(verify(rows, {}))
                    self.assertIsNone(verify(rows, {'input_pages':n}))
                    for bad in (n-1,n+1):
                        with self.assertRaisesRegex(ValueError, 'input pages differ from reviewed XML'):
                            verify(rows, {'input_pages':bad})
            # Other input bytes or a second XML do not inherit this census.
            for rows in ([[*row[:3],size+1,sha1]], [[*row[:4],'0'*40]],
                         [row,[wiki,date,'legacy.xml.bz2',size,sha1]]):
                self.assertIsNone(verify(rows, {'input_pages':n+1}))

    def test_census_only_namespace_distribution_is_bound_to_the_single_original_member(self):
        p = audit.edition_publication
        cases = json.loads(p.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())['single_xml_members']
        for name, census in cases.items():
            wiki, date, _ = name.split('-', 2)
            row = [wiki, date, name, census['size'], census['sha1']]
            ns = census['namespace_rows']
            def check(counts, files):
                report = dict(namespaces=[dict(id=int(k),input_rows=v,source_unavailable_rows=0) for k,v in counts.items()])
                p.verify_namespace_inputs(report, {}, dict(edition=wiki,date=date,build_inputs=dict(files=files)))
            with self.subTest(edition=wiki):
                self.assertEqual(sum(ns.values()), census['pages'])
                check(ns, [row])
                changed = dict(ns)
                donor = next(k for k in ns if k != '0')
                changed[donor] -= 1
                changed['0'] = changed.get('0', 0) + 1
                with self.assertRaisesRegex(ValueError, 'Namespace 0 differs from reviewed XML'):
                    check(changed, [row])
                check(changed, [[*row[:4], '0'*40]])
                check(changed, [row, [wiki,date,'extra.xml.bz2',1,'0'*40]])

    def test_pinned_xml_redirects_cannot_be_counted_as_completed_direct_pages(self):
        p = audit.edition_publication
        cases = json.loads(p.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())['single_xml_members']
        for name, census in cases.items():
            wiki, date, _ = name.split('-', 2)
            xml = [wiki, date, name, census['size'], census['sha1']]
            def check(aliases, files, *, omitted=0):
                rows = [dict(id=int(ns), input_rows=n, source_unavailable_rows=0, alias_pages=aliases if ns == '0' else 0,
                             expanded_pages=n-omitted if ns == '0' else 0, fallback_pages=0)
                        for ns,n in census['namespace_rows'].items()]
                p.verify_namespace_inputs(dict(namespaces=rows), {}, dict(edition=wiki,date=date,build_inputs=dict(files=files)))
            main = census['namespace_rows'].get('0', 0)
            if not main:
                continue
            actual = census['redirect_rows'].get('0', 0)
            with self.subTest(edition=wiki):
                check(actual, [xml])
                bad = actual - 1 if actual else 1
                with self.assertRaisesRegex(ValueError, 'redirect count differs from reviewed XML'):
                    check(bad, [xml])
                check(bad, [[*xml[:4], '0'*40]])
                if actual:
                    # If one source page did not complete, it may have been a redirect.
                    check(actual-1, [xml], omitted=1)

    def test_main_wikitext_verified_in_the_selected_bytes_cannot_be_charged_as_unavailable(self):
        p = audit.edition_publication
        cases = json.loads(p.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())['single_xml_members']
        main_total = 0
        for name,census in cases.items():
            wiki,date,_ = name.split('-',2)
            present = census['verified_main_wikitext_pages']
            main_total += present
            if not present:
                continue
            xml = [wiki,date,name,census['size'],census['sha1']]
            rows = [dict(id=int(ns),input_rows=n,source_unavailable_rows=0) for ns,n in census['namespace_rows'].items()]
            main = next(row for row in rows if row['id'] == 0)
            def verify(files):
                p.verify_namespace_inputs(dict(namespaces=rows),{},dict(edition=wiki,date=date,build_inputs=dict(files=files)))
            with self.subTest(edition=wiki):
                main['source_unavailable_rows'] = main['input_rows']-present
                verify([xml])
                main['source_unavailable_rows'] += 1
                with self.assertRaisesRegex(ValueError, 'main source availability differs from reviewed XML'):
                    verify([xml])
                verify([[*xml[:4],'0'*40]])
        self.assertEqual(main_total,10706)

    def test_fallback_page_identity_from_authenticated_manx_source_index(self):
        import download_wiktionaries as discovery
        archive = Path(__file__).parent / 'testdata/gv-current-figure/dumpstatus.json.gz'
        jobs = json.loads(gzip.decompress(archive.read_bytes()))['jobs']
        wiki,date = 'gvwiktionary','20261001'
        rows = [[wiki,date,name,info['size'],info['sha1']] for job in discovery.JOBS for name,info in jobs[job]['files'].items()]
        p = audit.edition_publication
        pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0'
        manifest = dict(edition=wiki,date=date,build_inputs=dict(files=rows),fallback_pages=1,fallback_report='fallback-pages.jsonl')
        review = p.verify_source_inventory(manifest,pin)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def check(title,ns,binding):
                raw = json.dumps(dict(title=title,namespace=ns,reasons=['notice'])).encode()
                name = manifest['fallback_report']
                (root/name).write_bytes(raw)
                manifest['publication_files'] = {name:dict(size=len(raw),sha256=hashlib.sha256(raw).hexdigest())}
                return p.verify_namespace_dispositions(root,manifest,source_review=binding)
            self.assertIsNone(check('Gaelg',0,review))
            for title,ns in [('Gaelg ',0),('Clowan:Sitesupportpage',0),('Gaelg',2)]:
                with self.subTest(title=title,ns=ns):
                    self.assertIsNone(check(title,ns,None))
                    with self.assertRaisesRegex(ValueError,'Fallback page absent from reviewed source'):
                        check(title,ns,review)

    def test_selected_source_inventory_has_disjoint_inclusive_page_ranges(self):
        p = audit.edition_publication
        fixture = Path(__file__).parent/'testdata/category-tree-siteinfo-element/capture.complete.json'
        source = json.loads(fixture.read_bytes())['source_xml']
        original = [source[k] for k in ('wiki','date','name','size','sha1')]
        def check(span, rename=lambda name:name):
            extra = original.copy()
            extra[2] = extra[2].split('.xml-')[0]+'.xml-'+span+'.bz2'
            extra[2] = rename(extra[2])
            rows = [original,extra]  # reverse numeric order for the valid preceding range
            return p.verify_source_inventory(dict(edition=original[0],date=original[1],build_inputs=dict(files=rows)),
                                             p._inventory_digest(rows))
        self.assertIsNone(check('p1p2999999'))
        self.assertIsNone(check('p3541109p3541109'))
        for span in ('p1p3000001','p3000002p3000002','p4000001p4000000'):
            with self.subTest(span=span), self.assertRaisesRegex(ValueError,'XML page ranges'):
                check(span)
        for old,new in [(original[0],'itwiktionary'),(original[1],'20260901')]:
            with self.subTest(old=old), self.assertRaisesRegex(ValueError,'filename differs.*generation'):
                check('p1p2999999',lambda name:name.replace(old,new))

    def test_dated_foreign_project_xml_is_not_a_legacy_wiktionary_input(self):
        import download_wiktionaries as discovery
        publication = audit.edition_publication
        capture = Path(__file__).parent / 'testdata/category-tree-siteinfo-element/capture.complete.json'
        source = json.loads(capture.read_bytes())['source_xml']
        wiki, date = source['wiki'], source['date']
        def inputs(names):
            files = [dict(source, name=n, url=f'{discovery.BASE}/{wiki}/{date}/{n}') for n in names]
            pin = discovery.source_inventory_sha256(files)
            rows = [[f[k] for k in ('wiki','date','name','size','sha1')] for f in files]
            return (lambda: discovery.select_manifest_files(dict(files=files, source_inventory_sha256={wiki:pin})),
                    lambda: publication.verify_source_inventory(dict(edition=wiki,date=date,build_inputs=dict(files=rows)),pin))
        for name in (source['name'], 'archive-20261001-selected.xml.bz2'):
            for verify in inputs([name]):
                verify()
        for foreign in ('commonswiki-20261101-pages-meta-current.xml.bz2', 'enwiki-20261001-pages-articles.xml.bz2',
                        source['name'].replace(wiki,'enwikibooks')):
            for names in ([foreign], [source['name'],foreign]):
                for i,verify in enumerate(inputs(names)):
                    with self.subTest(names=names,consumer=i), self.assertRaisesRegex(ValueError,'filename differs'):
                        verify()

    def test_source_bound_edition_requires_the_page_input_not_just_its_companion_tables(self):
        import download_wiktionaries as discovery
        publication = audit.edition_publication
        archive = Path(__file__).parent/'testdata/gv-current-figure/dumpstatus.json.gz'
        jobs = json.loads(gzip.decompress(archive.read_bytes()))['jobs']
        def rows(job):
            return [['gvwiktionary','20261001',name,info['size'],info['sha1']] for name,info in jobs[job]['files'].items()]
        xml = rows('metacurrentdump')
        companions = [row for job in discovery.JOBS if job != 'metacurrentdump' for row in rows(job)]
        def verify(files):
            return publication.verify_source_inventory(dict(edition='gvwiktionary',date='20261001',
                                                          build_inputs=dict(files=files)),publication._inventory_digest(files))
        self.assertEqual(verify(xml + companions)['edition'],'gvwiktionary')
        for replacement in ([], [[*xml[0][:2], xml[0][2].replace('pages-meta-current','pages-articles'), *xml[0][3:]]]):
            with self.subTest(replacement=replacement), self.assertRaisesRegex(ValueError,'no current XML'):
                verify(replacement + companions)
        # An XML-only plan is not incomplete just because optional tables were omitted.
        verify(xml)
        for legacy in ('selected.xml', 'dump.xml.bz2'):
            verify([[*xml[0][:2], legacy, *xml[0][3:]], *companions])

    def test_complete_digest_cannot_replace_a_pinned_source_generation(self):
        import download_wiktionaries as discovery
        archive = Path(__file__).parent / 'testdata/gv-current-figure/dumpstatus.json.gz'
        jobs = json.loads(gzip.decompress(archive.read_bytes()))['jobs']
        rows = [['gvwiktionary','20261001',name,info['size'],info['sha1']]
                for job in discovery.JOBS for name, info in jobs[job]['files'].items()]
        pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0'
        manifest = dict(edition='gvwiktionary', date='20261001', status='empty', blobs=0,
                        publication_files={}, build_inputs=dict(files=rows[::-1]))
        audit.edition_publication.verify_source_inventory(manifest, pin)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            complete = root / 'complete.json'
            report = Path(tmp) / 'report.json'
            for label, inputs, diagnostic in [
                    ('missing member', rows[1:], 'differs from discovery'),
                    ('absent', [], 'no source inventory'),
                    ('another generation', [[rows[0][0],'20260901',*rows[0][2:]], *rows[1:]], 'Invalid publication'),
                    ('duplicate', [*rows,rows[0]], 'Invalid publication')]:
                with self.subTest(label=label):
                    complete.write_text(json.dumps(dict(manifest, build_inputs={'files':inputs})))
                    args = ['audit','--root',str(root),'--binary',str(Path(tmp) / 'unused-reader'),
                            '--report',str(report),'--publication-sha256',audit.file_sha256(complete),
                            '--source-inventory-sha256',pin]
                    with mock.patch('sys.argv', args), mock.patch.object(audit, 'cli_query') as query:
                        self.assertEqual(audit.main(), 2)
                        query.assert_not_called()
                    result = json.loads(report.read_bytes())
                    self.assertIn(diagnostic, result['error'])
                    self.assertFalse(result['scan_complete'])
                    self.assertNotIn('source_inventory_sha256', result)


    def test_source_bound_page_and_namespace_claims_cover_the_complete_dated_index(self):
        from collections import Counter
        import download_wiktionaries as discovery
        tools = Path(__file__).parent
        index = tools / 'testdata/gv-regional-proper-nouns/dated-page-index.tsv'
        rows = [line.split(b'\t') for line in index.read_bytes().split(b'\n') if line]
        counts = Counter(int(row[9]) for row in rows)
        self.assertEqual((len(rows), len(counts), len({row[4] for row in rows})), (1560, 14, 1560))
        self.assertEqual((counts[0], counts[2], counts[3]), (613, 335, 97))
        jobs = json.loads(gzip.decompress((tools / 'testdata/gv-current-figure/dumpstatus.json.gz').read_bytes()))['jobs']
        files = [['gvwiktionary','20261001',name,info['size'],info['sha1']]
                 for job in discovery.JOBS for name, info in jobs[job]['files'].items()]
        pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0'
        manifest = dict(edition='gvwiktionary', date='20261001', build_inputs={'files':files}, input_pages=1560)
        publication = audit.edition_publication
        review = publication.verify_source_inventory(manifest, pin)
        self.assertEqual(review['page_index_sha256'],audit.file_sha256(index))
        self.assertEqual(review['namespace_rows'], {str(ns):n for ns,n in counts.items()})
        actual_redirects = {}
        for row in rows:
            if row[3]:
                ns = row[9].decode()
                actual_redirects[ns] = actual_redirects.get(ns,0) + 1
        self.assertEqual(review['redirect_rows'],actual_redirects)
        self.assertEqual(sum(actual_redirects.values()),142)
        self.assertEqual({row[10] for row in rows}, {b'1'})
        self.assertEqual(review['rows_without_source'], {})
        with self.assertRaisesRegex(ValueError,'expected 1560, got 1559'):
            publication.verify_source_inventory(dict(manifest,input_pages=1559), pin)

        # Only the input-row census comes from the dated index. Disposition
        # counters here exercise the report boundary and imply no compiler run.
        def report_row(ns, n):
            return dict(id=ns, name=str(ns) if ns else '', kind=None if ns else 'language', input_rows=n,
                        compile_only_rows=n if ns else 0, source_unavailable_rows=0,
                        dispatched_rows=0 if ns else n, expanded_pages=0 if ns else n, fallback_pages=0, duplicate_rows=0)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / 'namespace-coverage.json'
            def compare(observed, unavailable=0):
                rows = [report_row(ns,n) for ns,n in observed.items()]
                main = next(row for row in rows if row['id'] == 0)
                main['source_unavailable_rows'] += unavailable
                main['dispatched_rows'] -= unavailable
                main['expanded_pages'] -= unavailable
                report = dict(version=1,namespaces=rows)
                path.write_text(json.dumps(report))
                sealed = dict(manifest,namespace_coverage_report=path.name,
                              publication_files={path.name:dict(size=path.stat().st_size,sha256=audit.file_sha256(path))},
                              namespace_coverage_totals=publication.namespace_totals(report,1560))
                return publication.verify_namespace_dispositions(root,sealed,source_review=review)
            self.assertEqual(compare(counts)['input_rows'],1560)
            self.assertEqual(compare({**counts,11:0})['input_rows'],1560)
            shifted = dict(counts)
            shifted[2] -= 1
            shifted[3] += 1
            with self.assertRaisesRegex(ValueError,'Namespace 2 .*expected 335, got 334'):
                compare(shifted)
            with self.assertRaisesRegex(ValueError,'main source availability differs from reviewed XML: at most 0 unavailable, got 1'):
                compare(counts,unavailable=1)


class PublicationPageCoverageTests(unittest.TestCase):
    def test_unsampled_producer_metadata_must_be_lossless_text(self):
        from page_index_audit import producer_census, selected_index_census
        from verify_wikimedia import select_pages
        path=Path(__file__).parent/'testdata/gv-regional-proper-nouns/dated-page-index.tsv'
        data=path.read_bytes()
        self.assertEqual(hashlib.sha256(data).hexdigest(),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        selected=[line.split(b'\t') for line in data.splitlines() if line.split(b'\t')[2] in (b'an tSicil',b'An tSicil')]
        self.assertEqual([(row[2],row[3],row[4]) for row in selected],
                         [(b'an tSicil',b'',b'2121'),(b'An tSicil',b'an tSicil',b'2373')])
        with tempfile.TemporaryDirectory() as tmp:
            index=Path(tmp)/'page-index.tsv'
            def write(field,bad):
                other=selected[1].copy()
                if field is not None: other[field]=bad
                raw=b'\t'.join(selected[0])+b'\n'+b'\t'.join(other)+b'\n'
                index.write_bytes(raw)
                return dict(pages_seen=2,page_index_sha256=hashlib.sha256(raw).hexdigest(),
                            page_index_identity={'size':len(raw)})
            for field,value in [(None,None),(7,'\ufeffe\u0301\ufffd'.encode())]:
                seal=write(field,value)
                self.assertEqual(producer_census(index,seal)['input_pages'],2)
                self.assertEqual(selected_index_census(index)['redirect_rows'],{'0':1})
                self.assertEqual(select_pages(index,0,0,['an tSicil'])[1]['an tSicil']['page_id'],2121)
            for field,bad in [(2,b'An\0tSicil'),(3,b'an \xffSicil'),(6,b'2009\0'),(7,b'\xed\xa0\x80'),
                              (8,b'wikitext\0')]:
                seal=write(field,bad)
                for verify in (lambda: producer_census(index,seal),lambda: selected_index_census(index),
                               lambda: select_pages(index,0,0,['an tSicil'])):
                    with self.subTest(field=field), self.assertRaisesRegex(ValueError,'index text at ordinal 1'):
                        verify()

    def test_sealed_index_cannot_count_reused_page_ids_without_an_xml_join(self):
        from page_index_audit import producer_census
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'page-index.tsv'
            def observe(second_id):
                # A matching digest and row count can seal an internally wrong index.
                # Different titles/owners do not make repeated wiki-wide IDs distinct.
                raw=(f'0\t1\tx\t\t1024\t9\tT\tu\twikitext\t0\t1\t0\n'
                     f'1\t0\tTemplate:y\t\t{second_id}\t10\tT\tu\twikitext\t10\t0\t0\n').encode()
                path.write_bytes(raw)
                return producer_census(path,dict(pages_seen=2,page_index_sha256=hashlib.sha256(raw).hexdigest(),
                                                 page_index_identity={'size':len(raw)}))
            for page in (1023,1025,2**64-1):
                self.assertEqual(observe(page)['namespace_rows'],{'0':1,'10':1})
            for page,reason in [('1_024','Duplicate producer page ID 1024'),(0,'zero page ID')]:
                with self.subTest(page=page), self.assertRaisesRegex(ValueError,reason): observe(page)

    def test_census_of_retained_producer_indexes_without_an_edition_claim(self):
        from page_index_audit import producer_census
        data = Path(__file__).with_name('testdata')
        hsb = data/'hsb-figure242/page-index.tsv'
        gv = data/'gv-regional-proper-nouns/dated-page-index.tsv'
        # These are pins for the physical retained artifacts, not complete.json for a publication.
        for index, sha, total, main, redirects in [
            (hsb,'bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce',7016,4252,10),
            (gv,'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540',1560,613,4)]:
            observed = producer_census(index,dict(page_index_sha256=sha, pages_seen=total, page_index_identity={'size':index.stat().st_size}))
            self.assertEqual((sum(observed['namespace_rows'].values()),len(observed['namespace_rows']),
                              observed['namespace_rows']['0'], observed['redirect_rows']['0'], observed['rows_without_source']),
                             (total,14,main,redirects,{}))

    def test_sealed_current_revision_population_is_not_just_a_page_row_count(self):
        from page_index_audit import PageIdMembership, producer_census
        data = Path(__file__).with_name('testdata')
        def read(index, rows, pin):
            evidence = producer_census(index,dict(page_index_sha256=pin,pages_seen=rows,page_index_identity={'size':index.stat().st_size}))
            return evidence['distinct_revision_id_rows']
        gv = data/'gv-regional-proper-nouns/dated-page-index.tsv'
        hsb = data/'hsb-figure242/page-index.tsv'
        self.assertEqual(read(gv,1560,'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540'),1560)
        self.assertEqual(read(hsb,7016,'bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce'),7016)
        # Distinct, valid page IDs with reused, absent or numerically equivalent
        # revision IDs cannot certify one distinct current revision per page.
        with gv.open('rb') as f:
            rows = [next(f).rstrip(b'\n').split(b'\t') for _ in range(3)]
        with tempfile.TemporaryDirectory() as tmp:
            index = Path(tmp)/'index'
            for revisions,expected in [([],0),([0,0,0],0),([2203,'002203',0],1),
                                       ([17, (1<<64)-1, 17],2),([17,1041,(1<<64)-1],3)]:
                raw = b''.join(b'\t'.join(row[:5]+[str(n).encode()]+row[6:])+b'\n' for row,n in zip(rows,revisions))
                index.write_bytes(raw)
                pin=hashlib.sha256(raw).hexdigest()
                self.assertEqual(read(index,len(revisions),pin),expected)
                # Historical unpaired evidence can count observable IDs. A
                # paired current XML audit must not bless one ID on two pages.
                coverage=dict(page_index_sha256=pin,pages_seen=len(revisions),page_index_identity={'size':len(raw)})
                if sum(int(n)>0 for n in revisions)>expected:
                    with self.assertRaisesRegex(ValueError,'Duplicate producer current revision ID'):
                        producer_census(index,coverage,page_ids=PageIdMembership())
                else:
                    self.assertEqual(producer_census(index,coverage,page_ids=PageIdMembership())['distinct_revision_id_rows'],expected)

    def test_raw_preflight_rejects_a_second_owner_of_the_same_current_revision(self):
        from page_index_audit import selected_index_census
        # Keep genuine Manx rows, changing only the second revision. Their page
        # IDs, source extents and titles still identify two different pages.
        original = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        with original.open('rb') as f:
            a, b = [next(f).rstrip(b'\n').split(b'\t') for _ in range(2)]
        self.assertNotEqual(a[4], b[4]); self.assertNotEqual(a[5], b[5])
        with tempfile.TemporaryDirectory() as tmp:
            index = Path(tmp)/'page-index.tsv'
            def write():
                index.write_bytes(b'\t'.join(a) + b'\n' + b'\t'.join(b) + b'\n')
            write()
            self.assertEqual(selected_index_census(index)['input_pages'], 2)
            b[5] = b'0' + a[5]
            write()
            with self.assertRaisesRegex(ValueError,'Duplicate producer current revision ID'):
                selected_index_census(index)
            # A zero sentinel reports no known current revision, not a collision.
            a[5] = b[5] = b'0'
            write()
            self.assertEqual(selected_index_census(index)['distinct_revision_id_rows'], 0)

    def test_exact_membership_of_retained_hsb_and_manx_page_ids(self):
        from page_index_audit import PageIdMembership, producer_census
        data = Path(__file__).with_name('testdata')
        for path, pin, count, skip, witness in (
                ('hsb-figure242/page-index.tsv','bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce',7016,1,(332,0)),
                ('gv-regional-proper-nouns/dated-page-index.tsv','fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540',1560,0,(1958,10))):
            index = data/path
            ids = PageIdMembership()
            producer_census(index,dict(page_index_sha256=pin,pages_seen=count,page_index_identity={'size':index.stat().st_size}),
                            page_ids=ids)
            # Independent raw-column decoding, reverse physical order. This
            # checks the two real indexes, not XML or a built edition.
            pairs = []
            with index.open('rb') as f:
                for line in f:
                    if line.startswith(b'#'):
                        continue
                    fields = line.split(b'\t')
                    pairs.append((int(fields[4+skip]), int(fields[9+skip]), fields[2+skip], fields[3+skip] or None, int(fields[5+skip])))
            self.assertTrue(any(pair[:2] == witness for pair in pairs))
            self.assertEqual(len({pair[0] for pair in pairs}),count)
            with self.assertRaisesRegex(ValueError,'absent or already consumed'):
                ids.take(witness[0], witness[1]+1, b'unrelated')
            for pid, ns, title, target, revision in reversed(pairs):
                ids.take(pid,ns,title,target,revision=revision)
            self.assertEqual(ids.matched_revisions,count)
            self.assertEqual(ids.finish(),pin)

    @contextmanager
    def italian_source_pair(self):
        from page_index_audit import PageIdMembership, producer_census
        from source_definition_audit import SourceDefinitions
        import xml.etree.ElementTree as ET
        data = Path(__file__).with_name('testdata')/'it-static-poster'
        raw = (data/'figure-page-observations.outer03.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'1e3eebf24c230eabfac673e71bcb3090d6db7498edd970ecba98b6e15c8b705d')
        observed = json.loads(raw)
        wiki, date = observed['wiki'], observed['date']
        pages = sorted(observed['pages'],key=lambda p:p['page_id'])
        self.assertEqual([(p['title'],p['revision_id']) for p in pages],[('tibia',4013082),('cranio',4018843)])
        # Physical rows and separately recorded identities/text. The XML envelope
        # and selection below are test controls, not a complete Italian edition.
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); (root/'languages.tsv').write_text('heading\n')
            index=root/'index.tsv'
            # Nonmonotone IDs in the same band; XML order needn't match the index.
            originals=[(data/p['title']/'index-row.tsv').read_bytes() for p in pages]
            self.assertEqual([hashlib.sha256(r).hexdigest() for r in originals],[
                '585ca6daf9011dc773aadbdbf6233b45e37ce1bdf6e052e7e15e0f4302356d40',
                'fb915d703624be5201a9a58b945b36994b05fa3b82280792ebd64ed8254f49a3'])
            def read(ids,*,current=True,counts=None,edit=None,checkpoint=None):
                rows=[]
                for i,r in enumerate(originals):
                    cells=r.rstrip(b'\n').split(b'\t')
                    if counts:
                        if counts[i] is None: del cells[-2:]
                        else: cells[-1]=str(counts[i]).encode()
                    rows.append(b'\t'.join(cells)+b'\n')
                raw_index=b'# dict-page-index-v3\tmultistream-zstd\n'+b''.join(reversed(rows))
                index.write_bytes(raw_index)
                coverage=dict(pages_seen=2,page_index_identity=dict(size=len(raw_index)),page_index_sha256=hashlib.sha256(raw_index).hexdigest())
                xml=ET.Element('mediawiki',{'xmlns':'http://www.mediawiki.org/xml/export-0.11/','version':'0.11'} if current else {})
                ET.SubElement(ET.SubElement(xml,'siteinfo'),'dbname').text=wiki
                for p,identity,row in zip(pages,ids,originals,strict=True):
                    node=ET.SubElement(xml,'page')
                    for name,value in [('title',p['title']),('ns',p['namespace_id']),('id',p['page_id'])]:
                        ET.SubElement(node,name).text=str(value)
                    rev=ET.SubElement(node,'revision')
                    if identity: rev.extend(ET.fromstring('<fields>'+identity+'</fields>'))
                    ET.SubElement(rev,'timestamp').text={'tibia':'2025-01-26T17:17:51Z','cranio':'2025-02-28T08:51:37Z'}[p['title']]
                    actor=ET.SubElement(rev,'contributor')
                    ET.SubElement(actor,'id').text=str(p['revision_id'])
                    ET.SubElement(actor,'username').text=row.rstrip(b'\n').split(b'\t')[8].decode()
                    body=(data/p['title']/'raw.wikitext').read_bytes()
                    self.assertEqual(hashlib.sha256(body).hexdigest(),p['raw_sha256'])
                    ET.SubElement(rev,'model').text='wikitext'
                    ET.SubElement(rev,'format').text='text/x-wiki'
                    ET.SubElement(rev,'text',{'bytes':str(len(body)),'xml:space':'preserve'}).text=body.decode()
                    if edit and p is pages[0]: edit(rev)
                dump=root/f'{wiki}-{date}-pages-meta-current.xml.bz2'
                raw=bz2.compress(ET.tostring(xml,encoding='utf-8'));dump.write_bytes(raw)
                (root/'complete.json').write_text(json.dumps(dict(edition=wiki,date=date,
                    build_inputs={'files':[[wiki,date,dump.name,len(raw),hashlib.sha1(raw).hexdigest()]]})))
                selected=PageIdMembership()
                producer_census(index,coverage,page_ids=selected)
                return SourceDefinitions('',root,[dump],producer_page_ids=selected,checkpoint=checkpoint)
            first,second = [f"<id>{p['revision_id']}</id>" for p in pages]
            yield read,(first,second)

    def test_paired_revision_ids_cannot_be_exchanged_between_italian_pages(self):
        with self.italian_source_pair() as (read,(first,second)):
            with self.assertRaisesRegex(ValueError,'revision ID differs.*13385'),closing(read([second,first])):
                pass
            for invalid in ['',first+first,'<id xmlns="urn:other">4013082</id>','<id><value>4013082</value></id>',
                            '<id>0</id>','<id>18446744073709551616</id>']:
                with self.subTest(invalid=invalid),self.assertRaisesRegex(ValueError,'XML revision ID'),closing(read([invalid,second])):
                    pass
            for ids,current,count in [([first,second],True,2),([None,second],False,1)]:
                with closing(read(ids,current=current)) as result:
                    self.assertEqual(result.xml_indexed_revision_rows,count)
            with self.assertRaisesRegex(ValueError,'revision ID differs.*13425'),closing(read([None,first],current=False)):
                pass

    def test_paired_contributor_is_exact_revision_input_including_on_resume(self):
        import xml.etree.ElementTree as ET
        with self.italian_source_pair() as (read,ids):
            def crossed(rev):
                value=rev.find('contributor/username')
                # Numeric IDs, similarly named nested elements or a prior
                # comparison before resume cannot certify the Writer field.
                ET.SubElement(rev,'username').text=value.text
                value.text='different compiler input'
            with self.assertRaisesRegex(ValueError,'revision contributor differs.*13385'):
                read(ids,edit=crossed)
            with closing(read(ids,current=False,edit=crossed)) as partial:
                self.assertEqual(partial.xml_indexed_contributor_rows,0)
            with tempfile.TemporaryDirectory() as td, ExitStack() as stack:
                cp=audit.AuditCheckpoint(stack,Path(td)/'audit.db',{'test':'revision contributor'})
                cp.guard=lambda:None
                with closing(read(ids,checkpoint=cp)) as result:
                    self.assertEqual(result.xml_indexed_contributor_rows,2)
                with mock.patch('source_definition_audit.SourceDefinitions._read_pages',side_effect=AssertionError('replayed XML')):
                    with closing(read(ids,checkpoint=cp)) as cached:
                        self.assertEqual(cached.xml_indexed_contributor_rows,2)
                    for bad in (None,True,0,3):
                        cp.put('xml_indexed_contributor_rows',bad)
                        with self.assertRaisesRegex(ValueError,'checkpoint XML revision contributor'):
                            read(ids,checkpoint=cp)

    def test_paired_revision_timestamp_belongs_to_the_page_not_its_contributor(self):
        import xml.etree.ElementTree as ET
        with self.italian_source_pair() as (read,ids):
            def change(rev):
                stamp=rev.find('timestamp')
                rev.find('contributor').append(ET.fromstring(ET.tostring(stamp)))
                stamp.text='2025-02-28T08:51:37Z'  # from cranio, not tibia
            with self.assertRaisesRegex(ValueError,'revision timestamp differs.*13385'):
                read(ids,edit=change)
            for edit in [lambda rev:rev.remove(rev.find('timestamp')),
                         lambda rev:ET.SubElement(rev,'{urn:foreign}timestamp'),
                         lambda rev:ET.SubElement(rev.find('timestamp'),'time')]:
                with self.assertRaisesRegex(ValueError,'ambiguous XML revision timestamp'):
                    read(ids,edit=edit)
            with closing(read(ids,current=False,edit=change)) as review:
                self.assertEqual(review.xml_indexed_timestamp_rows,0)
            with tempfile.TemporaryDirectory() as td, ExitStack() as stack:
                cp=audit.AuditCheckpoint(stack,Path(td)/'audit.db',{'test':'timestamps'})
                cp.guard=lambda:None
                with closing(read(ids,checkpoint=cp)) as review:
                    self.assertEqual(review.xml_indexed_timestamp_rows,2)
                from source_definition_audit import SourceDefinitions
                with mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')):
                    with closing(read(ids,checkpoint=cp)) as cached:
                        self.assertEqual(cached.xml_indexed_timestamp_rows,2)
                    for bad in [True,None,0,1,3]:
                        cp.put('xml_indexed_timestamp_rows',bad)
                        with self.assertRaisesRegex(ValueError,'checkpoint XML revision timestamp'):
                            read(ids,checkpoint=cp)

    def test_escaped_italian_size_claim_belongs_to_a_single_stored_xml_revision(self):
        import xml.etree.ElementTree as ET
        with self.italian_source_pair() as (read,ids):
            # Same combined decoded size; both claims still fit the raw XML
            # extents. All names, IDs and original UTF-8 texts are untouched.
            with self.assertRaisesRegex(ValueError,'producer revision size.*13385'), closing(read(ids,counts=(1917,3047))):
                pass
            for mutate in (lambda rev: rev.find('text').attrib.pop('bytes'),
                           lambda rev: ET.SubElement(rev,'content'),
                           lambda rev: rev.find('model').__setattr__('text','javascript')):
                with self.assertRaisesRegex(ValueError,'producer revision size.*13385'), closing(read(ids,edit=mutate)):
                    pass
            for options,matched in [({},2),({'counts':(None,3048)},1),({'current':False},0)]:
                with closing(read(ids,**options)) as review:
                    self.assertEqual(review.xml_indexed_size_rows,matched)

    def test_current_revision_main_model_is_bound_without_a_size_claim(self):
        import xml.etree.ElementTree as ET
        with self.italian_source_pair() as (read,ids):
            # Even without a size claim, a matching revision ID/extent is not
            # enough to interpret its source as the Writer's indexed model.
            def check(**options):
                return closing(read(ids,counts=(None,None),**options))
            def side(rev):
                ET.SubElement(ET.SubElement(rev,'content'),'model').text='json'
            with check(edit=side) as review:
                self.assertEqual(review.xml_indexed_model_rows,2)
            with check(current=False) as review:
                self.assertEqual(review.xml_indexed_model_rows,0)
            for edit in [lambda rev: setattr(rev.find('model'),'text','javascript'),
                         lambda rev: setattr(rev.find('model'),'tag','{urn:else}model'),
                         lambda rev: rev.remove(rev.find('model')),
                         lambda rev: ET.SubElement(rev,'model'),
                         lambda rev: ET.SubElement(rev.find('model'),'value')]:
                with self.assertRaisesRegex(ValueError,'XML content model.*13385'),check(edit=edit):
                    pass

    def test_reviewed_main_edges_are_checked_in_the_writer_pass_and_sealed_index(self):
        import build_wiktionaries as builder
        from page_index_audit import producer_census, ZSTD_HEADER
        data = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        raw = data.read_bytes()
        seal = dict(page_index_sha256='fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540',
                    pages_seen=1560,page_index_identity={'size':len(raw)})
        p = audit.edition_publication
        name = 'gvwiktionary-20261001-pages-meta-current.xml.bz2'
        census = json.loads(p.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())['single_xml_members'][name]
        edges = census['main_redirect_targets']
        self.assertEqual(census['redirect_rows']['0'],len(edges))
        self.assertEqual(len(edges),4)
        report=producer_census(data,seal,reviewed_xml=census)
        self.assertEqual(report['reviewed_xml_main_redirects'],4)
        self.assertEqual(report['reviewed_page_identities_sha256'],census['page_identities_sha256'])
        original = builder.inspect_page_index(data,shard_pages=317)
        self.assertEqual(dict(original,reviewed_text_ranges=report['reviewed_text_ranges']),
                         builder.inspect_page_index(data,shard_pages=317,reviewed_xml=census))
        self.assertEqual(original['sha256'],seal['page_index_sha256'])
        swapped=dict(edges)
        a,b = next((a,b) for a in edges for b in edges if edges[a]!=edges[b])
        swapped[a],swapped[b]=edges[b],edges[a]
        for wrong in [swapped,{},dict(edges,Extra='unseen')]:
            for call in [lambda: builder.inspect_page_index(data,reviewed_xml=dict(census, main_redirect_targets=wrong)),
                         lambda: producer_census(data,seal,reviewed_xml=dict(census, main_redirect_targets=wrong))]:
                with self.assertRaisesRegex(ValueError,'main redirect'):
                    call()
        # The stream number precedes offset only in a declared multistream index.
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/'page-index.tsv'
            path.write_bytes(ZSTD_HEADER+b'\n'+b''.join(b'0\t'+line for line in raw.splitlines(keepends=True)))
            self.assertEqual(builder.inspect_page_index(path,reviewed_xml=census)['rows'],1560)

    def test_reviewed_page_identities_ignore_order_but_not_exchanged_ordinary_revisions(self):
        import build_wiktionaries as builder
        from page_index_audit import producer_census
        p = audit.edition_publication
        name = 'gvwiktionary-20261001-pages-meta-current.xml.bz2'
        census=json.loads(p.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())['single_xml_members'][name]
        raw=(Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv').read_bytes()
        rows=raw.splitlines(keepends=True)
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/'page-index.tsv'
            path.write_bytes(b''.join(reversed(rows)))
            self.assertEqual(builder.inspect_page_index(path,reviewed_xml=census)['rows'],1560)
            left,right=(row.split(b'\t') for row in rows[:2])
            self.assertNotEqual(left[5],right[5]);self.assertEqual(left[3],right[3])
            left[5],right[5]=right[5],left[5]
            changed=b''.join([b'\t'.join(left),b'\t'.join(right),*rows[2:]])
            self.assertEqual(len(raw),len(changed))
            path.write_bytes(changed)
            seal=dict(pages_seen=1560,page_index_sha256=hashlib.sha256(changed).hexdigest(),
                      page_index_identity={'size':len(changed)})
            # The altered index is self-consistent, but its revisions belong to other pages.
            producer_census(path,seal)
            for check in [lambda: builder.inspect_page_index(path,reviewed_xml=census),
                          lambda: producer_census(path,seal,reviewed_xml=census)]:
                with self.assertRaisesRegex(ValueError,'page identities differ'):
                    check()

    def test_manx_source_text_not_exchangeable_between_two_valid_dictionary_entries(self):
        import build_wiktionaries as builder
        from page_index_audit import producer_census, TextFrameMap, ZSTD_HEADER
        data = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        census = json.loads(audit.edition_publication.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())[
            'single_xml_members']['gvwiktionary-20261001-pages-meta-current.xml.bz2']
        rows = [line.split(b'\t') for line in data.read_bytes().splitlines()]
        a,b = (next(row for row in rows if row[2] == title.encode()) for title in ('An Dún','Glaschú'))
        self.assertEqual(a[1],b'49'); self.assertEqual(b[1],a[1])
        text = census['original_text_ranges']
        with tempfile.TemporaryDirectory() as tmp:
            index = Path(tmp)/'page-index.tsv'
            def check(*, streamed=False, swapped=False):
                # Split at the beginning of An Dún's body in this coordinate-map
                # test. No new Writer generation or historical repack is implied.
                split = 618580
                frames = TextFrameMap(text['xml_bytes'])
                frames.append(0,split); frames.append(split,text['xml_bytes']-split)
                buffer = bytearray(ZSTD_HEADER+b'\n' if streamed else b'')
                for row in rows:
                    offset = int(row[0])
                    if swapped and row is a: offset = int(b[0])
                    if swapped and row is b: offset = int(a[0])
                    if streamed:
                        buffer.extend(b'1\t' if offset >= split else b'0\t')
                        if offset >= split: offset -= split
                    buffer.extend(b'\t'.join([str(offset).encode(),*row[1:]])+b'\n')
                index.write_bytes(buffer)
                seal=dict(pages_seen=1560,page_index_identity={'size':len(buffer)},
                          page_index_sha256=hashlib.sha256(buffer).hexdigest())
                if streamed or not swapped:
                    report = producer_census(index,seal,reviewed_xml=census)
                    key = 'shape_sum256' if streamed else 'absolute_sum256'
                    self.assertEqual(report['reviewed_text_ranges'],{key:text[key]})
                else:
                    with self.assertRaisesRegex(ValueError,'text ranges differ'):
                        producer_census(index,seal,reviewed_xml=census)
                def before_shards():
                    return builder.inspect_page_index(index,reviewed_xml=census,text_frame_map=frames.finish,
                                                      expected_layout='zstd' if streamed else 'raw')
                with self.assertRaisesRegex(ValueError,'index layout differs'):
                    builder.inspect_page_index(index,reviewed_xml=census,text_frame_map=frames.finish,
                                               expected_layout='raw' if streamed else 'zstd')
                if swapped:
                    with self.assertRaisesRegex(ValueError,'text ranges differ'):
                        before_shards()
                else:
                    self.assertEqual(before_shards()['rows'],1560)
                if not streamed:
                    # Model the direct bundle's same-filesystem rename: this
                    # must be the Writer's reported index, not an equal-sized copy.
                    with tempfile.TemporaryDirectory(dir=tmp) as out:
                        root=Path(out); review=root/'.coverage-index'; review.mkdir()
                        identity=builder.index_identity(index.stat())
                        index.rename(review/'page-index.tsv')
                        (root/'page-coverage.json').write_text(json.dumps(dict(version=1,start_page=0,
                            requested_limit=None,index_byte_offset=0,pages_seen=1560,page_index_identity=identity)))
                        selected=lambda: builder.direct_page_coverage(root,1560,census,root/'block-directory.json',
                            {'version':builder.FRESH_BZIP2_INPUT_VERSION})
                        if swapped:
                            with self.assertRaisesRegex(ValueError,'text ranges differ'):
                                selected()
                            self.assertTrue((review/'page-index.tsv').is_file())
                        else:
                            result=selected()
                            self.assertEqual(result['page_index_sha256'],seal['page_index_sha256'])
                            self.assertFalse(review.exists())
            for streamed in (False,True):
                for swapped in (False,True):
                    with self.subTest(streamed=streamed,swapped=swapped):
                        check(streamed=streamed,swapped=swapped)
            # The unpaired stream index cannot prove which offset was read.
            # It can still detect truncation with all identifiers intact.
            a[1]=b'48'; del a[12:]
            with self.assertRaisesRegex(ValueError,'text ranges differ'):
                check(streamed=True)

    def test_selected_zstd_and_original_bridge_translate_only_within_each_xml_frame(self):
        from compression import zstd
        from page_index_audit import staged_text_frame_map
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); dump=root/'pages.xml.zst'; table=root/'dump-streams.tsv'
            parts=[b'first',b'next frame',b'']
            frames=list(map(zstd.compress,parts)); dump.write_bytes(b''.join(frames))
            table.write_text('# dict-dump-streams-v1\n'+''.join(
                f'{i}\t{sum(map(len,frames[:i]))}\t{len(f)}\n' for i,f in enumerate(frames)))
            bridge=root/'bridge.json'
            bridge.write_text(json.dumps({'zstd_frame_bridge':{'frames':[[0,5],[5,10],[15,0]]}}))
            for source,bridged in [(dump,False),(bridge,True)]:
                mapped=staged_text_frame_map(source,table,15,original_archive=bridged)
                self.assertEqual(mapped.absolute(1,3,7),8)
                self.assertEqual(mapped.absolute(2,0,0),15)
                for args in [(1,3,8),(2,0,1),(3,0,0)]:
                    with self.assertRaisesRegex(ValueError,'reviewed XML frame'):
                        mapped.absolute(*args)
                with self.assertRaisesRegex(ValueError,'cover the complete reviewed XML'):
                    staged_text_frame_map(source,table,16,original_archive=bridged)
            bridge.write_text(json.dumps({'zstd_frame_bridge':{'frames':[[0,5],[6,9]]}}))
            with self.assertRaisesRegex(ValueError,'Invalid reviewed XML frame'):
                staged_text_frame_map(bridge,table,15,original_archive=True)

    def test_exchanged_manx_models_do_not_cancel_out_within_one_namespace(self):
        from page_index_audit import PageIdMembership, producer_census
        data=Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        raw=data.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        ids=PageIdMembership()
        producer_census(data,dict(page_index_sha256=hashlib.sha256(raw).hexdigest(),pages_seen=1560,
            page_index_identity=dict(size=len(raw))),page_ids=ids)
        for pid,rid,path,model,wrong in [(2234,5324,b'self.js',b'javascript',b'css'),(2231,5319,b'frame.css',b'css',b'javascript')]:
            title=b'Ymmydeyr:WikimediaNotifier/'+path
            with self.assertRaisesRegex(ValueError,f'content model.*{pid}'):
                ids.take(pid,2,title,revision=rid,content_model=wrong)
            ids.take(pid,2,title,revision=rid,content_model=model)
        self.assertEqual(ids.matched_models,2)

    def test_paired_current_nonlexical_sources_cannot_be_silently_dropped(self):
        from page_index_audit import PageIdMembership, producer_census
        from source_definition_audit import SourceDefinitions
        # Metadata from the physical Manx CSS row used in the model exchange
        # control. The small XML envelopes below vary storage, not edition data.
        wiki,date='gvwiktionary','20261001'
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); (root/'languages.tsv').write_bytes(b'heading\n')
            index=root/'index.tsv'
            dump=root/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            def inspect(main,available,side=''):
                raw=f'0\t{4 if available else 0}\tYmmydeyr:WikimediaNotifier/frame.css\t\t2231\t5319\tdate\t\tcss\t2\t{int(available)}\t0\n'.encode()
                index.write_bytes(raw); ids=PageIdMembership()
                producer_census(index,dict(page_index_sha256=hashlib.sha256(raw).hexdigest(),pages_seen=1,
                    page_index_identity=dict(size=len(raw))),page_ids=ids)
                xml=(f'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
                    '<page><title>Ymmydeyr:WikimediaNotifier/frame.css</title><ns>2</ns><id>2231</id><revision><id>5319</id><timestamp>date</timestamp>'
                    f'<model>css</model><format>text/css</format>{main}{side}</revision></page></mediawiki>')
                data=bz2.compress(xml.encode());dump.write_bytes(data)
                (root/'complete.json').write_text(json.dumps(dict(edition=wiki,date=date,build_inputs={
                    'files':[[wiki,date,dump.name,len(data),hashlib.sha1(data).hexdigest()]]})))
                with closing(SourceDefinitions('',root,[dump],producer_page_ids=ids)) as checked:
                    self.assertEqual((checked.xml_indexed_model_rows,checked.xml_indexed_size_rows,checked.matched_revision_sha1_rows),(1,0,0))
                    self.assertEqual(checked.source_availability,{})  # Do not widen stored-wikitext evidence.
                    return checked.xml_other_model_source_rows
            side='<content><role>aux</role><text>side</text></content>'
            for main,available in [('<text>body</text>',True),('<text bytes="0"/>',True),
                                   ('<text location="tt:1"/>',False),('<text deleted="deleted"/>',False)]:
                self.assertEqual(inspect(main,available,side),1)
                with self.assertRaisesRegex(ValueError,'source availability differs.*2231'):
                    inspect(main,not available,side)
            for ambiguous in ['','<text bytes="8"/>','<text>a</text><text>b</text>']:
                self.assertEqual(inspect(ambiguous,False,side),0)

    def test_current_revision_main_model_is_bound_on_resume(self):
        from source_definition_audit import SourceDefinitions
        with self.italian_source_pair() as (read,ids), tempfile.TemporaryDirectory() as td, ExitStack() as stack:
            cp=audit.AuditCheckpoint(stack,Path(td)/'audit.db',{'test':'model'})
            cp.guard=lambda:None
            with closing(read(ids,checkpoint=cp)) as review:
                self.assertEqual(review.xml_indexed_model_rows,2)
            with mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')):
                with closing(read(ids,checkpoint=cp)) as cached:
                    self.assertEqual(cached.xml_indexed_model_rows,2)
                self.assertEqual(cached.xml_other_model_source_rows,0)
                for bad in [1,None,False]:
                    cp.put('xml_other_model_source_rows',bad)
                    with self.assertRaisesRegex(ValueError,'non-wikitext availability'),closing(read(ids,checkpoint=cp)):
                        pass
                cp.put('xml_other_model_source_rows',0)
                for bad in [None,True,0,1,3]:
                    cp.put('xml_indexed_model_rows',bad)
                    with self.assertRaisesRegex(ValueError,'checkpoint XML content model'),closing(read(ids,checkpoint=cp)):
                        pass

    def test_paired_size_proof_resume_rejects_impossible_coverage(self):
        from source_definition_audit import SourceDefinitions
        with self.italian_source_pair() as (read,ids), tempfile.TemporaryDirectory() as td, ExitStack() as stack:
            checkpoint=audit.AuditCheckpoint(stack,Path(td)/'audit.db',{'test':'size-proof'})
            checkpoint.guard=lambda:None
            def resume():
                return read(ids,counts=(1916,None),checkpoint=checkpoint)
            with closing(resume()) as initial:
                self.assertEqual(initial.xml_indexed_size_rows,1)
            with mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed dump')):
                with closing(resume()) as cached:
                    self.assertEqual(cached.xml_indexed_size_rows,1)
                for bad in (2,True,None,-1):
                    checkpoint.put('xml_indexed_size_rows',bad)
                    with self.assertRaisesRegex(ValueError,'checkpoint XML revision size comparison'):
                        resume()

    def test_packed_size_claims_keep_sparse_zeros_and_full_width_sizes_distinct(self):
        from page_index_audit import PageIdMembership
        join=PageIdMembership()
        # Promote a band after a small value, then insert a zero before it.
        rows=[(23,19),(24,None),(26,(1<<64)-1),(21,0),(1049,None)]
        for pid,size in rows:
            join.add(pid,10,b'Name',revision=pid,content_model=b'wikitext',timestamp=b'date',revision_size=size)
        for pid,size in reversed(rows):
            if size is not None:
                with self.assertRaisesRegex(ValueError,'revision size'):
                    join.take(pid,10,b'Name',revision=pid,verify_size=True,revision_size=None)
            join.take(pid,10,b'Name',revision=pid,verify_size=True,revision_size=size)
        self.assertEqual((join.matched_sizes,join.matched_revisions,join.size_proof_rows),(3,5,3))
        self.assertFalse(join.bands)

    def test_paired_page_ids_are_unique_wiki_wide_and_checkpointed_only_after_exact_match(self):
        from page_index_audit import PageIdMembership, producer_census
        from source_definition_audit import SourceDefinitions
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            (base/'languages.tsv').write_bytes(b'heading\n')
            edition,date = 'testwiktionary','20261001'
            dump = base/f'{edition}-{date}-pages-meta-current.xml.bz2'
            index = base/'producer.tsv'
            expected = [(1023,10),(1024,12),((1<<64)-1,10)]
            def membership(rows):
                raw = ''.join(f'0\t1\tT{n}\t\t{n}\t{n}\tdate\tuser\twikitext\t{ns}\t1\t0\n' for n,ns in rows).encode()
                index.write_bytes(raw)
                ids = PageIdMembership()
                producer_census(index,dict(page_index_sha256=hashlib.sha256(raw).hexdigest(),pages_seen=len(rows),
                    page_index_identity={'size':len(raw)}),page_ids=ids)
                return ids
            def write_xml(rows):
                pages = ''.join(f'<page><id>{n}</id><ns>{ns}</ns><title>T{n}</title><revision><id>{n}</id></revision></page>' for n,ns in rows)
                raw = bz2.compress(f'<mediawiki>{pages}</mediawiki>'.encode())
                dump.write_bytes(raw)
                (base/'complete.json').write_text(json.dumps(dict(edition=edition,date=date,build_inputs={
                    'files':[[edition,date,dump.name,len(raw),hashlib.sha1(raw).hexdigest()]]})))
            for pair, msg in [((1023,10),'Duplicate'),((1023,12),'Duplicate'),((0,10),'zero')]:
                with self.assertRaisesRegex(ValueError,msg):
                    membership([*expected,pair])
            for rows, msg in [
                    ([(1023,12),(1024,10),expected[2]],'XML page ID 1023 in namespace 12'),
                    ([expected[0],expected[1],expected[0]],'already consumed'),
                    (expected[:-1],f'Producer page ID {(1<<64)-1} in namespace 10 absent')]:
                write_xml(rows)
                with self.assertRaisesRegex(ValueError,msg):
                    SourceDefinitions('',base,[dump],producer_page_ids=membership(expected))
            write_xml(reversed(expected))
            for resume in (False,True):
                ids = membership(expected)
                with ExitStack() as stack:
                    cp = audit.AuditCheckpoint(stack,base/'audit.db',{'test':'ids'})
                    cp.guard = lambda:None
                    if resume:
                        stack.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')))
                    with closing(SourceDefinitions('',base,[dump],checkpoint=cp,producer_page_ids=ids)) as checked:
                        self.assertEqual(checked.xml_page_ids_index_sha256,ids.index_sha256)
                        self.assertEqual(checked.xml_indexed_revision_rows,len(expected))
                    self.assertEqual(cp.get('xml_page_ids_index_sha256'),ids.index_sha256)
                    self.assertIs(type(cp.get('xml_redirect_edges')),int)
                    self.assertEqual(cp.get('xml_redirect_edges'),0)
                    if resume:
                        for bad in (True,None,len(expected)+1,-1):
                            cp.put('xml_indexed_revision_rows',bad)
                            with self.assertRaisesRegex(ValueError,'checkpoint XML revision identity count'):
                                SourceDefinitions('',base,[dump],checkpoint=cp,producer_page_ids=ids)
                        # A stored revision digest from a complete export has an
                        # indexed identity when the XML and producer index are paired.
                        cp.put('source_availability',{'10':[1,0]})
                        cp.put('xml_indexed_availability_rows',1)
                        cp.put('matched_revision_sha1_rows',1)
                        cp.put('xml_indexed_revision_rows',0)
                        with self.assertRaisesRegex(ValueError,'checkpoint XML revision identity count'):
                            SourceDefinitions('',base,[dump],checkpoint=cp,producer_page_ids=ids)
                        cp.put('source_availability',{})
                        cp.put('xml_indexed_availability_rows',0)
                        cp.put('matched_revision_sha1_rows',0)
                        cp.put('xml_indexed_revision_rows',len(expected))
                        for another in (None,membership(expected[::-1])):
                            with self.assertRaisesRegex(ValueError,'checkpoint XML page ID comparison differs'):
                                SourceDefinitions('',base,[dump],checkpoint=cp,producer_page_ids=another)
                        for bad in (None,False,1):
                            cp.put('xml_indexed_availability_rows',bad)
                            with self.assertRaisesRegex(ValueError,'checkpoint XML source availability comparison differs'):
                                SourceDefinitions('',base,[dump],checkpoint=cp,producer_page_ids=ids)
                        cp.put('xml_indexed_availability_rows',0)
                        for bad in (None,False,1):
                            cp.put('xml_redirect_edges',bad)
                            with self.assertRaisesRegex(ValueError,'checkpoint XML redirect comparison differs'):
                                SourceDefinitions('',base,[dump],checkpoint=cp,producer_page_ids=ids)
                        cp.put('xml_redirect_edges',0)
                        cp.put('xml_page_ids_index_sha256',None)
                        with self.assertRaisesRegex(ValueError,'checkpoint XML page ID comparison differs'):
                            SourceDefinitions('',base,[dump],checkpoint=cp,producer_page_ids=ids)

    def test_xml_source_availability_belongs_to_the_indexed_page_not_just_its_namespace(self):
        from page_index_audit import PageIdMembership, producer_census
        from source_definition_audit import SourceDefinitions
        with tempfile.TemporaryDirectory() as temp:
            base=Path(temp)
            (base/'languages.tsv').write_bytes(b'heading\n')
            dump=base/'testwiktionary-20261001-pages-meta-current.xml.bz2'
            # Two known, one indeterminate. The namespace has one stored
            # page and one withheld page in either XML permutation.
            rows=b''.join(f'0\t0\tT{n}\t\t{n}\t{n}\tdate\tuser\twikitext\t0\t{flag}\t0\n'.encode()
                          for n,flag in [(1023,1),(1024,0),(1025,0)])
            idx=base/'index'; idx.write_bytes(rows)
            def read(swapped):
                ids=PageIdMembership()
                producer_census(idx,dict(page_index_sha256=hashlib.sha256(rows).hexdigest(),pages_seen=3,
                                page_index_identity={'size':len(rows)}),page_ids=ids)
                text=['<text bytes="0"/>','<text deleted="deleted"/>']
                if swapped: text.reverse()
                pages=[]
                for n in (1025,1024,1023):
                    payload=(('<model>wikitext</model><format>text/x-wiki</format>'+text[n-1023])
                             if n!=1025 else '<model>json</model><text>{}</text>')
                    pages.append(f'<page><title>T{n}</title><id>{n}</id><ns>0</ns><revision><id>{n}</id>{payload}</revision></page>')
                raw=bz2.compress(('<mediawiki>'+''.join(pages)+'</mediawiki>').encode())
                dump.write_bytes(raw)
                (base/'complete.json').write_text(json.dumps(dict(edition='testwiktionary',date='20261001',build_inputs={
                    'files':[['testwiktionary','20261001',dump.name,len(raw),hashlib.sha1(raw).hexdigest()]]})))
                return SourceDefinitions('',base,[dump],producer_page_ids=ids)
            with self.assertRaisesRegex(ValueError,'source availability differs.*page ID 1024'), closing(read(True)):
                pass
            with closing(read(False)) as review:
                self.assertEqual(review.source_availability,{'0':[1,1]})
                self.assertEqual(review.xml_indexed_availability_rows,2)

    def test_paired_xml_rejects_swapped_ordinary_titles_and_redirects_with_unchanged_counts(self):
        from page_index_audit import PageIdMembership, producer_census
        from source_definition_audit import SourceDefinitions
        import xml.etree.ElementTree as ET
        index = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        # Three authentic redirect rows (two in the same namespace), plus a
        # pair of nonredirects in the same namespace. The XML is controlled.
        keep = {17, 1952, 1958, 2251, 2373}
        rows = [line.split(b'\t') for line in index.read_bytes().splitlines() if int(line.split(b'\t',5)[4]) in keep]
        self.assertEqual(len(rows),5)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td); (root/'languages.tsv').write_bytes(b'heading\n')
            raw = b''.join(b'\t'.join(row)+b'\n' for row in rows)
            sub = root/'index'; sub.write_bytes(raw)
            pin = hashlib.sha256(raw).hexdigest()
            def selected(change=None):
                ids = PageIdMembership()
                producer_census(sub,dict(page_index_sha256=pin,pages_seen=5,page_index_identity={'size':len(raw)}),page_ids=ids)
                xml = ET.Element('mediawiki')
                for row in reversed(rows):
                    title, target, pid, ns = [row[k].decode() for k in (2,3,4,9)]
                    if change=='ordinary' and pid in ('17','1958'):
                        # Same ID set, same title multiset, and no change to any redirect.
                        title = 'Clowan:f' if pid=='17' else 'Clowan:Sitesupportpage'
                    if change=='targets' and pid in ('1952','2251'):
                        target = {'1952':'Clowan:ennym 1','2251':'Clowan:Çhengaghyn'}[pid]
                    if change=='role' and pid in ('1952','1958'):
                        target = 'Clowan:Çhengaghyn' if pid=='1958' else ''
                    if change=='title' and pid=='2373': title = 'an tSicil'
                    page = ET.SubElement(xml,'page')
                    for k,v in [('id',pid),('title',title),('ns',ns)]: ET.SubElement(page,k).text=v
                    if target: ET.SubElement(page,'redirect',title=target)
                    rev=ET.SubElement(page,'revision'); ET.SubElement(rev,'text').text='test'
                dump=root/'testwiktionary-20261001-pages-meta-current.xml.bz2'
                b=bz2.compress(ET.tostring(xml)); dump.write_bytes(b)
                (root/'complete.json').write_text(json.dumps(dict(edition='testwiktionary',date='20261001',
                    build_inputs={'files':[['testwiktionary','20261001',dump.name,len(b),hashlib.sha1(b).hexdigest()]]})))
                return SourceDefinitions('',root,[dump],producer_page_ids=ids)
            for change in ('targets','role','title'):
                with self.subTest(change=change), self.assertRaisesRegex(ValueError,'XML redirect differs'), closing(selected(change)):
                    pass
            with self.assertRaisesRegex(ValueError,'XML page titles differ'), closing(selected('ordinary')):
                pass
            with closing(selected()) as review:
                self.assertEqual(review.xml_redirect_edges,3)
                self.assertEqual(review.redirect_rows,{'10':2,'0':1})

    def test_reviewed_hungarian_section_ids_require_one_direct_owner_and_survive_resume(self):
        from source_definition_audit import SourceDefinitions
        from xml.sax.saxutils import escape
        import re
        article = Path(__file__).with_name('testdata')/'hu-klavulansav158'/'raw.wikitext'
        raw = article.read_bytes()
        title, wiki = 'klavulánsav', 'huwiktionary'
        pairs = re.findall(r'^<span id="([^"]+)"></span>\n=== (.+) ===$', raw.decode(), re.M)
        self.assertEqual(len(pairs), 9)
        xml = ('<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
               f'<siteinfo><dbname>{wiki}</dbname></siteinfo><page><title>{title}</title><ns>0</ns><id>83843</id>'
               '<revision><id>3513767</id><model>wikitext</model><format>text/x-wiki</format>'
               f'<text>{escape(raw.decode())}</text></revision></page></mediawiki>')
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root/'languages.tsv').write_text('heading\nUnclassified\n')
            dump = root/f'{wiki}-20261001-pages-meta-current.xml.bz2'
            def bind(text):
                data = bz2.compress(text.encode())
                dump.write_bytes(data)
                (root/'complete.json').write_text(json.dumps(dict(edition=wiki,date='20261001',
                    build_inputs=dict(files=[[wiki,'20261001',dump.name,len(data),hashlib.sha1(data).hexdigest()]]))))
            def record(ids, **rest):
                # A direct Reader comparison control, not a Writer encoding
                # proposal. A plain section can carry a literal primary ID;
                # it cannot declare a rich heading-content owner with no runs.
                return dict(dict(title=title,kind='language',language='Unclassified',language_code='',
                                 sections=[dict(level=3,title=label,anchor=value or label.replace(' ','_'),
                                                anchor_fallback='',blocks=[]) for (_,label), value in zip(pairs,ids)]),**rest)
            bind(xml)
            ids = [key for key,_ in pairs]
            with ExitStack() as stack:
                cp = audit.AuditCheckpoint(stack, root/'state.db', {'case':'literal HU heading IDs'})
                cp.guard = lambda: None
                review = stack.enter_context(closing(SourceDefinitions('',root,[dump],checkpoint=cp)))
                self.assertTrue(review.heading_pairs)
                self.assertFalse(review.has_definitions)
                seen = lambda: review.report()['reviewed_section_destinations']
                for wrong in (record(ids,kind='alias'), record(ids,title='más'), record(ids,language='Italiano',language_code='it')):
                    review.observe(wrong)
                self.assertFalse(seen()['direct_record_seen'])
                review.observe(record(['']*9))
                self.assertTrue(seen()['direct_record_seen'])
                self.assertEqual(seen()['unmatched_ids'], ids)
                review.observe(record(ids[1:]+ids[:1]))
                review.observe(record(ids,sections=record(ids)['sections'][::-1]))
                self.assertEqual(seen()['matched'], 0)
                review.observe(record(ids[:5]+['']*4))
                review.observe(record(['']*5+ids[5:]))
                self.assertEqual(seen()['unmatched_ids'], ids[5:])
                duplicate = record(ids)
                duplicate['sections'].append(dict(level=2,title='Other',anchor=ids[-1],blocks=[]))
                review.observe(duplicate)
                self.assertEqual(seen()['unmatched_ids'], ids[-1:])
                cp.db.commit()
            with ExitStack() as stack:
                cp = audit.AuditCheckpoint(stack, root/'state.db', {'case':'literal HU heading IDs'})
                cp.guard = lambda: None
                with mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')):
                    review = stack.enter_context(closing(SourceDefinitions('',root,[dump],checkpoint=cp)))
                self.assertEqual(seen()['unmatched_ids'], ids[-1:])
                review.observe(record(ids,language='Magyar',language_code='hu'))
                self.assertEqual((seen()['eligible'],seen()['matched'],seen()['unmatched_ids']), (9,9,[]))
            # Reach the maintained CLI status and JSON handoff even on a page
            # with no eligible simple source definitions. Mock the Reader RPC,
            # not the intake/scan, and do not claim a native execution.
            with Fixture() as fixture:
                (fixture.root/'complete.json').write_bytes((root/'complete.json').read_bytes())
                for expected,values in ((1, ['']*9), (0, ids)):
                    fixture.language('Unclassified',[record(values, preamble_spans=[])])
                    argv = ['audit','--root',str(fixture.root),'--report',str(root/'report.json'),'--definition-dump',
                            str(dump),'--binary',audit.__file__,'--summary-json']
                    with mock.patch('sys.argv',argv), mock.patch('sys.stdout',new_callable=io.StringIO) as out, mock.patch.object(
                            audit,'cli_query',side_effect=lambda _exe,_root,*parts:fixture.query(*parts)):
                        code = audit.main()
                        summary = json.loads(out.getvalue())
                        self.assertEqual(code,expected,summary)
                        self.assertEqual(summary['reviewed_section_destinations']['unmatched_ids'],ids if expected else [])
            bind(xml.replace('3513767','3513768'))
            with closing(SourceDefinitions('',root,[dump])) as other:
                self.assertNotIn('reviewed_section_destinations',other.report())
            bind(xml.replace(ids[-1],'different-id'))
            with self.assertRaisesRegex(ValueError,'reviewed.*source'):
                SourceDefinitions('',root,[dump])

    def test_producer_only_reader_intake_checks_literal_fallback_titles_before_lookup(self):
        # Original Hungarian source row; controlled generation, diagnostics
        # and Reader port, not an execution of the compiler or a real edition.
        row=(Path(__file__).with_name('testdata')/'hu-klavulansav158'/'index-row.tsv').read_bytes()
        self.assertEqual(hashlib.sha256(row).hexdigest(),'4792395673ff3a09aefcd4c3d078aae76ba9d9806d297d8a34eb367285e22001')
        title='klavulánsav'
        with tempfile.TemporaryDirectory() as temp, Fixture() as fixture:
            base,root=Path(temp),fixture.root
            fixture.language('Magyar',[fixture.entry(title,'text',language='Magyar')])
            index,output=base/'index.tsv',base/'summary.json'
            fallback=root/'fallback-pages.jsonl'
            def check(reported,stored=True,ns=0,xml_title=None):
                raw=b'# dict-page-index-v3\tmultistream-zstd\n'+row.rstrip(b'\n')+b'\n'
                if not stored:
                    fields=row.rstrip(b'\n').split(b'\t')
                    fields[2]=fields[-2]=fields[-1]=b'0'  # unavailable source has no addressed bytes
                    raw=raw.splitlines(keepends=True)[0]+b'\t'.join(fields)+b'\n'
                index.write_bytes(raw)
                coverage=dict(version=1,start_page=0,requested_limit=None,index_byte_offset=0,pages_seen=1,
                    expected_input_pages=1,page_index_sha256=hashlib.sha256(raw).hexdigest(),
                    page_index_identity=dict(size=len(raw),device_major=0,device_minor=1,inode=1,mtime_ns=1))
                (root/'page-coverage.json').write_text(json.dumps(coverage))
                fallback.write_text(json.dumps(dict(namespace=ns,title=reported,reasons=['controlled']))+'\n')
                paths=[root/'languages.tsv',root/'page-coverage.json',fallback,*((root/'languages').glob('*.wikblb'))]
                files={p.relative_to(root).as_posix():dict(size=p.stat().st_size,sha256=audit.file_sha256(p)) for p in paths}
                manifest=dict(edition='testwiktionary',date='20261001',status='built',blobs=1,input_pages=1,publication_files=files,
                              fallback_pages=1,fallback_report=fallback.name)
                if xml_title is not None:
                    # Same page ID and namespace on both sides, independent literal title.
                    dump=base/'testwiktionary-20261001-pages-meta-current.xml.bz2'
                    xml=(f'<mediawiki><page><id>83843</id><ns>0</ns><title>{xml_title}</title>'
                         '<revision><id>3513767</id><model>wikitext</model><format>text/x-wiki</format>'
                         '<text>text</text></revision></page></mediawiki>')
                    data=bz2.compress(xml.encode())
                    dump.write_bytes(data)
                    manifest['build_inputs']=dict(files=[['testwiktionary','20261001',dump.name,len(data),hashlib.sha1(data).hexdigest()]])
                (root/'complete.json').write_text(json.dumps(manifest))
                args=['audit','--root',str(root),'--report',str(output),'--producer-page-index',str(index),
                      '--publication-sha256',audit.file_sha256(root/'complete.json'),'--binary',audit.__file__,'--summary-json']
                if xml_title is not None:
                    args.extend(['--definition-dump',str(dump)])
                with mock.patch('sys.argv',args), mock.patch('sys.stdout',new_callable=io.StringIO) as stdout, mock.patch.object(
                        audit,'cli_query',side_effect=lambda _exe,_root,*parts:fixture.query(*parts)) as reader:
                    code=audit.main()
                    result=json.loads(stdout.getvalue())
                    if stored and ns==0 and reported==title and xml_title in (None,title):
                        self.assertEqual(code,0,result)
                        self.assertEqual(result['producer_page_index']['fallback_pages'],
                            dict(pages=1,report_sha256=audit.file_sha256(fallback)))
                        if xml_title is None:
                            self.assertNotIn('source_xml_fallback_pages',result)
                        else:
                            self.assertEqual(result['source_xml_fallback_pages'],
                                dict(pages=1,report_sha256=audit.file_sha256(fallback),stored_main_source_pages=1))
                        self.assertTrue(reader.called)
                    else:
                        self.assertEqual(code,2,result)
                        expected='sealed producer index' if xml_title is None else 'selected XML dumps'
                        self.assertIn('Fallback page absent from '+expected,result['error'])
                        self.assertNotIn('source_xml_fallback_pages',result)
                        reader.assert_not_called()
            check(title+' ')
            check(title,False)
            check(title,ns=10)
            check(title)
            check(title,xml_title=title)
            check(title,xml_title=title+'x')

    @contextmanager
    def alpha_source(self, *, ns=0, title='A:B C', dbkey='A:B_C'):
        import download_wiktionaries as discovery
        wiki,date = 'testwiktionary','20261001'
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            index = base/'page-index.tsv'
            index.write_bytes(f'0\t0\t{title}\t\t3\t7\tdate\tuser\twikitext\t{ns}\t1\t0\n'.encode())
            sql = base/f'{wiki}-{date}-page.sql.gz'
            sql.write_bytes(gzip.compress(b"CREATE TABLE `page` (\n"
                b"  `page_title` varbinary(255),\n  `page_namespace` int,\n  `page_latest` int,\n"
                b"  `page_content_model` varbinary(32),\n  `page_id` int,\n  `page_is_redirect` int,\n  `page_len` int\n);\n"
                + f"INSERT INTO `page` VALUES ('{dbkey}',{ns},7,NULL,3,0,0);\n".encode()))
            jobs = {}
            for role in discovery.JOBS:
                suffix = 'pages-meta-current.xml.bz2' if role=='metacurrentdump' else discovery.SQL_TABLES[role]+'.sql.gz'
                name = f'{wiki}-{date}-{suffix}'
                jobs[role] = dict(status='done',files={name:dict(size=sql.stat().st_size if name==sql.name else 1,
                    sha1=hashlib.sha1(sql.read_bytes()).hexdigest() if name==sql.name else '1'*40,
                    url=f'/{wiki}/{date}/{name}')})
            status = base/'dumpstatus.json'
            status.write_text(json.dumps(dict(jobs=jobs)))
            items = discovery.files_from_status(wiki,date,discovery.JOBS,jobs)
            pin = discovery.source_inventory_sha256(items)
            yield base, wiki, date, pin, status, sql, index

    def test_pinned_monolithic_xml_checks_revisions_without_inventing_a_discovery_inventory(self):
        import verify_source_index as check
        from raw_export_extents import EXPORT
        with tempfile.TemporaryDirectory() as directory:
            wiki, date = 'iuwiktionary', '20261001'
            file = Path(directory)/f'{wiki}-{date}-pages-meta-current.xml.bz2.response'
            xml = (f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
                   '<page><title>ᐃ</title><ns>0</ns><id>3</id><revision><id>4</id><model>wikitext</model>'
                   '<format>text/x-wiki</format><text bytes="4">ᐃ&amp;</text></revision></page></mediawiki>')
            def select(body):
                data = bz2.compress(body.encode())
                file.write_bytes(data)
                return ['--original-xml-sha256',hashlib.sha256(data).hexdigest(),'--original-xml-bytes',str(len(data))]
            def invoke(pin, *flags, path=file):
                return subprocess.run([sys.executable,check.__file__,'--xml-only','--edition',wiki,'--date',date,
                                       '--source-xml',str(path),*pin,*flags],capture_output=True,text=True)
            pin = select(xml)
            ok = invoke(pin)
            self.assertEqual(ok.returncode,0,ok.stderr)
            out = json.loads(ok.stdout)
            self.assertEqual(out['scope'],'pinned-monolithic-xml-only')
            self.assertNotIn('source_inventory_sha256',out)
            self.assertNotIn('producer_page_index',out)
            self.assertEqual(out['original_archive'],dict(name=file.name.removesuffix('.response'),
                                                          sha256=pin[1],bytes=int(pin[3])))
            census = out['original_xml_revisions']
            self.assertEqual((census['distinct_current_revisions'],census['measured_main_bytes']),(1,4))
            self.assertEqual(census['member_sha1'],{out['original_archive']['name']:hashlib.sha1(file.read_bytes()).hexdigest()})
            reviewed = invoke(pin, '--review-text-ranges')
            self.assertEqual(reviewed.returncode,0,reviewed.stderr)
            import struct
            body = xml.encode()
            span = 'ᐃ&amp;'.encode()
            def digest_at(start):
                return hashlib.sha256(struct.pack('>QQQQBB',3,4,start,len(span),1,1)).hexdigest()
            self.assertEqual(json.loads(reviewed.stdout)['decoded_xml_sha256'], hashlib.sha256(body).hexdigest())
            self.assertEqual(json.loads(reviewed.stdout)['original_text_ranges'],dict(xml_bytes=len(body),
                shape_sum256=digest_at(0),absolute_sum256=digest_at(body.index(span))))
            for bad, reason in [
                (invoke(pin[:2]), 'byte count'), (invoke([pin[0],'0'*64,*pin[2:]]), 'digest differs'),
                (invoke([*pin[:3],str(int(pin[3])+1)]),'size or type differs'),
                (invoke(pin,'--dumpstatus',str(file)), 'standalone'),
                (invoke(pin,'--source-redirect-sql',str(file)), 'standalone'),
                (invoke(pin,'--source-xml',str(file)), 'every selected XML member'),
                (invoke(pin,path=file.with_name(f'{wiki}-{date}-pages-meta-current1.xml-p1p3.bz2')), 'every selected XML member'),
            ]:
                self.assertNotEqual(bad.returncode,0)
                self.assertIn(reason,bad.stderr)
                self.assertEqual(bad.stdout,'')
            for other in [xml.replace(wiki,'zawiktionary'),xml[:-12]]:
                bad = invoke(select(other))
                self.assertNotEqual(bad.returncode,0)
                self.assertEqual(bad.stdout,'')
            mismatch = invoke(select(xml.replace('bytes="4"','bytes="3"')), '--review-text-ranges')
            self.assertEqual(mismatch.returncode,2,mismatch.stderr)
            self.assertEqual(json.loads(mismatch.stdout)['revision_differences']['mismatched_pages'],1)

    def test_xml_only_qualifies_all_dated_members_without_a_local_page_table(self):
        import download_wiktionaries as discovery
        import verify_source_index as check
        from raw_export_extents import EXPORT
        with self.alpha_source() as (base,wiki,date,_,status,sql,index):
            sql.unlink(); index.unlink()
            jobs = json.loads(status.read_bytes())['jobs']
            files = jobs['metacurrentdump']['files'] = {}
            parts = [base/f'{wiki}-{date}-pages-meta-current{i}.xml-p{i}p{i}.bz2' for i in (1,2)]
            def write(i,body,revision=None):
                p = parts[i-1]
                xml = (f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
                       f'<page><title>{i}</title><ns>0</ns><id>{i}</id><revision><id>{revision or i}</id>'
                       '<model>wikitext</model><format>text/x-wiki</format>'+body+'</revision></page></mediawiki>')
                data = bz2.compress(xml.encode())
                p.write_bytes(data)
                files[p.name] = dict(size=len(data),sha1=hashlib.sha1(data).hexdigest(),url=f'/{wiki}/{date}/{p.name}')
            def invoke(*options):
                status.write_text(json.dumps(dict(jobs=jobs)))
                pin = discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
                return subprocess.run([sys.executable,check.__file__,'--xml-only','--edition',wiki,'--date',date,
                    '--source-inventory-sha256',pin,'--dumpstatus',str(status),*options],capture_output=True,text=True)
            selected = [arg for part in parts for arg in ('--source-xml',str(part))]
            write(1,'<text bytes="3">é&amp;</text>');write(2,'<text bytes="0"/>')
            valid = invoke(*selected)
            self.assertEqual(valid.returncode,0,valid.stderr)
            output = json.loads(valid.stdout)
            self.assertEqual(output['scope'],'original-xml-only')
            self.assertNotIn('source_page_sql',output)
            self.assertNotIn('producer_page_index',output)
            measured = output['original_xml_revisions']
            self.assertEqual((measured['measured_main_bytes'],measured['distinct_current_revisions']),(3,2))
            self.assertEqual(measured['matched_main_text_sha1'],0)  # A missing claim does not become a match.
            self.assertTrue(measured['all_main_bodies_stored'])
            # Keep a captured member in place. Its suffix grants no latitude
            # about coverage, page range, duplicate names, size or SHA-1.
            captured = parts[1].with_name(parts[1].name+'.response')
            parts[1].rename(captured)
            bound = [*selected[:-1],str(captured)]
            self.assertEqual(json.loads(invoke(*bound).stdout),output)
            self.assertIn('every selected XML member',invoke(*bound,'--source-xml',str(parts[1])).stderr)
            original = captured.read_bytes()
            captured.write_bytes(b'BZh1'+original[4:])
            self.assertIn('digest differs',invoke(*bound).stderr)
            captured.unlink()
            write(2,'<text bytes="0"/>')
            outside = bz2.decompress(parts[1].read_bytes()).replace(b'<id>2',b'<id>7',1)
            changed = bz2.compress(outside)
            files[parts[1].name].update(size=len(changed),sha1=hashlib.sha1(changed).hexdigest())
            captured.write_bytes(changed)
            self.assertIn('out-of-range XML page ID',invoke(*bound).stderr)
            captured.unlink()
            write(2,'<text bytes="0"/>')
            self.assertIn('every selected XML member',invoke(*selected[:2]).stderr)
            self.assertIn('cannot also compare',invoke(*selected,'--source-page-sql',str(sql)).stderr)
            write(1,'<text bytes="2">é&amp;</text>');write(2,'<text bytes="7">b</text>')
            bad = invoke(*selected)
            self.assertEqual(bad.returncode,2,bad.stderr)
            failed = json.loads(bad.stdout)
            self.assertEqual(failed['original_xml_revisions']['stored_main_bytes'],4)
            self.assertEqual(failed['original_xml_revisions']['measured_main_size_rows'],0)
            differences = failed['revision_differences']
            self.assertEqual(differences['mismatched_pages'],2)
            self.assertEqual(differences['mismatched_fields'],{'bytes':2})
            self.assertEqual([x['page_id'] for x in differences['examples']],[1,2])
            # Never emit even an attributable discrepancy from an unbound stream.
            files[parts[1].name]['sha1']='1'*40
            wrong = invoke(*selected)
            self.assertEqual(wrong.stdout,''); self.assertIn('digest differs',wrong.stderr)
            write(2,'<text bytes="7"/>',revision=1)
            self.assertIn('Duplicate XML current revision ID',invoke(*selected).stderr)
            write(1,'<text bytes="3">é&amp;</text>');write(2,'<text bytes="7"/>')
            stub = invoke(*selected)
            self.assertEqual(stub.returncode,2,stub.stderr)
            self.assertEqual(json.loads(stub.stdout)['original_xml_revisions']['main_text_rows'],{'stored':1,'stub':1})

    def test_sql_explanation_is_bound_to_the_disputed_xml_revision_and_cannot_clear_it(self):
        import download_wiktionaries as discovery
        import verify_source_index as check
        from raw_export_extents import EXPORT
        with self.alpha_source() as (base,wiki,date,_,status,sql,index):
            index.unlink()
            jobs=json.loads(status.read_bytes())['jobs']
            xml=base/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            # 2 delivered UTF-8 bytes, XML claims 1. No changed source is
            # admitted regardless of whether SQL agrees with either number.
            xml.write_bytes(bz2.compress((f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname>'
                '</siteinfo><page><title>A:B C</title><ns>0</ns><id>3</id><revision><id>7</id><model>wikitext</model>'
                '<format>text/x-wiki</format><text bytes="1">é</text></revision></page></mediawiki>').encode()))
            schema=gzip.decompress(sql.read_bytes()).partition(b'INSERT INTO')[0]
            def run(records, wrong=False):
                data=schema+(b'INSERT INTO `page` VALUES '+records+b';\n' if records else b'')
                sql.write_bytes(gzip.compress(data))
                for job,path in [('metacurrentdump',xml),('pagetable',sql)]:
                    d=path.read_bytes()
                    jobs[job]['files'][path.name].update(size=len(d),sha1='0'*40 if wrong and path==sql else hashlib.sha1(d).hexdigest())
                status.write_text(json.dumps(dict(jobs=jobs)))
                pin=discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
                return subprocess.run([sys.executable,check.__file__,'--xml-only','--edition',wiki,'--date',date,
                    '--source-inventory-sha256',pin,'--dumpstatus',str(status),'--source-xml',str(xml),
                    '--explain-page-lengths',str(sql)],capture_output=True,text=True)
            row=b"('A:B_C',0,7,NULL,3,0,2)"
            for size,expected in [(2,'delivered'),(1,'declared'),(0,'neither')]:
                outcome=run(row[:-2]+str(size).encode()+b')')
                self.assertEqual(outcome.returncode,2,outcome.stderr)
                report=json.loads(outcome.stdout)
                self.assertEqual(report['revision_differences']['mismatched_fields'],{'bytes':1})
                self.assertNotIn('source_page_sql',report)
                exp=report['disputed_page_lengths']
                self.assertEqual((exp['compared_revisions'],exp['agrees_with'],exp['page_sql_sha1']),
                                 (1,{expected:1},hashlib.sha1(sql.read_bytes()).hexdigest()))
                self.assertEqual(exp['examples'],[dict(page_id=3,revision_id=7,namespace=0,page_len=size,
                                    xml_declared_bytes=1,delivered_main_bytes=2,agrees_with=expected)])
            for records,wrong in [(b'',False),(row+b','+row,False),(row.replace(b'0,7',b'0,8'),False),
                                  (row.replace(b'0,7',b'1,7'),False),(row,True)]:
                bad=run(records,wrong)
                self.assertEqual(bad.returncode,1)
                self.assertEqual(bad.stdout,'')

            # The normal discrepancy display is bounded. A 21st size conflict
            # still has to join its own latest revision even though it is not printed.
            template=bz2.decompress(xml.read_bytes()).decode()
            first=template[template.index('<page>'):template.index('</page>')+7]
            pages=[first.replace('A:B C',str(n)).replace('<revision><id>7</id>',f'<revision><id>{100+n}</id>')
                   .replace('<id>3</id><revision>',f'<id>{n}</id><revision>') for n in range(1,22)]
            xml.write_bytes(bz2.compress(template.replace(first,''.join(pages)).encode()))
            records=[f"('{n}',0,{100+n},NULL,{n},0,{2 if n<21 else 1})".encode() for n in range(1,22)]
            joined=run(b','.join(reversed(records)))
            self.assertEqual(joined.returncode,2,joined.stderr)
            exp=json.loads(joined.stdout)['disputed_page_lengths']
            self.assertEqual((exp['compared_revisions'],exp['agrees_with']),(21,{'delivered':20,'declared':1}))
            self.assertEqual([e['page_id'] for e in exp['examples']],list(range(1,21)))
            missed=run(b','.join(records[:-1]))
            self.assertEqual(missed.returncode,1)
            self.assertIn('missing from selected page SQL',missed.stderr)
            duplicate=run(b','.join(records+[records[-1]]))
            self.assertEqual(duplicate.returncode,1)
            self.assertIn('unique matching',duplicate.stderr)

    def test_original_single_slot_revision_hash_covers_compiler_inputs_other_than_wikitext(self):
        import verify_source_index as check
        from raw_export_extents import EXPORT
        # Base36 SHA-1 of the delivered UTF-8 text, independent of its model.
        good, wrong = '3jqj2q5l6q02du0s0nj9ryhpisqpmyw', 'phoiac9h4m842xq45sp7s6u21eteeq1'
        wiki,date='aswiktionary','20261001'
        with tempfile.TemporaryDirectory() as td:
            path=Path(td)/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            def read(model,fmt,rev_sha,extra='',slot_sha=good,*,text='Café &amp; tea',attrs='bytes="11" xml:space="preserve"'):
                digest='' if slot_sha is None else f' sha1="{slot_sha}"'
                data=bz2.compress((f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
                    f'<page><title>Source</title><ns>10</ns><id>1</id><revision><id>2</id><model>{model}</model>'
                    f'<format>{fmt}</format><text {attrs}{digest}>{text}</text>'
                    f'{extra}{rev_sha}</revision></page></mediawiki>').encode())
                path.write_bytes(data)
                result=check.verify(wiki,date,None,None,None,None,xml_only=True,source_xml=[path],
                                    original_xml_sha256=hashlib.sha256(data).hexdigest(),original_xml_bytes=len(data))
                return result['original_xml_revisions'],result['revision_differences']['mismatched_fields']
            # The old census silently accepted a wrong revision when only the
            # slot hash matched, including for a module consumed by the compiler.
            counts,issues=read('Scribunto','text/plain',f'<sha1>{wrong}</sha1>')
            self.assertEqual(issues,{'revision_sha1':1})
            self.assertEqual(counts['matched_main_text_sha1'],1)
            for model,fmt in [('Scribunto','text/plain'),('css','text/css'),('json','application/json')]:
                counts,issues=read(model,fmt,f'<sha1>{good}</sha1>',slot_sha=None)
                self.assertEqual(issues,{})
                self.assertEqual((counts['matched_non_wikitext_revision_sha1'],counts['matched_revision_sha1']),(1,1))
                self.assertEqual(counts['matched_main_text_sha1'],0)
            for extra,sha in [('', ''),('', '<sha1 deleted="deleted"/>'),
                              ('<content><role>aux</role></content>', f'<sha1>{wrong}</sha1>')]:
                counts,issues=read('javascript','text/javascript',sha,extra)
                self.assertEqual((counts['matched_non_wikitext_revision_sha1'],counts['matched_revision_sha1'],issues),(0,0,{}))
            # Bhojpuri page 1808 has a stored, zero-byte JavaScript slot with
            # no xml:space attribute. A suppressed or external stub is different.
            for attrs,expected in [('bytes="0"',1),('bytes="0" deleted="deleted"',0),('bytes="0" location="elsewhere"',0),
                                   ('bytes="11"',0)]:
                counts,issues=read('javascript','text/javascript',f'<sha1>{wrong}</sha1>',slot_sha=wrong,text='',attrs=attrs)
                self.assertEqual((counts['matched_non_wikitext_revision_sha1'],issues),(expected,{}))
            counts,issues=read('wikitext','text/x-wiki',f'<sha1>{good}</sha1>')
            self.assertEqual((counts['matched_non_wikitext_revision_sha1'],counts['matched_revision_sha1'],issues),(0,1,{}))

    def test_source_only_joins_xml_to_sql_without_a_writer_index(self):
        import download_wiktionaries as discovery
        import verify_source_index as check
        from raw_export_extents import EXPORT
        with self.alpha_source() as (base,wiki,date,_,status,sql,index):
            index.unlink()  # Absence is expected before the first alpha build.
            jobs=json.loads(status.read_bytes())['jobs']
            part=base/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            header=f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
            text='<text bytes="3" xml:space="preserve">é&amp;</text>'
            page=('<page><title>A:B C</title><ns>0</ns><id>3</id><revision><id>7</id>'
                  '<timestamp>date</timestamp><model>wikitext</model><format>text/x-wiki</format>'+
                  text+'</revision></page>')
            source_sql=gzip.decompress(sql.read_bytes()).replace(b',3,0,0);',b',3,0,3);')
            def pin_files(parts):
                for role,paths in [('metacurrentdump',parts),('pagetable',[sql])]:
                    jobs[role]['files']={p.name:dict(size=p.stat().st_size,
                        sha1=hashlib.sha1(p.read_bytes()).hexdigest(),url=f'/{wiki}/{date}/{p.name}') for p in paths}
                status.write_text(json.dumps(dict(jobs=jobs)))
                return discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
            def write(p,record,root=header):
                p.write_bytes(bz2.compress((root+record+'</mediawiki>').encode()))
            def compare(pin,parts,**kw):
                return check.verify(wiki,date,pin,status,sql,None,source_only=True,source_xml=parts,**kw)
            write(part,page)
            sql.write_bytes(gzip.compress(source_sql))
            pin=pin_files([part]); result=compare(pin,[part])
            self.assertEqual(result['scope'],'original-xml-vs-page-sql')
            self.assertNotIn('producer_page_index',result)
            self.assertNotIn('page_index_sha256',result['source_page_sql'])
            self.assertEqual(result['source_page_sql']['matched_single_slot_sizes'],1)
            self.assertEqual(result['original_xml_revisions']['distinct_current_revisions'],1)
            self.assertEqual(result['original_xml_revisions']['matched_revision_sha1'],0)
            self.assertEqual(result['original_xml_revisions']['measured_main_bytes'],3)
            with self.assertRaisesRegex(ValueError,'every selected XML'):
                compare(pin,[])
            with self.assertRaisesRegex(ValueError,'cannot attest'):
                compare(pin,[part],verify_original_offsets=True)
            for record,message in [
                    (page.replace('bytes="3"','bytes="4"'),'revision size'),
                    (page.replace('<title>A:B C','<title>A C:B'),'local titles differ'),
                    (page.replace('<id>7','<id>8'),'latest revision'),
                    (page.replace(text,text+text),'Ambiguous original main text'),
                    (page+page.replace('<id>7','<id>8'),'Duplicate XML page ID')]:
                write(part,record)
                with self.subTest(message=message), self.assertRaisesRegex(ValueError,message):
                    compare(pin_files([part]),[part])
            write(part,page,header.replace('0.11','0.10'))
            with self.assertRaisesRegex(ValueError,'complete 0.11'):
                compare(pin_files([part]),[part])
            sql.write_bytes(gzip.compress(source_sql.replace(b',3,0,3);',b',3,0,4);')))
            write(part,page)
            with self.assertRaisesRegex(ValueError,'single-slot size'):
                compare(pin_files([part]),[part])
            # An auxiliary slot makes page_len aggregate. The direct main
            # slot's bytes still get checked, but never claim an SQL size match.
            write(part,page.replace('</revision>','<content><role>aux</role></content></revision>'))
            self.assertEqual(compare(pin_files([part]),[part])['source_page_sql']['matched_single_slot_sizes'],0)
            for empty, disposition in [('', 'missing'), ('<text deleted="deleted"/>','suppressed'),
                    ('<text location="tt:3" bytes="4"/>','external'), ('<text bytes="4"/>','stub')]:
                write(part,page.replace(text,empty))
                pin=pin_files([part])
                result=compare(pin,[part])
                self.assertEqual(result['original_xml_revisions']['main_text_rows'],{disposition:1})
                self.assertFalse(result['original_xml_revisions']['all_main_bodies_stored'])
                self.assertEqual(result['source_page_sql']['matched_single_slot_sizes'],0)
            cli=subprocess.run([sys.executable,check.__file__,'--source-only','--edition',wiki,'--date',date,
                '--source-inventory-sha256',pin,'--dumpstatus',str(status),'--source-page-sql',str(sql),
                '--source-xml',str(part)],capture_output=True,text=True)
            self.assertEqual(cli.returncode,2,cli.stderr)
            self.assertFalse(json.loads(cli.stdout)['original_xml_revisions']['all_main_bodies_stored'])
            parts=[base/f'{wiki}-{date}-pages-meta-current{i}.xml-p{i}p{i}.bz2' for i in (3,4)]
            write(parts[0],page);write(parts[1],page.replace('<id>3','<id>4'))
            with self.assertRaisesRegex(ValueError,'Duplicate XML current revision ID'):
                compare(pin_files(parts),parts)
            write(parts[1],page.replace('<id>3','<id>5').replace('<id>7','<id>8'))
            with self.assertRaisesRegex(ValueError,'out-of-range XML page ID'):
                compare(pin_files(parts),parts)
            write(parts[1],page.replace('A:B C','D').replace('<id>3','<id>4').replace('<id>7','<id>8'))
            sql.write_bytes(gzip.compress(source_sql.replace(b',3,0,3);',b",3,0,3),('D',0,8,'wikitext',4,0,3);")))
            pin=pin_files(parts); joined=compare(pin,parts[::-1])
            self.assertEqual(joined['source_page_sql']['matched_pages'],2)
            self.assertEqual(joined['original_xml_revisions']['measured_main_bytes'],6)
            self.assertEqual(joined['original_xml_revisions']['main_text_rows'],{'stored':2})
            changed=parts[1].read_bytes()
            # Same contents with a different legal compression level must
            # still fail selection even when the byte size is unchanged.
            parts[1].write_bytes(b'BZh1'+changed[4:])
            with self.assertRaisesRegex(ValueError,'digest differs'):
                compare(pin,parts)


    def test_alpha_index_check_needs_no_generation_tree_and_keeps_main_namespace_colons(self):
        import verify_source_index as source_check
        with self.alpha_source() as (base,wiki,date,pin,status,sql,index):
            def verify(source_pin=pin, index_pin=None):
                return source_check.verify(wiki,date,source_pin,status,sql,index,index_pin)
            result = verify(index_pin=audit.file_sha256(index))
            self.assertEqual(result['scope'],'source-index-vs-page-sql')
            self.assertEqual(result['producer_page_index']['source_page_sql']['matched_local_titles'],1)
            self.assertNotIn('publication_manifest_sha256',result)
            with self.assertRaisesRegex(ValueError,'selected source inventory'):
                verify(source_pin='0'*64)
            with self.assertRaisesRegex(ValueError,'selected digest'):
                verify(index_pin='0'*64)
            index.write_bytes(index.read_bytes().replace(b'A:B C',b'B C'))
            with self.assertRaisesRegex(ValueError,'local titles differ'):
                verify()
            self.assertEqual(set(base.iterdir()),{status,index,sql})

    @staticmethod
    def alpha_namespace(base,wiki,date):
        (base/'namespace-registry.tsv').write_text(f'# wikidict-namespace-registry-v1\n# wiki\t{wiki}\n'
            f'# dump-date\t{date}\n# content-language\ten\n'
            '0\t\t\tcase-sensitive\t0\t1\t0\t\tmain\tdictionary_entries\n'
            '10\tTemplate\tTemplate\tfirst-letter\t0\t0\t0\t\tcompile_only\tstandard_build_input\n'
            '14\tCategory\tCategory\tfirst-letter\t0\t0\t0\t\tcompile_only\tstandard_build_input\n')

    def test_same_spelled_redirect_destination_must_belong_to_the_sql_namespace(self):
        import argparse
        import download_wiktionaries as discovery
        import prepare_page_redirects as redirects
        import validate_corpus as corpus
        import verify_source_index as check
        from raw_export_extents import EXPORT
        with self.alpha_source(ns=10,title='Template:A B',dbkey='A_B') as (base,wiki,date,_,status,sql,index):
            self.alpha_namespace(base,wiki,date)
            registry=base/'namespace-registry.tsv'
            jobs=json.loads(status.read_bytes())['jobs']
            xml=base/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            redirect=base/f'{wiki}-{date}-redirect.sql.gz'
            rows=[('Template:A B',10,3,7,''),('From',0,4,9,'Template:A B')]
            pages=''.join(f'<page><title>{title}</title><ns>{ns}</ns><id>{pid}</id>'+
                (f'<redirect title="{to}"/>' if to else '')+
                f'<revision><id>{revision}</id><timestamp>date</timestamp><contributor><username>user</username></contributor>'
                '<model>wikitext</model><format>text/x-wiki</format><text bytes="1">x</text></revision></page>'
                for title,ns,pid,revision,to in rows)
            header=(f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname><namespaces>'
                '<namespace key="0" case="case-sensitive"/><namespace key="10" case="first-letter">Template</namespace>'
                '<namespace key="14" case="first-letter">Category</namespace></namespaces></siteinfo>')
            xml.write_bytes(bz2.compress((header+pages+'</mediawiki>').encode()))
            index.write_bytes(b''.join(f'0\t1\t{title}\t{to}\t{pid}\t{revision}\tdate\tuser\twikitext\t{ns}\t1\t0\n'.encode()
                                       for title,ns,pid,revision,to in rows))
            sql.write_bytes(gzip.compress(gzip.decompress(sql.read_bytes()).replace(b',3,0,0);',b",3,0,1),('From',0,9,NULL,4,1,1);")))
            def verify(ns,dbkey,writer=False,original=False,records=None,graph=False):
                schema=('CREATE TABLE `redirect` (\n  `rd_from` int,\n  `rd_namespace` int,\n  `rd_title` varbinary(255),\n'
                        '  `rd_interwiki` varbinary(255),\n  `rd_fragment` varbinary(255)\n);\n')
                if records is None:
                    records = f"(4,{ns},'{dbkey}',NULL,'S')"
                statement = f"INSERT INTO `redirect` VALUES {records};\n" if records else ''
                redirect.write_bytes(gzip.compress((schema+statement).encode()))
                for path in (sql,xml,redirect):
                    data=path.read_bytes()
                    next(role['files'][path.name] for role in jobs.values() if path.name in role['files']).update(
                        size=len(data),sha1=hashlib.sha1(data).hexdigest())
                status.write_text(json.dumps(dict(jobs=jobs)))
                pin=discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
                if graph:
                    return check.verify(wiki,date,pin,status,None,None,source_xml=[xml],xml_only=True,redirect_sql=redirect)
                if original:
                    return check.verify(wiki,date,pin,status,sql,None,namespace_registry=registry,
                                        registry_sha256=audit.file_sha256(registry),source_xml=[xml],
                                        source_only=True,redirect_sql=redirect)
                if writer:
                    wire = base/'page-redirects.tsv'
                    identity = dict(source=dict(wiki=wiki,date=date), sql_sha256=audit.file_sha256(redirect))
                    wire.write_bytes(redirects.header(identity)+redirects.wire_row((4,ns,dbkey.encode(),None,b'S'))+b'# end\t1\n')
                    dump = base/'selected.xml'
                    dump.write_bytes(b'x')
                    args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,
                        output=base/f'out-{ns}',report=base/f'report-{ns}',workers=1,source_page_sql=sql,dumpstatus=status,
                        source_inventory_sha256=pin,source_redirect_sql=redirect,source_xml=[xml],verify_xml_pages=True)
                    class ReachedWriter(Exception): pass
                    with mock.patch.object(corpus.subprocess,'run',side_effect=ReachedWriter) as run:
                        try: corpus.validate(args)
                        except ReachedWriter:
                            run.assert_called_once()
                            return json.loads((args.report/'status.json').read_bytes())
                        finally:
                            if ns==0: run.assert_not_called()
                return check.verify(wiki,date,pin,status,sql,index,namespace_registry=registry,registry_sha256=audit.file_sha256(registry),
                                    source_xml=[xml],verify_xml_pages=True,redirect_sql=redirect)
            self.assertEqual(verify(10,'A_B')['source_xml_redirect_destinations'],
                dict(distinct_local_titles=1,reader_kind_rows=0,compile_only_rows=1,unavailable_source_rows=0,
                     missing_local_rows=0,ambiguous_availability_rows=0,interwiki_rows=0))
            with self.assertRaisesRegex(ValueError,'namespace differs from local target page'):
                verify(0,'Template:A_B')
            self.assertEqual(verify(10,'A_B',writer=True)['source_xml_redirect_destinations']['compile_only_rows'],1)
            with self.assertRaisesRegex(ValueError,'namespace differs from local target page'):
                verify(0,'Template:A_B',writer=True)

            index.unlink()
            original=verify(10,'A_B',original=True)
            self.assertEqual(original['scope'],'original-xml-vs-page-and-redirect-sql')
            self.assertNotIn('producer_page_index',original)
            targets=original['source_redirect_sql']
            self.assertEqual((targets['matched_targets'],targets['sql_fragment_rows']),(1,1))
            self.assertNotIn('page_index_sha256',targets)
            self.assertNotIn('writer_provider',targets)
            self.assertEqual(original['source_xml_redirect_destinations']['compile_only_rows'],1)
            for ns,dbkey,records,reason in [
                    (0,'Template:A_B',None,'namespace differs from local target page'),
                    (10,'Other',None,'differs from original XML'),
                    (10,'A_B','','absent from selected redirect SQL'),
                    (10,'A_B',"(3,10,'A_B',NULL,'S')",'not an original XML redirect'),
                    (10,'A_B',"(4,10,'A_B',NULL,'S'),(4,10,'A_B',NULL,'S')",'Duplicate')]:
                with self.subTest(reason=reason), self.assertRaisesRegex(ValueError,reason):
                    verify(ns,dbkey,original=True,records=records)

            registry.unlink()
            exact=verify(10,'A_B',graph=True)
            self.assertEqual(exact['scope'],'original-xml-vs-redirect-sql')
            topology=exact['source_redirect_graph']
            self.assertEqual(topology,dict(matched_targets=1,sql_fragment_rows=1,destinations={'page':1},
                main_destinations={'page':1},acyclic_chain_lengths={1:1},distinct_cycles=0,
                redirect_sql_sha1=hashlib.sha1(redirect.read_bytes()).hexdigest(),redirect_sql_sha256=audit.file_sha256(redirect)))
            self.assertNotIn('source_page_sql',exact)
            self.assertNotIn('producer_page_index',exact)
            for ns,key,records,reason in [
                    (0,'Template:A_B',None,'wrong-namespace'),
                    (10,'Other',None,'XML and SQL redirect differ'),
                    (10,'A_B','','XML and SQL redirect differ'),
                    (10,'A_B',"(4,10,'A_B',NULL,NULL),(99,10,'A_B',NULL,NULL)",'not matched'),
                    (10,'A_B',"(4,10,'A_B',NULL,NULL),(4,10,'A_B',NULL,NULL)",'Duplicate')]:
                with self.subTest(ns=ns,key=key,records=records),self.assertRaisesRegex(ValueError,reason):
                    verify(ns,key,records=records,graph=True)

    def test_redirect_destination_partition_counts_edges_not_distinct_titles_or_fake_follows(self):
        from types import SimpleNamespace
        from verify_source_index import RedirectDestinations
        facts=RedirectDestinations()
        for title in (b'Hit',b'Hit',b'Missing',b'Ambiguous',b'Hidden'):
            facts.mention(title,0,b'')
        facts.mention(b'Hit',0,b'w')
        for title,available in ((b'Hit',True),(b'Hidden',False),(b'Ambiguous',True),(b'Ambiguous',False),
                                (b'Ambiguous',True),(b'Unrelated',True)):
            facts.page(title,0,available)
        self.assertEqual(facts.summary(SimpleNamespace(routes={0:('','language')})),dict(distinct_local_titles=4,
            reader_kind_rows=2,compile_only_rows=0,unavailable_source_rows=1,missing_local_rows=1,
            ambiguous_availability_rows=1,interwiki_rows=1))

    def test_ordered_writer_redirect_verification_inflates_sql_once_without_a_sorted_copy(self):
        from types import SimpleNamespace
        import prepare_page_redirects as redirects
        from verify_source_index import verify_source_redirect_sql
        with tempfile.TemporaryDirectory() as work:
            base = Path(work)
            wiki, date = 'gvwiktionary', '20261001'
            sql = base / f'{wiki}-{date}-redirect.sql.gz'
            wire = base / 'wire.tsv'
            schema = (b"CREATE TABLE `redirect` (\n  `rd_from` int,\n  `rd_namespace` int,\n"
                      b"  `rd_title` varbinary(255),\n  `rd_interwiki` varbinary(255),\n  `rd_fragment` varbinary(255)\n);\n")
            registry = SimpleNamespace(routes={0: ('', 'language')}, sha256='1'*64)
            for order, passes in (([],1),([3,7],1),([7,3],2)):
                with self.subTest(order=order):
                    values = ','.join(f"({n},0,'T{n}',NULL,'Section_{n}')" for n in order)
                    sql.write_bytes(gzip.compress(schema + (('INSERT INTO `redirect` VALUES '+values+';\n').encode() if order else b'')))
                    source = sql.read_bytes()
                    files = [(wiki,date,sql.name,len(source),hashlib.sha1(source).hexdigest())]
                    ids = SimpleNamespace(index_sha256='2'*64,registry=registry,track_redirect_targets=True,
                        redirects={n:(None,f'T{n}'.encode()) for n in order})
                    identity = dict(source=dict(wiki=wiki,date=date),sql_sha256=hashlib.sha256(source).hexdigest())
                    canonical = (redirects.header(identity) +
                        b''.join(redirects.wire_row((n,0,f'T{n}'.encode(),None,f'Section_{n}'.encode())) for n in sorted(order)) +
                        f'# end\t{len(order)}\n'.encode())
                    wire.write_bytes(canonical)
                    files_before = set(base.iterdir())
                    def check():
                        return verify_source_redirect_sql(sql,wiki,date,files,ids,writer_wire=wire)['writer_provider']
                    with mock.patch.object(redirects,'source_records',wraps=redirects.source_records) as parsed:
                        self.assertEqual(check(), dict(row_count=len(order),output_bytes=len(canonical),
                                                      output_sha256=hashlib.sha256(canonical).hexdigest()))
                        self.assertEqual(parsed.call_count,passes)
                    if passes == 1:
                        for damaged in [canonical + b'x',canonical[:-1],canonical.replace(b'# end',b'# fin')] + (
                                [canonical.replace(b'Section_3'.hex().encode(),b'Section_7'.hex().encode())] if order else []):
                            wire.write_bytes(damaged)
                            with self.assertRaises(ValueError): check()
                    self.assertEqual(set(base.iterdir()),files_before)

    def test_all_redirect_sql_targets_and_writer_fragment_provider_before_encoding(self):
        import argparse
        import download_wiktionaries as discovery
        import prepare_page_redirects as redirects
        import validate_corpus as corpus
        import verify_source_index as check
        class WriterBoundary(Exception): pass
        with self.alpha_source() as (base,wiki,date,_,status,sql,index):
            self.alpha_namespace(base,wiki,date)
            reg = base/'namespace-registry.tsv'
            jobs = json.loads(status.read_bytes())['jobs']
            redirects_path = base/f'{wiki}-{date}-redirect.sql.gz'
            schema = (b"CREATE TABLE `redirect` (\n"
                      b"  `rd_fragment` varbinary(255),\n  `rd_title` varbinary(255),\n  `rd_from` int,\n"
                      b"  `rd_interwiki` varbinary(255),\n  `rd_namespace` int\n);\n")
            source_rows = [b"(NULL,'Other',5,NULL,0)",b"('part_A','A_B',3,'w',10)"]
            pages = gzip.decompress(sql.read_bytes()).replace(b',3,0,0);',b",3,1,0),('B',0,8,NULL,4,0,0),('C',0,9,NULL,5,1,0);")
            sql.write_bytes(gzip.compress(pages))
            original = (b'0\t0\tA:B C\tw:Template:A B\t3\t7\tdate\tuser\twikitext\t0\t1\t0\n'
                        b'0\t0\tB\t\t4\t8\tdate\tuser\twikitext\t0\t1\t0\n'
                        b'0\t0\tC\tOther\t5\t9\tdate\tuser\twikitext\t0\t1\t0\n')
            index.write_bytes(original)
            def select(rows):
                body = schema+(b'INSERT INTO `redirect` VALUES '+b','.join(rows)+b';\n' if rows else b'')
                redirects_path.write_bytes(gzip.compress(body))
                for path in [sql,redirects_path]:
                    spec = next(j['files'][path.name] for j in jobs.values() if path.name in j['files'])
                    spec.update(size=path.stat().st_size,sha1=hashlib.sha1(path.read_bytes()).hexdigest())
                status.write_text(json.dumps(dict(jobs=jobs)))
                return discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
            def verify(pin,wire=None):
                return check.verify(wiki,date,pin,status,sql,index,namespace_registry=reg,registry_sha256=audit.file_sha256(reg),
                                    redirect_sql=redirects_path,writer_redirects=wire)['source_redirect_sql']
            pin = select(source_rows)
            proof = verify(pin)
            self.assertEqual([proof[k] for k in ('matched_targets','sql_fragment_rows','interwiki_rows','nonmain_target_rows')],[2,1,1,1])
            self.assertNotIn('writer_provider',proof)
            for invalid,error in [(source_rows[:1],'absent'),(source_rows+[source_rows[0]],'Duplicate'),
                    ([source_rows[0].replace(b',5,',b',4,'),source_rows[1]],'not a producer redirect'),
                    ([source_rows[0],source_rows[1].replace(b',10)',b',12)')],'Unknown redirect target namespace'),
                    ([source_rows[0],source_rows[1].replace(b"'w'",b"'de'")],'target differs')]:
                with self.subTest(error=error), self.assertRaisesRegex(ValueError,error):
                    verify(select(invalid))
            pin = select(source_rows)
            index.write_bytes(original.replace(b'Template:A B',b'Template:A B#part_A'))
            with self.assertRaisesRegex(ValueError,'target differs'): verify(pin)
            index.write_bytes(original)
            digest = audit.file_sha256(redirects_path)
            identity = dict(source=dict(wiki=wiki,date=date),sql_sha256=digest)
            correct = (redirects.header(identity)+redirects.wire_row((3,10,b'A_B',b'w',b'part_A'))+
                       redirects.wire_row((5,0,b'Other',b'',b''))+b'# end\t2\n')
            actual, wire = base/'snapshot.tsv', base/'page-redirects.tsv'
            wire.symlink_to(actual.name)
            actual.write_bytes(correct)
            self.assertEqual(verify(pin,wire)['writer_provider']['output_sha256'],audit.file_sha256(actual))
            # Both derived files have legal syntax and equal counts. Only
            # the exact SQL fragment is authoritative, including underscores.
            bad = correct.replace(b'part_A'.hex().encode(),b'part A'.hex().encode())
            dump = base/'selected.xml'
            dump.write_bytes(b'')
            for label,data in [('wrong-fragment',bad),('good',correct)]:
                actual.write_bytes(data)
                args = argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,output=base/('out-'+label),
                    report=base/('report-'+label),workers=1,source_page_sql=sql,dumpstatus=status,source_inventory_sha256=pin,
                    source_redirect_sql=redirects_path)
                with mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as writer:
                    if label=='good':
                        with self.assertRaises(WriterBoundary): corpus.validate(args)
                        writer.assert_called_once()
                        saved = json.loads((args.report/'status.json').read_bytes())['selected_redirect_sql']
                        self.assertEqual(saved, dict(proof,writer_provider=verify(pin,wire)['writer_provider']))
                    else:
                        with self.assertRaisesRegex(ValueError,'differs from selected SQL'): corpus.validate(args)
                        writer.assert_not_called()

    def test_original_xml_slice_owners_flags_and_writer_operand(self):
        import argparse
        import download_wiktionaries as discovery
        import verify_source_index as check
        import validate_corpus as corpus
        from raw_export_extents import EXPORT
        class WriterBoundary(Exception): pass
        with self.alpha_source() as (base,wiki,date,_,status,sql,index):
            self.alpha_namespace(base,wiki,date)
            registry = base/'namespace-registry.tsv'
            jobs = json.loads(status.read_bytes())['jobs']
            archive = jobs['metacurrentdump']['files']
            member = base/next(iter(archive))
            table = '<namespace key="0" case="case-sensitive"/><namespace key="10" case="first-letter">Template</namespace><namespace key="14" case="first-letter">Category</namespace>'
            header = f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname><namespaces>{table}</namespaces></siteinfo>'.encode()
            def opening(title,pid):
                return (f'<page><title>{title}</title><ns>0</ns><id>{pid}</id><revision><id>{pid+4}</id>'
                        '<timestamp>date</timestamp><contributor><username>user</username></contributor>'
                        '<model>wikitext</model><format>text/x-wiki</format><text>').encode()
            close = b'</text></revision></page>'
            # Split a numeric reference across parser feeds. The second page's
            # equal body cannot substitute for the first page at another offset.
            body = '&#65;\r\n😀'.encode()
            first = opening('A:B C',3)
            xml = header + b' '*(65535-len(header)-len(first)) + first + body + close
            second = len(xml)+len(opening('Other',4))
            xml += opening('Other',4)+body+close+opening('Empty',5)+close+b'</mediawiki>'
            member.write_bytes(bz2.compress(xml))
            dump = base/'selected.xml'
            dump.write_bytes(xml)
            raw_sql = gzip.decompress(sql.read_bytes()).replace(b',3,0,0);',b",3,0,7),('Other',0,8,NULL,4,0,7),('Empty',0,9,NULL,5,0,0);")
            sql.write_bytes(gzip.compress(raw_sql))
            for path,role in [(sql,'pagetable'),(member,'metacurrentdump')]:
                jobs[role]['files'][path.name].update(size=path.stat().st_size,sha1=hashlib.sha1(path.read_bytes()).hexdigest())
            status.write_text(json.dumps(dict(jobs=jobs)))
            pin = discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
            def rows(a=65535,b=second,flag=1,empty=1):
                return (f'{a}\t{len(body)}\tA:B C\t\t3\t7\tdate\tuser\twikitext\t0\t1\t{flag}\n'
                        f'{b}\t{len(body)}\tOther\t\t4\t8\tdate\tuser\twikitext\t0\t1\t1\n'
                        f'{empty}\t0\tEmpty\t\t5\t9\tdate\tuser\twikitext\t0\t1\t0\n').encode()
            def check_index(data):
                index.write_bytes(data)
                return check.verify(wiki,date,pin,status,sql,index,namespace_registry=registry,
                                    registry_sha256=audit.file_sha256(registry),source_xml=[member],verify_original_offsets=True)
            proof = check_index(rows())['source_xml_text_slices']
            self.assertEqual(proof,dict(nonempty=2,zero_length=1,needs_decode=2,xml_bytes=len(xml)))
            for bad,error in [(rows(second,65535),'coordinates or decode'),(rows(flag=0),'coordinates or decode'),
                              (rows().replace(f'\t{len(body)}\tOther'.encode(),b'\t1\tOther'),'coordinates or decode'),
                              (rows(empty=len(xml)+1),'outside'),(audit.page_index_audit.ZSTD_HEADER+b'\n','Stream-relative')]:
                with self.subTest(error=error), self.assertRaisesRegex(ValueError,error):
                    check_index(bad)
            part = member.with_name(member.name.replace('.xml.bz2','1.xml-p1p9.bz2'))
            spec = archive.pop(member.name)
            archive[part.name] = dict(spec,url=f'/{wiki}/{date}/{part.name}')
            status.write_text(json.dumps(dict(jobs=jobs)))
            part_pin = discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
            index.write_bytes(rows())
            with self.assertRaisesRegex(ValueError,'one entire original'):
                check.verify(wiki,date,part_pin,status,sql,index,namespace_registry=registry,
                             registry_sha256=audit.file_sha256(registry),source_xml=[part],verify_original_offsets=True)
            del archive[part.name]
            archive[member.name] = spec
            status.write_text(json.dumps(dict(jobs=jobs)))
            for name,staged in [('altered',xml.replace(b'&#65;',b'&#66;',1)),('padded',xml+b' '),('correct',xml)]:
                dump.write_bytes(staged)
                args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,output=base/('out-'+name),
                    report=base/('report-'+name),workers=1,source_page_sql=sql,dumpstatus=status,source_inventory_sha256=pin,
                    source_xml=[member],verify_original_offsets=True)
                with mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as writer:
                    if name=='correct':
                        with self.assertRaises(WriterBoundary): corpus.validate(args)
                        writer.assert_called_once()
                        self.assertEqual(json.loads((args.report/'status.json').read_bytes())['source_xml_text_slices'],
                                         dict(proof,matched_writer_dump_bytes=len(xml)))
                    else:
                        with self.assertRaisesRegex(ValueError,'Writer dump differs'): corpus.validate(args)
                        writer.assert_not_called()

            # Same original input and identities, read through two physical
            # Writer frames. Bind the selected relative range *and* decoded bytes.
            from compression import zstd
            from page_index_audit import ZSTD_HEADER
            split = xml.index(opening('Other',4))
            frame_table = base/'dump-streams.tsv'
            for name,staged in [('zstd-altered',xml.replace(b'&#65;',b'&#66;',1)),
                                ('zstd-shift',xml),('zstd-correct',xml)]:
                first_frame = zstd.compress(staged[:split]); last_frame = zstd.compress(staged[split:])
                dump.write_bytes(first_frame+last_frame)
                frame_table.write_text(f'# dict-dump-streams-v1\n0\t0\t{len(first_frame)}\n1\t{len(first_frame)}\t{len(last_frame)}\n')
                relative = rows(b=second-split+int(name=='zstd-shift')).splitlines(keepends=True)
                index.write_bytes(ZSTD_HEADER+b'\n'+b'0\t'+relative[0]+b'1\t'+relative[1]+b'1\t'+relative[2])
                def strict():
                    return check.verify(wiki,date,pin,status,sql,index,namespace_registry=registry,
                        registry_sha256=audit.file_sha256(registry),source_xml=[member],verify_original_offsets=True,
                        writer_zstd=dump,writer_frame_table=frame_table)
                args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,
                    output=base/('out-'+name), report=base/('report-'+name), workers=1,source_page_sql=sql,
                    dumpstatus=status,source_inventory_sha256=pin,source_xml=[member],
                    verify_original_offsets=True,verify_zstd_frames=True)
                with self.subTest(name=name), mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as writer:
                    if name=='zstd-correct':
                        expected=dict(proof,matched_writer_dump_bytes=len(xml),decoded_xml_sha256=hashlib.sha256(xml).hexdigest())
                        self.assertEqual(strict()['source_xml_text_slices'],expected)
                        with self.assertRaises(WriterBoundary): corpus.validate(args)
                        self.assertEqual(json.loads((args.report/'status.json').read_bytes())['source_xml_text_slices'],expected)
                        writer.assert_called_once()
                    else:
                        reason = 'Decoded Writer frames differ' if name=='zstd-altered' else 'text coordinates'
                        for call in [strict,lambda:corpus.validate(args)]:
                            with self.assertRaisesRegex(ValueError,reason): call()
                        writer.assert_not_called()

    def test_whole_xml_source_before_compilation_and_shared_reader_senses(self):
        import argparse
        import download_wiktionaries as discovery
        import verify_source_index as check
        import validate_corpus as corpus
        from source_definition_audit import SourceDefinitions
        from raw_export_extents import EXPORT
        class WriterBoundary(Exception): pass
        with self.alpha_source() as (base,wiki,date,_,status,sql,index):
            self.alpha_namespace(base,wiki,date)
            reg = base/'namespace-registry.tsv'
            jobs = json.loads(status.read_bytes())['jobs']
            selected = jobs['metacurrentdump']['files']
            selected.clear()
            parts = [base/f'{wiki}-{date}-pages-meta-current{i}.xml-p{lo}p{hi}.bz2'
                     for i,lo,hi in [(1,1,3),(2,4,5)]]
            table = ('<namespace key="0" case="case-sensitive"/>'
                     '<namespace key="10" case="first-letter">Template</namespace>'
                     '<namespace key="14" case="first-letter">Category</namespace>')
            header = f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname><namespaces>{table}</namespaces></siteinfo>'
            word = '==English==\n# a retained sense'
            def page(pid,rev,title,text,edge=''):
                return (f'<page><title>{title}</title><ns>0</ns><id>{pid}</id>{edge}<revision><id>{rev}</id>'
                        f'<timestamp>date</timestamp><contributor><username>user</username></contributor>'
                        f'<model>wikitext</model><format>text/x-wiki</format><text bytes="{len(text)}">{text}</text>'
                        '</revision></page>')
            main = page(3,7,'A:B C',word)
            alias = page(4,9,'Other','alias','<redirect title="A:B C"/>')
            data = gzip.decompress(sql.read_bytes()).replace(b',3,0,0);',f',3,0,{len(word)}),'.encode()+b"('Other',0,9,NULL,4,1,5);")
            sql.write_bytes(gzip.compress(data))
            jobs['pagetable']['files'][sql.name].update(size=sql.stat().st_size,sha1=hashlib.sha1(sql.read_bytes()).hexdigest())
            index.write_bytes(f'0\t{len(word)}\tA:B C\t\t3\t7\tdate\tuser\twikitext\t0\t1\t0\n'.encode() +
                b'0\t5\tOther\tA:B C\t4\t9\tdate\tuser\twikitext\t0\t1\t0\n')
            def select(a=main,b=alias):
                for path,body in zip(parts,(a,b)):
                    data = bz2.compress((header+body+'</mediawiki>').encode())
                    path.write_bytes(data)
                    selected[path.name] = dict(size=len(data),sha1=hashlib.sha1(data).hexdigest(),url=f'/{wiki}/{date}/{path.name}')
                status.write_text(json.dumps(dict(jobs=jobs)))
                return discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
            def compare(pin):
                return check.verify(wiki,date,pin,status,sql,index,namespace_registry=reg,registry_sha256=audit.file_sha256(reg),
                                    source_xml=parts[::-1],verify_xml_pages=True)['source_xml_pages']
            pin = select()
            with mock.patch('sqlite3.connect',side_effect=AssertionError('unexpected database')):
                proof = compare(pin)
            self.assertEqual(proof['namespace_rows'],{'0':2})
            self.assertEqual(proof['redirect_rows'],{'0':1})
            self.assertEqual(proof['matched_revision_ids'],2)
            self.assertEqual(proof['wikitext_availability'],{'0':[2,0]})
            # Stream-relative indexes retain logical identity, not physical-offset evidence.
            original = index.read_bytes()
            index.write_bytes(audit.page_index_audit.ZSTD_HEADER+b'\n'+b''.join(str(i).encode()+b'\t'+row for i,row in enumerate(original.splitlines(True))))
            self.assertEqual(compare(pin)['matched_contributors'],2)
            index.write_bytes(original)
            for a,b,error in [(main,'','absent from XML'), (main,alias*2,'already consumed'),(alias,main,'out-of-range'),
                    (main.replace('A:B C','A:B X'),alias,'titles differ'),(main,alias.replace('title="A:B C"','title="Changed"'),'redirect differs'),
                    (main,alias.replace('<id>9</id>','<id>19</id>'),'revision ID differs'),
                    (main.replace('# a retained sense','# lost sense'),alias,'size differs'),
                    (main,alias.replace('>date<','>yesterday<'),'timestamp differs')]:
                with self.subTest(error=error), self.assertRaisesRegex(ValueError,error): compare(select(a,b))
            # A readable page and matching XML declaration do not authenticate the member.
            pin = select()
            selected[parts[-1].name]['sha1'] = '0'*40
            status.write_text(json.dumps(dict(jobs=jobs)))
            with self.assertRaisesRegex(ValueError,'digest differs'):
                compare(discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs)))
            # Same source-page iterator must still deliver lexical rows to the maintained reader audit.
            pin = select()
            root = base/'reader'
            root.mkdir()
            (root/'languages.tsv').write_text('heading\nEnglish\n')
            (root/'complete.json').write_text(json.dumps(dict(edition=wiki,date=date,
                build_inputs=dict(files=check.selected_source_files(wiki,date,pin,status)))))
            with closing(SourceDefinitions('',root,parts[::-1],track_main_redirects=True)) as reader:
                self.assertEqual(reader.report()['examples'][0]['text'],'a retained sense')
                self.assertEqual(reader.main_redirect_target('Other'),'A:B C')
            dump = base/'pages.xml'
            dump.write_text(word)
            for i,body in enumerate((alias.replace('>user<','>another<'),alias)):
                args = argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,
                    output=base/f'out{i}',report=base/f'report{i}',workers=1,source_page_sql=sql,dumpstatus=status,
                    source_inventory_sha256=select(main,body),source_xml=parts,verify_xml_pages=True)
                with mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as writer:
                    if not i:
                        with self.assertRaisesRegex(ValueError,'contributor differs'): corpus.validate(args)
                        writer.assert_not_called()
                    else:
                        with self.assertRaises(WriterBoundary): corpus.validate(args)
                        writer.assert_called_once()
                        self.assertEqual(json.loads((args.report/'status.json').read_bytes())['source_xml_pages'],proof)

    def test_every_selected_site_header_binds_the_writer_registry_even_in_empty_parts(self):
        import argparse
        import build_wiktionaries as build
        import download_wiktionaries as discovery
        import validate_corpus as corpus
        import verify_source_index as check
        from source_definition_audit import SourceDefinitions
        from raw_export_extents import EXPORT
        class WriterBoundary(Exception): pass
        with self.alpha_source() as (base,wiki,date,_,status,sql,index):
            self.alpha_namespace(base,wiki,date)
            reg = base/'namespace-registry.tsv'
            sha = audit.file_sha256(reg)
            registry = build.read_pinned_namespace_routes(reg,sha,wiki,date)
            cat = '<namespace key="14" case="first-letter">Category</namespace>'
            table = ('<namespaces><namespace key="0" case="case-sensitive" />'
                     '<namespace key="10" case="first-letter">Template</namespace>' + cat + '</namespaces>')
            header = f'<mediawiki xmlns="{EXPORT}" version="0.11"><siteinfo><dbname>{wiki}</dbname>{table}</siteinfo></mediawiki>'
            parts = [base/f'{wiki}-{date}-pages-meta-current{i}.xml-p{i}p{i}.bz2' for i in (1,2)]
            jobs = json.loads(status.read_bytes())['jobs']
            archive = jobs['metacurrentdump']['files']
            archive.clear()
            root = base/'selected'
            root.mkdir()
            (root/'languages.tsv').write_text('heading\n')
            def select(second):
                for path, text in zip(parts,(header,second)):
                    data = bz2.compress(text.encode())
                    path.write_bytes(data)
                    archive[path.name] = dict(size=len(data),sha1=hashlib.sha1(data).hexdigest(),url=f'/{wiki}/{date}/{path.name}')
                status.write_text(json.dumps(dict(jobs=jobs)))
                items = discovery.files_from_status(wiki,date,discovery.JOBS,jobs)
                rows = [(wiki,date,v['name'],v['size'],v['sha1']) for v in items]
                (root/'complete.json').write_text(json.dumps(dict(edition=wiki,date=date,build_inputs=dict(files=rows))))
                return discovery.source_inventory_sha256(items)
            def compare(paths=parts):
                return check.verify(wiki,date,pin,status,sql,index,namespace_registry=reg,registry_sha256=sha,
                                    source_xml=paths)['source_xml_namespace_headers']
            def definitions(cp=None):
                ids = audit.page_index_audit.PageIdMembership(track_sql_titles=True,namespace_registry=registry)
                ids.seal(hashlib.sha256(b'').hexdigest()) # these source members have no pages
                return closing(SourceDefinitions('',root,parts,checkpoint=cp,producer_page_ids=ids))
            pin = select(header)
            expected = dict(registry_sha256=sha,namespaces_per_member=3,member_sha1={k:v['sha1'] for k,v in archive.items()})
            self.assertEqual(compare(parts[::-1]),expected)
            for paths in (parts[:1],[parts[0],parts[0]],[parts[0],parts[1].with_name(parts[1].name.replace(date,'20260901'))]):
                with self.assertRaisesRegex(ValueError,'exactly once'): compare(paths)
            with self.assertRaisesRegex(ValueError,'pinned namespace registry'):
                check.verify(wiki,date,pin,status,sql,index,source_xml=parts)
            for resume in (False,True):
                with ExitStack() as stack:
                    cp = audit.AuditCheckpoint(stack,base/'headers.db',{'test':'per-member headers'})
                    cp.guard = lambda:None
                    if resume:
                        stack.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')))
                    with definitions(cp) as defs:
                        self.assertEqual(defs.namespace_headers,expected)
            with ExitStack() as stack:
                cp = audit.AuditCheckpoint(stack,base/'headers.db',{'test':'per-member headers'})
                cp.put('source_xml_namespace_headers',None)
                with self.assertRaisesRegex(ValueError,'checkpoint XML namespace declarations'): definitions(cp)
            variants = [(header.replace(wiki,'otherwiki'),'site database'),
                        (header.replace(cat,''),'omit selected'), (header.replace(cat,cat*2),'repeated'),
                        (header.replace('Category<','category<'),'XML namespace 14'),
                        (header.replace('14" case="first-letter','14" case="case-sensitive'),'XML namespace 14'),
                        (header.replace('key="14"','key="014"'),'Invalid XML namespace'),
                        (header.replace(cat,cat.replace('<namespace ', '<namespace xmlns="urn:other" ')),'Invalid XML namespace'),
                        (header.replace(table,table*2),'ambiguous XML siteinfo namespaces')]
            for second, error in variants:
                with self.subTest(error=error):
                    pin = select(second)
                    with self.assertRaisesRegex(ValueError,error): compare()
                    with self.assertRaisesRegex(ValueError,error): definitions()
            # The full-corpus entry point checks the Writer's own registry,
            # not an independent table supplied only to the source checker.
            dump = base/'pages.xml'
            dump.touch()
            for i,second in enumerate((variants[2][0],header)):
                pin = select(second)
                args = argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,
                    output=base/f'edition{i}',report=base/f'report{i}',workers=1,source_page_sql=sql,dumpstatus=status,
                    source_inventory_sha256=pin,source_xml=parts)
                with mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as writer:
                    if i == 0:
                        with self.assertRaisesRegex(ValueError,'repeated'): corpus.validate(args)
                        writer.assert_not_called()
                    else:
                        with self.assertRaises(WriterBoundary): corpus.validate(args)
                        writer.assert_called_once()
                        self.assertEqual(json.loads((args.report/'status.json').read_bytes())['source_xml_namespace_headers'],expected)
            data = parts[-1].read_bytes()
            parts[-1].write_bytes(data[:-1] + bytes([data[-1]^1]))
            with self.assertRaisesRegex(ValueError,'digest differs'): compare()

    def test_source_namespace_spelling_is_bound_before_writer_or_reader_work(self):
        import argparse
        import verify_source_index as source_check
        import validate_corpus as corpus
        class WriterBoundary(Exception): pass
        for ns, title, dbkey, expected in [
            (10,'Vorlage:A:B C','A:B_C',(1,0)), (10,'Template:A','A',(1,0)),
            (10,'V:A','A',(1,0)), (10,'vorlage:A','A',(0,1)),
            (0,'Template:A B','Template:A_B',(0,0)),
            (10,'Category:A','A','prefix belongs to 14, not 10'),
            (44,'Vorlage:A','A','Unregistered producer namespace')]:
            with self.subTest(title=title, ns=ns), self.alpha_source(ns=ns,title=title,dbkey=dbkey) as (base,wiki,date,pin,status,sql,index):
                self.alpha_namespace(base,wiki,date)
                path = base/'namespace-registry.tsv'
                path.write_bytes(path.read_bytes().replace(b'10\tTemplate\t',b'10\tVorlage\t').replace(
                    b'standard_build_input\n',b'standard_build_input\tV\n',1))
                digest = audit.file_sha256(path)
                dump = base/'pages.xml'
                dump.touch()
                args = argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,
                    output=base/'edition',report=base/'report',workers=1,source_page_sql=sql,dumpstatus=status,source_inventory_sha256=pin)
                def compare(hash=digest):
                    return source_check.verify(wiki,date,pin,status,sql,index,namespace_registry=path,registry_sha256=hash)
                with mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as writer:
                    if isinstance(expected,str):
                        with self.assertRaisesRegex(ValueError,expected): compare()
                        with self.assertRaisesRegex(ValueError,expected): corpus.validate(args)
                        writer.assert_not_called()
                    else:
                        proof = dict(registry_sha256=digest,exact=expected[0],other=expected[1])
                        self.assertEqual(compare()['producer_page_index']['source_page_sql']['namespace_prefixes'],proof)
                        with self.assertRaises(WriterBoundary): corpus.validate(args)
                        writer.assert_called_once()
                        self.assertEqual(json.loads((args.report/'status.json').read_bytes())['selected_page_sql']['namespace_prefixes'],proof)
                        with self.assertRaisesRegex(ValueError,'selected digest'): compare('1'*64)

    def test_reader_audit_requires_the_registry_from_sealed_namespace_coverage(self):
        self.check_reader_registry(('matching','swapped','changed-registry','absent-pin'))

    def test_reader_joins_empty_and_contradictory_redirect_sql_before_its_first_query(self):
        self.check_reader_registry(('empty-redirect-sql','extra-redirect-sql'))

    def test_reader_refuses_misrouted_zero_page_namespaces_with_a_matching_registry_digest(self):
        self.check_reader_registry(('wrong-route','wrong-label','unknown-id'))

    def check_reader_registry(self, variants):
        for variant in variants:
            title = 'Category:Example' if variant == 'swapped' else 'Vorlage:Example'
            with self.subTest(variant), self.alpha_source(ns=10,title=title,dbkey='Example') as (base,wiki,date,pin,status,sql,index):
                root = base/'edition'
                root.mkdir()
                self.alpha_namespace(base,wiki,date)
                reg = base/'namespace-registry.tsv'
                reg.write_bytes(reg.read_bytes().replace(b'10\tTemplate\t',b'10\tVorlage\t'))
                digest = audit.file_sha256(reg)
                counts = dict(input_rows=1,compile_only_rows=1,source_unavailable_rows=0,dispatched_rows=0,
                              expanded_pages=0,fallback_pages=0,duplicate_rows=0)
                coverage = dict(version=1,namespaces=[dict(counts,id=10,name='Vorlage',kind=None)])
                if variant in ('wrong-route','wrong-label','unknown-id'):
                    coverage['namespaces'].append(dict(dict.fromkeys(counts,0),id=16 if variant=='unknown-id' else 14,
                        name='Kategorie' if variant=='wrong-label' else 'Category',kind='supplemental' if variant=='wrong-route' else None))
                if variant!='absent-pin': coverage['registry_sha256']=digest
                (root/'namespace-coverage.json').write_text(json.dumps(coverage))
                (root/'page-coverage.json').write_text(json.dumps(dict(version=1,start_page=0,requested_limit=None,
                    index_byte_offset=0,pages_seen=1,expected_input_pages=1,page_index_sha256=audit.file_sha256(index),
                    page_index_identity=dict(size=index.stat().st_size,device_major=0,device_minor=1,inode=1,mtime_ns=1))))
                (root/'languages.tsv').write_bytes(b'heading\n')
                import verify_source_index as source_check
                if variant in ('empty-redirect-sql','extra-redirect-sql'):
                    import download_wiktionaries as discovery
                    redirects = base/f'{wiki}-{date}-redirect.sql.gz'
                    extra = b"INSERT INTO `redirect` VALUES (3,0,'Unknown',NULL,NULL);\n" if variant=='extra-redirect-sql' else b''
                    redirects.write_bytes(gzip.compress(b"CREATE TABLE `redirect` (\n  `rd_from` int,\n  `rd_namespace` int,\n"
                        b"  `rd_title` varbinary(255),\n  `rd_interwiki` varbinary(255),\n  `rd_fragment` varbinary(255)\n);\n"+extra))
                    jobs = json.loads(status.read_bytes())['jobs']
                    next(j['files'][redirects.name] for j in jobs.values() if redirects.name in j['files']).update(
                        size=redirects.stat().st_size,sha1=hashlib.sha1(redirects.read_bytes()).hexdigest())
                    status.write_text(json.dumps(dict(jobs=jobs)))
                    pin = discovery.source_inventory_sha256(discovery.files_from_status(wiki,date,discovery.JOBS,jobs))
                manifest = dict(edition=wiki,date=date,status='empty',input_pages=1,blobs=0,
                    build_inputs=dict(files=source_check.selected_source_files(wiki,date,pin,status)),
                    namespace_coverage_totals=counts,namespace_coverage_report='namespace-coverage.json',
                    publication_files={p.name:dict(size=p.stat().st_size,sha256=audit.file_sha256(p)) for p in root.iterdir()})
                (root/'complete.json').write_text(json.dumps(manifest))
                if variant=='changed-registry':
                    reg.write_bytes(reg.read_bytes().replace(b'Vorlage',b'VorlagX'))
                args = ['audit','--binary',audit.__file__,'--root',str(root),'--report',str(base/'report.json'),'--summary-json',
                        '--publication-sha256',audit.file_sha256(root/'complete.json'),'--producer-page-index',str(index),
                        '--source-inventory-sha256',pin,'--source-page-sql',str(sql),'--namespace-registry',str(reg)]
                if variant.endswith('redirect-sql'):
                    args += ['--source-redirect-sql',str(redirects)]
                with Fixture() as fixture, mock.patch('sys.argv',args), mock.patch('sys.stdout',new_callable=io.StringIO) as out, mock.patch.object(
                        audit,'cli_query',side_effect=lambda _exe,_root,*parts:fixture.query(*parts)) as reader:
                    rc = audit.main()
                    result = json.loads(out.getvalue())
                    if variant=='empty-redirect-sql':
                        self.assertEqual(rc,0,result)
                        proof = result['producer_page_index']['source_redirect_sql']
                        self.assertEqual((proof['matched_targets'],proof['checked_alias_views'],result['alias_views']),(0,0,0))
                    elif variant=='matching':
                        self.assertEqual(rc,0,result)
                        reader.assert_called()
                        self.assertEqual(result['producer_page_index']['source_page_sql']['namespace_prefixes'],
                                         dict(registry_sha256=digest,exact=1,other=0))
                    else:
                        self.assertEqual(rc,2,result)
                        self.assertIn({'swapped':'belongs to 14','absent-pin':'No selected namespace registry',
                                       'extra-redirect-sql':'not a producer redirect','changed-registry':'differs from selected digest','wrong-route':'namespace 14 routing',
                                       'wrong-label':'namespace 14 routing','unknown-id':'namespace 16 routing'}[variant],result['error'])
                        reader.assert_not_called()

    def test_staged_writer_checks_xml_inventory_recipe_not_just_frames_and_page_sql(self):
        import argparse
        from compression import zstd
        import build_wiktionaries as build
        import download_wiktionaries as discovery
        import validate_corpus as corpus
        class WriterBoundary(Exception): pass
        for variant in ('match','legacy-order','wrong-xml','missing-part','wrong-order','unknown-order'):
            with self.subTest(variant), self.alpha_source() as (base,wiki,date,_,status,sql,index):
                jobs = json.loads(status.read_bytes())['jobs']
                parts = {}
                for n, start, end in ((2,101,200),(10,201,300)):
                    name = f'{wiki}-{date}-pages-meta-current{n}.xml-p{start}p{end}.bz2'
                    parts[name] = dict(size=n,sha1=f'{n:040x}',url=f'/{wiki}/{date}/{name}')
                jobs['metacurrentdump']['files'] = parts
                status.write_text(json.dumps(dict(jobs=jobs)))
                items = discovery.files_from_status(wiki,date,discovery.JOBS,jobs)
                pin = discovery.source_inventory_sha256(items)
                xml = [i.copy() for i in items if i['name'] in parts]
                if variant=='wrong-xml': xml[0]['sha1']='c'*40
                if variant=='missing-part': xml.pop()
                order = None if variant=='legacy-order' else build.STAGE_PART_ORDER_RANGE
                fingerprint = build.dump_input_fingerprint(xml,part_order=None if variant=='wrong-order' else order)
                dump = base/'pages.xml.zst'
                frame = zstd.compress(b'abc')
                dump.write_bytes(frame)
                marker = dict(version=build.DUMP_STAGING_VERSION,dump_codec='zstd',dump_stream_kind='multistream-zstd',
                    part_order='unknown' if variant=='unknown-order' else order,input_sha256=fingerprint,source_pages=1,
                    dump_size=len(frame),dump_sha256=hashlib.sha256(frame).hexdigest())
                if variant=='legacy-order': del marker['part_order']
                (base/'.complete.json').write_text(json.dumps(marker))
                (base/'dump-streams.tsv').write_text(f'# dict-dump-streams-v1\n0\t0\t{len(frame)}\n')
                index.write_bytes(b'# dict-page-index-v3\tmultistream-zstd\n0\t'+index.read_bytes())
                self.alpha_namespace(base,wiki,date)
                args = argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,
                    output=base/'edition',report=base/'report',workers=1,verify_zstd_frames=True,
                    source_page_sql=sql,dumpstatus=status,source_inventory_sha256=pin)
                with mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as invoke:
                    if variant in ('match','legacy-order'):
                        with self.assertRaises(WriterBoundary): corpus.validate(args)
                        proof = json.loads((args.report/'status.json').read_bytes())['selected_staging_dump']
                        self.assertEqual(proof['matched_xml_inventory_parts'],2)
                        self.assertEqual(proof['recorded_input_sha256'],fingerprint)
                        self.assertEqual(invoke.call_count,1)
                    else:
                        with self.assertRaisesRegex(ValueError,'XML (inventory|part order)'): corpus.validate(args)
                        invoke.assert_not_called()
                    self.assertFalse(args.output.exists())

    def test_corpus_writer_admission_uses_its_own_namespace_generation_and_existing_index_pass(self):
        import argparse
        import validate_corpus as corpus
        class WriterBoundary(Exception): pass
        for variant in ('matched','wrong-revision','different-generation','no-registry'):
            with self.subTest(variant), self.alpha_source() as (base,wiki,date,pin,status,sql,index):
                dump = base/'pages.xml'
                dump.write_bytes(b'')  # This controlled row has a zero-byte extent.
                if variant == 'wrong-revision':
                    index.write_bytes(index.read_bytes().replace(b'\t7\tdate',b'\t8\tdate'))
                if variant != 'no-registry':
                    routed = '20260901' if variant == 'different-generation' else date
                    self.alpha_namespace(base,wiki,routed)
                args = argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=base,
                    output=base/'edition',report=base/'report',workers=1,source_page_sql=sql,dumpstatus=status,source_inventory_sha256=pin)
                with mock.patch.object(corpus.subprocess,'run',side_effect=WriterBoundary) as invoke, mock.patch.object(
                        corpus,'selected_index_census',wraps=corpus.selected_index_census) as scan:
                    if variant == 'matched':
                        with self.assertRaises(WriterBoundary):
                            corpus.validate(args)
                        self.assertEqual(invoke.call_args.args[0][0],'writer')
                        scan.assert_called_once()
                        receipt = json.loads((args.report/'status.json').read_bytes())['selected_page_sql']
                        self.assertEqual((receipt['source_inventory_sha256'],receipt['page_index_sha256'],receipt['matched_pages']),
                                         (pin,audit.file_sha256(index),1))
                    else:
                        reason = {'wrong-revision':'latest revision','different-generation':'dump filename','no-registry':'namespace registry'}[variant]
                        with self.assertRaisesRegex(ValueError,reason):
                            corpus.validate(args)
                        invoke.assert_not_called()
                        self.assertNotIn('selected_page_sql',json.loads((args.report/'status.json').read_bytes()))

    def test_dated_page_sql_binds_every_id_before_browsing_with_partial_size_proof(self):
        with Fixture() as fixture, tempfile.TemporaryDirectory() as tmp:
            base, root = Path(tmp), fixture.root
            wiki, date = 'testwiktionary', '20261001'
            sql = base/f'{wiki}-{date}-page.sql.gz'
            index = base/'pages.tsv'
            # Two records in one band, not in SQL order. Only one is a
            # proved single-slot record. A SQL NULL must not attest a model.
            index.write_bytes(b'1\t3\tTemplate:B\tTemplate:A\t3\t8\tdate\tuser\twikitext\t10\t1\t0\n'
                              b'4\t2\tTemplate:A\t\t2\t7\tdate\tuser\twikitext\t10\t1\t0\tmw-export-0.11-single-main-wikitext-v1\t2\n')
            index_sha = audit.file_sha256(index)
            (root/'page-coverage.json').write_text(json.dumps(dict(version=1, start_page=0, requested_limit=None,
                index_byte_offset=0, pages_seen=2, expected_input_pages=2, page_index_sha256=index_sha,
                page_index_identity=dict(size=index.stat().st_size,device_major=0,device_minor=1,inode=1,mtime_ns=1))))
            files = {p.name:dict(sha256=audit.file_sha256(p),size=p.stat().st_size) for p in root.iterdir()}
            columns = ('page_id','page_namespace','page_latest','page_is_redirect','page_content_model','page_len','page_title')
            types = ('int','int','int','int','varbinary(32)','int','varbinary(255)')
            schema = 'CREATE TABLE `page` (\n'+',\n'.join(f'  `{name}` {typ}' for name,typ in zip(columns,types))+'\n);\n'
            xml = base/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            xml.write_bytes(bz2.compress((f'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
                '<page><title>Template:A</title><ns>10</ns><id>2</id><revision><id>7</id><timestamp>date</timestamp>'
                '<contributor><username>user</username></contributor><model>wikitext</model><format>text/x-wiki</format>'
                '<text bytes="2" xml:space="preserve">ab</text></revision></page>'
                '<page><title>Template:B</title><ns>10</ns><id>3</id><redirect title="Template:A"/><revision><id>8</id>'
                '<timestamp>date</timestamp><contributor><username>user</username></contributor><model>wikitext</model><format>text/x-wiki</format><text bytes="3" xml:space="preserve">xyz</text></revision></page></mediawiki>').encode()))
            a,b = "(2,10,7,0,'wikitext',2,'A')", "(3,10,8,1,NULL,99,'B')"
            def check(rows, error=None, *, table='page', sha1=None, filename=None, pair=False):
                sql.write_bytes(gzip.compress((schema+f'INSERT INTO `{table}` VALUES\n'+',\n'.join(rows)+';\n').encode()))
                sql_sha = sha1 or hashlib.sha1(sql.read_bytes()).hexdigest()
                inventory = [[wiki,date,xml.name,xml.stat().st_size,hashlib.sha1(xml.read_bytes()).hexdigest()],
                             [wiki,date,filename or sql.name,sql.stat().st_size,sql_sha]]
                manifest = dict(edition=wiki,date=date,status='empty',blobs=0,input_pages=2,publication_files=files,
                                build_inputs=dict(files=inventory))
                (root/'complete.json').write_text(json.dumps(manifest))
                args = ['audit','--binary',audit.__file__,'--root',str(root),'--report',str(base/'report.json'),'--summary-json',
                        '--publication-sha256',audit.file_sha256(root/'complete.json'),'--producer-page-index',str(index),
                        '--source-inventory-sha256',audit.edition_publication._inventory_digest(inventory),'--source-page-sql',str(sql)]
                if pair:
                    args.extend(['--definition-dump',str(xml)])
                with mock.patch('sys.argv',args), mock.patch('sys.stdout',new_callable=io.StringIO) as out, mock.patch.object(
                        audit,'cli_query',side_effect=lambda _exe,_root,*parts:fixture.query(*parts)) as reader:
                    rc = audit.main()
                    result = json.loads(out.getvalue())
                    if error:
                        self.assertEqual(rc,2,result)
                        self.assertIn(error,result['error'])
                        self.assertNotIn('producer_page_index',result)
                        reader.assert_not_called()
                    else:
                        self.assertEqual(rc,0,result)
                        reader.assert_called()
                        self.assertEqual(result['producer_page_index']['source_page_sql'],dict(page_sql_sha1=sql_sha,
                            page_index_sha256=index_sha,matched_pages=2,matched_local_titles=2,matched_explicit_models=1,matched_single_slot_sizes=1))
                        if pair:
                            self.assertEqual(result['source_xml_page_coverage']['matched_page_ids_index_sha256'],index_sha)
                            self.assertEqual(result['source_xml_page_coverage']['matched_revision_id_rows'],2)
                        else:
                            self.assertNotIn('source_xml_page_coverage',result)
            check([a,b])
            check([a,b],pair=True)
            check([a.replace(',7,',',8,'),b.replace(',8,',',7,')], 'latest revision differs')
            check([a.replace("'A'","'B'"),b.replace("'B'","'A'")], 'local titles differ')
            check([a,a], 'Duplicate SQL page ID')
            check([b], 'absent from page SQL')
            check([a,b.replace('(3','(4')], 'absent from producer index')
            check([a,b.replace(',10,',',11,')], 'absent from producer index')
            check([a,b.replace(',1,NULL',',0,NULL')], 'redirect flag differs')
            check([a.replace('wikitext','json'),b], 'content model differs')
            check([a.replace(",2,'A'",",3,'A'"),b], 'single-slot size differs')
            check([a,b], 'Unexpected SQL insert table',table='other')
            check([a,b], 'digest differs',sha1='2'*40)
            check([a,b], 'not selected',filename='unrelated.sql.gz')

    def test_retained_producer_index_reconciles_with_sealed_generation_and_xml_before_browsing(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            root, index, output = base/'edition', base/'original-index.tsv', base/'summary.json'
            root.mkdir()
            (root/'languages.tsv').write_bytes(b'heading\n')
            wiki,date = 'testwiktionary','20261001'
            xml = base/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            template = b'0\t4\tTemplate:A\t\t2\t7\tdate\tuser\twikitext\t10\t1\t0'
            observed = b'# dict-page-index-v2\tmultistream-bz2\n0\t'+template+b'\n'
            index.write_bytes(observed)
            counts = dict(input_rows=1,compile_only_rows=1,source_unavailable_rows=0,dispatched_rows=0,
                          expanded_pages=0,fallback_pages=0,duplicate_rows=0,alias_pages=0)
            def check(problem=None, *, index_digest=True, ns=10, xml_ns=10, target='', identity='<id>2</id>', revision=7, body=observed, full=False):
                start=(f'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>{wiki}</dbname></siteinfo>'
                       if full else '<mediawiki>')
                source=('<timestamp>date</timestamp><contributor><username>user</username></contributor><model>wikitext</model><format>text/x-wiki</format><text bytes="3" xml:space="preserve">a&amp;b</text>'
                        if full else '<text>body</text>')
                xml.write_bytes(bz2.compress((start+f'<page><title>Template:A</title><ns>{xml_ns}</ns>{identity}{target}<revision><id>{revision}</id>{source}</revision></page></mediawiki>').encode()))
                page = dict(version=1,start_page=0,requested_limit=None,index_byte_offset=0,pages_seen=1,
                    expected_input_pages=1,page_index_identity=dict(size=len(body),device_major=0,device_minor=1,inode=1,mtime_ns=1))
                if index_digest:
                    page['page_index_sha256'] = hashlib.sha256(body).hexdigest()
                (root/'page-coverage.json').write_text(json.dumps(page))
                (root/'namespace-coverage.json').write_text(json.dumps(dict(version=1,namespaces=[
                    dict(counts,id=ns,name='Template',kind=None)])))
                files = {f.name:dict(size=f.stat().st_size,sha256=audit.file_sha256(f)) for f in (
                    root/'languages.tsv',root/'page-coverage.json',root/'namespace-coverage.json')}
                manifest = dict(edition=wiki,date=date,status='empty',blobs=0,input_pages=1, publication_files=files,
                    namespace_coverage_totals=counts,namespace_coverage_report='namespace-coverage.json',
                    build_inputs=dict(files=[[wiki,date,xml.name,xml.stat().st_size,hashlib.sha1(xml.read_bytes()).hexdigest()]]))
                (root/'complete.json').write_text(json.dumps(manifest))
                args=['audit','--root',str(root),'--report',str(output),'--producer-page-index',str(index),
                      '--publication-sha256',audit.file_sha256(root/'complete.json'),'--binary',audit.__file__,
                      '--definition-dump',str(xml),'--summary-json']
                with Fixture() as fixture, mock.patch('sys.argv',args), mock.patch('sys.stdout',new_callable=io.StringIO) as stdout, mock.patch.object(
                        audit,'cli_query',side_effect=lambda _exe,_root,*parts:fixture.query(*parts)) as reader:
                    self.assertEqual(audit.main(),2 if problem else 0)
                    result = json.loads(stdout.getvalue())
                    if problem:
                        reader.assert_not_called()
                        self.assertIn(problem,result['error'])
                        self.assertNotIn('producer_page_index',result)
                    else:
                        reader.assert_called()
                        self.assertEqual(result['source_xml_page_coverage']['matched_page_ids_index_sha256'],page['page_index_sha256'])
                        self.assertEqual(result['source_xml_page_coverage']['matched_redirect_edges'],int(bool(target)))
                        self.assertEqual(result['source_xml_page_coverage']['ordinary_title_fingerprint_rows'],int(not target))
                        self.assertEqual(result['source_xml_page_coverage']['matched_revision_id_rows'],1)
                        self.assertEqual(result['source_xml_page_coverage']['matched_source_availability_rows'],int(full))
                        self.assertEqual(result['source_xml_page_coverage']['matched_revision_size_rows'],int(full))
                        self.assertEqual(result['source_xml_page_coverage']['matched_revision_timestamp_rows'],int(full))
                        self.assertEqual(result['source_xml_page_coverage']['matched_revision_contributor_rows'],int(full))
                        self.assertEqual(result['producer_page_index'],dict(page_index_sha256=page['page_index_sha256'],
                            input_pages=1,distinct_revision_id_rows=1,revision_size_proof_rows=int(full),namespaces_checked=True,namespace_rows={'10':1},rows_without_source={},
                            compressed_text_ranges=dict(nonempty_rows=1,members_with_text=1,
                                text_bytes=7 if full else 4,largest_end=7 if full else 4),
                            redirect_rows_without_source={},redirect_rows=({'10':1} if target else {})))
            check()
            check('no sealed producer',index_digest=False)
            check('differs from sealed',body=observed.replace(b'Template:A',b'Template:B'))
            check('size or type',body=observed+b' ')
            check('differs from sealed producer page index',ns=12)
            check('XML page ID 2 in namespace 12',xml_ns=12)
            check('XML page ID 3 in namespace 10',identity='<id>3</id>')
            check('revision ID differs from producer index at page ID 2',revision=8)
            for identity in ('', '<id>0</id>', '<id>18446744073709551616</id>', '<id>١</id>'):
                check('out-of-range XML page ID',identity=identity)
            for identity in ('<id>2</id><id>2</id>', '<id xmlns="foreign">2</id>', '<id><v>2</v></id>'):
                check('misowned XML page id',identity=identity)
            check('misowned XML page ns',target='<ns>10</ns>')
            check('XML redirect differs',target='<redirect title="B"/>')
            renamed = observed.replace(b'Template:A',b'Template:B')
            index.write_bytes(renamed)
            check('XML page titles differ',body=renamed)
            with_edge = observed.replace(b'Template:A\t\t',b'Template:A\tB\t')
            index.write_bytes(with_edge)
            check(body=with_edge,target='<redirect title="B"/>')
            check('XML redirect differs',body=with_edge,target='<redirect title="C"/>')
            check('XML redirect differs',body=with_edge)
            check('misowned XML page redirect',body=with_edge,target='<redirect xmlns="other" title="B"/>')
            proof=observed.replace(b'0\t4\tTemplate:A',b'0\t7\tTemplate:A').removesuffix(b'0\n')+b'1\tmw-export-0.11-single-main-wikitext-v1\t'
            for size in (3,4):
                claimed=proof+str(size).encode()+b'\n'
                index.write_bytes(claimed)
                check(None if size==3 else 'producer revision size at page ID 2',body=claimed,full=True)
            for raw,problem in [(b'1'+template,b'Invalid index'), (b'not-an-id\t'+template,b'Invalid unsigned'),
                    (b'0\t'+template+b'\tbad proof\t4',b'Invalid revision size proof')]:
                bad = observed.splitlines(keepends=True)[0]+raw+b'\n'
                index.write_bytes(bad)
                check(problem.decode(),body=bad)

    def test_sealed_index_binds_nonlexical_exclusion_before_reader(self):
        from reviewed_nonlexical import NAME, SCHEMA
        # Real Serbian producer row and decoded source. The one-page selection
        # and nonlexical decision here are controls, not a compiled edition.
        source = Path(__file__).with_name('testdata') / 'sr-current-events'
        row = (source/'page.index-row.tsv').read_bytes()
        self.assertEqual(hashlib.sha256(row).hexdigest(), '25513c65c5ec5ed324f525298bb17d125778156c68857a74439476412a74150d')
        title = 'Тренутни догађаји'
        original = dict(namespace=0, page_id=3536, revision_id=676116, title=title,
                        decoded_source_sha256=audit.file_sha256(source/'page.wikitext'))
        with tempfile.TemporaryDirectory() as temp, Fixture() as fixture:
            base, root = Path(temp), fixture.root
            index, out = base/'index', base/'report'
            def check(changed=None, *, raw=row, problem=None):
                index.write_bytes(b'# dict-page-index-v3\tmultistream-zstd\n'+raw+b'\n')
                pin = audit.file_sha256(index)
                chosen = dict(original, **(changed or {}))
                def put(name, value):
                    p = root/name
                    p.write_text(json.dumps(value))
                    return dict(size=p.stat().st_size, sha256=audit.file_sha256(p))
                files = {NAME:put(NAME, dict(schema=SCHEMA,wiki='srwiktionary',date='20261001',rows=[chosen],
                    dump_sha256='a'*64,page_index_sha256=pin,namespace_registry_sha256='b'*64,source_review_sha256='c'*64))}
                seal = files[NAME]['sha256']
                counts = dict(input_rows=1,compile_only_rows=0,source_unavailable_rows=0,site_metadata_rows=0,
                              reviewed_nonlexical_rows=1,dispatched_rows=0,expanded_pages=0,fallback_pages=0,duplicate_rows=0)
                ns = 'namespace-coverage.json'
                files[ns] = put(ns,dict(version=2,registry_sha256='b'*64,reviewed_nonlexical_sha256=seal,
                    reviewed_nonlexical_page_ids=[chosen['page_id']],namespaces=[dict(counts,id=0,name='',kind='language')]))
                files['page-coverage.json'] = put('page-coverage.json',dict(version=1,start_page=0,requested_limit=None,index_byte_offset=0,
                    pages_seen=1,expected_input_pages=1,page_index_sha256=pin,page_index_identity=dict(device_major=0,device_minor=0,
                    inode=1,size=index.stat().st_size,mtime_ns=1)))
                catalog = root/'languages.tsv'
                catalog.write_bytes(b'heading\n')
                files[catalog.name] = dict(size=catalog.stat().st_size,sha256=audit.file_sha256(catalog))
                put('complete.json',dict(edition='srwiktionary',date='20261001',status='empty',blobs=0,input_pages=1,
                    namespace_coverage_report=ns,namespace_coverage_totals=counts,publication_files=files,build_inputs=dict(
                    files=[['srwiktionary','20261001','control.xml',1,'a'*40]],
                    reviewed_nonlexical_source_review_sha256='c'*64,reviewed_nonlexical_sha256=seal)))
                args = ['audit','--root',str(root),'--binary',audit.__file__,'--report',str(out),
                        '--publication-sha256',audit.file_sha256(root/'complete.json'),'--producer-page-index',str(index)]
                with mock.patch('sys.argv',args), mock.patch('sys.stdout',new_callable=io.StringIO), mock.patch.object(audit,'cli_query',
                        side_effect=lambda _exe,_root,*parts:fixture.query(*parts)) as reader:
                    code = audit.main()
                    result = json.loads(out.read_bytes())
                    if problem:
                        self.assertEqual(code,2,result)
                        self.assertIn(problem,result['error'])
                        reader.assert_not_called()
                    else:
                        self.assertEqual(code,0,result)
                        self.assertEqual(result['producer_page_index']['reviewed_exclusions'],dict(pages=1,review_sha256=seal))
                        self.assertNotIn('source_xml_reviewed_exclusions',result)
            for change in [dict(revision_id=676117),dict(title=title+' '),dict(page_id=3537)]:
                check(change,problem='Reviewed exclusion identity differs')
            check(dict(page_id=3537,title=title+' '),problem='Reviewed exclusion absent')
            fields=row.split(b'\t')
            fields[-3]=b'10'
            check(raw=b'\t'.join(fields),problem='Reviewed exclusion identity differs')
            fields[-3:]=[b'0',b'0',b'0']
            fields[2]=b'0'
            check(raw=b'\t'.join(fields),problem='Reviewed exclusion identity differs')
            check()

    def test_reviewed_exclusions_must_match_the_selected_xml_source_before_browsing(self):
        from source_definition_audit import SourceDefinitions
        from reviewed_nonlexical import NAME, SCHEMA
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            root = base/'edition'
            root.mkdir()
            (root/'languages.tsv').write_text('heading\n')
            edition, date = 'testwiktionary','20261001'
            dump = base/f'{edition}-{date}-pages-meta-current.xml.bz2'
            sha = lambda text: hashlib.sha256(text.encode()).hexdigest()
            page = '<page><id>18</id><title>A&amp;B</title><ns>0</ns><revision><id>23</id><text>甲&amp;amp;乙\n</text></revision></page>'
            original = dict(page_id=18,revision_id=23,namespace=0,title='A&B',decoded_source_sha256=sha('甲&amp;乙\n'))
            counts = dict(input_rows=1,compile_only_rows=0,source_unavailable_rows=0,site_metadata_rows=0,
                          reviewed_nonlexical_rows=1,dispatched_rows=0,expanded_pages=0,fallback_pages=0,duplicate_rows=0)
            def seal(row, xml, **producer):
                data = bz2.compress(('<mediawiki xmlns="urn:mw">'+xml+'</mediawiki>').encode())
                dump.write_bytes(data)
                record = dict(schema=SCHEMA,wiki=edition,date=date,namespace_registry_sha256=sha('registry'),
                              source_review_sha256=sha('review'),dump_sha256=sha('decoded dump'),page_index_sha256=sha('index'),rows=[row])
                (root/NAME).write_text(json.dumps(record))
                digest = audit.file_sha256(root/NAME)
                coverage = dict(version=2,namespaces=[dict(counts,id=0,name='',kind='language')],
                                registry_sha256=sha('registry'),reviewed_nonlexical_page_ids=[row['page_id']],reviewed_nonlexical_sha256=digest)
                (root/'namespace-coverage.json').write_text(json.dumps(coverage))
                (root/'page-coverage.json').write_text(json.dumps(dict(version=1,start_page=0,requested_limit=None,index_byte_offset=0,
                    pages_seen=1,expected_input_pages=1,page_index_identity=dict(device_major=0,device_minor=1,inode=1,size=12,mtime_ns=1),**producer)))
                files = {name:dict(size=(root/name).stat().st_size,sha256=audit.file_sha256(root/name))
                         for name in [NAME,'namespace-coverage.json','page-coverage.json','languages.tsv']}
                generation = dict(edition=edition,date=date,status='empty',blobs=0,input_pages=1,
                    publication_files=files,namespace_coverage_report='namespace-coverage.json',namespace_coverage_totals=counts,
                    build_inputs=dict(files=[[edition,date,dump.name,len(data),hashlib.sha1(data).hexdigest()]],
                        reviewed_nonlexical_source_review_sha256=sha('review'),reviewed_nonlexical_sha256=digest))
                (root/'complete.json').write_text(json.dumps(generation))
                return digest
            cases = [(dict(original,revision_id=24),page,'revision'),(dict(original,page_id=19),page,'identity'),
                     (dict(original,title='A & B'),page,'identity'),(dict(original,page_id=19,title='Absent'),page,'absent'),
                     (original,page.replace('<ns>0','<ns>10'),'identity'),(original,page+page,'Duplicate'),
                     (dict(original,decoded_source_sha256=sha('甲&乙\n')),page,'digest'),
                     (original,page.replace('<text>', '<text location="tt:18">'),'revision text'),
                     (dict(original,decoded_source_sha256=sha('')),page.replace('<text>甲&amp;amp;乙\n</text>','<text bytes="9"/>'),'revision text'),
                     (original,page.replace('<text>', '<text deleted="deleted">'),'revision text'),
                     (original,page.replace('<text>','<content><text>').replace('</text>','</text></content>'),'revision text')]
            for row, xml, problem in cases:
                with self.subTest(row=row,xml=xml):
                    seal(row,xml)
                    args = ['audit','--root',str(root),'--binary',audit.__file__,'--report',str(base/'report.json'),
                            '--definition-dump',str(dump),'--publication-sha256',audit.file_sha256(root/'complete.json')]
                    with mock.patch('sys.argv',args), mock.patch.object(audit,'cli_query',side_effect=AssertionError('Reader reached')) as reader:
                        self.assertEqual(audit.main(),2)
                        reader.assert_not_called()
                    result = json.loads((base/'report.json').read_bytes())
                    self.assertIn(problem, result['error'])
                    self.assertNotIn('source_xml_reviewed_exclusions',result)
            for index_hash, problem in [(sha('different index'),'Reviewed page index differs'),
                                        (None,'Invalid page index digest'), ('A'*64,'Invalid page index digest')]:
                seal(original,page,page_index_sha256=index_hash)
                with mock.patch('sys.argv',args[:-1]+[audit.file_sha256(root/'complete.json')]), mock.patch.object(audit,'cli_query') as query:
                    self.assertEqual(audit.main(),2)
                    query.assert_not_called()
                self.assertIn(problem,json.loads((base/'report.json').read_bytes())['error'])
            digest = seal(original,page,page_index_sha256=sha('index'))
            # Drive the normal summary writer with an explicitly supplied
            # empty Reader catalog, not an executed native Reader.
            summary = io.StringIO()
            with Fixture() as reader, mock.patch('sys.stdout',summary), mock.patch('sys.argv',
                    args[:-1]+[audit.file_sha256(root/'complete.json'),'--summary-json']), mock.patch.object(audit,'cli_query',
                    side_effect=lambda _binary,_root,*parts:reader.query(*parts)):
                self.assertEqual(audit.main(),0)
            self.assertEqual(json.loads(summary.getvalue())['source_xml_reviewed_exclusions'],
                             dict(pages=1,review_sha256=digest,stored_main_source_pages=1))
            for resume in (False,True):
                with ExitStack() as stack:
                    rows = []
                    audit.coverage_rows(root,collect_reviewed=rows)
                    cp = audit.AuditCheckpoint(stack,base/'audit.db',{'test':'exclusions'})
                    cp.guard = lambda: None
                    if resume:
                        stack.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')))
                    with closing(SourceDefinitions('',root,[dump],checkpoint=cp,reviewed_exclusions=rows)) as checked:
                        self.assertEqual(checked.xml_reviewed_exclusions,dict(pages=1,review_sha256=digest,stored_main_source_pages=1))
            empty = dict(original,decoded_source_sha256=sha(''))
            empty_digest = seal(empty,page.replace('<text>甲&amp;amp;乙\n</text>','<text bytes="0"/>'))
            with closing(SourceDefinitions('',root,[dump],reviewed_exclusions=[empty])) as checked:
                self.assertEqual(checked.xml_reviewed_exclusions,dict(pages=1,stored_main_source_pages=1,review_sha256=empty_digest))
            seal(dict(original,revision_id=24),page)
            with ExitStack() as stack:
                rows = []
                audit.coverage_rows(root,collect_reviewed=rows)
                cp = audit.AuditCheckpoint(stack,base/'audit.db',{'test':'exclusions'})
                with self.assertRaisesRegex(ValueError,'checkpoint XML exclusion evidence differs'):
                    SourceDefinitions('',root,[dump],checkpoint=cp,reviewed_exclusions=rows)

    def test_bound_exclusion_cannot_be_a_reader_search_source(self):
        from reviewed_nonlexical import NAME, SCHEMA
        pin = 'a'*64
        def disposition(f, title, neutral):
            record = dict(schema=SCHEMA, wiki='testwiktionary', date='20261001', dump_sha256=pin,
                page_index_sha256=pin, namespace_registry_sha256=pin, source_review_sha256=pin,
                rows=[dict(namespace=0,page_id=42,revision_id=73,title=title,decoded_source_sha256=pin)])
            (f.root/NAME).write_text(json.dumps(record))
            digest = audit.file_sha256(f.root/NAME)
            (f.root/'.build-inputs.json').write_text(json.dumps(dict(
                files=[['testwiktionary','20261001','selected.xml',1,'0'*40]],
                reviewed_nonlexical_sha256=digest, reviewed_nonlexical_source_review_sha256=pin)))
            counts = dict(input_rows=2,compile_only_rows=0,source_unavailable_rows=0,site_metadata_rows=0,
                reviewed_nonlexical_rows=1,dispatched_rows=1,expanded_pages=1,fallback_pages=0,duplicate_rows=0)
            (f.root/'namespace-coverage.json').write_text(json.dumps(dict(version=2,registry_sha256=pin,
                reviewed_nonlexical_page_ids=[42],reviewed_nonlexical_sha256=digest,
                namespaces=[dict(counts,id=0,kind='language',alias_pages=int(neutral))])))
        for neutral in (False,True):
            with self.subTest(neutral=neutral), Fixture() as f:
                if neutral:
                    edge = dict(source_title='É',target_title='Elsewhere',fragment='',followed=False)
                    f.neutral([dict(f.entry('É','redirect',kind='alias'),redirect=edge)])
                else:
                    f.language('English',[f.entry('É','Elsewhere',language='English')])
                for valid in ('E\u0301','Elsewhere'):
                    disposition(f,valid,neutral)
                    self.assertEqual(audit.scan(f.root,f.query)['status'],'passed')
                disposition(f,'É',neutral)
                with self.assertRaisesRegex(audit.ScanError,'Reviewed exclusion.*search source.*É'):
                    audit.scan(f.root,f.query)

    def test_generation_cannot_drop_the_report_which_binds_its_exclusions(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for claims in (dict(publication_files={'reviewed-nonlexical.json':{}}),
                           dict(build_inputs={'reviewed_nonlexical_sha256':'a'*64}),
                           dict(build_inputs={'reviewed_nonlexical_source_review_sha256':'b'*64})):
                with self.subTest(claims=claims), self.assertRaisesRegex(ValueError,'Reviewed publication requires namespace coverage'):
                    audit.edition_publication.verify_namespace_dispositions(root,claims)
            # Original inventories without review claims still do not need a namespace report.
            self.assertIsNone(audit.edition_publication.verify_namespace_dispositions(root,{}))

    def test_reviewed_exclusion_cannot_also_be_a_declared_fallback(self):
        from reviewed_nonlexical import NAME, SCHEMA
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            def write(name, data):
                (root/name).write_bytes(data)
                return dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
            pin = 'a'*64
            wiki, date = 'testwiktionary', '20261001'
            excluded = dict(page_id=3, revision_id=9, namespace=0, title='É', decoded_source_sha256=pin)
            review = dict(schema=SCHEMA, wiki=wiki, date=date, dump_sha256=pin, page_index_sha256=pin,
                          namespace_registry_sha256=pin, source_review_sha256=pin, rows=[excluded])
            member = write(NAME, json.dumps(review).encode())
            counts = dict(input_rows=2, compile_only_rows=0, source_unavailable_rows=0, site_metadata_rows=0,
                          reviewed_nonlexical_rows=1, dispatched_rows=1, fallback_pages=1, expanded_pages=0, duplicate_rows=0)
            ns = 'namespace-coverage.json'
            coverage = write(ns,json.dumps(dict(version=2, registry_sha256=pin,
                reviewed_nonlexical_page_ids=[3], reviewed_nonlexical_sha256=member['sha256'],
                namespaces=[dict(counts, id=0, name='', kind='language')])).encode())
            def check(title, compressed):
                logical = (json.dumps(dict(namespace=0,title=title,reasons=['notice']))+'\n').encode()
                name = 'fallback-pages.jsonl'
                data = gzip.compress(logical) if compressed else logical
                (root/(name if compressed else name+'.gz')).unlink(missing_ok=True)
                if compressed:
                    name += '.gz'
                manifest = dict(edition=wiki,date=date,input_pages=2,fallback_pages=1,fallback_report=name,
                    namespace_coverage_report=ns,namespace_coverage_totals=counts,
                    build_inputs=dict(files=[[wiki,date,'chosen.xml',1,'0'*40]],reviewed_nonlexical_sha256=member['sha256'],
                                      reviewed_nonlexical_source_review_sha256=pin),
                    publication_files={NAME:member,ns:coverage,name:write(name,data)})
                if compressed:
                    manifest['fallback_report_decoded'] = dict(size=len(logical),sha256=hashlib.sha256(logical).hexdigest())
                return audit.edition_publication.verify_namespace_dispositions(root,manifest)
            for compressed in (False,True):
                # Exact page keys, not normalized display names.
                self.assertEqual(check('E\u0301',compressed),counts)
                with self.assertRaisesRegex(ValueError,'Reviewed exclusion also appears in fallback'):
                    check('É',compressed)

    def test_selected_xml_rejects_fallback_page_substitution_before_reader(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / 'edition'
            root.mkdir()
            (root / 'languages.tsv').write_bytes(b'heading\n')
            wiki, date = 'testwiktionary','20261001'
            dumps, inputs = [], []
            # Deliberately overlap the literal title between namespaces. Moving
            # a row must not be masked by a title-only membership test.
            for n,(ns,names) in enumerate([(0,['A','Same']), (100,['Same','B'])],1):
                xml = '<mediawiki>'+''.join(f'<page><ns>{ns}</ns><id>{i}</id><title>{title}</title><revision><text>x</text></revision></page>' for i,title in enumerate(names,2*n-1))+'</mediawiki>'
                data = bz2.compress(xml.encode())
                dump = base / f'{wiki}-{date}-pages-meta-current.xml-p{2*n-1}p{2*n}.bz2'
                dump.write_bytes(data)
                dumps.append(dump)
                inputs.append([wiki,date,dump.name,len(data),hashlib.sha1(data).hexdigest()])
            name = 'fallback-pages.jsonl'
            def seal(title,ns):
                (root/name).write_text(json.dumps(dict(namespace=ns,title=title,reasons=['notice']))+'\n')
                files = {f.name:dict(size=f.stat().st_size,sha256=audit.file_sha256(f)) for f in [root/name,root/'languages.tsv']}
                manifest = dict(edition=wiki,date=date,build_inputs=dict(files=inputs),status='empty',blobs=0,
                                fallback_report=name,fallback_pages=1,fallback_reason_counts={'notice':1},publication_files=files)
                (root/'complete.json').write_text(json.dumps(manifest))
                return manifest
            for title,ns in [('A',100),('B ',100)]:
                seal(title,ns)
                output = base/'report.json'
                args = ['audit','--root',str(root),'--binary',audit.__file__,'--report',str(output),
                        '--publication-sha256',audit.file_sha256(root/'complete.json')]
                for dump in dumps:
                    args.extend(['--definition-dump',str(dump)])
                with self.subTest(title=title), mock.patch('sys.argv',args), mock.patch.object(
                        audit,'cli_query',side_effect=ValueError('should not reach Reader')) as reader:
                    self.assertEqual(audit.main(),2)
                    result = json.loads(output.read_bytes())
                    self.assertIn('Fallback page absent from selected XML',result['error'])
                    reader.assert_not_called()
                    self.assertIs(result['scan_complete'],False)
                    self.assertNotIn('source_xml_fallback_pages',result)

    def test_matching_fallback_titles_use_one_authenticated_xml_pass_and_resume_without_a_second(self):
        from source_definition_audit import SourceDefinitions
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / 'edition'
            root.mkdir()
            (root/'languages.tsv').write_bytes(b'heading\n')
            wiki, date = 'testwiktionary','20261001'
            dump = base/f'{wiki}-{date}-pages-meta-current.xml.bz2'
            xml = ('<mediawiki><page><title>R&amp;D</title><ns>100</ns><redirect title="Other"/>'
                   '<revision><text>#REDIRECT [[Other]]</text></revision></page>'
                   '<page><title>R&amp;D</title><ns>0</ns><revision><text/></revision></page></mediawiki>')
            packed = bz2.compress(xml.encode())
            dump.write_bytes(packed)
            name = 'fallback-pages.jsonl.gz'
            def select(names):
                data = b''.join(json.dumps(dict(namespace=ns,title=title,reasons=['notice'])).encode()+b'\n'
                                for ns,title in names)
                stored = gzip.compress(data,mtime=0)
                (root/name).write_bytes(stored)
                generation = dict(edition=wiki,date=date,build_inputs=dict(files=[
                    [wiki,date,dump.name,len(packed),hashlib.sha1(packed).hexdigest()]]),
                    fallback_report=name,fallback_pages=len(names),fallback_report_decoded=dict(
                    size=len(data),sha256=hashlib.sha256(data).hexdigest()),publication_files={
                    name:dict(size=len(stored),sha256=hashlib.sha256(stored).hexdigest())})
                (root/'complete.json').write_text(json.dumps(generation))
                titles = {}
                audit.edition_publication.verify_namespace_dispositions(root,generation,xml_titles=titles)
                return titles,dict(pages=len(names),stored_main_source_pages=len(names),report_sha256=generation['publication_files'][name]['sha256'])
            for resumed in (False,True):
                with ExitStack() as resources:
                    cp = audit.AuditCheckpoint(resources,base/'index.db',{'case':'xml fallback titles'})
                    cp.guard = lambda: None
                    titles, proof = select([(0,'R&D'),(100,'R&D')])
                    if resumed:
                        resources.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')))
                    review = SourceDefinitions('',root,[dump],checkpoint=cp,fallback_titles=titles)
                    self.assertEqual(review.xml_fallback_pages,proof)
                    self.assertEqual(titles,{})
                    self.assertFalse(review.has_definitions)
            with ExitStack() as resources:
                cp = audit.AuditCheckpoint(resources,base/'index.db',{'case':'xml fallback titles'})
                titles,_ = select([(0,'Other'),(100,'R&D')])
                with self.assertRaisesRegex(ValueError,'checkpoint XML fallback evidence differs'):
                    SourceDefinitions('',root,[dump],checkpoint=cp,fallback_titles=titles)
            # A final dump digest mismatch must not commit an XML census
            # even when every expected title was seen before EOF.
            titles,_ = select([(0,'R&D'),(100,'R&D')])
            bad = json.loads((root/'complete.json').read_bytes())
            bad['build_inputs']['files'][0][4] = '0'*40
            (root/'complete.json').write_text(json.dumps(bad))
            with ExitStack() as resources:
                cp = audit.AuditCheckpoint(resources,base/'bad.db',{'case':'xml digest'})
                cp.guard = lambda: None
                with self.assertRaisesRegex(ValueError,'Dump SHA-1 differs'):
                    SourceDefinitions('',root,[dump],checkpoint=cp,fallback_titles=titles)
                self.assertIsNone(cp.get('source_index'))
                self.assertIsNone(cp.get('xml_fallback_pages'))

    def test_fallback_identity_must_belong_to_a_stored_main_revision(self):
        from source_definition_audit import SourceDefinitions
        with tempfile.TemporaryDirectory() as td:
            root=Path(td)
            (root/'languages.tsv').write_text('heading\n')
            # Same titles, counts and namespace. An available neighbour does
            # not supply bytes for a fallback attributed to a withheld page.
            sources=[('Present','<text>definition</text>'), ('Empty','<text bytes="0"/>'),
                ('Deleted','<text deleted="deleted"/>'), ('Remote','<text location="tt:7"/>'),
                ('OtherSlot','<content><role>extra</role><text>x</text></content>'),
                ('SizeOnly','<text bytes="7"/>'), ('Multiple','<text>x</text><text>y</text>'),
                ('Duplicate','<text deleted="deleted"/>'), ('Duplicate','<text>x</text>')]
            xml='<mediawiki xmlns="urn:mw">'+''.join(f'<page><title>{t}</title><ns>0</ns><revision><model>wikitext</model>'
                f'<format>text/x-wiki</format>{text}</revision></page>' for t,text in sources)+'</mediawiki>'
            dump=root/'testwiktionary-20261001-pages-meta-current.xml.bz2'
            packed=bz2.compress(xml.encode()); dump.write_bytes(packed)
            files=[['testwiktionary','20261001',dump.name,len(packed),hashlib.sha1(packed).hexdigest()]]
            name='fallback-pages.jsonl'
            def select(title):
                data=json.dumps(dict(namespace=0,title=title,reasons=['notice'])).encode()+b'\n'
                (root/name).write_bytes(data)
                manifest=dict(edition='testwiktionary',date='20261001',build_inputs={'files':files},
                    fallback_pages=1,fallback_report=name,publication_files={name:dict(size=len(data),sha256=hashlib.sha256(data).hexdigest())})
                (root/'complete.json').write_text(json.dumps(manifest))
                titles={}
                audit.edition_publication.verify_namespace_dispositions(root,manifest,xml_titles=titles)
                return titles
            for title in ('Deleted','Remote','OtherSlot','SizeOnly','Multiple'):
                with self.subTest(title=title),self.assertRaisesRegex(ValueError,'stored main revision'):
                    SourceDefinitions('',root,[dump],fallback_titles=select(title)).close()
            for title in ('Present','Empty','Duplicate'):
                with closing(SourceDefinitions('',root,[dump],fallback_titles=select(title))) as review:
                    self.assertEqual(review.xml_fallback_pages['stored_main_source_pages'],1)

    def test_xml_main_slot_availability_bounds_are_bound_and_resumable(self):
        from source_definition_audit import SourceDefinitions
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\nEnglish\n')
            model = '<model>wikitext</model><format>text/x-wiki</format>'
            extra = '<content><role>aux</role>'+model+'<text>side slot</text></content>'
            revisions = [model+'<text>==English==\n===Noun===\n# A green tree.</text>', model+'<text bytes="0"/>',
                model+'<text deleted="deleted">==English==\n===Noun===\n# Hidden text.</text>', model+'<text location="tt:7"/>',
                model+'<text bytes="3"/>', model+extra,
                '<model>json</model><format>application/json</format><text>{}</text>',
                model+'<text>a</text><text>b</text>']
            xml = ''.join(f'<page><ns>0</ns><title>T{i}</title><revision>{rev}</revision></page>'
                          for i,rev in enumerate(revisions))
            data = bz2.compress(('<mediawiki xmlns="urn:mw">'+xml+'</mediawiki>').encode())
            dump = root/'testwiktionary-20261001-pages-meta-current.xml.bz2'
            dump.write_bytes(data)
            files = [['testwiktionary','20261001',dump.name,len(data),hashlib.sha1(data).hexdigest()]]
            (root/'complete.json').write_text(json.dumps(dict(edition='testwiktionary',date='20261001',build_inputs={'files':files})))
            for resume in (False,True):
                with ExitStack() as resources:
                    cp = audit.AuditCheckpoint(resources,root/'state.db',{'test':'stored main source'})
                    cp.guard = lambda: None
                    if resume:
                        resources.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('XML replay')))
                    source = resources.enter_context(closing(SourceDefinitions('',root,[dump],checkpoint=cp)))
                    self.assertEqual(source.source_availability,{'0':[2,2]})
                    self.assertEqual(list(source.db.execute('SELECT title FROM sense')), [('T0',)])
                    def check(kind,count):
                        row = dict(id=0,kind=kind,input_rows=8,source_unavailable_rows=count)
                        audit.edition_publication.verify_namespace_input_rows([row],source.namespace_rows,'selected XML dumps',
                            availability=source.source_availability)
                    for n in (2,6): check('language',n)
                    for n in (0,7):
                        with self.assertRaisesRegex(ValueError,'Namespace 0 source availability.*2..6'):
                            check('language',n)
                    reader = mock.Mock(side_effect=AssertionError('Reader called for false empty edition'))
                    row = dict(kind='language',id=0,input_rows=8,source_unavailable_rows=8)
                    with self.assertRaisesRegex(ValueError,'source availability differs from selected XML dumps'):
                        audit.scan(root,reader,validated_coverage=([row],[]),source_namespace_rows=source.namespace_rows,
                                   source_availability=source.source_availability)
                    reader.assert_not_called()
                    check(None,0)  # compile-only pages are not counted as missing by the writer

    def test_xml_redirect_census_bounds_outputs_in_each_namespace_after_resume(self):
        from source_definition_audit import SourceDefinitions
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root/'languages.tsv').write_text('heading\n')
            xml = '<mediawiki xmlns="urn:mw">'
            for i,(ns,redirect) in enumerate([(0,True),(0,False),(0,False),(100,True),(100,True)]):
                edge = '<redirect title="Exact &amp; target"/>' if redirect else ''
                xml += (f'<page><title>T{i}</title><ns>{ns}</ns><id>{i+1}</id>{edge}'
                    '<revision><id>9</id><text>&lt;redirect title="prose"/&gt;</text></revision></page>')
            data = bz2.compress((xml+'</mediawiki>').encode())
            dump = root/'testwiktionary-20261001-pages-meta-current.xml.bz2'
            dump.write_bytes(data)
            files = [['testwiktionary','20261001',dump.name,len(data),hashlib.sha1(data).hexdigest()]]
            (root/'complete.json').write_text(json.dumps(dict(edition='testwiktionary',date='20261001',build_inputs={'files':files})))
            for resume in (False,True):
                with ExitStack() as resources:
                    cp = audit.AuditCheckpoint(resources,root/'state.db',{'test':'source redirects'})
                    cp.guard = lambda: None
                    if resume:
                        resources.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')))
                    source = resources.enter_context(closing(SourceDefinitions('',root,[dump],checkpoint=cp)))
                    self.assertEqual(source.redirect_rows,{'0':1,'100':2})
                    def check(main,feature,completed=3):
                        rows = [dict(id=0,input_rows=3,expanded_pages=completed-1,fallback_pages=1,alias_pages=main),
                                dict(id=100,input_rows=2,expanded_pages=2,fallback_pages=0,alias_pages=feature)]
                        audit.edition_publication.verify_namespace_input_rows(rows,source.namespace_rows,'selected XML dumps',
                            redirect_rows=source.redirect_rows)
                    check(1,2)
                    check(0,2,2)  # The non-emitted page might have been the redirect.
                    check(1,2,2)  # Or an ordinary page might have been excluded.
                    for main,feature in [(2,1),(0,2)]:
                        with self.assertRaisesRegex(ValueError,'Namespace 0 redirect count.*selected XML dumps'):
                            check(main,feature)
                    with self.assertRaisesRegex(ValueError,'Namespace 100 redirect count'):
                        check(1,1)

    def test_catalogless_empty_summary_binds_the_xml_actually_read(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            root = base / 'edition'
            root.mkdir()
            edition, date = 'akwiktionary', '20261001'
            # Private compressed source, not the dated Akan archive.
            dump = base / f'{edition}-{date}-pages-meta-current.xml.bz2'
            dump.write_bytes(bz2.compress(b'<mediawiki><page><title>Template:A</title><ns>10</ns><id>2</id>'
                                          b'<revision><id>9</id><text>A</text></revision></page></mediawiki>'))
            member = [edition, date, dump.name, dump.stat().st_size, hashlib.sha1(dump.read_bytes()).hexdigest()]
            source_hash = audit.edition_publication._inventory_digest([member])
            page = root / 'page-coverage.json'
            page.write_text(json.dumps(dict(version=1, start_page=0, requested_limit=None, index_byte_offset=0,
                pages_seen=1, expected_input_pages=1, page_index_rows=1,
                page_index_identity=dict(device_major=0, device_minor=1, inode=1, size=12, mtime_ns=1))))
            counts = dict(input_rows=1, compile_only_rows=1, source_unavailable_rows=0, dispatched_rows=0,
                          expanded_pages=0, fallback_pages=0, duplicate_rows=0)
            ns = root / 'namespace-coverage.json'
            ns.write_text(json.dumps(dict(version=1,namespaces=[dict(counts,id=10,name='Template',kind=None)])))
            manifest = root / 'complete.json'
            manifest.write_text(json.dumps(dict(edition=edition,date=date,status='empty',blobs=0,input_pages=1,
                build_inputs=dict(files=[member]),namespace_coverage_report=ns.name,namespace_coverage_totals=counts,
                publication_files={p.name:dict(size=p.stat().st_size,sha256=audit.file_sha256(p)) for p in (ns,page)})))
            binary = base / 'reader'
            binary.touch()
            seal = audit.file_sha256(manifest)
            full = base / 'scan.json'
            args = ['audit','--root',str(root),'--binary',str(binary),'--report',str(full),'--summary-json',
                    '--publication-sha256',seal,'--source-inventory-sha256',source_hash,'--definition-dump',str(dump)]
            summary = io.StringIO()
            # Only the empty language catalog reply is controlled. The CLI,
            # sealed intake, compressed XML parser and both reports are real.
            with mock.patch('sys.argv',args), mock.patch('sys.stdout',summary), mock.patch.object(
                    audit,'cli_query',return_value={'languages':[],'accounting':[]}) as query:
                self.assertEqual(audit.main(),0,summary.getvalue())
            self.assertEqual([call.args[2:] for call in query.call_args_list],[('languages',)])
            for result in (json.loads(full.read_bytes()),json.loads(summary.getvalue())):
                self.assertTrue(result['scan_complete'])
                self.assertEqual(result['publication_manifest_sha256'],seal)
                self.assertEqual(result['source_inventory_sha256'],source_hash)
                self.assertEqual(result['records'],0)
                proof = result['source_xml_page_coverage']
                self.assertEqual(proof['namespace_rows'],{'10':1})
                self.assertEqual(proof['single_empty_xml'],dict(name=dump.name,bytes=member[3],sha1=member[4],
                                                               sha256=audit.file_sha256(dump)))
            self.assertFalse((root/'languages.tsv').exists())

    def test_authenticated_multipart_xml_refuses_an_omitted_page_or_moved_namespace_before_reader(self):
        from source_definition_audit import SourceDefinitions
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / 'edition'
            root.mkdir()
            catalog = root / 'languages.tsv'
            catalog.write_bytes(b'heading\n')
            binary = base / 'unused-reader'
            binary.touch()
            files, dumps = [], []
            edition, date = 'testwiktionary', '20261001'
            # No compiled edition is needed: both negative cases must fail
            # before the Reader sees a request, even with zero eligible senses.
            for number, namespace in [(1,0), (2,10)]:
                dump = base / f'{edition}-{date}-pages-meta-current.xml-p{number}p{number}.bz2'
                marker = '<redirect title="Template:Else"/>' if namespace == 10 else ''
                xml = (f'<mediawiki><page><title>page{number}</title><id>{number}</id><ns>{namespace}</ns>{marker}'
                       '<revision><id>10</id><text>{{template}}</text></revision></page></mediawiki>')
                data = bz2.compress(xml.encode())
                dump.write_bytes(data)
                dumps.append(dump)
                files.append([edition,date,dump.name,len(data),hashlib.sha1(data).hexdigest()])
            complete = root / 'complete.json'
            coverage = root / 'page-coverage.json'
            namespaces = root / 'namespace-coverage.json'
            def seal(total, main):
                coverage.write_text(json.dumps(dict(version=1,start_page=0,requested_limit=None,index_byte_offset=0,
                    pages_seen=total,expected_input_pages=total,page_index_rows=total,
                    page_index_identity=dict(device_major=0,device_minor=1,inode=1,size=12,mtime_ns=1))))
                counters = dict(input_rows=main,compile_only_rows=0,source_unavailable_rows=main,dispatched_rows=0,
                                expanded_pages=0,fallback_pages=0,duplicate_rows=0)
                other = dict.fromkeys(counters,0)
                other.update(input_rows=total-main,compile_only_rows=total-main)
                rows = [dict(counters,id=0,name='',kind='language'),dict(other,id=10,name='Template',kind=None)]
                namespaces.write_text(json.dumps(dict(version=1,namespaces=rows)))
                members = {p.name:dict(size=p.stat().st_size,sha256=audit.file_sha256(p))
                           for p in (catalog,coverage,namespaces)}
                complete.write_text(json.dumps(dict(edition=edition,date=date,status='empty',blobs=0,
                    publication_files=members,build_inputs=dict(files=files),input_pages=total,
                    namespace_coverage_report=namespaces.name,
                    namespace_coverage_totals={k:n+other[k] for k,n in counters.items()})))
            seal(2,1)
            for resume in (False,True):
                with ExitStack() as resources:
                    cp = audit.AuditCheckpoint(resources,base/'source.db',{'case':'source rows'})
                    cp.guard = lambda: None
                    if resume:
                        resources.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('replayed XML')))
                    review = SourceDefinitions('',root,dumps,checkpoint=cp)
                    self.assertFalse(review.has_definitions)
                    self.assertEqual(review.report()['namespace_rows'],{'0':1,'10':1})
                    self.assertIsNone(review.single_empty_xml)
            for total, main, error in [(1,1,'expected 2, got 1'),(2,0,'Namespace 0 differs from selected XML dumps')]:
                seal(total,main)
                output = base/'audit.json'
                args = ['audit','--root',str(root),'--binary',str(binary),'--report',str(output),
                        '--publication-sha256',audit.file_sha256(complete)]
                for dump in dumps:
                    args.extend(['--definition-dump',str(dump)])
                with self.subTest(total=total), mock.patch('sys.argv',args), mock.patch.object(audit,'cli_query') as query:
                    self.assertEqual(audit.main(),2)
                    query.assert_not_called()
                    record = json.loads(output.read_bytes())
                    self.assertFalse(record['scan_complete'])
                    self.assertIn(error,record['error'])
                    self.assertNotIn('source_xml_page_coverage',record)

            seal(2,1)
            args[args.index('--publication-sha256')+1] = audit.file_sha256(complete)
            summary = io.StringIO()
            with Fixture() as reader, mock.patch('sys.argv',args+['--summary-json']), mock.patch('sys.stdout',summary), \
                    mock.patch.object(audit,'cli_query',side_effect=lambda _binary,_root,*parts:reader.query(*parts)):
                self.assertEqual(audit.main(),0)
            self.assertEqual(json.loads(summary.getvalue())['source_xml_page_coverage']['redirect_rows'],{'10':1})
            # Same authenticated page and namespace totals, but the one main
            # source is ordinary while the producer claims to have emitted DAL1.
            seal(2,1)
            manifest = json.loads(complete.read_bytes())
            claimed = json.loads(namespaces.read_bytes())
            for row in claimed['namespaces']:
                main = int(row['id'] == 0)
                row.update(alias_pages=main, expanded_pages=main, dispatched_rows=main, source_unavailable_rows=0)
            manifest['namespace_coverage_totals'].update(alias_pages=1,expanded_pages=1,dispatched_rows=1,source_unavailable_rows=0)
            namespaces.write_text(json.dumps(claimed))
            manifest['publication_files'][namespaces.name] = dict(size=namespaces.stat().st_size,sha256=audit.file_sha256(namespaces))
            complete.write_text(json.dumps(manifest))
            args[args.index('--publication-sha256')+1] = audit.file_sha256(complete)
            with mock.patch('sys.argv',args), mock.patch.object(audit,'cli_query') as query:
                self.assertEqual(audit.main(),2)
                query.assert_not_called()
            self.assertIn('Namespace 0 redirect count differs from selected XML dumps',json.loads(output.read_bytes())['error'])

    def test_whole_edition_audit_refuses_rehashed_partial_coverage_before_reader(self):
        identity = dict(device_major=1, device_minor=0, inode=2, size=1234, mtime_ns=1234567890123456789)
        full = dict(version=1, start_page=0, requested_limit=None, index_byte_offset=0, pages_seen=500,
                    expected_input_pages=500, page_index_rows=500, page_index_identity=identity)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            page_report = root / 'page-coverage.json'
            complete = root / 'complete.json'
            result = Path(tmp) / 'audit.json'
            def seal(record, **changes):
                page_report.write_text(json.dumps(record))
                entry = dict(size=page_report.stat().st_size, sha256=audit.file_sha256(page_report))
                manifest = dict(edition='gvwiktionary', date='20261001', status='empty', blobs=0, input_pages=500,
                                page_coverage_report=page_report.name, publication_files={page_report.name:entry})
                manifest.update(changes)
                complete.write_text(json.dumps(manifest))
                return manifest

            audit.edition_publication.verify_whole_page_coverage(root, seal(full))
            name='gvwiktionary-20261001-pages-meta-current.xml.bz2'
            original=json.loads(audit.edition_publication.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())['single_xml_members'][name]
            selected=dict(build_inputs={'files':[['gvwiktionary','20261001',name,original['size'],original['sha1']]]},
                          input_pages=1560)
            indexed=dict(full,pages_seen=1560,page_index_rows=1560,expected_input_pages=1560,
                         page_index_sha256='fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
            for key in ('absolute_sum256','shape_sum256'):
                proof={key:original['original_text_ranges'][key]}
                claimed=dict(indexed,reviewed_text_ranges=proof)
                self.assertEqual(audit.edition_publication.verify_whole_page_coverage(root,seal(claimed,**selected)),claimed)
                for wrong in [{key:'0'*64},dict(proof,extra=1),None]:
                    with self.assertRaisesRegex(ValueError,'text ranges differ'):
                        audit.edition_publication.verify_whole_page_coverage(root,seal(dict(indexed,reviewed_text_ranges=wrong),**selected))
                with self.assertRaisesRegex(ValueError,'text ranges differ'):
                    audit.edition_publication.verify_whole_page_coverage(root,seal(claimed,input_pages=1560))
            for record, changes, error in [
                    (dict(full, start_page=430, requested_limit=10, pages_seen=10), {}, 'Page selection mismatch'),
                    (dict(full, pages_seen=499), {}, 'Incomplete page coverage'),
                    (dict(full, expected_input_pages=501), {}, 'Unverified total page coverage'),
                    (dict(full, page_index_rows=501), {}, 'Inconsistent index page total'),
                    (full, dict(input_pages=True), 'no matching whole-edition'),
                    (full, dict(page_coverage_report='other.json'), 'no matching whole-edition'),
                    (full, dict(publication_files={}), 'no matching whole-edition')]:
                with self.subTest(error=error):
                    seal(record, **changes)
                    args = ['audit','--root',str(root),'--binary',str(Path(tmp) / 'unused-reader'),
                            '--report',str(result),'--publication-sha256',audit.file_sha256(complete)]
                    with mock.patch('sys.argv', args), mock.patch.object(audit, 'cli_query') as query:
                        self.assertEqual(audit.main(), 2)
                        query.assert_not_called()
                    report = json.loads(result.read_bytes())
                    self.assertFalse(report['scan_complete'])
                    self.assertIn(error, report['error'])


class PublicationNamespaceTests(unittest.TestCase):
    def test_sealed_fallback_dispositions_require_the_actual_rows(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def seal(data):
                return dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
            def write(name, data):
                (root/name).write_bytes(data)
                return seal(data)
            base = dict(input_rows=1, compile_only_rows=0, source_unavailable_rows=0,
                        dispatched_rows=1, expanded_pages=0, fallback_pages=1, duplicate_rows=0)
            totals = {k: v*2 for k,v in base.items()}
            rows = [dict(base, id=0, name='', kind='language'), dict(base, id=100, name='Appendix', kind='supplemental')]
            ns = 'namespace-coverage.json'
            namespace = write(ns,json.dumps(dict(version=1,namespaces=rows)).encode())
            plain = 'fallback-pages.jsonl'
            first = dict(namespace=0,title='日',reasons=['notice','rendered_lua_error'])
            other = dict(namespace=100,title='日',reasons=['notice'])
            def verify(records, packed=False, **changes):
                data = b''.join((json.dumps(r,ensure_ascii=False)+'\n').encode() for r in records)
                name = plain+'.gz' if packed else plain
                (root/(plain if packed else plain+'.gz')).unlink(missing_ok=True)
                files = {ns:namespace, name:write(name,gzip.compress(data) if packed else data)}
                manifest = dict(input_pages=2,namespace_coverage_report=ns,namespace_coverage_totals=totals,
                                publication_files=files,fallback_report=name,fallback_pages=2,
                                fallback_reason_counts={'notice':2,'rendered_lua_error':1})
                if packed: manifest['fallback_report_decoded'] = seal(data)
                return audit.edition_publication.verify_namespace_dispositions(root,{**manifest,**changes})
            for packed in (False, True):
                self.assertEqual(verify([first,other],packed),totals)
                with self.assertRaisesRegex(ValueError, 'Namespace fallback'):
                    verify([first,dict(other,namespace=0,title='月')],packed)
                with self.assertRaisesRegex(ValueError, 'Duplicate fallback page'):
                    verify([first,first],packed)
                with self.assertRaisesRegex(ValueError, 'Fallback reason counts'):
                    verify([first,other],packed,fallback_reason_counts={'notice':2,'missing_template':1})
                with self.assertRaisesRegex(ValueError, 'Fallback page count'):
                    verify([first],packed)
                with self.assertRaisesRegex(ValueError, 'Operational expansion timeout'):
                    verify([first,dict(other,reasons=['expansion_error:Timeout'])],packed)
            with self.assertRaisesRegex(ValueError, 'Decoded fallback report'):
                verify([first,other],True,fallback_report_decoded=dict(size=1,sha256='0'*64))
            with self.assertRaisesRegex(ValueError, 'fallback report declaration'):
                verify([first,other],fallback_report='../other')

    def test_operational_worker_failure_is_not_a_sealed_semantic_fallback(self):
        publication = audit.edition_publication
        def descriptor(data):
            return dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for packed in (False, True):
                name = publication.FALLBACK_GZIP_NAME if packed else publication.FALLBACK_REPORT_NAME
                def check(reason):
                    raw = (json.dumps(dict(namespace=0, title='頁', reasons=[reason])) + '\n').encode()
                    wire = gzip.compress(raw) if packed else raw
                    (root / name).write_bytes(wire)
                    manifest = dict(fallback_report=name, fallback_pages=1, fallback_reason_counts={reason:1},
                                    publication_files={name:descriptor(wire)})
                    if packed:
                        manifest['fallback_report_decoded'] = descriptor(raw)
                    return publication.verify_declared_fallback(root, manifest, None)
                for semantic in ('expansion_error:expand:LuaRaised', 'expansion_error:ExpansionFailed',
                                 'expansion_error:expand:InvalidPageIndexHint', 'rendered_lua_error'):
                    self.assertEqual(check(semantic), {0:1})
                for name_part in ('InvalidPageIndex', 'BundleDumpChanged', 'InvalidStoredRedirectTarget',
                                  'InvalidProgramMetadata', 'MissingPoemMetadata', 'FrameTooLarge'):
                    for prefix in ('expansion_error:', 'expansion_error:expand:'):
                        with self.subTest(packed=packed, reason=prefix+name_part):
                            with self.assertRaisesRegex(ValueError, 'Infrastructure expansion failure'):
                                check(prefix + name_part)
                (root / name).unlink()

    def test_empty_fallback_and_both_stored_and_decoded_seals(self):
        verify = audit.edition_publication.verify_namespace_dispositions
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plain, packed = 'fallback-pages.jsonl', 'fallback-pages.jsonl.gz'
            def desc(data):
                return dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())
            def manifest(name, data, count):
                return dict(fallback_pages=count, fallback_report=name, publication_files={name:desc(data)})
            (root/plain).write_bytes(b'')
            self.assertIsNone(verify(root, manifest(plain,b'',0)))
            logical = b'{"namespace":0,"title":"a","reasons":["note"]}'
            (root/plain).write_bytes(logical.replace(b'"a"',b'"b"'))
            with self.assertRaisesRegex(ValueError, 'differs from publication'):
                verify(root, manifest(plain,logical,1))
            stored = gzip.compress(logical)
            (root/packed).write_bytes(stored)
            sealed = dict(manifest(packed,stored,1),fallback_report_decoded=desc(logical))
            with self.assertRaisesRegex(ValueError, 'Ambiguous fallback report'):
                verify(root,sealed)
            (root/plain).unlink()
            self.assertIsNone(verify(root,sealed))
            sealed['publication_files'][packed]['sha256'] = '0'*64
            with self.assertRaisesRegex(ValueError, 'Stored fallback report digest differs'):
                verify(root,sealed)
            with self.assertRaisesRegex(ValueError, 'fallback report declaration'):
                verify(root,{'fallback_reason_counts':{}})

    def test_namespace_report_uses_the_selected_routing_inputs(self):
        fixtures = Path(__file__).parent / 'testdata'
        ti = audit.file_sha256(fixtures / 'ti-heading-owners/namespace-registry.tsv')
        rw = audit.file_sha256(fixtures / 'rw-current-figure-source/namespace-registry.tsv')
        self.assertNotEqual(ti, rw)
        site = hashlib.sha256(b'test site info').hexdigest()
        name = 'namespace-coverage.json'
        pins = {'namespace-registry': ti, 'site-info': site}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def check(report_inputs, *, outer=None, nested=None, used=0):
                counts = dict(input_rows=1, compile_only_rows=0, source_unavailable_rows=1-used,
                              dispatched_rows=0, expanded_pages=0, fallback_pages=0, duplicate_rows=0,
                              site_metadata_rows=used)
                data = json.dumps(dict(version=1, namespaces=[dict(counts, id=0, name='', kind='language')],
                                       **report_inputs)).encode()
                (root / name).write_bytes(data)
                manifest = dict(input_pages=1, namespace_coverage_report=name, namespace_coverage_totals=counts,
                                publication_files={name:dict(size=len(data), sha256=hashlib.sha256(data).hexdigest())})
                if outer is not None:
                    manifest['auxiliary_snapshot_sha256'] = outer
                if nested is not None:
                    manifest['build_inputs'] = {'auxiliary_snapshot_sha256': nested}
                return audit.edition_publication.verify_namespace_dispositions(root, manifest)

            selected = dict(registry_sha256=ti)
            self.assertEqual(check(selected, outer=pins, nested=pins)['source_unavailable_rows'], 1)
            for outer, nested in [(pins, None), (None, pins), ({'namespace-registry':rw}, pins)]:
                with self.subTest(outer=outer, nested=nested), self.assertRaisesRegex(ValueError, 'registry mismatch'):
                    check(dict(registry_sha256=rw), outer=outer, nested=nested)
            with self.assertRaisesRegex(ValueError, 'registry mismatch'):
                check({}, nested=pins)
            selected_site = dict(selected, site_info_sha256=site)
            self.assertEqual(check(selected_site, nested=pins, used=1)['site_metadata_rows'], 1)
            with self.assertRaisesRegex(ValueError, 'authority differs'):
                check(selected_site, outer={'site-info':rw}, nested=pins, used=1)
            with self.assertRaisesRegex(ValueError, 'Missing site metadata'):
                check(selected, nested=pins, used=1)
            with self.assertRaisesRegex(ValueError, 'Unused site metadata'):
                check(selected_site, nested=pins)

    def test_one_canonical_homepage_cannot_dispose_multiple_nonredirect_entries(self):
        # isSiteMetadata compares each terminal's page+revision identity to one
        # canonical page. Distinct nonredirects terminate on themselves.
        p = audit.edition_publication
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def compare(redirects, aliases, missing_redirects):
                counts = dict(input_rows=5,compile_only_rows=0,source_unavailable_rows=1,site_metadata_rows=2,
                              dispatched_rows=2,duplicate_rows=0,expanded_pages=2,fallback_pages=0)
                if aliases is not None: counts['alias_pages'] = aliases
                site = 'c'*64; name = 'namespace-coverage.json'
                data = json.dumps(dict(version=1,site_info_sha256=site,
                    namespaces=[dict(counts,id=0,name='',kind='language')])).encode()
                (root/name).write_bytes(data)
                manifest = dict(input_pages=5,namespace_coverage_report=name,namespace_coverage_totals=counts,
                    publication_files={name:dict(size=len(data),sha256=hashlib.sha256(data).hexdigest())},
                    build_inputs={'auxiliary_snapshot_sha256':{'site-info':site}})
                census = dict(namespace_rows={'0':5},rows_without_source={'0':1},redirect_rows={'0':redirects})
                if missing_redirects is not None:
                    census['redirect_rows_without_source']={'0':missing_redirects}
                return p.verify_namespace_dispositions(root,manifest,producer_index=census)
            self.assertEqual(compare(1,0,0)['site_metadata_rows'],2)  # canonical + redirect, two ordinary outputs
            self.assertEqual(compare(2,1,0)['alias_pages'],1)        # distinct redirect supplies the alias
            self.assertEqual(compare(2,1,None)['alias_pages'],1)     # overlap unknown, still possible
            with self.assertRaisesRegex(ValueError,'site metadata'): compare(0,None,0)
            for redirects,missing in [(1,0),(2,1)]:
                with self.subTest(redirects=redirects), self.assertRaisesRegex(ValueError,'redirect count'):
                    compare(redirects,1,missing)

    def test_namespace_dispositions_are_bound_before_invoking_reader(self):
        main = dict(input_rows=2, compile_only_rows=0, source_unavailable_rows=1, dispatched_rows=1,
                    expanded_pages=0, fallback_pages=1, duplicate_rows=0, alias_pages=1, site_metadata_rows=0)
        template = dict.fromkeys(main, 0)
        template.update(input_rows=3, compile_only_rows=3)
        rows = [dict(main, id=0, name='', kind='language'), dict(template, id=10, name='Template', kind=None)]
        totals = {key: count + template[key] for key, count in main.items()}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            name = 'namespace-coverage.json'
            page = root / 'page-coverage.json'
            page.write_text(json.dumps(dict(version=1, start_page=0, requested_limit=None, index_byte_offset=0,
                pages_seen=5, expected_input_pages=5, page_index_identity=dict(device_major=0, device_minor=1,
                                                                              inode=1, size=50, mtime_ns=2))))
            def seal(report_rows, version=1, **changes):
                report = root / name
                report.write_text(json.dumps(dict(version=version, namespaces=report_rows)))
                inventory = {f.name:dict(size=f.stat().st_size, sha256=audit.file_sha256(f)) for f in (report,page)}
                manifest = dict(edition='testwiktionary',date='20261001',status='empty',blobs=0,input_pages=5,
                                namespace_coverage_report=name,namespace_coverage_totals=totals,fallback_pages=1,
                                publication_files=inventory)
                manifest.update(changes)
                (root/'complete.json').write_text(json.dumps(manifest))
                return manifest
            self.assertEqual(audit.edition_publication.verify_namespace_dispositions(root, seal(rows)), totals)
            changed = dict(totals, source_unavailable_rows=0, dispatched_rows=2, expanded_pages=1)
            # Both summaries add up to five, but only one describes the sealed namespace rows.
            for report_rows, changes, error in [
                    (rows, dict(namespace_coverage_totals=changed), 'Namespace totals differ'),
                    (rows, dict(namespace_coverage_totals=dict(totals, source_unavailable_rows=True)), 'Namespace totals differ'),
                    (rows, dict(fallback_pages=0), 'Namespace fallback total differs'),
                    ([dict(rows[0], input_rows=3), dict(rows[1], input_rows=2)], {}, 'Incomplete namespace coverage'),
                    (rows, dict(namespace_coverage_report='another.json'), 'Missing publication namespace coverage')]:
                with self.subTest(error=error, changes=changes):
                    seal(report_rows, **changes)
                    report = Path(tmp)/'result.json'
                    argv = ['audit','--root',str(root),'--binary',str(Path(tmp)/'unused-reader'),'--report',str(report),
                            '--publication-sha256',audit.file_sha256(root/'complete.json')]
                    with mock.patch('sys.argv',argv), mock.patch.object(audit,'cli_query') as query:
                        self.assertEqual(audit.main(), 2)
                        query.assert_not_called()
                    result = json.loads(report.read_bytes())
                    self.assertFalse(result['scan_complete'])
                    self.assertIn(error,result['error'])
            manifest = seal(rows)
            (root/name).write_bytes((root/name).read_bytes().replace(b'Template',b'template'))
            with self.assertRaisesRegex(ValueError,'differs from publication inventory'):
                audit.edition_publication.verify_namespace_dispositions(root,manifest)
            self.assertIsNone(audit.edition_publication.verify_namespace_dispositions(root,{}))

    def test_reviewed_rows_are_counted_separately_from_unavailable_source(self):
        counts = dict(input_rows=4, compile_only_rows=0, source_unavailable_rows=1, dispatched_rows=1,
                      expanded_pages=1, fallback_pages=0, duplicate_rows=0, reviewed_nonlexical_rows=2)
        rows = [dict(counts, id=0, name='', kind='language')]
        self.assertEqual(audit.edition_publication.namespace_totals(dict(version=2,namespaces=rows),4),counts)
        with self.assertRaisesRegex(ValueError,'Unexpected reviewed coverage'):
            audit.edition_publication.namespace_totals(dict(version=1,namespaces=rows),4)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            name = 'namespace-coverage.json'
            reviewed_hash = hashlib.sha256(b'test review').hexdigest()
            manifest = dict(input_pages=4, namespace_coverage_totals=counts, namespace_coverage_report=name,
                            build_inputs={'reviewed_nonlexical_sha256':reviewed_hash},
                            publication_files={'reviewed-nonlexical.json':dict(sha256=reviewed_hash)})
            def verify(ids):
                data = json.dumps(dict(version=2,namespaces=rows,reviewed_nonlexical_page_ids=ids,
                                       reviewed_nonlexical_sha256=reviewed_hash)).encode()
                (root/name).write_bytes(data)
                manifest['publication_files'][name] = dict(size=len(data),sha256=hashlib.sha256(data).hexdigest())
                return audit.edition_publication.verify_namespace_dispositions(root, manifest)
            self.assertEqual(verify([12,18]),counts)
            for ids in ([12], [12,12], [18,12], [True,18]):
                with self.subTest(ids=ids), self.assertRaisesRegex(ValueError,'page IDs differ'):
                    verify(ids)
            manifest['build_inputs'].clear()
            with self.assertRaisesRegex(ValueError,'identity differs'):
                verify([12,18])


class PagedCatalogTests(unittest.TestCase):
    def test_bound_scan_enforces_published_language_owners_without_restricting_loose_readers(self):
        # Installed native decoder response, passed through a controlled CLI.
        # No executable, full Malagasy generation or new compilation is implied.
        raw = (Path(__file__).resolve().parents[2]/'desktop/tests/fixtures/mg194-unclassified-ac.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(), 'd423e9cad04c1866d29ce59430080ecac1fd674f2657259949929524202cad0c')
        entry, = json.loads(raw)['entries']
        self.assertEqual((entry['title'],entry['language'],entry['language_code']), ('-ac','Unclassified',''))
        for owner, code, records, error in [
            ('Unclassified','',1,None), ('Unclassified','mg',1,None),
            ('Unclassified ','',1,'unverified publication heading'), ('Unclassified','',0,'empty publication heading'),
        ]:
            with self.subTest(owner=owner,code=code,records=records), Fixture() as f:
                f.language(owner, [dict(entry,language=owner,language_code=code)] if records else [])
                def query(op,*parts):
                    reply = f.query(op,*parts)
                    if op == 'languages':
                        reply.update(schema='dict.languages.v1')
                        reply['accounting'][0].update(code=code, classification='language' if code else 'unverified')
                    return reply
                if error:
                    with ExitStack() as stack:
                        cp = audit.AuditCheckpoint(stack,f.root/'scan.db',{'test':'selected-owner'})
                        self.assertEqual(audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)['records'],records)
                        # Even an existing inventory cannot bypass the selected
                        # publication rule or require another Reader command.
                        def no_query(*parts):
                            self.fail(f'unexpected Reader request: {parts}')
                        with self.assertRaisesRegex(audit.ScanError,error):
                            audit.scan(f.root,no_query,publication=True,checkpoint=cp,checkpoint_guard=lambda:None)
                    with self.assertRaisesRegex(audit.ScanError,error):
                        audit.scan(f.root,query,publication=True)
                else:
                    self.assertEqual(audit.scan(f.root,query,publication=True)['records'],records)

    def test_catalog_code_binds_the_ordinary_export_even_with_the_same_heading_and_key(self):
        import zlib
        packed = (Path(__file__).resolve().parents[2] / 'desktop/tests/fixtures/zh-geoyigsimjo-reader.qz').read_bytes()
        raw = zlib.decompress(packed[4:])
        self.assertEqual(hashlib.sha256(raw).hexdigest(), '3632474a63b5c0969e3f8ea2535d68c73666a06f9aa7b9f03927790d8f64f577')
        entry, = json.loads(raw)['entries']
        owner, code = entry['language'], entry['language_code']
        self.assertEqual((owner, code, entry['title']), ('朝鮮語', 'ko', '거익심조'))
        with Fixture() as fixture:
            fixture.language(owner, [entry])
            catalog_code = code
            def query(op, *parts):
                result = fixture.query(op, *parts)
                if op == 'languages':
                    result.update(schema='dict.languages.v1')
                    result['accounting'][0].update(code=catalog_code, classification='language')
                return result
            result = audit.scan(fixture.root, query)
            self.assertEqual(result['language_catalog_sha256'], 'f2c36930b752ed88c98d2c2d53a6d49ab8b4d81ffb759432b3e983b07f7a6fa3')
            catalog_code = 'ja'
            with self.assertRaisesRegex(audit.ScanError, 'language code'):
                audit.scan(fixture.root, query)
            # An old catalog with no code cannot supply this comparison.
            self.assertNotIn('language_catalog_sha256', audit.scan(fixture.root, fixture.query))
            # The blank code really is an identity, not an absent field.
            entry['language_code'] = catalog_code = ''
            def unverified(op, *parts):
                result = query(op, *parts)
                if op == 'languages':
                    result['accounting'][0]['classification'] = 'unverified'
                return result
            self.assertNotEqual(audit.scan(fixture.root, unverified)['language_catalog_sha256'],
                                result['language_catalog_sha256'])
            del entry['language_code']
            with self.assertRaisesRegex(audit.ScanError, 'language code'):
                audit.scan(fixture.root, unverified)

    def test_joins_empty_exact_and_partial_pages(self):
        owners = [('Afrikaans', 'af', 'language'), ('Translingual', 'mul', 'translingual'),
                  ('未分類', '', 'unverified')]
        for count in range(4):
            with self.subTest(count=count):
                rows = [dict(heading=h, code=c, classification=k, records=i)
                        for i, (h, c, k) in enumerate(owners[:count])]
                calls = []

                def query(command, size_flag, size, offset_flag, offset):
                    calls.append((command, size_flag, size, offset_flag, offset))
                    start = int(offset)
                    return dict(schema='dict.languages.page.v1', offset=start, total_headings=count,
                                accounting=rows[start:start + int(size)])

                catalog = audit.language_catalog(query, 2)
                self.assertEqual([r['heading'] for r in rows], catalog['languages'])
                self.assertEqual(rows, catalog['accounting'])
                self.assertEqual([('languages', '--catalog-page-size', '2', '--offset', str(i))
                                  for i in range(0, max(count, 1), 2)], calls)

    def test_rejects_wrong_or_incomplete_second_page(self):
        first = dict(heading='A', code='en', classification='language', records=0)
        last = dict(first, heading='B')
        for mutation in [dict(schema='other'), dict(offset=True), dict(total_headings=3),
                         dict(accounting=[]), dict(accounting=[first]), dict(accounting=[last, last]),
                         dict(accounting=[dict(last, records=False)]),
                         dict(accounting=[dict(last, classification='unverified')])]:
            with self.subTest(mutation=mutation):
                def query(*args):
                    offset = int(args[-1])
                    page = dict(schema='dict.languages.page.v1', offset=offset, total_headings=2,
                                accounting=[last if offset else first])
                    if offset:
                        page.update(mutation)
                    return page

                with self.assertRaises(audit.ScanError):
                    audit.language_catalog(query, 1)


class PresentationDiagnosticTests(unittest.TestCase):
    def test_retained_lua_dependency_requests_keep_record_owner_exact_key_and_span(self):
        base = Path(__file__).resolve().parents[1] / 'src' / 'encoder'
        # Original normal Reader exports, not generated records or edition passes.
        cases = [
            ('gd-cat-support-reader.json', 'fc3427a5a5651f26e2e50e0679fc9d3a20a5d2bce31b38fe6a36816db4772a81', [
                ('entry.sections[0].blocks[1].spans[0].text', dict(operation='page-link', title='cat')),
                ('entry.references[1].spans[1].text', dict(operation='entity', entity='Q190593'))]),
            ('testdata/zh-estoire-etymology/reader.json', 'ccc129ac9f8412da13267fb1378640397d0bc66c60496cca85c46685acf867af', [
                ('entry.sections[1].blocks[0].spans[0].text', dict(operation='sitelink', entity='Q397', site='zhwiki')),
                ('entry.sections[5].blocks[0].spans[1].text', dict(operation='sitelink', entity='Q35497', site='zhwiki'))]),
        ]
        for name, digest, expected in cases:
            with self.subTest(name=name), Fixture() as fixture:
                raw = (base / name).read_bytes()
                self.assertEqual(hashlib.sha256(raw).hexdigest(), digest)
                entry, = json.loads(raw)['entries']
                fixture.language(entry['language'], [entry])
                report = audit.scan(fixture.root, fixture.query)
                rows = [r for r in report['issues'] if 'missing_input' in r]
                self.assertEqual([(r['path'], r['missing_input']) for r in rows], expected)
                self.assertTrue(all(r['nonwaivable'] and r['title'] == entry['title'] and
                                    r['language'] == entry['language'] for r in rows))
                self.assertEqual(report['status'], 'failed')
                self.assertTrue(report['scan_complete'])

    def test_serbian_glyph_missing_file_input_has_no_invented_filename(self):
        raw = (Path(__file__).resolve().parents[1] / 'src/encoder/testdata/sr-ji-mul210/chinese-reader.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),
                         '6931dcefa5d048090138106d16855d9348b8b34f2e2022b94fc453267a938090')
        entry, = json.loads(raw)['entries']
        self.assertEqual((entry['title'], entry['language']), ('日', 'Кинески'))
        with Fixture() as fixture:
            fixture.language(entry['language'], [entry])
            report = audit.scan(fixture.root, fixture.query)
        glyph = [r for r in report['issues'] if r.get('missing_input',{}).get('operation') == 'expansion']
        self.assertEqual([(r['path'], r['missing_input'], r['nonwaivable']) for r in glyph],
                         [('entry.sections[8].blocks[0].spans[0].text',
                           dict(operation='expansion', error='FileMetadataSnapshotMissing'), True)])

    def test_input_witness_does_not_promote_nearby_prose_or_truncate_the_key(self):
        with Fixture() as f:
            e = f.entry('example','',language='English')
            # An ordinary quoted diagnostic touches a real marked run; the
            # whole field is marked but only the second span identifies an input.
            prefix = 'Lua error in Module:Example: '
            e['preamble_spans'] = [
                dict(kind='text', text='a' * 510 + prefix + 'Wikibase page-link snapshot missing title=Not an input'),
                dict(kind='text', classes='error scribunto-error', text=prefix + 'Wikibase page-link snapshot missing title=cù'),
                dict(kind='text', classes='not-scribunto-error', text=prefix + 'Wikibase entity snapshot missing entity=Q9')]
            f.language('English', [e])
            rows = audit.scan(f.root, f.query)['issues']
            self.assertEqual([(r['path'],r['missing_input']) for r in rows if 'missing_input' in r],
                             [('entry.preamble_spans[1].text',dict(operation='page-link',title='cù'))])
            self.assertTrue(any(r.get('text') == 'a' * 500 for r in rows))

    def test_qt_layout_refusal_counts_distinct_destinations_and_survives_resume(self):
        with Fixture() as fixture, ExitStack() as resources:
            entries = [fixture.entry(title, 'definition', language='Fazyij') for title in ('Chongzuo', 'football')]
            alias = dict(entries[0], redirect=dict(source_title='redirect', target_title='Chongzuo', fragment='', followed=True))
            fixture.language('Fazyij', entries, aliases={'redirect': alias})
            checkpoint = audit.AuditCheckpoint(resources, fixture.root / 'audit.sqlite', {})
            observed = []

            def inspect(entry):
                observed.append(entry['title'])
                return dict(links=1, tables=1, tallest_table_rows=3,
                            error='geometry refused' if entry['title'] == 'football' else '')

            def run():
                kinds = iter(('issues', 'annotations'))
                return audit.scan(fixture.root, fixture.query, inspect_layout=inspect,
                                  checkpoint=checkpoint, checkpoint_guard=lambda: None,
                                  row_factory=lambda: checkpoint.rows(next(kinds), paged=True))

            for _ in range(2):
                report = run()
                self.assertEqual(observed, ['Chongzuo', 'football'])
                self.assertEqual(report['duplicate_destinations'], 1)
                counts = report['views'][0]['qt_layout']
                self.assertEqual([counts[key] for key in ('records', 'failures', 'links', 'tables', 'tallest_table_rows')],
                                 [2, 1, 2, 2, 3])
                self.assertGreaterEqual(counts['reader_round_trip_ns'], counts['slowest_ns'])
                self.assertIn(counts['slowest_title'], observed)
                self.assertEqual(counts['reasons'], {'renderer exception': 1})
                self.assertEqual(report['status'], 'failed')
                issues = json.loads(''.join(report['issues'].chunks(audit.nested_json, audit.row_body)))
                self.assertEqual(len(issues), 1)
                self.assertEqual(issues[0]['categories'], ['qt-reader-layout'])
                self.assertEqual(issues[0]['layout']['error'], 'geometry refused')
                self.assertEqual(issues[0]['title'], 'football')
                self.assertEqual(issues[0]['member'], 'languages/' + hashlib.sha256(b'Fazyij').hexdigest() + '.wikblb')

    def test_two_language_owners_cannot_cover_a_missing_main_title(self):
        for checkpointed in (False, True):
            for omit in (False, True):
                with self.subTest(checkpoint=checkpointed, omit=omit), Fixture() as f, ExitStack() as resources:
                    # The two Zhuang source pages each declare French and English.
                    titles = ['Chongzuo'] if omit else ['Chongzuo', 'football']
                    for owner in ('Fazyij', 'Yinghyij'):
                        f.language(owner, [f.entry(t, 'word', language=owner) for t in titles])
                    row = dict(id=0, kind='language', expanded_pages=1, fallback_pages=1, alias_pages=0)
                    (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1, namespaces=[row])))
                    checkpoint = audit.AuditCheckpoint(resources, f.root / 'check.sqlite', {}) if checkpointed else None
                    result = audit.scan(f.root, f.query, checkpoint=checkpoint, checkpoint_guard=lambda: None)
                    self.assertEqual(result['main_title_counts'], dict(expected_distinct=2, observed_distinct=len(titles)))
                    self.assertIs(result['main_title_count_mismatch'], omit)
                    self.assertEqual(result['status'], 'failed' if omit else 'passed')
                    self.assertFalse(result['semantic_acceptance'])

    def test_alias_coverage_counts_source_matches_in_each_reader_view(self):
        # Both language views expose the main alias directory. A missing alias in
        # one cannot be compensated by an extra match in the other or by language bodies.
        for observed in [(1,1), (1,0), (0,2)]:
            with self.subTest(observed=observed), Fixture() as f:
                rows = [dict(id=0,kind='language',expanded_pages=1,fallback_pages=1,alias_pages=1),
                        dict(id=100,kind='supplemental',expanded_pages=2,fallback_pages=0,alias_pages=1)]
                (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1,namespaces=rows)))
                (f.root / 'aliases.wikblb').touch()
                for owner,count in zip(('L1','L2'),observed):
                    target = f.entry('abandon','word',language=owner)
                    aliases = {title:dict(target,redirect=dict(source_title=title,target_title='abandon',fragment='', followed=True))
                               for title in ('Abandon','ABANDON')[:count]}
                    f.language(owner,[target],aliases)
                dest = f.entry('Appendix:Word','word',kind='supplemental')
                redirect = f.entry('Appendix:Old','word',kind='alias')
                redirect['redirect'] = dict(source_title='Appendix:Old',target_title='missing',fragment='', followed=False)
                f.feature('supplemental',[dest,redirect])
                result = audit.scan(f.root,f.query)
                self.assertFalse(result['main_title_count_mismatch'])
                self.assertEqual(result['status'],'passed' if observed == (1,1) else 'failed')
                self.assertEqual(result['alias_count_mismatches'], [
                    dict(kind='language',language=owner,expected=1,observed=count)
                    for owner,count in zip(('L1','L2'),observed) if count != 1])

    def test_redirect_cannot_stand_in_for_another_headings_ordinary_record(self):
        for coverage in (False, True):
            for moved in (False, True):
                with self.subTest(coverage=coverage, moved=moved), Fixture() as f:
                    for owner in ('L1', 'L2'):
                        shared = f.entry('shared', 'shared definition', language=owner)
                        ordinary = [shared]
                        if owner == 'L1':
                            ordinary.append(f.entry('only', 'second definition', language=owner))
                        alias = dict(shared, redirect=dict(source_title='old', target_title='shared', fragment='', followed=True))
                        f.language(owner, ordinary, aliases={'old':alias})
                    if coverage:
                        row = dict(id=0, kind='language', expanded_pages=2, fallback_pages=1, alias_pages=1)
                        (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1,namespaces=[row])))
                    if moved:
                        record = f.tables['language', 'L1'].pop('only')
                        f.tables['language', 'L2']['only'] = dict(record, language='L2')
                    result = audit.scan(f.root, f.query)
                    self.assertEqual(result['search_matches'], 5)
                    if coverage:
                        self.assertFalse(result['main_title_count_mismatch'])
                        self.assertEqual(result['alias_count_mismatches'], [])
                    self.assertEqual(result['status'], 'failed' if moved else 'passed')
                    self.assertEqual(result['language_record_count_mismatches'], [
                        dict(language='L1', expected=2, observed=1),
                        dict(language='L2', expected=1, observed=2),
                    ] if moved else [])

    def test_missing_alias_only_language_view_cannot_pass_as_an_empty_edition(self):
        with Fixture() as f:
            row = dict(id=0,kind='language',expanded_pages=1,fallback_pages=0,alias_pages=1)
            (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1,namespaces=[row])))
            result = audit.scan(f.root,f.query)
            self.assertEqual(result['view_count'],0)
            self.assertFalse(result['main_title_count_mismatch'])
            self.assertEqual(result['status'],'failed')
            self.assertEqual(result['alias_count_mismatches'], [
                dict(kind='language',language=None,expected=1,observed=None)])

    def test_distinct_main_titles_use_binary_unicode_identity(self):
        for checkpointed in (False, True):
            with self.subTest(checkpointed=checkpointed), Fixture() as f, ExitStack() as resources:
                titles = ['É', 'é', 'E\u0301']
                f.language('Lang', [f.entry(title, 'word', language='Lang') for title in titles])
                row = dict(id=0, kind='language', expanded_pages=3, fallback_pages=0, alias_pages=0)
                (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1, namespaces=[row])))
                checkpoint = audit.AuditCheckpoint(resources, f.root / 'check.sqlite', {}) if checkpointed else None
                result = audit.scan(f.root, f.query, checkpoint=checkpoint, checkpoint_guard=lambda: None)
                self.assertEqual(result['main_title_counts'], dict(expected_distinct=3, observed_distinct=3))
                self.assertFalse(result['main_title_count_mismatch'])

    def test_legacy_main_page_coverage_counts_source_keys_across_owners_and_restarts(self):
        for checkpointed in (False, True):
            for missing in (False, True):
                with self.subTest(checkpointed=checkpointed, missing=missing), Fixture() as f, ExitStack() as resources:
                    row = dict(id=0, kind='language', expanded_pages=2, fallback_pages=1)
                    (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1, namespaces=[row])))
                    for owner in ('L1', 'L2'):
                        target = f.entry('旅路', 'path', language=owner)
                        entry = f.entry('たびぢ', 'historical spelling', language=owner)
                        alias = dict(target, redirect=dict(source_title='たびじ', target_title='旅路', fragment='', followed=True))
                        f.language(owner, [target,entry], aliases={} if missing else {'たびじ':alias})
                    f.page_size = 1
                    checkpoint = None
                    if checkpointed:
                        db = f.root / 'checkpoint.sqlite'
                        def interrupt(*parts):
                            if parts[0] == 'export' and 'L2' in parts:
                                raise InterruptedError('stop during second owner')
                            return f.query(*parts)
                        with ExitStack() as first:
                            partial = audit.AuditCheckpoint(first, db, {})
                            with self.assertRaises(InterruptedError):
                                audit.scan(f.root, interrupt, checkpoint=partial, checkpoint_guard=lambda:None)
                        checkpoint = audit.AuditCheckpoint(resources, db, {})
                    calls = []
                    def query(*parts):
                        calls.append(parts[0])
                        return f.query(*parts)
                    result = audit.scan(f.root, query, checkpoint=checkpoint, checkpoint_guard=lambda:None)
                    counts = dict(basis='source_keys_including_aliases', expected_distinct=3,
                                  observed_distinct=2 if missing else 3)
                    self.assertEqual(result['main_title_counts'], counts)
                    self.assertEqual(result['main_title_count_mismatch'], missing)
                    self.assertEqual(result['status'], 'failed' if missing else 'passed')
                    if checkpointed:
                        calls.clear()
                        resumed = audit.scan(f.root, query, checkpoint=checkpoint, checkpoint_guard=lambda:None)
                        self.assertEqual(resumed['main_title_counts'], counts)
                        self.assertEqual(calls, [])

    def test_legacy_neutral_alias_coverage_requires_reader_selection_only_for_main_pages(self):
        for kind in ('language','supplemental'):
            with self.subTest(kind=kind), Fixture() as f:
                entry = f.entry('redirect', 'word', kind='alias')
                entry['redirect'] = dict(source_title='redirect', target_title='missing', fragment='', followed=False)
                if kind == 'language':
                    f.neutral([entry])
                else:
                    f.feature(kind,[entry])
                    f.alias_inventory([dict(id=100,kind=kind,alias_pages=1)])
                path = f.root / 'namespace-coverage.json'
                report = json.loads(path.read_bytes())
                del report['namespaces'][0]['alias_pages']
                path.write_text(json.dumps(report))
                calls = []
                def query(*parts):
                    calls.append(parts[0])
                    return f.query(*parts)
                result = audit.scan(f.root, query)
                self.assertEqual([view['kind'] for view in result['views']], [kind])
                self.assertEqual(calls.count('stats'), int(kind == 'language'))
                self.assertEqual(result['status'], 'passed')
                if kind == 'language':
                    self.assertEqual(result['main_title_counts']['observed_distinct'],1)
                    f.tables[(kind,None)].clear()
                    with self.assertRaisesRegex(audit.ScanError, 'invalid neutral alias stats'):
                        audit.scan(f.root, query)

    def test_empty_language_bodies_are_counted_once_with_one_example_per_view(self):
        with Fixture() as f:
            blank = dict(kind='language', language='polski', language_code='pl', display_title=[],
                         organization={'lexemes': [], 'other_sections': []}, preamble_spans=[],
                         sections=[], references=[], media=[], redirect=None, alias=None)
            first = dict(blank, title='czytać')
            entries = [first, dict(blank, title='other')]
            for field in ('display_title', 'preamble_spans', 'sections', 'references', 'media'):
                entries.append(dict(blank, title=field, **{field: [dict(text='visible')]}))
            entries.append(dict(blank, title='lexeme', sections=[dict(title='rzeczownik', blocks=[])],
                                organization={'lexemes': [dict(section=0, language='polski', kind='noun', definitions=[])],
                                              'other_sections': []}))
            entries.append(f.entry('legacy', '', language='polski'))
            alias = dict(first, redirect=dict(source_title='alias', target_title='czytać', fragment='', followed=True))
            f.language('polski', entries, aliases={'alias': alias})
            report = audit.scan(f.root, f.query)
            self.assertEqual(report['status'], 'failed')
            self.assertEqual(report['empty_language_records'], 2)
            self.assertEqual(report['views'][0]['empty_language_records'], 2)
            self.assertEqual([(r['categories'], r['title']) for r in report['issues']],
                             [(['empty-language-body'], 'czytać')])
            self.assertEqual(report['duplicate_destinations'], 1)

    def test_malagasy_reader_reports_both_localized_missing_module_fields(self):
        path = Path(__file__).resolve().parents[1] / 'src/encoder/testdata/mg-affix-form-organization/lunsj-nb.json'
        raw = path.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'79272c904168e80f07d9e4b4e7f6937bde65d0d4b18517da7c968849ebf367ee')
        result = json.loads(raw)
        message = 'Erreur de script : le module « R:nb:NAOB » n’existe pas.'
        with Fixture() as f:
            f.language(result['language'], result['entries'])
            report = audit.scan(f.root, f.query)
            marked = [row for row in report['issues'] if 'scribunto-error' in row['categories']]
            self.assertEqual([(row['path'],row['text']) for row in marked if 'error-prose' not in row['categories']],
                [(f'entry.sections[{index}].blocks[2].spans',message) for index in (3,8)])
            self.assertEqual(len(marked),4)
            # No extra row for one field when both spelling and semantic flags match.
            self.assertEqual(sum('error-prose' in row['categories'] for row in marked),2)

    def test_marked_script_prose_does_not_require_english_or_confuse_tokens_and_tooltips(self):
        marker = 'scribunto-error'
        message = 'Erreur de script : le module « R:nb:NAOB » n’existe pas.'
        text = dict(kind='text', text=message)
        with Fixture() as f:
            entry = f.entry('candidates', '', language='English')
            entry['preamble_spans'] = [dict(text, classes='not-'+marker), dict(text, tooltip=marker)]
            entry['sections'] = [dict(blocks=[dict(spans=[dict(kind='text', text='',
                clipped_absolute=dict(children=[dict(text, classes='error\t'+marker)]))])])]
            f.language('English', [entry])
            result = audit.scan(f.root, f.query)
            issues = [(row['categories'],row.get('interpretation'),row['text']) for row in result['issues']]
            self.assertEqual(issues,[(['scribunto-error'],'clipped-semantic-text',message)])
            self.assertEqual(result['status'],'failed')
            entry['sections'].clear()
            self.assertEqual(audit.scan(f.root,f.query)['status'],'passed')

    def test_category_prescreen_preserves_multiple_matches_and_unicode(self):
        self.assertEqual(audit.diagnostic_categories('ſcript ERROR: [[猫]] __NOTOC__ [MISSING TEMPLATE]'),
                         ['source-markup', 'behavior-switch', 'error-prose', 'unavailable-template'])
        for markup in (']]', '}}', '|}', '{|', '<b>'):
            self.assertEqual(audit.diagnostic_categories(markup), ['source-markup'])

    def test_behavior_markers_include_localized_word_spelling(self):
        for text in ('__NOEDITSECTION__', '__noeditsection__', '__لاتحريرقسم__', '__NO_CONTENT_CONVERT__'):
            with self.subTest(text=text):
                self.assertIn('behavior-switch', audit.diagnostic_categories(text))
        for source_rule in ('________________', 'approx________________', '_' * 8192):
            self.assertNotIn('behavior-switch', audit.diagnostic_categories(source_rule))
        self.assertIn('behavior-switch', audit.diagnostic_categories('______________ __NOTOC__'))

    def test_existing_source_markup_remains_a_candidate(self):
        for text in ('[[cat]]', '{{missing}}', '<span>literal</span>', '{| table |}'):
            with self.subTest(text=text):
                self.assertIn('source-markup', audit.diagnostic_categories(text))

    def test_visible_runtime_error_spellings_are_candidates(self):
        for text in ('Lua error in Module:Fixture: intentional failure',
                     'Script error', 'Parser error: invalid argument', 'Scribunto error'):
            with self.subTest(text=text):
                self.assertIn('error-prose', audit.diagnostic_categories(text))

    def test_generated_error_adjacent_to_chinese_and_thai_prose(self):
        root = Path(__file__).parents[1] / 'src/encoder/testdata'
        for folder, title, prefix in (
                ('zh-estoire-etymology', 'estoire', '源自Lua error in Module:'),
                ('th-image-pos', 'image', 'สืบทอดจากLua error in มอดูล:')):
            with self.subTest(title=title):
                entry, = json.loads((root / folder / 'reader.json').read_bytes())['entries']
                self.assertEqual(entry['title'], title)
                prose, = [value for _, value in audit.text_fields(entry) if value.startswith(prefix)]
                self.assertIn('error-prose', audit.diagnostic_categories(prose))

    def test_writer_parser_diagnostics_in_retained_hungarian_expansion(self):
        root = Path(__file__).parent/'testdata/hu-klavulansav158'
        original = (root/'raw.wikitext').read_text()
        expanded = (root/'expanded.wikitext').read_text()
        diagnostic = 'Expression error: UnrecognisedPunctuation'
        self.assertNotIn(diagnostic, original)
        self.assertIn('<strong class="error">' + diagnostic + '</strong>', expanded)
        for spelling in (diagnostic, 'Time error: InvalidDate'):
            self.assertIn('error-prose', audit.diagnostic_categories(spelling))
        for ordinary in ('time error estimate', 'Expression error in the proof', 'Time error:'):
            self.assertNotIn('error-prose', audit.diagnostic_categories(ordinary))

    def test_unavailable_template_is_distinct_from_raw_markup(self):
        self.assertEqual(['unavailable-template'],
                         audit.diagnostic_categories('[unavailable template: Missing]'))

    def test_native_recovery_messages_in_visible_prose(self):
        for message in ('malformed template', 'malformed link', 'malformed table', 'missing parameter',
                        'render nesting limit', 'render output truncated'):
            spans = [dict(kind='text', text='before ['), dict(kind='text', text=message + '] after')]
            [(_, prose)] = audit.text_fields(spans)
            self.assertEqual(audit.diagnostic_categories(prose), ['render-diagnostic'])
            self.assertEqual(audit.diagnostic_categories(message), [])

    def test_visible_missing_template_marker_from_native_writer(self):
        spans = [dict(kind='text', text='cat', trail=''),
                 dict(kind='text', text=' [missing template]', trail='')]
        [(path, text)] = audit.text_fields({'blocks': [{'spans': spans}]})
        self.assertEqual(path, 'entry.blocks[0].spans')
        self.assertEqual(['unavailable-template'], audit.diagnostic_categories(text))
        self.assertEqual([], audit.diagnostic_categories('a missing template name'))

    def test_ordinary_prose_has_no_candidate(self):
        for text in ('cat and dog', 'Lua programming language', 'a script without an error', 'NOEDITSECTION'):
            with self.subTest(text=text):
                self.assertEqual([], audit.diagnostic_categories(text))

    def test_decoded_protected_literals_are_not_silently_suppressed(self):
        # Deliberate nowiki/source examples have no reliable decoded provenance.
        # A code flag is a hint, not proof that an error is an intentional example.
        for code in (False, True):
            value = [{'kind': 'text', 'text': 'Lua error in Module:Fixture: text',
                      'trail': ' __NOEDITSECTION__', 'flags': {'code': code}}]
            [(path, text)] = audit.text_fields(value)
            self.assertEqual('entry', path)
            self.assertEqual(['behavior-switch', 'error-prose'], audit.diagnostic_categories(text))

    def test_text_and_trail_join_before_scanning(self):
        spans = [{'kind': 'text', 'text': '__NO', 'trail': 'EDIT'},
                 {'kind': 'text', 'text': 'SECTION__', 'trail': ''}]
        [(path, text)] = audit.text_fields({'blocks': [{'spans': spans}]})
        self.assertEqual('entry.blocks[0].spans', path)
        self.assertEqual(['behavior-switch'], audit.diagnostic_categories(text))

    def test_ruby_base_reading_and_fallback_are_separate_visible_runs(self):
        def span(text, **fields):
            return dict(kind='text', text=text, **fields)

        ruby = dict(segments=[dict(bases=[dict(spans=[span('日')])], annotations=[dict(
            spans=[span('__NO'), span('TOC__', explanation='{{tooltip}}')],
            fallback_before=[span('(')], fallback_after=[span(')')])])])
        body = [span('{'), span('', ruby=ruby, trail='{'), span('after')]
        fields = list(audit.text_fields(body))
        self.assertEqual(['{', '日', '__NOTOC__', '(', ')', '{after'], [text for _, text in fields])
        self.assertEqual([('entry[1].ruby.segments[0].annotations[0].spans', ['behavior-switch'])],
                         [(path, audit.diagnostic_categories(text)) for path, text in fields
                          if audit.diagnostic_categories(text)])

    def test_nested_inline_groups_scan_visible_text_once_and_keep_target_separate(self):
        visible = dict(kind='link', text='Lua ', target='{{target}}', explanation='{{tooltip}}')
        child = dict(kind='text', text='', inline_action_group=dict(spans=[visible, dict(kind='text', text='error')]))
        for group in ('inline_padding_group', 'inline_box_group'):
            with self.subTest(group=group):
                body = [dict(kind='text', text='', **{group: dict(spans=[child])})]
                self.assertEqual([('entry', 'Lua error')],
                                 list(audit.text_fields(body)))
                self.assertEqual(['{{target}}'], [target for _, target in audit.action_fields(body)])
                self.assertEqual(['{{tooltip}}'], [note for _, note in audit.annotation_fields(body)])


    def test_inline_group_text_joins_outer_prose_and_respects_overlay_order(self):
        def span(text, **fields):
            return dict(kind='text', text=text, **fields)

        for key in ('inline_action_group', 'inline_padding_group', 'inline_box_group'):
            with self.subTest(key=key):
                spans = [span('__NO'), span('', **{key: dict(spans=[span('TO')])}), span('C__')]
                self.assertEqual([('entry', '__NOTOC__')], list(audit.text_fields(spans)))
        group = dict(spans=[span('Lua '), span('error')], overlays=[dict(content=None),
            dict(content=dict(before_child=1, spans=[span('example')])),
            dict(content=dict(before_child=1, spans=[span(' without ')]))])
        fields = list(audit.text_fields([span('', inline_box_group=group, trail='.')]))
        self.assertEqual([('entry', 'Lua example without error.')], fields)
        self.assertEqual([], audit.diagnostic_categories(fields[0][1]))

    def test_image_alternatives_are_checked_independently_of_tooltips_and_body(self):
        with Fixture() as f:
            entry = f.entry('icons', '', language='English')
            images = [dict(file='Vraagteken-2.svg'), dict(file='X mark.svg', alt='איקס', tooltip='איקס'),
                      dict(file='Yes check.svg', alt='וי', tooltip='וי'), dict(file='decorative.svg', alt=''),
                      dict(file='example.svg', alt='[missing template]', tooltip='')]
            spans = [dict(kind='text', text='', image=image) for image in images]
            entry['sections'] = [dict(blocks=[dict(spans=spans)])]
            f.language('English', [entry])
            result = audit.scan(f.root, f.query)
            self.assertEqual(4, result['image_alternatives'])
            self.assertEqual('failed', result['status'])
            self.assertEqual([('entry.sections[0].blocks[0].spans[4].image.alt',
                               'image-alternative', ['unavailable-template'])],
                             [(row['path'], row['interpretation'], row['categories']) for row in result['issues']])
            self.assertEqual(['איקס', 'וי'], [row['text'] for row in result['annotations']])
            self.assertEqual([], list(audit.action_fields(spans)))
            self.assertEqual([('entry', '')], list(audit.text_fields(spans)))

    def test_clipped_semantic_body_and_action_survive_separately_from_painted_text(self):
        with Fixture() as f:
            entry = f.entry('clipped', '', language='English')
            children = [dict(kind='text', text='Lua '), dict(kind='link', text='error', target='{{target}}')]
            spans = [dict(kind='text', text='before'), dict(kind='text', text='',
                     clipped_absolute=dict(children=children)), dict(kind='text', text='after')]
            entry['sections'] = [dict(blocks=[dict(spans=spans)])]
            f.language('English', [entry])
            self.assertEqual([('entry', 'beforeafter')], list(audit.text_fields(spans)))
            result = audit.scan(f.root, f.query)
            self.assertEqual('failed', result['status'])
            self.assertEqual(0, result['image_alternatives'])
            prefix = 'entry.sections[0].blocks[0].spans[1].clipped_absolute.children'
            self.assertEqual([(prefix, 'clipped-semantic-text', ['error-prose']),
                              (prefix + '[1].target', None, ['unresolved-action-target'])],
                             [(row['path'], row.get('interpretation'), row['categories']) for row in result['issues']])

    def test_explanations_traverse_span_lists_tables_and_references_once(self):
        span = dict(kind='text', text='body', trail='', explanation='literal {{x}}')
        entry = dict(sections=[dict(blocks=[dict(spans=[span], table=dict(
            caption=[span], rows=[dict(cells=[dict(spans=[span])])]))])],
            references=[dict(spans=[span])])
        paths = [path for path, _ in audit.annotation_fields(entry)]
        self.assertEqual([
            'entry.sections[0].blocks[0].spans[0].explanation',
            'entry.sections[0].blocks[0].table.caption[0].explanation',
            'entry.sections[0].blocks[0].table.rows[0].cells[0].spans[0].explanation',
            'entry.references[0].spans[0].explanation'], paths)
        self.assertEqual([], list(audit.annotation_fields([
            dict(kind='text', text='body'), dict(kind='text', text='body', explanation='')])))

    def test_plain_annotations_do_not_become_body_or_action_failures(self):
        with Fixture() as f:
            entry = f.entry('annotated', 'ordinary', language='English')
            entry['sections'] = [dict(blocks=[dict(spans=[dict(kind='text', text='__NO',
                trail='', explanation='EDITSECTION__ {{literal}} Lua error')])])]
            f.language('English', [entry])
            result = audit.scan(f.root, f.query)
            self.assertEqual('passed', result['status'])
            self.assertEqual([], result['issues'])
            [annotation] = result['annotations']
            self.assertEqual('EDITSECTION__ {{literal}} Lua error', annotation['text'])
            self.assertEqual(['source-markup', 'error-prose'], annotation['spelling_matches'])
            self.assertFalse(annotation['lexical_body'] or annotation['runtime_markup'] or annotation['review_issue'])
            self.assertFalse(result['semantic_acceptance'])
            self.assertEqual([], list(audit.action_fields(entry)))

    def test_followed_alias_annotations_keep_owner_join_without_duplication(self):
        with Fixture() as f:
            target = f.entry('destination', 'ordinary', language='English')
            target['sections'] = [dict(blocks=[dict(spans=[dict(kind='link', text='cat',
                target='cat', explanation='plain <literal> __NOTOC__')])])]
            alias = dict(target, redirect=dict(source_title='alias', target_title='destination',
                fragment='', followed=True))
            f.language('English', [target], aliases={'alias': alias})
            result = audit.scan(f.root, f.query)
            self.assertEqual((1, 1), (result['records'], result['duplicate_destinations']))
            [annotation] = result['annotations']
            self.assertEqual(('alias', 'destination', 'English'),
                (annotation['query_title'], annotation['title'], annotation['language']))
            self.assertTrue(annotation['redirect']['followed'])
            self.assertEqual('passed', result['status'])
            self.assertEqual([], result['issues'])

    def test_visible_advice_matches_native_image_precedence_and_keeps_body_separate(self):
        with Fixture() as f:
            entry = f.entry('advice', 'ordinary', language='English')
            entry['sections'] = [dict(blocks=[dict(spans=[
                dict(kind='text', text='†', explanation='abbreviation', tooltip='Obsolete sense'),
                dict(kind='text', text='', tooltip='outer', image=dict(tooltip='{{own image title}}')),
                dict(kind='text', text='', tooltip='suppressed', image=dict(tooltip='')),
                dict(kind='text', text='', tooltip='inherited', image=dict(tooltip=None)),
                dict(kind='text', text='plain', tooltip=None),
            ])])]
            f.language('English', [entry])
            result = audit.scan(f.root, f.query)
            notes = result['annotations']
            self.assertEqual(['abbreviation', 'Obsolete sense', '{{own image title}}', 'inherited'],
                             [note['text'] for note in notes])
            self.assertEqual(['[0].explanation', '[0].tooltip', '[1].image.tooltip', '[3].tooltip'],
                             [note['path'].split('.spans')[1] for note in notes])
            self.assertEqual(['source-markup'], notes[2]['spelling_matches'])
            self.assertEqual([], result['issues'])
            self.assertEqual('passed', result['status'])

    def test_ukrainian_grouped_marker_must_reach_its_own_glossary_note(self):
        raw=(Path(__file__).parents[1]/'src/encoder/testdata/uk-tomato/english-reader123.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'3a250492b52fba2156e80159ad98f016e189ce190027bac76ef73800e3f75065')
        entry,=json.loads(raw)['entries']
        self.assertEqual([(r['group'],r['group_number']) for r in entry['references']],[('≈',1),('≠',1),('▲',1),('▼',1)])
        def objects(value):
            if isinstance(value,list):
                for child in value: yield from objects(child)
            elif isinstance(value,dict):
                yield value
                for child in value.values(): yield from objects(child)
        marker,=(v for v in objects(entry['sections']) if v.get('role')=='reference' and v['text']=='[▲ 1]')
        with Fixture() as f:
            f.language(entry['language'],[entry])
            def findings():
                result=audit.scan(f.root,f.query)
                self.assertEqual(result['records'],1)
                return [issue for issue in result['issues'] if 'citation-marker-destination' in issue['categories']]
            self.assertEqual(findings(),[])
            marker['target']='#reference-4'
            bad,=findings()
            self.assertTrue(bad['path'].startswith('entry.sections['))
            self.assertEqual((bad['title'],bad['text']),('tomato','#reference-4'))
            marker.update(target='',target_fragment='reference-3')
            self.assertEqual(findings(),[])
            entry['references'].append(dict(entry['references'][2]))
            self.assertEqual(len(findings()),1)
            entry['references'].pop()
            entry['references'][2]['kind']='fragment'
            self.assertEqual(len(findings()),1)
            # An ordinary authored anchor is not a generated note marker.
            marker['role']='normal'
            self.assertEqual(findings(),[])

    def test_residual_action_targets_are_separate_nonwaivable_candidates(self):
        with Fixture() as f:
            entry = f.entry('citation', 'clean prose', language='Hindi')
            entry['sections'] = [dict(blocks=[dict(spans=[
                dict(kind='external_link', text='page ', target='https://dsal.test/?page={{{page=}}}'),
                dict(kind='external_link', text='741', target='https://dsal.test/?page={{{page=}}}'),
                dict(kind='external_link', text='शारदा', target='https://hindwi.test/?q={{#urlencode:शारदा}}')])])]
            f.language('Hindi', [entry])
            result = audit.scan(f.root, f.query)
            self.assertEqual('failed', result['status'])
            self.assertEqual(3, len(result['issues']))
            self.assertEqual(1, result['records'])
            self.assertTrue(all(x['categories'] == ['unresolved-action-target'] and x['nonwaivable'] for x in result['issues']))
            self.assertTrue(all(x['path'].endswith('.target') for x in result['issues']))
            self.assertFalse(result['semantic_acceptance'])

    def test_action_fields_cover_direct_span_tables_references_and_code_actions(self):
        target = 'https://example.test/?q={{missing}}'
        span = dict(kind='external_link', text='label', target=target, code=True)
        self.assertEqual([('entry.target', target)], list(audit.action_fields(span)))
        entry = dict(sections=[dict(blocks=[dict(table=dict(rows=[dict(cells=[dict(spans=[span])])]))])],
                     references=[dict(spans=[dict(kind='link', text='label', target='{{{arg}}}')])])
        paths = [p for p, _ in audit.action_fields(entry)]
        self.assertEqual(2, len(paths))
        self.assertIn('entry.sections[0].blocks[0].table.rows[0].cells[0].spans[0].target', paths)
        self.assertIn('entry.references[0].spans[0].target', paths)

    def test_valid_action_urls_and_nonaction_metadata_are_unchanged(self):
        for target in ('https://example.test/{literal}', 'https://example.test/%7B%7Bx%7D%7D',
                       'https://example.test/शारदा?a=1&b=2', 'cat#English'):
            self.assertFalse(audit.unresolved_action_target(target))
        self.assertEqual([], list(audit.action_fields(dict(title='{{literal}}', redirect=dict(target_title='{{old}}')))))
        # Existing visible-text diagnostics still apply, including code=true.
        spans = [dict(kind='text', text='{{literal}}', trail='', code=True)]
        self.assertEqual([], list(audit.action_fields(spans)))
        self.assertEqual(['source-markup'], audit.diagnostic_categories(list(audit.text_fields(spans))[0][1]))

    def test_split_fragment_and_image_map_destinations_follow_native_action_paths(self):
        with Fixture() as f:
            entry = f.entry('map', 'clean', language='English')
            region = dict(kind='internal', target='term', target_fragment='{{section}}', label='visible')
            default = dict(kind='external', target='https://example.test/{{page}}', label='fallback')
            image_map = dict(regions=[dict(shape='rectangle', coordinates=[0, 0, 2, 2], action=region)],
                             default_action=default)
            entry['sections'] = [dict(blocks=[dict(spans=[
                dict(kind='link', text='word', target='word', target_fragment='{{heading}}'),
                dict(kind='text', text='', image=dict(file='Map.png', map=image_map)),
                dict(kind='link', text='clean', target='word', target_fragment='%7B%7Bencoded%7D%7D'),
            ])])]
            entry['metadata'] = dict(kind='internal', target='{{not an action}}', target_fragment='{{ignored}}')
            f.language('English', [entry])
            result = audit.scan(f.root, f.query)
            self.assertEqual('failed', result['status'])
            self.assertEqual({'[0].target_fragment', '[1].image.map.regions[0].action.target_fragment',
                              '[1].image.map.default_action.target'},
                             {issue['path'].split('.spans')[1] for issue in result['issues']})
            self.assertTrue(all(issue['nonwaivable'] for issue in result['issues']))

    def test_image_map_button_labels_are_visible_text_independent_of_destinations(self):
        with Fixture() as f:
            entry = f.entry('kōukāng', '', language='English')
            region = dict(kind='internal', target='kōukāng', label='[missing template]')
            fallback = dict(kind='external', target='https://example.test', label='Lua error')
            image = dict(map=dict(regions=[dict(shape='rectangle', coordinates=[0, 0, 1, 1], action=region)],
                                  default_action=fallback))
            entry['sections'] = [dict(blocks=[dict(spans=[dict(kind='text', text='', image=image)])])]
            entry['metadata'] = dict(label='{{old bookkeeping label}}')
            f.language('English', [entry])
            result = audit.scan(f.root, f.query)
            map_path = 'entry.sections[0].blocks[0].spans[0].image.map.'
            self.assertEqual([(map_path + 'regions[0].action.label', ['unavailable-template'], 'image-map-label'),
                              (map_path + 'default_action.label', ['error-prose'], 'image-map-label')],
                             [(issue['path'], issue['categories'], issue['interpretation']) for issue in result['issues']])
            self.assertEqual(result['image_alternatives'], 0)
            self.assertEqual(result['annotations'], [])

    def test_scans_static_poster_badge_as_visible_text(self):
        with Fixture() as f:
            entry = f.entry('tibia', '', language='Italiano')
            poster = dict(policy='three_d_stl_v1', label='3D',
                          file_sha1='832cafd6c58519ddd441e8f7fc7d78eb14165a2e',
                          file_timestamp='2020-07-25T07:26:20Z')
            image = dict(file='BodyParts3D Tibia.stl', static_poster=poster)
            span = dict(kind='link', text='', target='File:BodyParts3D Tibia.stl', image=image)
            entry['sections'] = [dict(blocks=[dict(spans=[span])])]
            entry['metadata'] = dict(label='{{private bookkeeping}}')
            f.language('Italiano', [entry])
            self.assertEqual([], audit.scan(f.root, f.query)['issues'])
            poster['label'] = '[missing template]'
            result = audit.scan(f.root, f.query)
            self.assertEqual('failed', result['status'])
            self.assertEqual(0, result['image_alternatives'])
            self.assertEqual([], result['annotations'])
            self.assertEqual([('entry.sections[0].blocks[0].spans[0].image.static_poster.label',
                               'static-poster-label', ['unavailable-template'])],
                             [(issue['path'], issue['interpretation'], issue['categories'])
                              for issue in result['issues']])

    def test_all_seven_views_and_owner_inventory(self):
        with Fixture() as f:
            f.language('Unverified exact heading', [f.entry('main', '__NOEDITSECTION__', language='Unverified exact heading')])
            for kind in audit.FEATURE_KINDS:
                f.feature(kind, [f.entry(kind, 'Lua error', kind=kind.replace('-', '_'))], compressed=True)
            result = audit.scan(f.root, f.query)
            self.assertEqual(7, result['view_count'])
            self.assertEqual(7, result['records'])
            self.assertEqual(7, result['search_matches'])
            self.assertEqual(7, len(result['issues']))
            self.assertEqual(15, result['commands'])
            self.assertTrue(result['scan_complete'])
            self.assertFalse(result['semantic_acceptance'])
            self.assertEqual('Unverified exact heading', result['views'][0]['language'])
            self.assertIn('not raw DAL1 coverage', result['scope']['aliases'])

    def test_raw_and_xz_select_one_feature_view(self):
        with Fixture() as f:
            f.feature('supplemental', [f.entry('Appendix:X', '__NOEDITSECTION__', kind='supplemental')])
            (f.root / 'supplemental.wikblb.xz').touch()
            result = audit.scan(f.root, f.query)
            self.assertEqual(1, result['view_count'])
            self.assertEqual('supplemental', result['issues'][0]['kind'])
            self.assertEqual('Appendix:X', result['issues'][0]['query_title'])

    def test_neutral_main_alias_only_root(self):
        with Fixture() as f:
            entry = f.entry('only redirect', 'literal __NOEDITSECTION__', kind='alias')
            entry['redirect'] = dict(source_title='only redirect', target_title='missing', fragment='', followed=False)
            f.neutral([entry])
            result = audit.scan(f.root, f.query)
            self.assertTrue(result['views'][0]['neutral'])
            self.assertIsNone(result['views'][0]['language'])
            self.assertEqual(1, result['records'])
            self.assertEqual('alias', result['issues'][0]['kind'])
            self.assertIsNone(result['issues'][0]['language'])

    def test_neutral_without_producer_coverage_uses_native_stats(self):
        with Fixture() as f:
            entry = f.entry('redirect', 'plain', kind='alias')
            entry['redirect'] = dict(source_title='redirect', target_title='missing', fragment='', followed=False)
            f.neutral([entry])
            (f.root / 'namespace-coverage.json').unlink()
            result = audit.scan(f.root, f.query)
            self.assertEqual(('passed', 1, 4), (result['status'], result['records'], result['commands']))
            for mutation in ({'language': 'invented owner'}, {'record_count': 0}, {'total_matches': 2}):
                def query(*parts):
                    value = f.query(*parts)
                    if parts[0] == 'stats': value.update(mutation)
                    return value
                with self.subTest(mutation=mutation), self.assertRaises(audit.ScanError):
                    audit.scan(f.root, query)
            def failed_stats(*parts):
                if parts[0] == 'stats': raise subprocess.CalledProcessError(1, ['dict'])
                return f.query(*parts)
            with self.assertRaises(subprocess.CalledProcessError):
                audit.scan(f.root, failed_stats)

    def test_feature_alias_only_does_not_invent_neutral_owner(self):
        with Fixture() as f:
            entry = f.entry('redirect', 'plain', kind='alias')
            entry['redirect'] = dict(source_title='redirect', target_title='missing', fragment='', followed=False)
            f.feature('supplemental', [entry])
            f.alias_inventory([dict(id=100, kind='supplemental', alias_pages=1)])
            result = audit.scan(f.root, f.query)
            self.assertEqual(1, result['view_count'])
            self.assertEqual('supplemental', result['views'][0]['kind'])

    def test_followed_alias_destination_is_scanned_once_and_keeps_join(self):
        with Fixture() as f:
            target = f.entry('destination', '__NOEDITSECTION__', language='English')
            alias = dict(target, redirect=dict(source_title='alias', target_title='destination', fragment='', followed=True))
            f.language('English', [target], aliases={'alias': alias})
            result = audit.scan(f.root, f.query)
            self.assertEqual((2, 1, 1, 1), (result['search_matches'], result['records'],
                result['duplicate_destinations'], result['alias_views']))
            issue = result['issues'][0]
            self.assertEqual(('alias', 'destination', 'English'),
                             (issue['query_title'], issue['title'], issue['language']))
            self.assertTrue(issue['redirect']['followed'])

    def test_cross_kind_follow_keeps_actual_owner(self):
        with Fixture() as f:
            target = f.entry('Appendix:T', 'Lua error', kind='supplemental')
            alias = dict(target, redirect=dict(source_title='entry alias', target_title='Appendix:T', fragment='', followed=True))
            f.language('English', [], aliases={'entry alias': alias})
            f.feature('supplemental', [target])
            result = audit.scan(f.root, f.query)
            self.assertEqual(1, result['records'])
            issue = result['issues'][0]
            self.assertEqual(('language', 'English', 'supplemental', None),
                (issue['view_kind'], issue['view_language'], issue['kind'], issue['language']))

    def test_feature_alias_key_and_full_title_join_deduplicates_destination(self):
        with Fixture() as f:
            target = f.entry('destination', '__NOEDITSECTION__', kind='thesaurus')
            alias = dict(target, redirect=dict(source_title='Thésaurus:A:old',
                         target_title='Thésaurus:destination', fragment='', followed=True))
            f.feature('thesaurus', [target])
            f.tables[('thesaurus', None)]['A:old'] = alias
            result = audit.scan(f.root, f.query)
            self.assertEqual((2, 1, 1), (result['search_matches'], result['records'], result['duplicate_destinations']))
            issue = result['issues'][0]
            self.assertEqual(('A:old', 'Thésaurus:A:old', 'destination', 'Thésaurus:destination'),
                (issue['query_title'], issue['source_title'], issue['title'], issue['redirect']['target_title']))
            for kind in ('language', 'supplemental'):
                self.assertEqual('Topic:part', audit.source_lookup_key(kind, 'Topic:part'))
            self.assertEqual('A:old', audit.source_lookup_key('thesaurus', 'Thésaurus:A:old'))

    def test_fixed_collections_require_every_published_source_key_in_its_kind(self):
        # Supplemental namespaces share one view. The alias is a source match
        # even when its destination was already scanned under another key.
        for modern in (False, True):
            for shift in (False, True):
                with self.subTest(modern=modern, shift=shift), Fixture() as f:
                    rows = [dict(id=100, kind='supplemental', expanded_pages=2, fallback_pages=0),
                            dict(id=102, kind='supplemental', expanded_pages=0, fallback_pages=1),
                            dict(id=104, kind='sign_gloss', expanded_pages=1, fallback_pages=0)]
                    if modern:
                        for row in rows:
                            row['alias_pages'] = int(row['id'] == 102)
                    (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1, namespaces=rows)))
                    (f.root / 'aliases.wikblb').touch()
                    word = f.entry('Appendix:Word', 'word', kind='supplemental')
                    redirect = dict(word, redirect=dict(source_title='Old:Word', target_title=word['title'], fragment='', followed=True))
                    words = [word] if shift else [word, f.entry('Appendix:Second', 'two', kind='supplemental')]
                    f.feature('supplemental', words)
                    f.tables['supplemental', None]['Old:Word'] = redirect
                    signs = ['original', 'extra'] if shift else ['original']
                    f.feature('sign-gloss', [f.entry(title, title, kind='sign_gloss') for title in signs])
                    result = audit.scan(f.root, f.query)
                    self.assertEqual(result['search_matches'], 4)
                    self.assertEqual(result['status'], 'failed' if shift else 'passed')
                    self.assertEqual(result['fixed_source_count_mismatches'], [
                        dict(kind='sign-gloss', expected=1, observed=2),
                        dict(kind='supplemental', expected=3, observed=2),
                    ] if shift else [])

    def test_coverage_present_rejects_missing_fixed_payload(self):
        with Fixture() as f:
            (f.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1,
                namespaces=[dict(id=110, kind='thesaurus', expanded_pages=1, fallback_pages=0, alias_pages=0)])))
            with self.assertRaisesRegex(audit.ScanError, 'missing fixed-kind payload'):
                audit.scan(f.root, f.query)

    def test_actual_cli_empty_search_rc1_only(self):
        with Fixture() as f:
            f.language('English', [])
            def query(operation, *parts):
                value = f.query(operation, *parts)
                if operation != 'search': return value
                error = subprocess.CalledProcessError(1, ['dict'], output=json.dumps(value).encode())
                with mock.patch.object(audit.subprocess, 'check_output', side_effect=error):
                    return audit.cli_query(f.root / 'dict', f.root, operation, *parts)
            result = audit.scan(f.root, query)
            self.assertEqual('passed', result['status'])
            self.assertEqual((1, 0), (result['view_count'], result['records']))
            for operation, mutation in (('export', {}), ('search', {'matches': [{'title': 'bad'}]}),
                                        ('search', {'has_more': True})):
                value = f.query('search', '--kind', 'language', '--language', 'English',
                    '--case-sensitive', '--limit', '1000', '--offset', '0', '--', '')
                value.update(mutation)
                error = subprocess.CalledProcessError(1, ['dict'], output=json.dumps(value).encode())
                with self.subTest(operation=operation, mutation=mutation), \
                     mock.patch.object(audit.subprocess, 'check_output', side_effect=error):
                    with self.assertRaises((audit.ScanError, subprocess.CalledProcessError)):
                        audit.cli_query(f.root / 'dict', f.root, operation)

    def test_conflicting_duplicate_destination_is_error(self):
        with Fixture() as f:
            target = f.entry('z', 'plain', language='English')
            alias = dict(target, preamble_spans=[dict(kind='text', text='different')],
                         redirect=dict(source_title='a', target_title='z', fragment='', followed=True))
            f.language('English', [target], aliases={'a': alias})
            with self.assertRaisesRegex(audit.ScanError, 'conflicting duplicate'):
                audit.scan(f.root, f.query)

    def test_repeated_caption_break_preserves_semantics_and_diagnostic_payload(self):
        # Authored witness: {|\n|+ {\n|+ {example}\n| cell\n|}
        # appendTableCaption emits an empty-text semantic break between caption parts.
        def caption_entry(f, spans):
            entry = f.entry('caption', '', language='English')
            entry['sections'] = [dict(blocks=[dict(table=dict(caption=spans,
                rows=[dict(cells=[dict(spans=[dict(kind='text', text='cell', trail='')])])]))])]
            return entry

        for stored_break in ('', '\n'):
            with self.subTest(stored_break=stored_break), Fixture() as f:
                entry = caption_entry(f, [dict(kind='text', text='{', trail=''),
                    dict(kind='line_break', text=stored_break, trail=''),
                    dict(kind='text', text='{example}', trail='')])
                f.language('English', [entry])
                result = audit.scan(f.root, f.query)
                self.assertEqual(1, result['records'])
                self.assertTrue(result['scan_complete'])
                self.assertEqual([], result['issues'])
                self.assertEqual('passed', result['status'])

        # A semantic break must not hide real artifacts in nonempty text or trail.
        with Fixture() as f:
            entry = caption_entry(f, [dict(kind='line_break', text='{{stored}}',
                trail=' __NOEDITSECTION__', code=True)])
            f.language('English', [entry])
            result = audit.scan(f.root, f.query)
            self.assertEqual('failed', result['status'])
            self.assertEqual(1, len(result['issues']))
            self.assertEqual(['source-markup', 'behavior-switch'], result['issues'][0]['categories'])
            self.assertIn('{{stored}} __NOEDITSECTION__', result['issues'][0]['text'])

    def test_split_marker_in_supplemental_table(self):
        with Fixture() as f:
            entry = f.entry('Appendix:T', '', kind='supplemental')
            entry['sections'] = [dict(blocks=[dict(table=dict(rows=[dict(cells=[dict(spans=[
                dict(kind='text', text='__NO', trail='EDIT'),
                dict(kind='text', text='SECTION__', trail='')])])]))])]
            f.feature('supplemental', [entry])
            result = audit.scan(f.root, f.query)
            self.assertEqual(['behavior-switch'], result['issues'][0]['categories'])

    def test_multiple_pages_are_complete(self):
        with Fixture() as f:
            f.page_size = 1
            f.language('English', [f.entry(x, 'plain', language='English') for x in ('a', 'b')])
            result = audit.scan(f.root, f.query)
            self.assertEqual(2, result['records'])
            self.assertEqual(5, result['commands'])

    def test_duplicate_same_owner_title_is_error(self):
        with Fixture() as f:
            f.language('English', [f.entry(t, 'plain', language='English') for t in ('a', 'b')])
            def query(*parts):
                value = f.query(*parts)
                if parts[0] == 'search':
                    value.update(matches=[{'title': 'a'}, {'title': 'a'}], record_count=2, total_matches=2)
                return value
            with self.assertRaisesRegex(audit.ScanError, 'duplicate or nonprogressing'):
                audit.scan(f.root, query)

    def test_nonprogressing_page_and_changed_count_are_errors(self):
        for mutation in ('empty', 'changed', 'has_more', 'owner'):
            with self.subTest(mutation=mutation), Fixture() as f:
                f.language('English', [f.entry('a', 'plain', language='English')])
                def query(*parts):
                    value = f.query(*parts)
                    if parts[0] == 'search':
                        if mutation == 'empty': value.update(matches=[], has_more=True)
                        if mutation == 'changed': value['record_count'] = 2
                        if mutation == 'has_more': value['has_more'] = True
                        if mutation == 'owner': value['language'] = 'Other'
                    return value
                with self.assertRaises(audit.ScanError):
                    audit.scan(f.root, query)

    def test_search_response_envelope_is_bound_on_both_transports(self):
        wrong = dict(schema='other', operation='lookup', query='a', match_mode='unicode-lowercase-prefix')
        for browse in (False, True):
            for field, value in wrong.items():
                for missing in (False, True):
                    with self.subTest(browse=browse, field=field, missing=missing), Fixture() as f:
                        f.language('Model owner', [f.entry('a', 'plain', language='Model owner')])
                        observed = []
                        def query(*parts):
                            reply = f.query(*parts)
                            if parts[0] == 'search':
                                if missing: reply.pop(field)
                                else: reply[field] = value
                            return reply
                        def page(selection, offset):
                            return query('search', *selection, '--case-sensitive', '--limit', '1000',
                                         '--offset', str(offset), '--', '')
                        with self.assertRaisesRegex(audit.ScanError, 'search response/query mismatch|invalid browse session response'):
                            audit.scan(f.root, query, browse_page=page if browse else None,
                                       observe_record=observed.append)
                        self.assertEqual(observed, [])

    def test_export_response_envelope_is_bound_before_observing_record(self):
        wrong = dict(schema='other', operation='search', query='other', match_mode='unicode-lowercase')
        for batch in (False, True):
            for field, value in wrong.items():
                for missing in (False, True):
                    with self.subTest(batch=batch, field=field, missing=missing), Fixture() as f:
                        f.language('Model owner', [f.entry('a', 'plain', language='Model owner')])
                        observed = []
                        def query(*parts):
                            reply = f.query(*parts)
                            if parts[0] == 'export':
                                if missing: reply.pop(field)
                                else: reply[field] = value
                            return reply
                        def exports(selection, matches):
                            return (query('export', *selection, '--case-sensitive', '--', match['title'])
                                    for match in matches)
                        with self.assertRaisesRegex(audit.ScanError, 'export response/query mismatch'):
                            audit.scan(f.root, query, export_page=exports if batch else None,
                                       observe_record=observed.append)
                        self.assertEqual(observed, [])

    def test_export_counts_are_bound_before_observing_record(self):
        # The source view has two keys but each exact lookup matches one.
        wrong = dict(total_matches=(0, 2, True, 1.0), record_count=(0, 3, 2.0),
                     offset=(1, False, 0.0), has_more=(True, 0), matches=([{'title': 'a'}], {}))
        for batch in (False, True):
            for field, values in wrong.items():
                for value in (*values, None):
                    with self.subTest(batch=batch, field=field, value=value), Fixture() as f:
                        f.language('Model owner', [f.entry(t, 'plain', language='Model owner') for t in ('a', 'b')])
                        observed = []
                        def query(*parts):
                            reply = f.query(*parts)
                            if parts[0] == 'export':
                                if value is None: reply.pop(field)
                                else: reply[field] = value
                            return reply
                        def exports(selection, matches):
                            return (query('export', *selection, '--case-sensitive', '--', match['title'])
                                    for match in matches)
                        with self.assertRaisesRegex(audit.ScanError, 'invalid export count metadata'):
                            audit.scan(f.root, query, export_page=exports if batch else None,
                                       observe_record=observed.append)
                        self.assertEqual(observed, [])

    def test_export_query_preserves_literal_alias_source(self):
        # Protocol-only rows: not decoded records or an edition fidelity oracle.
        source = ' \ufeffcontrol e\u0301 '
        with Fixture() as f:
            target = f.entry('destination', 'plain', language='Model owner')
            alias = dict(target, redirect=dict(source_title=source, target_title='destination', fragment='', followed=True))
            f.language('Model owner', [target], aliases={source: alias})
            queries = []
            def query(*parts):
                if parts[0] == 'export': queries.append(parts[-1])
                return f.query(*parts)
            result = audit.scan(f.root, query)
            self.assertEqual(queries, [source, 'destination'])
            self.assertEqual((result['search_matches'], result['records'], result['duplicate_destinations']), (2, 1, 1))
            self.assertTrue(result['scan_complete'])
            self.assertFalse(result['semantic_acceptance'])

    def test_missing_or_ambiguous_export_is_error(self):
        for count in (0, 2):
            with self.subTest(count=count), Fixture() as f:
                entry = f.entry('a', 'plain', language='English')
                f.language('English', [entry])
                def query(*parts):
                    value = f.query(*parts)
                    if parts[0] == 'export': value['entries'] = [entry] * count
                    return value
                with self.assertRaisesRegex(audit.ScanError, 'missing or ambiguous'):
                    audit.scan(f.root, query)

    def test_catalog_duplicates_and_orphan_payload_are_errors(self):
        for mutation in ('duplicate', 'missing_accounting', 'orphan'):
            with self.subTest(mutation=mutation), Fixture() as f:
                f.language('English', [f.entry('a', 'plain', language='English')])
                if mutation == 'orphan': (f.root / 'languages' / ('0' * 64 + '.wikblb')).touch()
                def query(*parts):
                    value = f.query(*parts)
                    if parts[0] == 'languages':
                        if mutation == 'duplicate': value['languages'] *= 2
                        if mutation == 'missing_accounting': value['accounting'] = []
                    return value
                with self.assertRaises(audit.ScanError):
                    audit.scan(f.root, query)

    def test_unfinished_root_emits_no_native_count_or_generation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            # An empty directory at the marker path has no regular-file row.
            (root / '.incomplete').mkdir()
            manifest = root / 'complete.json'
            manifest.write_text(json.dumps(dict(status='empty', blobs=0, publication_files={})))
            report = Path(tmp) / 'audit.json'
            argv = ['verify_presentation.py', '--root', str(root), '--report', str(report),
                    '--publication-sha256', audit.file_sha256(manifest)]
            with mock.patch('sys.argv', argv), mock.patch.object(audit, 'cli_query') as reader:
                self.assertNotEqual(audit.main(), 0)
                reader.assert_not_called()
            result = json.loads(report.read_bytes())
            self.assertEqual(result['status'], 'error')
            self.assertIn('Unfinished publication', result['error'])
            self.assertFalse(result['scan_complete'])
            self.assertNotIn('records', result)
            self.assertNotIn('publication_manifest_sha256', result)
            self.assertEqual(sorted(p.name for p in root.iterdir()), ['.incomplete', 'complete.json'])

    def test_ambiguous_selected_inventory_emits_no_reader_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            expected = dict(size=0, sha256=hashlib.sha256(b'').hexdigest())
            output = Path(tmp) / 'report.json'
            manifest = root / 'complete.json'
            raw = root / 'aliases.wikblb'
            raw.touch()
            for twins, error in [(True, 'both dictionary representations'), (False, 'Unlisted dictionary representation')]:
                with self.subTest(twins=twins):
                    files = {'aliases.wikblb.xz': expected}
                    if twins:
                        files[raw.name] = expected
                    manifest.write_text(json.dumps(dict(status='built', blobs=len(files), publication_files=files)))
                    args = ['verify_presentation.py', '--binary', str(Path(tmp) / 'no-reader-supplied'), '--root', str(root),
                            '--publication-sha256', audit.file_sha256(manifest), '--report', str(output)]
                    with mock.patch('sys.argv', args):
                        self.assertNotEqual(audit.main(), 0)
                    result = json.loads(output.read_bytes())
                    self.assertIn(error, result['error'])
                    self.assertFalse(result['scan_complete'])
                    self.assertNotIn('records', result)
                    self.assertNotIn('publication_manifest_sha256', result)

    def test_bound_scan_refuses_a_linked_edition_input_before_opening_the_reader(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            manifest = root / 'complete.json'
            manifest.write_text(json.dumps(dict(status='empty', blobs=0, publication_files={})))
            selected = audit.file_sha256(manifest)
            output = Path(tmp) / 'report.json'
            args = ['audit', '--root', str(root), '--binary', str(Path(tmp) / 'no-reader-supplied'),
                    '--publication-sha256', selected, '--report', str(output)]
            for name in ('languages', 'complete.json'):
                with self.subTest(name=name):
                    entry = root / name
                    if name == 'languages':
                        (root / 'unused-directory').mkdir()
                        entry.symlink_to('unused-directory', target_is_directory=True)
                    else:
                        manifest.rename(root / 'saved-manifest')
                        entry.symlink_to('saved-manifest')
                    with mock.patch('sys.argv', args):
                        self.assertNotEqual(audit.main(), 0)
                    result = json.loads(output.read_bytes())
                    self.assertIn('Linked publication path', result['error'])
                    self.assertFalse(result['scan_complete'])
                    self.assertNotIn('records', result)
                    self.assertFalse((root / 'unused-directory' / '.dict-cache').exists())
                    entry.unlink()

    def test_empty_manifest_with_a_language_heading_has_no_reader_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'edition'
            root.mkdir()
            catalog = root / 'languages.tsv'
            manifest = root / 'complete.json'
            output = Path(tmp) / 'report.json'
            for header in (b'heading', b'heading\n', 'heading\n\ufeff\n'.encode(), b'heading\r\n', b''):
                with self.subTest(header=header):
                    catalog.write_bytes(header)
                    selected = dict(status='empty', blobs=0, publication_files={
                        catalog.name: dict(size=len(header), sha256=audit.file_sha256(catalog))})
                    manifest.write_text(json.dumps(selected))
                    if header in (b'heading', b'heading\n'):
                        self.assertEqual(audit.edition_publication.validate_publication_inventory(root, selected), 0)
                        continue
                    args = ['verify_presentation.py', '--binary', str(Path(tmp) / 'no-reader-supplied'),
                            '--root', str(root), '--publication-sha256', audit.file_sha256(manifest),
                            '--report', str(output)]
                    with mock.patch('sys.argv', args):
                        self.assertNotEqual(audit.main(), 0)
                    report = json.loads(output.read_bytes())
                    self.assertIn('header-only language catalog', report['error'])
                    self.assertFalse(report['scan_complete'])
                    self.assertNotIn('records', report)
                    self.assertNotIn('publication_manifest_sha256', report)

    def test_bound_scan_refuses_manifest_members_which_no_reader_selection_can_open(self):
        with Fixture() as f, tempfile.TemporaryDirectory() as out:
            f.language('Pol', [f.entry('a', 'body', language='Pol')])
            base = {p.relative_to(f.root).as_posix(): dict(size=p.stat().st_size, sha256=audit.file_sha256(p))
                    for p in f.root.rglob('*') if p.is_file()}
            for name in ('other.wikblb', 'legacy/aliases.wikblb.xz', 'languages/' + 'A' * 64 + '.wikblb'):
                with self.subTest(name=name):
                    path = f.root / name
                    path.parent.mkdir(exist_ok=True)
                    path.write_bytes(b'test payload')
                    files = base | {name: dict(size=path.stat().st_size, sha256=audit.file_sha256(path))}
                    manifest = f.root / 'complete.json'
                    manifest.write_text(json.dumps(dict(status='built', blobs=2, publication_files=files)))
                    report = Path(out) / 'report.json'
                    argv = ['audit', '--root', str(f.root), '--binary', str(Path(out) / 'unused-reader'),
                            '--report', str(report), '--publication-sha256', audit.file_sha256(manifest)]
                    with mock.patch('sys.argv', argv), mock.patch.object(audit, 'cli_query') as query:
                        self.assertNotEqual(audit.main(), 0)
                        query.assert_not_called()
                    result = json.loads(report.read_bytes())
                    self.assertIn(name, result['error'])
                    self.assertFalse(result['scan_complete'])
                    self.assertNotIn('records', result)
                    self.assertNotIn('publication_manifest_sha256', result)
                    path.unlink()

    def test_report_counts_are_bound_to_the_completed_publication_scan(self):
        with Fixture() as f, tempfile.TemporaryDirectory() as out:
            f.language('Test', [f.entry('one', 'body', language='Test')])
            member = next((f.root / 'languages').iterdir())
            member.write_bytes(b'one')
            files = {p.relative_to(f.root).as_posix(): dict(size=p.stat().st_size, sha256=audit.file_sha256(p))
                     for p in (member, f.root / 'languages.tsv')}
            manifest = f.root / 'complete.json'
            publication = dict(edition='testwiktionary', date='20261001', status='built', blobs=1, publication_files=files)
            manifest.write_text(json.dumps(publication))
            seal = audit.file_sha256(manifest)
            binary = Path(out) / 'reader'
            binary.touch()
            report = Path(out) / 'result.json'
            for mode in ('ok', 'findings', 'other-generation', 'incomplete-response', 'wrong-blob-total', 'changed-member'):
                with self.subTest(mode=mode):
                    manifest.write_text(json.dumps(publication | ({'blobs':2} if mode == 'wrong-blob-total' else {})))
                    if mode == 'changed-member':
                        member.write_bytes(b'two')
                    argv = ['verify_presentation.py', '--binary', str(binary), '--root', str(f.root),
                            '--report', str(report), '--summary-json', '--publication-sha256',
                            '0' * 64 if mode == 'other-generation' else audit.file_sha256(manifest)]
                    def response(binary, root, operation, *args):
                        value = f.query(operation, *args)
                        if mode == 'findings' and operation == 'export':
                            entry = f.entry('one', '__NOEDITSECTION__', language='Test')
                            value['entries'] = [entry]
                        if mode == 'incomplete-response' and operation == 'search':
                            value['matches'] = []
                        return value
                    with mock.patch('sys.argv', argv), mock.patch('builtins.print') as printed, \
                         mock.patch.object(audit, 'cli_query', side_effect=response) as query:
                        rc = audit.main()
                    summary = json.loads(printed.call_args.args[0])
                    full = json.loads(report.read_bytes())
                    self.assertEqual(summary['scan_complete'], mode in ('ok', 'findings'))
                    if mode in ('ok', 'findings'):
                        self.assertEqual(rc, 0 if mode == 'ok' else 1)
                        self.assertEqual(summary['status'], 'passed' if mode == 'ok' else 'failed')
                        # The paired Web intake reads the compact stdout receipt, not
                        # the full report. Do not silently drop either view proof.
                        counts = hashlib.sha256(b'language\0Test\0' + bytes(8)).hexdigest()
                        for result in (summary, full):
                            self.assertEqual((result['publication_manifest_sha256'], result['records']), (seal, 1))
                            self.assertEqual(result['alias_view_counts_sha256'], counts)
                            self.assertEqual(result['direct_language_redirects'], dict(count=0, sha256=hashlib.sha256(
                                b'language\0Test\0' + bytes(32)).hexdigest()))
                    else:
                        self.assertNotEqual(rc, 0)
                        for result in (summary, full):
                            self.assertNotIn('direct_language_redirects', result)
                            self.assertNotIn('alias_view_counts_sha256', result)
                            self.assertEqual(result['status'], 'error')
                            self.assertNotIn('records', result)
                            self.assertNotIn('publication_manifest_sha256', result)
                        if mode != 'incomplete-response':
                            query.assert_not_called()

    def run_report(self, text=None, error=None, compressed=False, summary_json=False):
        with Fixture() as f:
            if text is not None: f.language('English', [f.entry('fixture', text, language='English')])
            report = f.root / ('audit.json.gz' if compressed else 'audit.json')
            report.write_text('{"status":"passed"}')
            def output(argv, timeout):
                self.assertEqual(60, timeout)
                if error is not None: raise error
                # Match actual CLI argv: operation --root ROOT --format json PARTS.
                return json.dumps(f.query(argv[1], *argv[6:])).encode()
            argv = ['verify_presentation.py', '--binary', str(f.root / 'dict'),
                    '--root', str(f.root), '--report', str(report)]
            if summary_json:
                argv.append('--summary-json')
            with mock.patch.object(audit.subprocess, 'check_output', side_effect=output), \
                 mock.patch('sys.argv', argv), mock.patch('builtins.print') as printed:
                exit_value = audit.main()
            raw = report.read_bytes()
            if compressed:
                raw = gzip.decompress(raw)
            result = json.loads(raw)
            self.assertEqual(raw, (json.dumps(result, ensure_ascii=False, indent=2) + '\n').encode())
            stdout = printed.call_args.args[0]
            if summary_json:
                expected = {k: result[k] for k in ('status', 'scan_complete', 'semantic_acceptance', 'error',
                    'records', 'empty_language_records', 'search_keys_sha256', 'redirect_edges_sha256',
                    'alias_views', 'alias_view_counts_sha256', 'direct_language_redirects', 'section_destinations_sha256',
                    'direct_body_destinations', 'direct_definition_runs', 'direct_tables', 'sense_owners',
                    'language_record_count_mismatches', 'language_destination_mismatches') if k in result}
                if 'issues' in result:
                    expected['review_fields'] = len(result['issues'])
                self.assertEqual(json.loads(stdout), expected)
            elif result['status'] == 'error':
                self.assertTrue(stdout.startswith('PRESENTATION_AUDIT error '))
                self.assertLess(len(stdout), 530)
            else:
                self.assertEqual(
                    f"PRESENTATION_AUDIT {result['status']} records={result['records']} "
                    f"issues={len(result['issues'])} views={result['view_count']} commands={result['commands']}", stdout)
            return exit_value, result

    def test_report_preserves_review_exit_and_explicit_scope(self):
        code, result = self.run_report('__NOEDITSECTION__')
        self.assertEqual(1, code)
        self.assertEqual('failed', result['status'])
        self.assertEqual(1, result['records'])
        self.assertTrue(result['scan_complete'])
        self.assertTrue(result['diagnostic_only'])
        self.assertFalse(result['semantic_acceptance'])
        self.assertFalse(result['scope']['protected_literal_provenance'])

    def test_zero_hits_is_not_semantic_acceptance(self):
        code, result = self.run_report('ordinary visible text')
        self.assertEqual(0, code)
        self.assertEqual('passed', result['status'])
        self.assertEqual([], result['issues'])
        self.assertFalse(result['semantic_acceptance'])
        self.assertEqual(list(audit.SUPPORTED_KINDS), result['scope']['record_kinds'])

    def test_compressed_cli_report_preserves_all_three_outcomes(self):
        for kwargs in ({'text': 'სიტყვა'}, {'text': '{{მცდარი}}'}, {'error': OSError('missing binary')}):
            with self.subTest(kwargs=kwargs):
                self.assertEqual(self.run_report(**kwargs), self.run_report(**kwargs, compressed=True))
                self.assertEqual(self.run_report(**kwargs), self.run_report(**kwargs, compressed=True, summary_json=True))

    def test_cli_saves_locations_beyond_the_source_example_limit(self):
        with Fixture() as f:
            f.language('English', [])
            (f.root / 'languages.tsv').write_text('heading\nEnglish\n')
            body = '==English==\n' + '# missing\n' * 35
            raw = bz2.compress(('<mediawiki><page><title>absent</title><ns>0</ns><id>17</id>'
                                '<revision><id>25</id><text>' + body + '</text></revision></page></mediawiki>').encode())
            dump = f.root / 'wiki-date-pages-meta-current.xml.bz2'
            dump.write_bytes(raw)
            member = ['wiki', 'date', dump.name, len(raw), hashlib.sha1(raw).hexdigest()]
            manifest = dict(edition='wiki', date='date', build_inputs=dict(files=[member]))
            (f.root / 'complete.json').write_text(json.dumps(manifest))
            binary = f.root / 'dict'
            binary.touch()
            report = f.root / 'report.json.gz'
            argv = ['verify_presentation.py', '--root', str(f.root), '--binary', str(binary),
                    '--report', str(report), '--definition-dump', str(dump)]
            def query(_binary, _root, *parts):
                return f.query(*parts)

            with (mock.patch('sys.argv', argv), mock.patch.object(audit, 'cli_query', side_effect=query),
                  mock.patch('builtins.print')):
                self.assertEqual(audit.main(), 1)
            with gzip.open(report) as stream:
                result = json.load(stream)
            self.assertEqual(result['source_definitions']['unmatched'], 35)
            self.assertEqual(len(result['source_definitions']['examples']), 32)
            self.assertEqual(result['additional_unmatched_definitions'],
                             [dict(title='absent', owner='English', page='17', revision='25', line=n) for n in (34, 35, 36)])

    def test_report_larger_than_one_write_preserves_exact_bytes(self):
        result = {'issues': [{'title': f'词{n}', 'text': 'მცდარი\n[[target]]'} for n in range(2050)]}
        expected = (json.dumps(result, ensure_ascii=False, indent=2) + '\n').encode()
        with tempfile.TemporaryDirectory() as folder:
            for name in ('result.json', 'result.json.gz'):
                target = Path(folder, name)
                audit.write_report(target, result)
                actual = target.read_bytes()
                self.assertEqual(gzip.decompress(actual) if name.endswith('.gz') else actual, expected)

    def test_interrupted_report_preserves_previous_file_and_removes_partial_output(self):
        def interrupted(_):
            yield '{"records":'
            raise OSError(errno.ENOSPC, 'disk full')

        with tempfile.TemporaryDirectory() as folder:
            for name in ('report.json', 'report.json.gz'):
                path = Path(folder, name)
                audit.write_report(path, {'records': 42})
                previous = path.read_bytes()
                with mock.patch.object(audit, 'report_chunks', interrupted), self.assertRaises(OSError) as caught:
                    audit.write_report(path, {'records': 50})
                self.assertEqual(caught.exception.errno, errno.ENOSPC)
                self.assertEqual(path.read_bytes(), previous)
                self.assertEqual(list(Path(folder).glob('.audit-report-*')), [])

    def test_report_keeps_existing_symlink_encoding_and_private_mode(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder, 'report-data')
            target.touch(mode=0o600)
            alias = Path(folder, 'result.json.gz')
            alias.symlink_to(target.name)
            audit.write_report(alias, {'records': 42})
            self.assertTrue(alias.is_symlink())
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(gzip.decompress(target.read_bytes())), {'records': 42})

    def test_durable_report_requires_a_file_before_index_cleanup(self):
        with self.assertRaisesRegex(audit.ScanError, 'regular report file'):
            audit.write_report(Path(os.devnull), {}, require_regular=True)

    def test_diagnostic_spools_preserve_order_counts_and_unicode_at_batch_boundaries(self):
        for codec in (None, audit.zstd):
            with self.subTest(codec=codec), mock.patch.object(audit, 'zstd', codec), ExitStack() as resources:
                for size in (0, 1, 128, 129, 256, 257):
                    rows = audit.ReportRows(resources)
                    expected = [{'title': f'𛀀 {n}', 'text': 'line\n\"ქართული\"' * 14} for n in range(size)]
                    for row in expected:
                        rows.append(row)
                    self.assertEqual(len(rows), size)
                    self.assertLessEqual(len(rows.pending), 128)
                    self.assertEqual(''.join(audit.report_chunks({'issues': rows})),
                                     json.dumps({'issues': expected}, ensure_ascii=False, indent=2) + '\n')

    def test_command_timeout_exit_and_json_errors_replace_stale_success(self):
        for error in (subprocess.CalledProcessError(1, ['dict']),
                      subprocess.TimeoutExpired(['dict'], 60),
                      json.JSONDecodeError('invalid', 'x', 0), OSError('missing binary')):
            with self.subTest(error=type(error).__name__):
                code, result = self.run_report(error=error)
                self.assertEqual(2, code)
                self.assertEqual('error', result['status'])
                self.assertFalse(result['scan_complete'])
                self.assertFalse(result['semantic_acceptance'])


class RedirectAuditTests(unittest.TestCase):
    def test_unfollowed_and_direct_reader_roles_must_match_reviewed_xml(self):
        with Fixture() as f:
            alias = dict(Fixture.entry('B','alias',kind='alias'),alias=dict(xml_target='C',target_title='C',fragment=''),
                         redirect=dict(source_title='B',target_title='C',fragment='',followed=False))
            f.neutral([alias])
            scan = lambda edges: audit.scan(f.root,f.query,reviewed_main_redirects=edges)
            scan({'B':'C','Excluded':'Else'})
            with self.assertRaisesRegex(audit.ScanError,'redirect role differs'):
                scan({})
            with self.assertRaisesRegex(audit.ScanError,'redirect destination differs'):
                scan({'B':'D'})
            f.tables[('language',None)]['B']['alias']['xml_target']='D'
            with self.assertRaisesRegex(audit.ScanError,'alias XML target differs'):
                scan({'B':'C'})
        with Fixture() as f:
            f.language('English',[f.entry('B','definition',language='English')])
            with self.assertRaisesRegex(audit.ScanError,'redirect role differs'):
                scan({'B':'C'})

    def test_bound_xml_targets_follow_selected_source_keys_once_across_resume(self):
        from source_definition_audit import SourceDefinitions
        with Fixture() as f:
            keys = ['An tSicil', 'Yn Rank']
            for owner in ('English','Welsh'):
                words = [f.entry(key[0].lower()+key[1:],'word',language=owner) for key in keys]
                f.language(owner,words,{key:dict(word,redirect=dict(source_title=key,
                    target_title=word['title'],fragment='',followed=True)) for key,word in zip(keys,words)})
            # Controlled XML/Reader inputs. The stored Manx member is exercised
            # separately in the Web test; no generation is manufactured here.
            pages = [('Yn Rank','yn Rank',0),('An tSicil','an tSicil',0),('Excluded','Other',0),
                     ('Conflict','One',0),('Conflict','Two',0),('Foreign','Else',100),
                     ('A&amp;B','Té#Here',0),('A&amp;B','Té#Here',0)]
            xml = '<mediawiki>'+''.join(f'<page><ns>{ns}</ns><title>{title}</title><redirect title="{target}"/><revision><text>#REDIRECT [[{target}]]</text></revision></page>'
                for title,target,ns in pages)+'<page><ns>0</ns><title>Private</title><redirect title="One"/><revision><text deleted="deleted"/></revision></page></mediawiki>'
            dump=f.root/'testwiktionary-20261001-pages-meta-current.xml.bz2'
            data=bz2.compress(xml.encode()); dump.write_bytes(data)
            files=[['testwiktionary','20261001',dump.name,len(data),hashlib.sha1(data).hexdigest()]]
            (f.root/'complete.json').write_text(json.dumps(dict(edition='testwiktionary',date='20261001',build_inputs={'files':files})))
            seen=[]
            f.page_size=1
            for resume in (False,True):
                with ExitStack() as resources:
                    cp=audit.AuditCheckpoint(resources,f.root/'audit.db',{'targets':'selected'})
                    cp.guard=lambda: None
                    if resume:
                        resources.enter_context(mock.patch.object(SourceDefinitions,'_read_pages',side_effect=AssertionError('XML replay')))
                    review=resources.enter_context(closing(SourceDefinitions('',f.root,[dump],checkpoint=cp,track_main_redirects=True)))
                    self.assertEqual(review.main_redirect_target('A&B'),'Té#Here')
                    self.assertIsNone(review.main_redirect_target('Conflict'))
                    for absent in ('Foreign','Private'):
                        with self.assertRaisesRegex(ValueError,'absent from selected XML'):
                            review.main_redirect_target(absent)
                    def target(title):
                        if not resume and seen:
                            raise RuntimeError('pause before second redirect')
                        seen.append(title)
                        return review.main_redirect_target(title)
                    def scan():
                        return audit.scan(f.root,f.query,checkpoint=cp,checkpoint_guard=lambda: None,xml_redirect_target=target)
                    if not resume:
                        with self.assertRaisesRegex(RuntimeError,'pause before second'):
                            scan()
                    else:
                        actual=scan()
                        self.assertEqual(actual['status'],'passed')
                        self.assertEqual(actual['source_xml_main_redirect_targets'],
                            dict(selected=2,ambiguous=0,unfollowed_checked=0,sha256='7f7b408a3b006ce02ef857d12511e8dcac98dab0001661f6eb369976e7f799f0'))
                        uncertain=audit.scan(f.root,f.query,xml_redirect_target=lambda _: review.main_redirect_target('Conflict'))
                        self.assertEqual(uncertain['source_xml_main_redirect_targets'],dict(selected=2,ambiguous=2,unfollowed_checked=0))
                        self.assertNotIn('source_xml_main_redirect_targets',audit.scan(f.root,f.query))
            self.assertEqual(seen,keys)  # no duplicate work for a second language or after resume

    def test_xml_target_is_compared_to_unfollowed_alias_body_not_a_second_hop(self):
        def alias(title, dest, shown, followed):
            return dict(Fixture.entry(shown, 'alias', kind='alias'),
                alias=dict(xml_target=dest,target_title=dest,fragment=''),
                redirect=dict(source_title=title,target_title=shown if followed else dest,fragment='',followed=followed))
        with Fixture() as f:
            f.neutral([alias('B','C','B',False)])
            def scan():
                return audit.scan(f.root,f.query,xml_redirect_target={'B':'C'}.__getitem__)
            self.assertEqual(scan()['source_xml_main_redirect_targets']['unfollowed_checked'],1)
            f.tables[('language',None)]['B']['alias']['xml_target']='D'
            with self.assertRaisesRegex(audit.ScanError,"alias XML target differs.*'B'"):
                scan()
            f.tables[('language',None)]['B']=alias('B','D','C',True)
            self.assertEqual(scan()['source_xml_main_redirect_targets']['unfollowed_checked'],0)
            # Same number of valid edges, current lookup/display agree, but the
            # incoming target no longer agrees with its selected XML source.
            f.tables[('language',None)]['B']=alias('B','D','Wrong',True)
            with self.assertRaisesRegex(audit.ScanError,"Reader redirect destination differs.*'B'"):
                scan()

    def test_alias_destination_needs_a_direct_headword_in_its_own_language(self):
        # Exercise a defective Reader boundary: one heading can export a target
        # via a redirect but omits its direct key, while its sibling lists it.
        # Catalog counts still agree with every ordinary search page.
        with Fixture() as f:
            for heading in ('English', 'Welsh'):
                car = f.entry('car', 'gleashtan', language=heading)
                edge = dict(source_title='Auto', target_title='car', fragment='', followed=True)
                alias = dict(car, redirect=edge)
                direct = [car] if heading == 'Welsh' else [f.entry('cat', 'animal', language=heading)]
                f.language(heading, direct, {'Auto':alias})

            witnessed = []
            result = audit.scan(f.root, f.query, observe_record=lambda e: witnessed.append((e['language'], e['title'])))
            self.assertEqual(result['language_record_count_mismatches'], [])
            self.assertEqual(result['language_destination_mismatches'],
                             [dict(language='English', ordinary_keys=1, distinct_destinations=2)])
            self.assertEqual(result['status'], 'failed')
            self.assertEqual(witnessed, [('English', 'cat'), ('Welsh', 'car')])

    def test_consumed_main_search_keys_have_the_dated_source_role(self):
        publication = audit.edition_publication
        review = json.loads(publication.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())[
            'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0']
        sources = {}
        publication.reviewed_language_records(review, main_sources=sources)
        self.assertEqual((len(sources), sum(bool(value) for value in sources.values())), (613,4))
        self.assertEqual(sources['Yn Rank'], 'yn Rank')
        self.assertEqual(sources['car'], '')
        # Each case has one direct row, one redirect. Only their source identities differ.
        for direct, redirect, error in [('car','Yn Rank',None), ('CAR-not-in-the-index','Yn Rank','absent'),
                ('Yn Rank','car','role'), ('car','awe','role')]:
            with self.subTest(direct=direct,redirect=redirect), Fixture() as f:
                edge = dict(source_title=redirect,target_title='yn Rank',fragment='',followed=False)
                f.language('English',[f.entry(direct,'word',language='English')],
                    {redirect:dict(f.entry(redirect,'redirect',kind='alias'),redirect=edge,alias=dict(xml_target='yn Rank'))})
                if error:
                    with self.assertRaisesRegex(audit.ScanError, 'Reviewed main source '+error):
                        audit.scan(f.root,f.query,main_sources=sources)
                else:
                    self.assertEqual(audit.scan(f.root,f.query,main_sources=sources)['status'],'passed')

    def test_source_route_uses_the_literal_index_title_source_bit_and_selected_reader_role(self):
        from types import SimpleNamespace
        from page_index_audit import PageIdMembership
        from verify_source_index import RedirectDestinations
        registry = SimpleNamespace(routes={0:('', 'language'),10:('Template',None),110:('R','rhymes')},
                                   prefix_ids={b'R':110,b'Alias':110,b'Template':10},sha256='1'*64)
        facts=audit.SourceRedirects(registry,RedirectDestinations())
        ids=PageIdMembership(retain_xml=False,track_sql_titles=True,namespace_registry=registry,track_redirect_targets=True,track_route_pages=True)
        # Even a registered alternate prefix is not equivalent to the Writer's
        # literal title. Capture it without retaining all ordinary titles.
        pages=[(1,110,b'Alias:Key',b'Key',True),(2,110,b'R:No text',b'No_text',False),
               (3,10,b'Template:X',b'X',True),(4,0,b'A:B',b'A:B',True)]
        for i,ns,title,_,has_source in pages:
            ids.add(i,ns,title,revision=i+10,content_model=b'wikitext',timestamp=b'date',has_source=has_source)
        ids.seal('0'*64)
        cases=[('A',110,'Alias:Key','rhymes','Key'),('B',110,'R:Key','',''),('C',110,'R:No text','',''),
               ('D',0,'A:B','language','A:B'),('E',None,'A:B','',''),('F',10,'Template:X','','')]
        for source,ns,title,_,_ in cases: facts.observe(0,source.encode(),title.encode(),b'',ns)
        ids.compare_page_sql(((i,ns,i+10,0,None,0,key) for i,ns,title,key,present in reversed(pages)),
                             observe_page=facts.destinations.page)
        for source,ns,title,role,key in cases:
            edge=dict(source_title=source,target_title=title,fragment='',followed=False)
            body=dict(alias=dict(xml_target=title,target_title=title,fragment=''))
            result=facts.check('language',source,body,edge,None)
            self.assertEqual(result.decode().split('\0'),[source,'0',title,str(ns) if ns is not None else '-',role,key])
            with self.assertRaisesRegex(audit.ScanError,'outside its source route'):
                facts.check('language',source,dict(kind='citations'),dict(edge,followed=True),None)
            if role:
                self.assertEqual(result,facts.check('language',source,dict(kind=role),dict(edge,followed=True),None))

    def test_source_redirect_route_resumes_at_the_next_original_key(self):
        from types import SimpleNamespace
        from verify_source_index import RedirectDestinations
        facts=audit.SourceRedirects(SimpleNamespace(routes={0:('','language')}),RedirectDestinations())
        with Fixture() as f, tempfile.TemporaryDirectory() as scratch:
            entries={}
            chain=bytes(32)
            for source,target in [('A','Target'),('B','Missing')]:
                facts.observe(0,source.encode(),target.encode(),b'',0)
                edge=dict(source_title=source,target_title=target,fragment='',followed=False)
                entries[source]=dict(f.entry(source,'alias',kind='alias'),redirect=edge,alias=dict(
                    target_title=target,xml_target=target,fragment=''))
                role,key=('language','Target') if source=='A' else ('','')
                chain=hashlib.sha256(chain+'\0'.join((source,'0',target,'0',role,key)).encode()).digest()
            facts.destinations.page(b'Target',0,True)
            f.language('Welsh',[],entries);f.page_size=1
            def run(resuming):
                def query(operation,*parts):
                    if operation=='search':
                        offset=parts[parts.index('--offset')+1]
                        if not resuming and offset=='1': raise RuntimeError('boundary after first route')
                        if resuming: self.assertNotEqual(offset,'0')
                    return f.query(operation,*parts)
                with ExitStack() as stack:
                    cp=audit.AuditCheckpoint(stack, Path(scratch)/'state.db',{'case':'route-resume'})
                    return audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None,source_redirects=facts)
            with self.assertRaisesRegex(RuntimeError,'after first route'): run(False)
            report=run(True)
            self.assertEqual(report['alias_views'],2)
            self.assertEqual(report['source_namespace_routes_sha256'],hashlib.sha256(b'language\0Welsh\0'+chain).hexdigest())

    def test_source_route_digest_counts_each_view_including_unfollowed_aliases(self):
        from types import SimpleNamespace
        from verify_source_index import RedirectDestinations
        facts=audit.SourceRedirects(SimpleNamespace(routes={0:('','language')}),RedirectDestinations())
        facts.observe(0,b'Origin',b'Target',b'part',0)
        facts.destinations.page(b'Target',0,True)
        with Fixture() as f:
            edge=dict(source_title='Origin',target_title='Target',fragment='part',followed=False)
            reading=dict(f.entry('Origin','alias',kind='alias'),alias=dict(xml_target='Target',target_title='Target',fragment='part'),redirect=edge)
            for lang in ('English','Welsh'): f.language(lang,[],{'Origin':reading})
            report=audit.scan(f.root,f.query,source_redirects=facts)
            selected=hashlib.sha256(bytes(32)+b'Origin\x000\0Target\x000\0language\0Target').digest()
            self.assertEqual(report['source_namespace_routes_sha256'],hashlib.sha256(
                b'language\0English\0'+selected+b'language\0Welsh\0'+selected).hexdigest())

    def test_one_verified_sql_edge_is_checked_in_each_reader_view_not_only_on_first_decode(self):
        from types import SimpleNamespace
        facts = audit.SourceRedirects(SimpleNamespace(routes={0:('', 'language'), 10:('Template',None), 110:('R','rhymes')}))
        facts.observe(0,b'Source',b'Destination',b'part_A')
        facts.observe(10,b'Template:Source',b'Destination',b'not shipped')
        facts.observe(110,b'R:Source',b'Destination',b'part_B')
        body = dict(xml_target='Destination',target_title='Destination',fragment='part_A')
        edge = dict(source_title='Source',target_title='Destination',fragment='part_A',followed=False)
        with Fixture() as f:
            one = dict(f.entry('Source','first alias',kind='alias'),alias=body,redirect=edge)
            # The second view follows this edge to a different alias; its
            # outgoing metadata must not overwrite the incoming section.
            two = dict(f.entry('Destination','second alias',kind='alias'),redirect=dict(edge,followed=True),
                       alias=dict(xml_target='Next',target_title='Next',fragment='Next section'))
            f.language('English',[],{'Source':one})
            f.language('Welsh',[],{'Source':two})
            def scan(): return audit.scan(f.root,f.query,source_redirects=facts)
            self.assertEqual(scan()['alias_views'],2)
            two['redirect']['fragment']='part A'
            with self.assertRaisesRegex(audit.ScanError,'fragment differs'): scan()
            two['redirect']['fragment']='part_A'
            one['alias']['fragment']='Changed'
            with self.assertRaisesRegex(audit.ScanError,'body differs'): scan()
            one['alias']['fragment']='part_A'
            f.tables[('language','English')]['Source']=f.entry('Source','ordinary',language='English')
            with self.assertRaisesRegex(audit.ScanError,'ordinary record'): scan()
        with self.assertRaisesRegex(audit.ScanError,'absent'):
            facts.check('rhymes','Source',one,edge,None)
        with self.assertRaisesRegex(audit.ScanError,'Ambiguous'):
            facts.observe(110,b'R:Source',b'Other',b'')

    def test_dated_redirect_sql_binds_reader_fragment_independently_of_xml_title(self):
        pub = audit.edition_publication
        review = json.loads(pub.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())[
            'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0']
        sources, fragments = {}, {}
        pub.reviewed_language_records(review, main_sources=sources, main_fragments=fragments)
        self.assertEqual(fragments,{'main Page':(1700,''),'Main Page':(2211,''),'An tSicil':(2373,''),'Yn Rank':(2468,'')})
        source, target = 'An tSicil', 'an tSicil'
        with Fixture() as f:
            edge = dict(source_title=source,target_title=target,fragment='',followed=False)
            body = dict(xml_target=target,target_title=target,fragment='')
            e = dict(f.entry(source,'alias',kind='alias'),redirect=edge,alias=body)
            f.language('English',[],{source:e})
            def scan():
                return audit.scan(f.root,f.query,main_sources=sources,main_fragments=fragments)
            self.assertEqual(scan()['source_sql_main_redirect_ids'],[2373])
            edge['fragment'] = body['fragment'] = 'Other'
            with self.assertRaisesRegex(audit.ScanError,'Reader redirect fragment differs from dated SQL'):
                scan()
            edge['fragment']=''
            with self.assertRaisesRegex(audit.ScanError,'Exported alias fragment differs from dated SQL'):
                scan()
        # A reviewed fragment is incoming. Even if the record we followed
        # happens to be another alias, its outgoing fragment is not this one.
        with Fixture() as f:
            f.language('English',[],{source:dict(f.entry(target,'second alias',kind='alias'),
                redirect=dict(edge,followed=True),alias=dict(xml_target='third',fragment='Elsewhere'))})
            self.assertEqual(scan()['status'],'passed')
        wrong = dict(review,main_redirect_fragments=dict(review['main_redirect_fragments'],by_page_id={'1700':''}))
        with self.assertRaisesRegex(ValueError,'differs from reviewed SQL page IDs'):
            pub.reviewed_language_records(wrong,main_fragments={})

    def test_main_redirect_must_route_to_its_indexed_title_in_each_view(self):
        publication = audit.edition_publication
        review = json.loads(publication.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())[
            'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0']
        sources = {}
        publication.reviewed_language_records(review, main_sources=sources)
        source, target = 'Yn Rank', 'yn Rank'
        self.assertEqual(sources[source], target)
        # An unfollowed full export exposes both the routed title and the
        # original alias body. Neither is an independent source for the other.
        for routed, xml, error in [(source,target,'redirect destination'),(target,source,'alias XML target'),
                                   (target,target,None)]:
            with self.subTest(routed=routed, xml=xml), Fixture() as f:
                edge = dict(source_title=source,target_title=routed,fragment='',followed=False)
                f.neutral([dict(f.entry(source,'alias',kind='alias'),redirect=edge,alias=dict(xml_target=xml))])
                if error:
                    with self.assertRaisesRegex(audit.ScanError, error):
                        audit.scan(f.root, f.query, main_sources=sources)
                else:
                    self.assertEqual(audit.scan(f.root, f.query, main_sources=sources)['status'], 'passed')
        # The displayed alias can be the *next* hop. Its own XML field must
        # not be checked against the first source. A self-consistent but
        # misrouted second overlay must still be rejected.
        for routed in (target, source):
            with self.subTest(second_overlay=routed), Fixture() as f:
                for owner, dest in [('English',target),('Welsh',routed)]:
                    edge = dict(source_title=source,target_title=dest,fragment='',followed=True)
                    f.language(owner, [], {source:dict(f.entry(dest,'second alias',kind='alias'),
                                                       redirect=edge,alias=dict(xml_target='another hop'))})
                if routed == target:
                    self.assertEqual(audit.scan(f.root,f.query,main_sources=sources)['status'],'passed')
                else:
                    with self.assertRaisesRegex(audit.ScanError, 'redirect destination'):
                        audit.scan(f.root,f.query,main_sources=sources)

    def test_source_marker_cohort_adds_exact_welsh_records_without_claiming_sole_owners(self):
        pub = audit.edition_publication
        review = json.loads(pub.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())['e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0']
        old = pub.reviewed_language_records(review)
        sole = {}
        full = pub.reviewed_language_records(review, sole_owners=sole, include_source_cohort=True)
        self.assertEqual((len(old['Welsh']),len(full['Welsh']),sum(map(len,full.values()))),(18,73,210))
        self.assertEqual(full['Welsh']['pili-pala'],('cy',2486,13177))
        self.assertEqual(full['Welsh']['barf'],('cy',2142,12921))
        self.assertNotIn('barf',sole)  # English on the same page is legitimate.
        # Drive the maintained scan with controlled views: the same spelling in
        # English cannot fill the Welsh requirement. No native process is run.
        required = {'Welsh':{t:full['Welsh'][t] for t in ('barf','pili-pala')}}
        with Fixture() as f:
            f.language('Welsh',[dict(f.entry('barf','faasaag',language='Welsh'),language_code='cy')],{})
            f.language('English',[dict(f.entry('pili-pala','other language',language='English'),language_code='en')],{})
            result = audit.scan(f.root,f.query,reviewed_records=required)
            self.assertEqual(result['status'],'failed')
            self.assertEqual(result['reviewed_language_records'],dict(expected=2,matched=1,missing=[
                dict(heading='Welsh',title='pili-pala',code='cy',page_id=2486,revision_id=13177,reason='missing-title')]))
        import download_wiktionaries as discovery
        jobs = json.loads(gzip.decompress((Path(__file__).with_name('testdata')/'gv-current-figure/dumpstatus.json.gz').read_bytes()))['jobs']
        rows = [['gvwiktionary','20261001',name,info['size'],info['sha1']] for j in discovery.JOBS for name,info in jobs[j]['files'].items()]
        pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0'
        manifest = dict(edition='gvwiktionary',date='20261001',build_inputs=dict(files=rows))
        self.assertEqual(pub.verify_source_inventory(manifest,pin),review)
        for key in ('source_marker_cohort','word_class_senses'):
            wrong = dict(review,**{key:dict(review[key],xml_sha1='0'*40)})
            with mock.patch.object(pub,'reviewed_page_index',return_value=wrong), self.assertRaisesRegex(ValueError,'differs from selected XML'):
                pub.verify_source_inventory(manifest,pin)
        cohort = review['source_marker_cohort']
        for ids in ([2486,2486],[False],[2486,0],[10**9],[17]):  # 17 is a real template, not a main article
            with self.subTest(ids=ids), self.assertRaisesRegex(ValueError,'source marker cohort'):
                pub.reviewed_language_records(dict(review,source_marker_cohort=dict(cohort,page_ids=ids)),include_source_cohort=True)

    def test_reviewed_manx_owners_demand_the_direct_key_and_code_after_resume(self):
        publication = audit.edition_publication
        reviews = json.loads(publication.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())
        review = reviews['e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0']
        all_records = publication.reviewed_language_records(review)
        self.assertEqual(sum(map(len, all_records.values())),155)
        self.assertEqual(all_records['Welsh']['dŵr'], ('cy',2938,13010))
        self.assertIsNone(publication.reviewed_language_records(None))
        with Fixture() as f, tempfile.TemporaryDirectory() as tmp:
            # Real source requirements, supplied Reader responses. Here the
            # Welsh view offers car directly and English can only redirect to it.
            expected = {h:{'car':all_records[h]['car']} for h in ('English','Welsh')}
            self.assertEqual(expected['English']['car'][1:],expected['Welsh']['car'][1:])
            target = dict(f.entry('car','gleashtan',language='English'),language_code='en')
            edge = dict(source_title='Auto',target_title='car',fragment='',followed=True)
            f.language('English',[],{'Auto':dict(target,redirect=edge)})
            welsh = dict(target,language='Welsh',language_code='en')
            f.language('Welsh',[welsh],{'Auto':dict(welsh,redirect=edge)})
            path = Path(tmp)/'progress.db'
            for resume in (False,True):
                with ExitStack() as resources:
                    cp = audit.AuditCheckpoint(resources,path,{'case':'reviewed owners'})
                    query = mock.Mock(side_effect=AssertionError('replayed Reader data')) if resume else f.query
                    result = audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None,reviewed_records=expected)
                    report = result['reviewed_language_records']
                    self.assertEqual((report['expected'],report['matched'],result['status']),(2,0,'failed'))
                    self.assertEqual([(r['heading'],r['reason'],r.get('observed_code')) for r in report['missing']],
                                     [('English','missing-title',None),('Welsh','language-code','en')])
            f.language('Welsh',[dict(target,language='Welsh',language_code='cy')])
            f.language('English',[target])
            positive = audit.scan(f.root,f.query,reviewed_records=expected)
            self.assertEqual(positive['reviewed_language_records'],dict(expected=2,matched=2,missing=[]))
            self.assertEqual(positive['status'],'passed')
        with Fixture() as empty:
            result = audit.scan(empty.root,empty.query,reviewed_records=all_records)
            report = result['reviewed_language_records']
            self.assertEqual((result['status'],report['expected'],report['matched']),('failed',155,0))
            self.assertEqual({r['reason'] for r in report['missing']},{'missing-heading'})

    def test_manx_zaza_source_owners_are_not_satisfied_by_the_dimli_view(self):
        publication = audit.edition_publication
        pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0'
        review = json.loads(publication.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())[pin]
        records = publication.reviewed_language_records(review)
        expected = records.get('Zaza', {})
        self.assertEqual(len(expected), 7)
        self.assertEqual(expected['awe'], ('zza', 3695, 14003))
        self.assertEqual(expected['kutık'], ('zza', 3701, 14011))
        # Supplied native responses reproduce the sealed member owner. A direct
        # search result with exactly the right title cannot repair its language.
        with Fixture() as f:
            f.language('Dimli', [dict(f.entry(t, 'body', language='Dimli'), language_code='diq') for t in expected])
            result = audit.scan(f.root, f.query, reviewed_records={'Zaza':expected})
            coverage = result['reviewed_language_records']
            self.assertEqual((result['status'], coverage['expected'], coverage['matched']), ('failed', 7, 0))
            self.assertEqual({(m['title'], m['reason']) for m in coverage['missing']},
                             {(t, 'missing-heading') for t in expected})

    def test_stale_dimli_copies_fail_even_with_every_zaza_headword_present(self):
        pub = audit.edition_publication
        review = json.loads(pub.REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())[
            'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0']
        sole = {}
        expected = {'Zaza':pub.reviewed_language_records(review, sole_owners=sole)['Zaza']}
        self.assertEqual(sole, dict.fromkeys(expected['Zaza'], 'Zaza'))
        with Fixture() as f, tempfile.TemporaryDirectory() as tmp:
            for heading, code in [('Zaza','zza'),('Dimli','diq')]:
                f.language(heading,[dict(f.entry(t,'body',language=heading),language_code=code) for t in sole])
            for resumed in (False, True):
                with ExitStack() as resources:
                    cp = audit.AuditCheckpoint(resources,Path(tmp)/'owner.db',{'review':'dual owner'})
                    query = mock.Mock(side_effect=AssertionError('replayed stored records')) if resumed else f.query
                    result = audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None,
                                        reviewed_records=expected,sole_owners=sole)
                    r = result['reviewed_language_records']
                    self.assertEqual((result['status'], r['matched'], r['missing'], r['unexpected_owner_count']),
                                     ('failed', 7, [], 7))
                    self.assertEqual({(v['title'],v['expected_heading'],v['observed_heading'],v['observed_code'])
                                      for v in r['unexpected_owner_examples']}, {(t,'Zaza','Dimli','diq') for t in sole})
            f.language('Dimli', [dict(f.entry('other','body',language='Dimli'),language_code='diq')])
            result = audit.scan(f.root,f.query,reviewed_records=expected,sole_owners=sole)
            self.assertEqual((result['status'],result['reviewed_language_records']['unexpected_owner_count']),('passed',0))

    def test_direct_language_witness_after_alias_survives_a_checkpoint(self):
        with Fixture() as f, tempfile.TemporaryDirectory() as temp:
            target = f.entry('car', 'gleashtan', language='Welsh')
            aliases = {name:dict(target, redirect=dict(source_title=name, target_title='car', fragment='', followed=True))
                       for name in ('Auto', 'z')}
            f.language('Welsh', [target], aliases)
            f.page_size = 1
            path = Path(temp) / 'progress.db'
            seen = []
            def observe(entry):
                seen.append((entry['title'], entry.get('redirect')))

            def interrupted(operation, *parts):
                if operation == 'search' and parts[parts.index('--offset') + 1] == '1':
                    raise RuntimeError('stop after first alias')
                return f.query(operation, *parts)
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, {'case':'direct headword'})
                with self.assertRaisesRegex(RuntimeError, 'stop after first alias'):
                    audit.scan(f.root, interrupted, checkpoint=checkpoint, checkpoint_guard=lambda: None, observe_record=observe)
            self.assertEqual(seen, [])
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, {'case':'direct headword'})
                result = audit.scan(f.root, f.query, checkpoint=checkpoint, checkpoint_guard=lambda: None, observe_record=observe)
            self.assertEqual(seen, [('car', None)])
            self.assertEqual((result['records'], result['duplicate_destinations']), (1, 2))
            self.assertEqual(result['language_destination_mismatches'], [])
            self.assertEqual(result['status'], 'passed')

    def test_followed_export_must_display_its_direct_target_even_if_the_target_is_an_alias(self):
        with Fixture() as f:
            start = dict(source_title='Loop A', target_title='Loop B', fragment='First', followed=True)
            following = dict(xml_target='cat', target_title='cat', fragment='Next')
            record = dict(f.entry('Loop B', 'next redirect', kind='alias'), redirect=start, alias=following)
            f.language('English', [], {'Loop A':record})
            self.assertEqual(audit.scan(f.root, f.query)['status'], 'passed')
            for change in [dict(title='cat'), dict(redirect=dict(start, followed=False)),
                           dict(redirect=dict(start, followed=1)), dict(redirect=dict(start, fragment=None)),
                           dict(redirect=dict(start, fragment='é' * 128))]:
                f.tables['language','English']['Loop A'] = dict(record, **change)
                with self.subTest(change=change), self.assertRaisesRegex(audit.ScanError, 'redirect'):
                    audit.scan(f.root, f.query)

    def test_followed_language_redirects_are_bound_to_the_selected_heading(self):
        # Same stored edges, headings, direct records and distinct destinations:
        # only the view which actually follows the redirect changes.
        with Fixture() as f:
            edge = dict(source_title='Abandon', target_title='abandon', fragment='', followed=True)
            unresolved = dict(f.entry('Abandon', 'link', kind='alias'), redirect=dict(edge, followed=False))
            reports = []
            for resolved in ('English', 'Other'):
                for language in ('English', 'Other'):
                    direct = f.entry('abandon', 'word', language=language)
                    f.language(language, [direct], {'Abandon':dict(direct, redirect=edge) if resolved == language else unresolved})
                reports.append(audit.scan(f.root, f.query))
            a, b = reports
            for field in ('search_keys_sha256', 'redirect_edges_sha256', 'alias_views', 'records'):
                self.assertEqual(a[field], b[field])
            self.assertEqual([r['direct_language_redirects']['count'] for r in reports], [1, 1])
            self.assertNotEqual(a['direct_language_redirects']['sha256'], b['direct_language_redirects']['sha256'])
            # Independently frame the one observed incoming edge in its original view.
            edge_hash = hashlib.sha256(bytes(32) + b'Abandon\0abandon\0').digest()
            self.assertEqual(a['direct_language_redirects']['sha256'], hashlib.sha256(
                b'language\0English\0' + edge_hash + b'language\0Other\0' + bytes(32)).hexdigest())

    def test_direct_language_redirect_digest_resumes_at_the_next_native_export(self):
        with Fixture() as f:
            record = f.entry('word', 'definition', language='English')
            edge = dict(source_title='Alias', target_title='word', fragment='Sense', followed=True)
            f.language('English', [record], {'Alias':dict(record, redirect=edge)})
            f.page_size = 1
            offsets = []
            def query(cmd, *parts):
                if cmd == 'search':
                    offsets.append(int(parts[parts.index('--offset') + 1]))
                    if offsets == [0, 1]:
                        raise RuntimeError('after redirect')
                return f.query(cmd, *parts)
            for paused in (True, False):
                with ExitStack() as stack:
                    cp = audit.AuditCheckpoint(stack, f.root/'follows.db', {'case':'followed routes'})
                    if paused:
                        with self.assertRaisesRegex(RuntimeError, 'after redirect'):
                            audit.scan(f.root, query, checkpoint=cp, checkpoint_guard=lambda:None)
                    else:
                        resumed = audit.scan(f.root, query, checkpoint=cp, checkpoint_guard=lambda:None)
            self.assertEqual(offsets, [0, 1, 1])
            chain = hashlib.sha256(bytes(32) + b'Alias\0word\0Sense').digest()
            self.assertEqual(resumed['direct_language_redirects'], dict(count=1,
                sha256=hashlib.sha256(b'language\0English\0' + chain).hexdigest()))

    def test_shared_main_redirect_can_resolve_differently_but_cannot_change_its_fragment(self):
        with Fixture() as f:
            edge = dict(source_title='Abandon', target_title='abandon', fragment='', followed=True)
            english = f.entry('abandon', 'word', language='English')
            unresolved = dict(f.entry('Abandon', 'link', kind='alias'), redirect=dict(edge, followed=False))
            f.language('English', [english], {'Abandon':dict(english, redirect=edge)})
            f.language('Unclassified', [], {'Abandon':unresolved})
            valid = audit.scan(f.root,f.query)
            self.assertEqual(valid['status'], 'passed')
            unresolved['redirect']['fragment'] = 'Sense'
            changed = audit.scan(f.root,f.query)
            self.assertEqual(changed['search_keys_sha256'], valid['search_keys_sha256'])
            self.assertEqual(changed['records'],valid['records'])
            self.assertEqual(changed['status'], 'failed')
            self.assertEqual([(v['example_heading'],v['headings'],v['redirects']) for v in changed['shared_redirect_edge_variants']],
                             [('English',1,1),('Unclassified',1,1)])

    def test_redirect_destinations_survive_disk_resume_and_detect_equal_key_substitution(self):
        # Read only these two source pages, independently of the DAL1 decoder.
        index = Path(__file__).parent / 'testdata/gv-regional-proper-nouns/dated-page-index.tsv'
        expected = 'e5e66fae508a86b63fb15cf3f6d2b7406e82afb6fb5317ce354b5149eb262f7f'
        self.assertEqual(audit.file_sha256(index), 'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        with Fixture() as f:
            entries = []
            for line in index.read_text(encoding='utf-8').splitlines():
                _, _, source, target, page, revision, *_ = line.split('\t')
                if (page, revision) in [('2373', '5718'), ('2468', '6022')]:
                    entries.append(dict(f.entry(source, 'redirect', kind='alias'), redirect=dict(
                        source_title=source, target_title=target, fragment='', followed=False)))
            self.assertEqual(len(entries), 2)
            f.neutral(entries)
            f.page_size = 1
            offsets = []
            def query(command, *args):
                if command == 'search':
                    offsets.append(int(args[args.index('--offset') + 1]))
                    if offsets == [0, 1]:
                        raise InterruptedError('committed first redirect')
                return f.query(command, *args)
            for reopen in (False, True):
                with ExitStack() as resources:
                    checkpoint = audit.AuditCheckpoint(resources, f.root / 'scan.db', {'test':'redirect-edges'})
                    if reopen:
                        result = audit.scan(f.root, query, checkpoint=checkpoint, checkpoint_guard=lambda:None)
                    else:
                        with self.assertRaises(InterruptedError):
                            audit.scan(f.root, query, checkpoint=checkpoint, checkpoint_guard=lambda:None)
            self.assertEqual(offsets, [0, 1, 1])
            self.assertEqual(result['redirect_edges_sha256'], expected)
            for field, value in [('target_title', 'an TSicil'), ('fragment', 'First section')]:
                edge = entries[0]['redirect']
                with self.subTest(field=field), mock.patch.dict(edge, {field:value}):
                    changed = audit.scan(f.root, f.query)
                    self.assertEqual(changed['search_keys_sha256'], result['search_keys_sha256'])
                    self.assertNotEqual(changed['redirect_edges_sha256'], expected)


class ResumeAuditTests(unittest.TestCase):
    def test_direct_body_destinations_bind_literal_ids_to_retained_serbian_owners(self):
        # Reader-shaped test projection, not a new native run or whole edition.
        data = Path(__file__).resolve().parents[2]/'desktop/web/testdata/sr-america/oracle.json'
        self.assertEqual(hashlib.sha256(data.read_bytes()).hexdigest(),
                         '3e9c48824d398b177a3ba037f32a4ce4b10f20ed6e6eeae0d207bd33063c1a8a')
        oracle = json.loads(data.read_bytes())
        owner = 'Енглески'
        with Fixture() as f:
            entry = f.entry(oracle['title'], 'body', language=owner)
            sections = entry['sections'] = [dict(title='',blocks=[]) for _ in range(11)]
            sections[5]['title'], sections[10]['title'] = 'Властита именица', 'Translations'
            def text(value):
                return dict(kind='text', text=value)
            for anchor, ref in oracle['owners'].items():
                _, sec, _, ordinal = ref['path']
                blocks = sections[sec]['blocks']
                while len(blocks) <= ordinal:
                    blocks.append(dict(kind='paragraph', spans=[]))
                name = ref['outgoing'].split('#')[0]
                link = dict(kind='link', text=name, target=ref['outgoing'])
                if ref['kind'] == 'definition':
                    spans = [text('The ' if ordinal == 1 else ' The '), link, text('.')]
                    blocks[ordinal].update(list_path='#', number='1' if ordinal == 1 else '4')
                else:
                    spans = [text(name+' '), text('— '), text('see'), text(' '), link]
                blocks[ordinal].update(kind=ref['kind'], anchor=anchor, spans=spans)
            f.language(owner, [entry, f.entry('B','later',language=owner)])
            f.page_size = 1
            offsets = []
            def query(cmd, *args):
                if cmd == 'search':
                    offsets.append(int(args[args.index('--offset')+1]))
                    if offsets == [0,1]:
                        raise RuntimeError('interrupt after addressed blocks')
                return f.query(cmd,*args)
            with ExitStack() as stack:
                cp = audit.AuditCheckpoint(stack,f.root/'body.db',{'test':'direct-body-addresses'})
                with self.assertRaisesRegex(RuntimeError,'interrupt after addressed blocks'):
                    audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
            with ExitStack() as stack:
                cp = audit.AuditCheckpoint(stack,f.root/'body.db',{'test':'direct-body-addresses'})
                result = audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
            self.assertEqual(offsets, [0,1,1])
            self.assertEqual(result['direct_body_destinations'],dict(count=4,
                sha256='02226c324bd947095e17da16f14e90e8d44ffcbb735eee3b404f50e92a1c348b'))
            a,b = sections[10]['blocks']
            a['anchor'],b['anchor'] = b['anchor'],a['anchor']
            changed = audit.scan(f.root,f.query)
            self.assertEqual(changed['direct_definition_runs'],result['direct_definition_runs'])
            self.assertEqual(changed['section_destinations_sha256'],result['section_destinations_sha256'])
            self.assertEqual(changed['direct_body_destinations']['count'],4)
            self.assertNotEqual(changed['direct_body_destinations'],result['direct_body_destinations'])

    def test_sense_owners_survive_resume_and_distinguish_misplaced_quotations(self):
        data = Path(__file__).resolve().parents[1]/'src/encoder/testdata/fr-reader13-organization'
        raw = (data/'desaparecido-es.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(), 'dfddb7151b54bd1d27957990f333e677c428ccb144b86550efed05cbe761509e')
        entry, = json.loads(raw)['entries']
        # The captured (older) Reader organized three senses. Use the actual
        # expanded noun section for the ownership oracle, not the checksum.
        src = (data/'desaparecido.expanded.wikitext').read_text().splitlines()[82:87]
        self.assertEqual([line.split('<',1)[0].split(' ',1)[0] for line in src], ['#','#*','#','#*','#*:'])
        self.assertTrue(all(word in line for line,word in zip(src,('disparu#fr-nom','Exemple d’utilisation',
            'Histoire','Ellas danzan','Elles dansent'))))
        noun = entry['organization']['lexemes'][1]
        blocks = entry['sections'][noun['section']]['blocks']
        senses = noun['definitions']
        texts = [[''.join(s['text'] for s in blocks[j]['spans']) for j in sense['quotations']] for sense in senses]
        self.assertEqual([len(q) for q in texts], [1,2])
        self.assertIn('Exemple d’utilisation',texts[0][0])
        self.assertIn('Ellas danzan',texts[1][0])
        self.assertIn('Elles dansent',texts[1][1])
        owner, title = entry['language'], entry['title']
        with Fixture() as f:
            f.language(owner,[entry,f.entry(title+'x','later',language=owner)],{'A':dict(entry,redirect=dict(
                source_title='A',target_title=title,fragment='',followed=True))})
            f.page_size = 1
            offsets = []
            def query(op,*args):
                if op == 'search':
                    offsets.append(int(args[args.index('--offset')+1]))
                    if offsets == [0,1,2]:
                        raise RuntimeError('interrupt after organized senses')
                return f.query(op,*args)
            for first in (True,False):
                with ExitStack() as stack:
                    cp = audit.AuditCheckpoint(stack,f.root/'owner.db',{'test':'sense-owner'})
                    if first:
                        with self.assertRaisesRegex(RuntimeError,'interrupt after organized senses'):
                            audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
                    else:
                        observed = audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
            self.assertEqual(offsets,[0,1,2,2])
            self.assertEqual(observed['sense_owners'],dict(count=3,
                sha256='abe8938364c88f3bbfd625045378500a202f65e622db54433809d0a176c08c87'))
            senses[0]['quotations'],senses[1]['quotations'] = senses[1]['quotations'],senses[0]['quotations']
            changed = audit.scan(f.root,f.query)
            for identity in ('search_keys_sha256','section_destinations_sha256','direct_definition_runs'):
                self.assertEqual(changed[identity],observed[identity])
            self.assertEqual(changed['sense_owners']['count'],3)
            self.assertNotEqual(changed['sense_owners'],observed['sense_owners'])

    def test_direct_table_caption_controls_are_bound_to_each_grid(self):
        from test_bew_source_partitions import records
        entry = next(e for e in records() if e['title'] == 'pisany')
        grid = entry['sections'][1]['blocks'][5]['table']
        policy = grid['caption_disclosure']
        self.assertEqual(policy, dict(initially_collapsed=True, expand_label='Tèmprakin', collapse_label='Gulung'))
        with Fixture() as f:
            def check():
                f.language(entry['language'], [entry])
                return audit.scan(f.root, f.query)['direct_tables']
            intact = check()
            self.assertEqual(intact['caption_disclosures'], dict(count=1, sha256=
                '879abd6ef904c9c4822c51754ba2f6948f2d20dcf2958a0d2cac7718bffcd067'))
            for changed in [None, dict(policy, initially_collapsed=False),
                            dict(policy, expand_label=policy['collapse_label'], collapse_label=policy['expand_label'])]:
                grid['caption_disclosure'] = changed
                actual = check()
                self.assertEqual((actual['sha256'], actual['count']), (intact['sha256'], 1))
                self.assertEqual(actual['caption_disclosures']['count'], int(changed is not None))
                self.assertNotEqual(actual['caption_disclosures']['sha256'], intact['caption_disclosures']['sha256'])
            grid['caption_disclosure'] = policy
            entry['sections'][1]['blocks'].insert(0, dict(kind='blank', spans=[]))
            self.assertNotEqual(check()['caption_disclosures'], intact['caption_disclosures'])

    def test_serbian_direct_tables_keep_reader_cell_owners_across_resume(self):
        raw = (Path(__file__).resolve().parents[2]/'compiler/src/encoder/testdata/sr-ji-affix210/reader.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'edc6a9c827c0e53c3bb27a749dd9571609a1e5ffeba34687704776cf426e09be')
        entry, = json.loads(raw)['entries']
        owner, title = entry['language'], entry['title']
        self.assertEqual((owner,title),('Јапански','日'))
        with Fixture() as f:
            # The real saved export, plus an alias and one paginated control.
            f.language(owner,[entry,f.entry(title+'x','later',language=owner)],{'A':dict(entry,redirect=dict(
                source_title='A',target_title=title,fragment='',followed=True))})
            f.page_size = 1
            offsets = []
            def query(op,*args):
                if op == 'search':
                    offsets.append(int(args[args.index('--offset')+1]))
                    if offsets == [0,1,2]:
                        raise RuntimeError('interrupted after table record')
                return f.query(op,*args)
            for first in (True,False):
                with ExitStack() as stack:
                    cp = audit.AuditCheckpoint(stack,f.root/'tables.db',{'test':'direct-tables'})
                    if first:
                        with self.assertRaisesRegex(RuntimeError,'interrupted after table record'):
                            audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
                    else:
                        result = audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
            self.assertEqual(offsets,[0,1,2,2])
            self.assertEqual(result['direct_tables'],dict(count=7,
                sha256='c6a66f0764cb3fe0503473f48d729e32b25e095b1845bdeb404bf86864a96a0d',
                caption_disclosures=dict(count=0,sha256=hashlib.sha256(b'language\0'+owner.encode()+b'\0'+bytes(32)).hexdigest()),
                link_languages=dict(count=337,sha256='934ee866825709d9eb2224f8085bc11d329d740b542bc9622bf593364c8240f1')))
            self.assertEqual(result['views'][0]['tables_sha256'],'12eda0163307b935239575de05d18ac6e2d8e1618b865f8dd703fbbf42e08f3f')

    def test_romanian_duplicate_translation_words_keep_their_own_language(self):
        raw = (Path(__file__).resolve().parents[1]/'src/encoder/testdata/ro-casa-etymology83/reader.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'d7086f12204989b8d122111342b81d86c398dfedc8cd9ba1ab101cab03ad8a0e')
        entry, = json.loads(raw)['entries']
        with Fixture() as f:
            f.language(entry['language'],[entry])
            before = audit.scan(f.root,f.query)['direct_tables']
            self.assertEqual(before,dict(count=4,sha256='a8f3398d1f76d3e73c94190217d24b70ec0d0b0877d8282455de2903dd90aee8',
                caption_disclosures=dict(count=0,sha256=hashlib.sha256(b'language\0'+entry['language'].encode()+b'\0'+bytes(32)).hexdigest()),
                link_languages=dict(count=18,sha256='7a0c5def15beef87b337c0395e54bc41b1aa068af3b711399ec7177dd90e670c')))
            words = [s for sec in entry['sections'] if sec['title']=='Traduceri'
                     for b in sec['blocks'] if b.get('table') for row in b['table']['rows']
                     for c in row['cells'] for s in c['spans'] if s['kind']=='link' and s['text']=='casa']
            self.assertEqual([(s['target'],s['language']) for s in words],[('casa#italiană','it'),('casa#spaniolă','es')])
            it, es = words
            it['language'], es['language'] = es['language'], it['language']
            after = audit.scan(f.root,f.query)['direct_tables']
            self.assertEqual((after['count'],after['sha256']),(4,before['sha256']))
            self.assertEqual(after['link_languages']['count'],18)
            self.assertNotEqual(after['link_languages']['sha256'],before['link_languages']['sha256'])

    def test_italian_sense_owner_native_reference_and_nested_control(self):
        raw = (Path(__file__).resolve().parents[2]/'desktop/tests/fixtures/it-cediglia-disclosure/entry.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'24858c50a946139afa44c87d4d4f34bf4c53b7dc519b9aca6d130e9f01c3ed70')
        entry = json.loads(raw)
        with Fixture() as f:
            f.language('italiano',[entry])
            proof = audit.scan(f.root,f.query)['sense_owners']
            self.assertEqual(proof,dict(count=1,sha256='e7cbbc1f3b5c7ab0e2fd85054ceeb9a499bf9862f7c9ea2f62079f6aa54c6f7b'))
            # Controlled nested representation, not a second real edition.
            sense, = entry['organization']['lexemes'][0]['definitions']
            blocks = entry['sections'][1]['blocks']
            root = sense['block']
            leaf = blocks[root]
            blocks[root] = dict(kind='container',description_body=dict(box=dict(blocks=[
                dict(kind='container',container=dict(blocks=[leaf,leaf]))])))
            sense['block_path'] = [0,0]
            sense['examples'],sense['example_paths'] = [root],[[0,1]]
            nested = audit.scan(f.root,f.query)['sense_owners']
            self.assertNotEqual(nested,proof)
            sense['example_paths'] = [[0,0]]
            self.assertNotEqual(audit.scan(f.root,f.query)['sense_owners'],nested)
            sense['example_paths'] = [[0,2]]
            with self.assertRaisesRegex(audit.ScanError,'sense block path'):
                audit.scan(f.root,f.query)

    def test_definition_body_comparison_credits_only_direct_records_across_resume(self):
        raw = (Path(__file__).resolve().parents[2]/'desktop/web/testdata/ruby/native-response01.json').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'50ca74c6a3662bd94d8fd136b7fb1ce6943156c545e4d1ca6948fa50a85d6605')
        entry, = json.loads(raw)['entries']
        title, owner = entry['title'], entry['language']
        with Fixture() as f:
            f.language(owner,[entry,f.entry(title+'2','word',language=owner)],{'A':dict(entry,redirect=dict(
                source_title='A',target_title=title,fragment='',followed=True))})
            f.page_size=1
            offsets=[]
            def query(cmd,*args):
                if cmd=='search':
                    offsets.append(int(args[args.index('--offset')+1]))
                    if offsets == [0,1,2]: raise RuntimeError('after the direct record')
                return f.query(cmd,*args)
            for first in (True,False):
                with ExitStack() as stack:
                    cp=audit.AuditCheckpoint(stack,f.root/'body.db',{'test':'definition-bodies'})
                    if first:
                        with self.assertRaisesRegex(RuntimeError,'after the direct record'):
                            audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
                    else: result=audit.scan(f.root,query,checkpoint=cp,checkpoint_guard=lambda:None)
            self.assertEqual(offsets,[0,1,2,2])
            self.assertEqual(result.get('direct_definition_runs'),dict(count=3,
                sha256='68cf85ed7ef06aa2b73547ece0e3b4a53ba794ce51cf85ad221926ae72135bd6'))
            sense=next(b for s in entry['sections'] for b in s['blocks'] if b['kind']=='definition')
            sense['spans'][0]['target']+='x'
            changed=audit.scan(f.root,f.query)
            self.assertEqual(result['search_keys_sha256'],changed['search_keys_sha256'])
            self.assertEqual(result['section_destinations_sha256'],changed['section_destinations_sha256'])
            self.assertEqual(changed['direct_definition_runs']['count'],3)
            self.assertNotEqual(result['direct_definition_runs']['sha256'],changed['direct_definition_runs']['sha256'])

    def test_ordinary_section_destinations_from_native_export_survive_resume(self):
        # A retained Reader export, not a regenerated edition. Drive the real
        # auditor via a paged CLI double; credit only the ordinary lookup, even
        # when a redirect to the identical body sorts before it.
        witness = Path(__file__).resolve().parents[2] / 'desktop/web/testdata/ruby/native-response01.json'
        raw = witness.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(), '50ca74c6a3662bd94d8fd136b7fb1ce6943156c545e4d1ca6948fa50a85d6605')
        entry, = json.loads(raw)['entries']
        title, owner = entry['title'], entry['language']
        expected = '07b28ea46a6c663f5b1bc70ab1e892d4f8ca761e9faa689cc882db727a0b915b'
        with Fixture() as f:
            later = f.entry(title + '2', 'word', language=owner)
            f.language(owner, [entry, later], {'A':dict(entry, redirect=dict(
                source_title='A', target_title=title, fragment='', followed=True))})
            f.page_size = 1
            offsets = []
            def query(cmd, *args):
                if cmd == 'search':
                    offsets.append(int(args[args.index('--offset') + 1]))
                    if offsets == [0, 1, 2]:
                        raise RuntimeError('interrupt after anchored record')
                return f.query(cmd, *args)
            for first in (True, False):
                with ExitStack() as resources:
                    db = audit.AuditCheckpoint(resources, f.root/'scan.db', {'test':'section-destinations'})
                    if first:
                        with self.assertRaisesRegex(RuntimeError, 'interrupt after anchored record'):
                            audit.scan(f.root, query, checkpoint=db, checkpoint_guard=lambda:None)
                    else:
                        result = audit.scan(f.root, query, checkpoint=db, checkpoint_guard=lambda:None)
            self.assertEqual(offsets, [0, 1, 2, 2])
            self.assertEqual(result['section_destinations_sha256'], expected)
            # Keep search keys, printed headings and count unchanged; change
            # only which section owns a genuine fallback destination.
            a,b = entry['sections'][1:3]
            a['anchor_fallback'],b['anchor_fallback'] = b['anchor_fallback'],a['anchor_fallback']
            changed = audit.scan(f.root, f.query)
            self.assertEqual(changed['search_keys_sha256'], result['search_keys_sha256'])
            self.assertNotEqual(changed['section_destinations_sha256'], expected)

    def test_search_key_fingerprint_survives_resume_and_detects_equal_count_substitution(self):
        # Keys from desktop/tests/generate_fixture.zig. The CLI responses are
        # supplied; the Web control indexes the retained compiled members.
        expected = '86116424f1c0374ede0964b0ea891c65f4ba714db7354323c26791e74aae1d74'
        with Fixture() as f:
            titles = ['cat', 'dog', *(f'page{i:03}' for i in range(1, 181))]
            definitions = [f.entry(title, 'word', language='English') for title in titles]
            redirects = {key:dict(definitions[0], redirect=dict(source_title=key, target_title='cat', fragment='', followed=True))
                         for key in ('Cats', 'History of cat', 'Loop A', 'Loop B', 'Missing')}
            f.language('English', definitions, redirects)
            supplement = [f.entry(key, 'word', kind='supplemental') for key in ('Annexe:école', 'Appendix:école')]
            f.feature('supplemental', supplement)
            f.tables['supplemental', None]['Annexe:École'] = dict(supplement[0],
                redirect=dict(source_title='Annexe:École', target_title='Annexe:école', fragment='', followed=True))
            f.page_size = 9
            offsets = []
            def query(cmd, *args):
                if cmd == 'search' and '--language' in args:
                    offset = int(args[args.index('--offset') + 1])
                    offsets.append(offset)
                    if offsets == [0, 9]:
                        raise RuntimeError('interrupt after committed keys')
                return f.query(cmd, *args)
            path = f.root / 'audit.db'
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, {'test':'search-keys'})
                with self.assertRaisesRegex(RuntimeError, 'interrupt after committed keys'):
                    audit.scan(f.root, query, checkpoint=checkpoint, checkpoint_guard=lambda:None)
            with ExitStack() as resources:
                reopened = audit.AuditCheckpoint(resources, path, {'test':'search-keys'})
                result = audit.scan(f.root, query, checkpoint=reopened, checkpoint_guard=lambda:None)
            self.assertEqual(offsets[:3], [0, 9, 9])
            self.assertEqual(result['search_keys_sha256'], expected)
            table = f.tables['language', 'English']
            table['page177\ufeff'] = dict(table.pop('page177'), title='page177\ufeff')
            changed = audit.scan(f.root, f.query)
            self.assertEqual((changed['status'], changed['records']), ('passed', result['records']))
            self.assertNotEqual(changed['search_keys_sha256'], expected)

    def test_shared_redirects_and_titles_are_bound_to_their_exact_language_heading(self):
        expected = '5ea9bd948440c62bc91ac701ca8834b1b0b83d7faa4a1124812b154497ef12cc'
        for swap in (False, True):
            with self.subTest(swap=swap), Fixture() as f:
                # UTF-16 sort and UTF-8 sort put these headings in opposite orders.
                for owner, title in zip(('\U00010000','\uf900'), ('k','c') if swap else ('c','k')):
                    entry = f.entry(title, 'word', language=owner)
                    aliases = {}
                    for key in ('A','a'):
                        displayed = entry if title == 'c' else f.entry(key,'redirect',kind='alias')
                        aliases[key] = dict(displayed,redirect=dict(source_title=key,target_title='c',fragment='',followed=title == 'c'))
                    f.language(owner,[entry],aliases)
                result = audit.scan(f.root,f.query)
                self.assertEqual((result['records'],result['search_matches'],result['status']),(4,6,'passed'))
                self.assertEqual(result['search_keys_sha256'] == expected, not swap)

    def test_pinned_scan_resumes_only_the_unread_page_of_its_generation(self):
        with Fixture() as f, tempfile.TemporaryDirectory() as out:
            f.page_size = 1
            f.language('Test', [f.entry(title, 'body', language='Test') for title in ('one', 'two')])
            files = {p.relative_to(f.root).as_posix(): dict(size=p.stat().st_size, sha256=audit.file_sha256(p))
                     for p in f.root.rglob('*') if p.is_file()}
            complete = f.root / 'complete.json'
            publication = dict(edition='testwiktionary', date='20261001', status='built', blobs=1, publication_files=files)
            complete.write_text(json.dumps(publication))
            selected = audit.file_sha256(complete)
            binary, checkpoint, report = (Path(out) / name for name in ('reader', 'checkpoint.sqlite', 'report.json'))
            binary.touch()

            def run(digest, query):
                argv = ['verify_presentation.py', '--binary', str(binary), '--root', str(f.root),
                        '--publication-sha256', digest, '--checkpoint', str(checkpoint), '--report', str(report)]
                with mock.patch('sys.argv', argv), mock.patch.object(audit, 'cli_query', side_effect=query), mock.patch('builtins.print'):
                    return audit.main()

            def interrupted(_binary, _root, op, *parts):
                if op == 'export' and parts[-1] == 'two':
                    raise InterruptedError('lost second page')
                return f.query(op, *parts)

            self.assertEqual(run(selected, interrupted), 2)
            self.assertFalse(json.loads(report.read_bytes())['scan_complete'])
            no_query = lambda *args: self.fail('generation mismatch reached the Reader')
            self.assertEqual(run('0' * 64, no_query), 2)
            wrong_pin = json.loads(report.read_bytes())
            self.assertIn('Selected publication manifest differs', wrong_pin['error'])
            self.assertNotIn('records', wrong_pin)

            offsets, exports = [], []
            def remaining(_binary, _root, op, *parts):
                if op == 'search':
                    offsets.append(parts[parts.index('--offset') + 1])
                if op == 'export':
                    exports.append(parts[-1])
                return f.query(op, *parts)

            self.assertEqual(run(selected, remaining), 0)
            result = json.loads(report.read_bytes())
            self.assertEqual((result['publication_manifest_sha256'], result['records'], offsets, exports),
                             (selected, 2, ['1'], ['two']))

            complete.write_text(json.dumps(publication | {'date':'20261101'}))
            self.assertEqual(run(audit.file_sha256(complete), no_query), 2)
            refused = json.loads(report.read_bytes())
            self.assertIn('checkpoint inputs or settings differ', refused['error'])
            self.assertNotIn('records', refused)
            self.assertNotIn('publication_manifest_sha256', refused)

    def test_invalid_reply_does_not_advance_the_committed_page(self):
        self.reject_reply_then_resume(lambda reply: reply.update(query='a'), 'export response/query mismatch')

    def test_invalid_export_count_does_not_advance_the_committed_page(self):
        self.reject_reply_then_resume(lambda reply: reply.update(total_matches=0), 'invalid export count metadata')

    def reject_reply_then_resume(self, mutate, error):
        # Response-model recovery only: no dump, compiled member or Reader.
        with Fixture() as f, tempfile.TemporaryDirectory() as output:
            path = Path(output) / 'checkpoint.sqlite'
            f.page_size = 1
            f.language('Model owner', [f.entry(t, 'plain', language='Model owner') for t in ('a', 'b')])
            observed = []
            def scan(query):
                with ExitStack() as resources:
                    checkpoint = audit.AuditCheckpoint(resources, path, {'unit': 'reply-envelope'})
                    kinds = iter(('issues', 'annotations'))
                    return audit.scan(f.root, query, checkpoint=checkpoint, checkpoint_guard=lambda: None,
                                      row_factory=lambda: checkpoint.rows(next(kinds), paged=True),
                                      observe_record=lambda entry: observed.append(entry['title']))
            def invalid(*parts):
                reply = f.query(*parts)
                if parts[0] == 'export' and parts[-1] == 'b': mutate(reply)
                return reply
            with self.assertRaisesRegex(audit.ScanError, error):
                scan(invalid)
            self.assertEqual(observed, ['a'])
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, {'unit': 'reply-envelope'})
                self.assertEqual(checkpoint.get('cursor'), [0, 1, 2, 'a'])
                self.assertEqual(checkpoint.get('counts')['records'], 1)
                self.assertIsNone(checkpoint.mapping('destinations').get(('language', 'Model owner', 'b')))
            calls = []
            def resumed(*parts):
                calls.append(parts)
                return f.query(*parts)
            result = scan(resumed)
            self.assertEqual([call[0] for call in calls], ['search', 'export'])
            self.assertEqual(calls[0][calls[0].index('--offset') + 1], '1')
            self.assertEqual(calls[1][-1], 'b')
            self.assertEqual(observed, ['a', 'b'])
            self.assertEqual((result['records'], result['search_matches']), (2, 2))
            self.assertTrue(result['scan_complete'])
            self.assertFalse(result['semantic_acceptance'])

    def test_checkpoint_rejects_a_partial_compressed_report_group(self):
        with tempfile.TemporaryDirectory() as out, ExitStack() as resources:
            checkpoint = audit.AuditCheckpoint(resources, Path(out) / 'audit.sqlite', {})
            rows = checkpoint.rows('issues', paged=True)
            for index in range(10):
                rows.append({'title': str(index)})
            rows.flush()
            checkpoint.db.execute('UPDATE report SET row_count=9')
            with self.assertRaisesRegex(ValueError, 'row count'):
                list(rows.chunks(audit.nested_json, audit.row_body))
            checkpoint.db.execute('UPDATE report SET row_count=0')
            with self.assertRaisesRegex(ValueError, 'row group'):
                list(rows.chunks(audit.nested_json, audit.row_body))

    def test_older_checkpoint_and_compressed_pages_resume_in_report_order(self):
        with tempfile.TemporaryDirectory() as out:
            path = Path(out) / 'audit.sqlite'
            binding = {'fixture': 'mixed rows'}
            initial = {'title': 'først'}
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, binding)
                # Recreate the previous on-disk report schema with a committed finding.
                checkpoint.db.execute('DROP TABLE report')
                checkpoint.db.execute('CREATE TABLE report (seq INTEGER PRIMARY KEY, kind TEXT NOT NULL, value TEXT NOT NULL)')
                checkpoint.db.execute('CREATE INDEX report_kind ON report(kind,seq)')
                checkpoint.db.execute('INSERT INTO report(kind,value) VALUES (?,?)', ('issues', json.dumps(initial)))
                checkpoint.db.commit()
            expected = [initial]
            final_cursor = [0, 173, 300, 'last']
            counts = dict.fromkeys(('records', 'search_matches', 'duplicate_destinations', 'alias_views', 'commands', 'image_alternatives'), 0)
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, binding)
                rows = checkpoint.rows('issues', paged=True)
                annotations = checkpoint.rows('annotations', paged=True)
                item = {}
                for index in range(173):
                    item['title'] = f'語-{index}'
                    expected.append(item.copy())
                    rows.append(item)
                annotations.append({'text': 'one annotation'})
                checkpoint.save_page(counts, 0, {}, final_cursor)
                for index in range(130):
                    rows.append({'discard': index})  # Includes a full group in the interrupted transaction.
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, binding)
                self.assertEqual(checkpoint.get('cursor'), final_cursor)
                self.assertEqual(len(checkpoint.rows('issues')), 174)
                for kind, wanted in [('issues', expected), ('annotations', [{'text': 'one annotation'}])]:
                    got = ''.join(checkpoint.rows(kind).chunks(audit.nested_json, audit.row_body))
                    self.assertEqual(got, audit.nested_json(wanted))

    def test_mode_two_reuses_only_previously_committed_alias_across_view_restart(self):
        with Fixture() as f, tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / 'audit.sqlite'
            token = 'a' * 64
            edge = dict(source_title='old', target_title='missing', fragment='x', followed=False)
            body = dict(f.entry('old', '__NOTOC__', kind='alias'), redirect=edge)
            for owner in ('Dutch', 'French'):
                f.language(owner, [], aliases={'old': body})
            f.alias_inventory([dict(id=0, kind='language', alias_pages=1)])
            baseline = root / 'legacy.json.gz'
            audit.write_report(baseline, audit.scan(f.root, f.query))

            def run(*, fail=False, mode=2):
                with ExitStack() as resources:
                    checkpoint = audit.AuditCheckpoint(resources, path, {'mode': mode})
                    hints = checkpoint.mapping('hints')
                    kinds = iter(('issues', 'annotations'))

                    def exports(selection, matches):
                        for match in matches:
                            title = match['title']
                            value = f.query('export', *selection, '--case-sensitive', '--', title)
                            value['audit_reference'] = token
                            if selection[-1] == 'French':
                                self.assertEqual(hints.get(title), token)
                                if fail:
                                    raise SystemExit(77)
                                value.update(entries=[], audit_reused=dict(kind='alias', title=title, redirect=edge))
                            yield value
                            hints[title] = token

                    result = audit.scan(f.root, f.query, exports, audit_references=True, audit_alias_references=True,
                        checkpoint=checkpoint, checkpoint_guard=lambda: None,
                        row_factory=lambda: checkpoint.rows(next(kinds)))
                    self.assertEqual([view['alias_matches'] for view in result['views']], [1, 1])
                    self.assertEqual(result['alias_count_mismatches'], [])
                    audit.write_report(root/'resumed.json.gz', result)

            with self.assertRaises(SystemExit):
                run(fail=True)
            with self.assertRaisesRegex(ValueError, 'inputs or settings differ'):
                run(mode=1)
            run()
            self.assertEqual(baseline.read_bytes(), (root/'resumed.json.gz').read_bytes())

    def test_abrupt_exit_keeps_previous_commit_and_discards_pending_rows(self):
        with tempfile.TemporaryDirectory() as output:
            path = Path(output) / 'checkpoint.sqlite'
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, {'version': 1})
                checkpoint.put('cursor', [0, 12, 16, 'last'])
                checkpoint.mapping('destinations')[('language', 'English', 'last')] = b'current'
                checkpoint.db.commit()
            child = """import os, sys
from contextlib import ExitStack, closing, contextmanager
from pathlib import Path
from audit_checkpoint import AuditCheckpoint
with ExitStack() as resources:
    checkpoint = AuditCheckpoint(resources, Path(sys.argv[1]), {'version': 1})
    checkpoint.put('cursor', [1, 0, None, None])
    checkpoint.rows('issues').append({'text': 'uncommitted'})
    checkpoint.mapping('destinations')[('language', 'English', 'new')] = b'unknown'
    os._exit(77)
"""
            script_path = str(Path(audit.__file__).parent)
            env = dict(os.environ, PYTHONPATH=script_path)
            self.assertEqual(subprocess.run([sys.executable, '-B', '-c', child, str(path)], env=env, timeout=5).returncode, 77)
            with ExitStack() as resources:
                checkpoint = audit.AuditCheckpoint(resources, path, {'version': 1})
                self.assertEqual(checkpoint.get('cursor'), [0, 12, 16, 'last'])
                self.assertEqual(len(checkpoint.rows('issues')), 0)
                self.assertIsNone(checkpoint.mapping('destinations').get(('language', 'English', 'new')))

    def test_interrupted_page_rolls_back_evidence_and_matches_and_resumes_exactly(self):
        with Fixture() as f, tempfile.TemporaryDirectory() as output:
            out = Path(output)
            f.page_size = 2
            (f.root / 'languages.tsv').write_text('heading\nEnglish\n')
            first = f.entry('a', '[[direct]]', language='English')
            final = f.entry('b', '[[second]]', language='English')
            for entry in (first, final):
                entry['sections'] = [dict(blocks=[dict(kind='definition', list_path='#',
                    spans=[dict(kind='text', text='authored')])])]
            third = dict(final, title='c')
            alias = dict(first, redirect=dict(source_title='d', target_title='a', fragment='', followed=True))
            f.language('English', [first, final, third], aliases={'d': alias})
            dump = out / 'wiki-date-pages-meta-current.xml.bz2'
            xml = '<mediawiki>' + ''.join(f'<page><title>{t}</title><ns>0</ns><id>{n}</id><revision><id>{n}</id><text>==English==\n# authored</text></revision></page>'
                for n, t in enumerate(('a', 'b', 'c'), 1)) + '</mediawiki>'
            raw = bz2.compress(xml.encode())
            dump.write_bytes(raw)
            binary = out / 'dict'; binary.touch()
            members = {p.relative_to(f.root).as_posix(): dict(size=p.stat().st_size, sha256=hashlib.sha256(p.read_bytes()).hexdigest())
                       for p in f.root.rglob('*') if p.is_file()}
            (f.root / 'complete.json').write_text(json.dumps(dict(edition='wiki', date='date', publication_files=members,
                build_inputs=dict(files=[['wiki', 'date', dump.name, len(raw), hashlib.sha1(raw).hexdigest()]]))))
            checkpoint = out / 'checkpoint.sqlite'

            def invoke(name, checkpoint_args, query):
                argv = ['verify_presentation.py', '--root', str(f.root), '--binary', str(binary),
                        '--definition-dump', str(dump), '--report', str(out / name), *checkpoint_args]
                with (mock.patch('sys.argv', argv), mock.patch.object(audit, 'cli_query', side_effect=query),
                      mock.patch('builtins.print')):
                    return audit.main()

            def ordinary(_binary, _root, *parts):
                return f.query(*parts)

            extra = ['--checkpoint', str(checkpoint)]
            self.assertEqual(invoke('ordinary.json.gz', [], ordinary), 1)

            def interrupted(_binary, _root, *parts):
                if parts[0] == 'export' and parts[-1] == 'd':
                    raise SystemExit(99)
                return f.query(*parts)

            with self.assertRaises(SystemExit):
                invoke('unpublished.json.gz', extra, interrupted)
            self.assertFalse((out / 'unpublished.json.gz').exists())
            with ExitStack() as resources:
                db = sqlite3.connect(checkpoint)
                resources.callback(db.close)
                self.assertEqual(db.execute("SELECT count(*) FROM report").fetchone()[0], 2)
                self.assertEqual(db.execute("SELECT sum(matched) FROM sense").fetchone()[0], 2)
                self.assertEqual(json.loads(db.execute("SELECT value FROM meta WHERE key='cursor'").fetchone()[0])[:2], [0, 2])

            def resumed(_binary, _root, *parts):
                self.assertNotEqual(parts[0], 'languages')
                if parts[0] == 'search':
                    self.assertEqual(parts[parts.index('--offset') + 1], '2')
                return f.query(*parts)

            def conflict(_binary, _root, *parts):
                value = resumed(_binary, _root, *parts)
                if parts[0] == 'export' and parts[-1] == 'd':
                    value['entries'] = [dict(alias, preamble_spans=[dict(kind='text', text='changed')])]
                return value

            self.assertEqual(invoke('conflict.json.gz', extra, conflict), 2)
            self.assertIn('conflicting duplicate destination', gzip.decompress((out / 'conflict.json.gz').read_bytes()).decode())
            self.assertEqual(invoke('resumed.json.gz', extra, resumed), 1)
            self.assertEqual((out / 'ordinary.json.gz').read_bytes(), (out / 'resumed.json.gz').read_bytes())
            self.assertEqual(invoke('again.json.gz', extra, lambda *unused: self.fail('completed state replayed')), 1)
            self.assertEqual((out / 'ordinary.json.gz').read_bytes(), (out / 'again.json.gz').read_bytes())
            dump.write_bytes(raw)
            self.assertEqual(invoke('wrong.json.gz', extra, lambda *unused: self.fail('changed input replayed')), 2)
            self.assertIn('checkpoint inputs or settings differ', gzip.decompress((out / 'wrong.json.gz').read_bytes()).decode())


class Fixture:
    """Small mocked CLI boundary, with native-shaped responses and inventory."""
    def __enter__(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        (self.root / 'languages.tsv').write_bytes(b'heading\n')
        self.owners, self.tables = {}, {}
        self.page_size = 1000
        return self

    def __exit__(self, *unused):
        self.directory.cleanup()

    @staticmethod
    def entry(title, text, kind='language', language=None):
        return dict(title=title, kind=kind, language=language,
                    preamble_spans=[dict(kind='text', text=text, trail='')])

    def language(self, owner, entries, aliases=None):
        path = self.root / 'languages'
        path.mkdir(exist_ok=True)
        (path / (hashlib.sha256(owner.encode()).hexdigest() + '.wikblb')).touch()
        self.owners[owner] = len(entries)
        (self.root / 'languages.tsv').write_bytes(('heading\n' + '\n'.join(self.owners) + '\n').encode())
        self.tables[('language', owner)] = {entry['title']: entry for entry in entries}
        self.tables[('language', owner)].update(aliases or {})

    def feature(self, kind, entries, compressed=False):
        (self.root / (kind + '.wikblb' + ('.xz' if compressed else ''))).touch()
        self.tables[(kind, None)] = {entry['title']: entry for entry in entries}

    def alias_inventory(self, rows):
        (self.root / 'aliases.wikblb').touch()
        (self.root / 'namespace-coverage.json').write_text(json.dumps(dict(version=1,
            namespaces=[dict(expanded_pages=row['alias_pages'], fallback_pages=0, **row) for row in rows])))

    def neutral(self, entries):
        self.alias_inventory([dict(id=0, kind='language', alias_pages=len(entries))])
        self.tables[('language', None)] = {entry['title']: entry for entry in entries}

    def query(self, operation, *parts):
        if operation == 'languages':
            return dict(languages=list(self.owners), accounting=[dict(heading=k, records=v) for k, v in self.owners.items()])
        kind = parts[parts.index('--kind') + 1]
        owner = parts[parts.index('--language') + 1] if '--language' in parts else None
        if owner == 'neutral-alias-view': owner = None
        table = self.tables[(kind, owner)]
        result = dict(schema='dict.results.v1', operation='lookup' if operation == 'export' else operation,
                      query='' if operation in ('search', 'stats') else parts[-1],
                      match_mode='exact-utf8' if operation == 'export' else 'exact-utf8-prefix',
                      kind=kind.replace('-', '_'), language=owner, record_count=len(table))
        if operation == 'search':
            offset = int(parts[parts.index('--offset') + 1])
            titles = sorted(table)[offset:offset + self.page_size]
            self.assert_search(parts)
            result.update(total_matches=len(table), offset=offset,
                          matches=[dict(title=t) for t in titles], has_more=offset + len(titles) < len(table))
        elif operation == 'export':
            result.update(total_matches=1, offset=0, has_more=False, matches=[], entries=[table[parts[-1]]])
        elif operation == 'stats':
            result['total_matches'] = len(table)
        else:
            raise AssertionError(operation)
        return result

    @staticmethod
    def assert_search(parts):
        assert '--case-sensitive' in parts and parts[-2:] == ('--', '')


class AymaraDirectTitleTests(unittest.TestCase):
    def test_roster_uses_exact_source_not_edition_name(self):
        wiki, date = 'aywiktionary', '20261001'
        name = f'{wiki}-{date}-pages-meta-current.xml.bz2'
        row = [wiki, date, name, 174446, 'bac21a1a119e97734b6ed7bacf9c469aebfe16f9']
        def plan(files):
            census = audit.edition_publication.reviewed_xml_member(dict(
                edition=wiki, date=date, build_inputs=dict(files=files)))
            return audit.dated_direct_titles(census)
        code, titles = plan([row])
        self.assertEqual((code, len(titles)), ('ay', 795))
        self.assertTrue({'chinchilla', 'achachila', '-naka', 'wila'} <= titles.keys())
        self.assertFalse({'Максим', 'Portada'} & titles.keys())
        for files in ([row[:-1] + ['0'*40]], [row, row], []):
            self.assertIsNone(plan(files))

    def test_direct_keys_not_total_count_or_followed_destinations(self):
        def row(title, code='ay', owner='Aymar aru'):
            return dict(Fixture.entry(title, 'body', language=owner), language_code=code)
        proof = ('ay', {'achachila': 0, 'wila': 1})
        with Fixture() as f:
            alias = dict(row('wila'), redirect=dict(source_title='A', target_title='wila', fragment='', followed=True))
            def run(entries, aliases=None):
                f.language('Aymar aru', entries, aliases)
                return audit.scan(f.root, f.query, direct_title_proof=proof)
            for entries in ([row('achachila'), row('wrong')], [row('wila'), row('achachila', 'en')],
                            [row('wila'), dict(row('achachila'), alias={})]):
                report = run(entries)
                self.assertEqual(report['dated_direct_titles'], dict(expected=2, matched=1, code='ay'))
                self.assertEqual(report['status'], 'failed')
            report = run([row('achachila')], {'A': alias})
            issue, = [item for item in report['issues'] if item.get('categories') == ['dated-direct-title-count']]
            self.assertEqual((issue['title'], issue['observed']), ('wila', 0))
            report = run([row('achachila'), row('wila')], {'A': alias})
            self.assertEqual(report['dated_direct_titles']['matched'], 2)
            self.assertEqual(report['status'], 'passed')
            f.language('Second heading', [row('wila', owner='Second heading')])
            report = run([row('achachila'), row('wila')])
            self.assertEqual(report['status'], 'failed')
            issue, = [i for i in report['issues'] if i.get('categories') == ['dated-direct-title-count']]
            self.assertEqual((issue['title'], issue['observed']), ('wila', 2))


class ZhuangInterlanguageAuditTests(unittest.TestCase):
    def audit_export(self, entries, *, date='20261001', xml_sha1='b6d3890d017732aa64121a18884e3abe6da0bf0c',
                     resume=False, interrupt_after_dutch=False):
        with Fixture() as f, tempfile.TemporaryDirectory() as d:
            out = Path(d)
            for heading in sorted({entry['language'] for entry in entries}):
                f.language(heading, [entry for entry in entries if entry['language'] == heading])
            members = {p.relative_to(f.root).as_posix(): dict(size=p.stat().st_size, sha256=audit.file_sha256(p))
                       for p in f.root.rglob('*') if p.is_file()}
            edition = 'zawiktionary'
            manifest = f.root / 'complete.json'
            inputs = [[edition, date, f'{edition}-{date}-pages-meta-current.xml.bz2', 124384, xml_sha1]]
            manifest.write_text(json.dumps(dict(edition=edition, date=date, status='built',
                blobs=len(f.owners), publication_files=members, build_inputs=dict(files=inputs))))
            binary = out / 'dict'
            binary.touch()
            report = out / 'report.json'
            args = ['verify_presentation.py', '--root', str(f.root), '--binary', str(binary), '--report', str(report),
                    '--publication-sha256', audit.file_sha256(manifest),
                    '--source-inventory-sha256', audit.edition_publication._inventory_digest(inputs)]
            if resume:
                args += ['--checkpoint', str(out / 'checkpoint.sqlite')]
            with mock.patch('sys.argv', args), mock.patch('builtins.print'):
                def query(_, __, *parts):
                    return f.query(*parts)
                if interrupt_after_dutch:
                    self.assertTrue(resume)
                    def interrupted(_, __, *parts):
                        if parts[0] == 'export' and 'English' in parts:
                            raise InterruptedError('interrupted after the Dutch view')
                        return f.query(*parts)
                    with mock.patch.object(audit, 'cli_query', side_effect=interrupted):
                        self.assertEqual(audit.main(), 2)
                    partial = json.loads(report.read_bytes())
                    self.assertFalse(partial['scan_complete'])
                    self.assertEqual(partial['dated_za_source_partitions']['status'], 'incomplete-scan')
                    def query(_, __, *parts):
                        self.assertFalse(parts[0] == 'export' and 'Dutch' in parts, 'repeated committed Dutch export')
                        return f.query(*parts)
                with mock.patch.object(audit, 'cli_query', side_effect=query):
                    code = audit.main()
                if resume:
                    before = json.loads(report.read_bytes())
                    with mock.patch.object(audit, 'cli_query', side_effect=AssertionError('repeated Reader query')):
                        self.assertEqual(audit.main(), code)
                    after = json.loads(report.read_bytes())
                    for key in ('dated_interlanguage_body_actions', 'dated_za_source_partitions', 'issues'):
                        self.assertEqual(after[key], before[key])
            return code, json.loads(report.read_bytes())

    @staticmethod
    def clean_canton():
        return dict(Fixture.entry('Canton', 'Body', language='Dutch'), language_code='nl')

    def test_dated_ordinary_export_rejects_exact_body_actions_only(self):
        title = 'Audaihleihya'
        record = dict(Fixture.entry(title, '', language='Zhuang'), language_code='za')
        spans = [
            dict(kind='link', text='Australien', target='Australien'),
            dict(kind='external_link', text='Other visible link', target='https://ko.wiktionary.org/wiki/Other'),
            dict(kind='text', text='ko:Audaihleihya'),
            dict(kind='link', text=title, target='ko:' + title),
            dict(kind='external_link', text=title, target='https://lb.wiktionary.org/wiki/' + title),
        ]
        record['sections'] = [dict(blocks=[dict(kind='paragraph', spans=spans)])]
        status, report = self.audit_export([record, self.clean_canton()])
        self.assertEqual(status, 1, report.get('error'))
        self.assertTrue(report['scan_complete'])
        self.assertEqual(report['status'], 'failed')
        leaks = [x for x in report['issues'] if x['categories'] != ['dated-za-source-partition']]
        self.assertEqual([(x['text'], x['source_page'], x['source_revision']) for x in leaks],
                         [('ko:Audaihleihya', 8795, 12221), ('https://lb.wiktionary.org/wiki/Audaihleihya', 8795, 12221)])
        self.assertTrue(all(x['categories'] == ['source-interlanguage-body-action'] and x['nonwaivable']
                            for x in leaks))
        for records, selection in [
            ([record], dict(date='20260901')), ([record], dict(xml_sha1='0' * 40)),
        ]:
            status, report = self.audit_export(records, **selection)
            self.assertEqual((status, report.get('status')), (0, 'passed'), report.get('error'))
        del spans[-2:]
        status, report = self.audit_export([record, self.clean_canton()])
        self.assertEqual((status, report['dated_interlanguage_body_actions']), (1, dict(checked=2, status='matched')))
        self.assertTrue(all(i['categories'] == ['dated-za-source-partition'] for i in report['issues']))

    def test_completed_exact_source_scan_requires_direct_audaihleihya(self):
        audai, cung = (dict(Fixture.entry(title, 'Body', language='Zhuang'), language_code='za')
                      for title in ('Audaihleihya', 'Cungzcoj'))
        for entries in ([cung], [cung, dict(audai, language_code='en')]):
            status, report = self.audit_export([*entries, self.clean_canton()], resume=True)
            self.assertEqual((status, report.get('status'), report['scan_complete']), (1, 'failed', True))
            issue, = [i for i in report['issues'] if i['categories'] != ['dated-za-source-partition']]
            self.assertEqual((issue['title'], issue['source_page'], issue['source_revision'], issue['categories']),
                             ('Audaihleihya', 8795, 12221, ['missing-source-interlanguage-record']))
        status, report = self.audit_export([cung, audai, self.clean_canton()], resume=True)
        self.assertEqual((status, report.get('status'), report['scan_complete']), (1, 'failed', True))
        self.assertEqual(report['dated_interlanguage_body_actions'], dict(checked=2, status='matched'))

    def test_followed_alias_is_not_a_direct_witness(self):
        proof = json.loads(audit.ZA_INTERLANGUAGE_PROOF.read_bytes())
        audai, cung = (dict(Fixture.entry(title, 'Body', language='Zhuang'), language_code='za')
                      for title in ('Audaihleihya', 'Cungzcoj'))
        alias = dict(audai, redirect=dict(source_title='A', target_title='Audaihleihya', fragment='', followed=True))
        with Fixture() as f:
            f.language('Zhuang', [cung], aliases={'A': alias})
            missing = audit.scan(f.root, f.query, interlanguage_proof=proof)
            self.assertEqual(missing['dated_interlanguage_body_actions'], dict(checked=0, status='missing'))
            f.language('Zhuang', [audai, cung], aliases={'A': alias})
            matched = audit.scan(f.root, f.query, interlanguage_proof=proof)
            self.assertEqual(matched['duplicate_destinations'], 1)
            self.assertEqual(matched['dated_interlanguage_body_actions'], dict(checked=1, status='missing'))

    def test_canton_owner_witnesses_do_not_mix_on_checkpoint(self):
        audai = dict(Fixture.entry('Audaihleihya', 'Body', language='Zhuang'), language_code='za')
        nl = self.clean_canton()
        nl['sections'] = [dict(blocks=[dict(kind='paragraph', spans=[dict(
            kind='link', text='Canton', target='en:Canton')])])]
        fr = dict(nl, language='French', language_code='fr')
        en = dict(nl, language='English', language_code='en')
        code, missing = self.audit_export([audai, en, fr], resume=True)
        self.assertEqual((code, missing['dated_interlanguage_body_actions']), (1, dict(checked=1, status='missing')))
        issue, = [i for i in missing['issues'] if i['categories'] != ['dated-za-source-partition']]
        self.assertEqual((issue['title'], issue['language_code'], issue['source_revision']), ('Canton', 'nl', 12108))
        code, red = self.audit_export([audai, en, fr, nl], resume=True, interrupt_after_dutch=True)
        self.assertEqual((code, red['dated_interlanguage_body_actions']), (1, dict(checked=2, status='different')))
        issue, = [i for i in red['issues'] if i['categories'] != ['dated-za-source-partition']]
        self.assertEqual((issue['source_page'], issue['source_revision'], issue['language_code'], issue['text']),
                         (8720, 12108, 'nl', 'en:Canton'))
        code, green = self.audit_export([audai, en, fr, self.clean_canton()], resume=True)
        self.assertEqual((code, green['dated_interlanguage_body_actions']), (1, dict(checked=2, status='matched')))


    def test_dated_partition_levels_and_flat_runs_share_the_native_publication_scan(self):
        from source_partition_review import ZHUANG_PROOF

        def definition(runs):
            text, links, styles = runs
            cuts = sorted({0, len(text), *(n for run in links + styles for n in run[:2])})
            spans = []
            for i, j in zip(cuts, cuts[1:]):
                link = next((t for a, b, t in links if a <= i < j <= b), None)
                style = next((t for a, b, t in styles if a <= i < j <= b), '')
                spans.append(dict(kind='link' if link is not None else 'text', text=text[i:j], target=link or '',
                                  bold='bold' in style, italic='italic' in style))
            return dict(kind='definition', depth=1, list_path='#', spans=spans)

        # Positive transport control from the dated source, not a Writer result.
        source = json.loads(ZHUANG_PROOF.read_bytes())
        entries = []
        for page, _, title, *roles in source['pages']:
            for role in roles:
                provider = source['providers'][role]
                code = provider['code']
                blocks = [definition(runs) for runs in source['direct_definitions'].get(str(page), {}).get(role, [])]
                section = dict(level=provider['level'], title=provider['section'], blocks=blocks)
                entries.append(dict(Fixture.entry(title, '', language=code), language_code=code, sections=[section]))
        status, report = self.audit_export(entries, resume=True)
        expected = dict(status='matched', titles=169, expected=179, matched=179,
                        direct_definitions=dict(expected=175, matched=175))
        self.assertEqual(report['dated_za_source_partitions'], expected)
        self.assertEqual((status, report['status']), (0, 'passed'), report.get('issues'))

        english = next(e for e in entries if e['title'] == 'Canton' and e['language_code'] == 'en')
        thai = next(e for e in entries if e['title'] == 'แม่')
        english['sections'][0]['blocks'][0]['spans'][0]['target'] = 'Guangzhou'
        thai['sections'][0]['level'] = 1
        status, report = self.audit_export(entries)
        self.assertEqual(status, 1)
        parts = report['dated_za_source_partitions']
        self.assertEqual((parts['matched'], parts['direct_definitions']['matched']), (177, 174))
        self.assertCountEqual([(i['title'], i['source_revision'], i['language_code'], i['reason']) for i in report['issues']],
                              [('Canton', 12108, 'en', 'different-definitions'), ('แม่', 12530, 'th', 'missing-section')])


class CherokeeBodyImageAuditTests(unittest.TestCase):
    def test_cli_fails_for_link_only_and_resumes_without_recounting(self):
        from xml.sax.saxutils import escape
        import source_definition_audit as source
        with Fixture() as f, tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            oracle = json.loads(source.CHR_BODY_IMAGE_ORACLE.read_bytes())
            pages, records = [], []
            for case in oracle['cases']:
                # Native-shaped Reader and compact source controls with the real
                # cohort's identities/owners, not a replacement for original XML.
                raw = '{{-mul-}}\n'
                if case['level'] == 2:
                    raw += f"=={case['section']}==\n"
                raw += '[[File:' + case.get('raw_file', case['file']) + '|80px|right|frameless|{{PAGENAME}}]]\n'
                case['raw_sha256'] = hashlib.sha256(raw.encode()).hexdigest()
                pages.append(f"<page><title>{escape(case['title'])}</title><ns>0</ns><id>{case['page']}</id>"
                             f"<revision><id>{case['revision']}</id><model>wikitext</model><format>text/x-wiki</format>"
                             f"<text>{escape(raw)}</text></revision></page>")
                record = f.entry(case['title'], '', language='Unclassified')
                record['language_code'] = ''
                record['sections'] = [dict(title=case['section'], level=case['level'], blocks=[dict(kind='paragraph',
                    spans=[dict(kind='link', text='', target='File:'+case['file'],
                                image=dict(file=case['file'], width_px=80))])])]
                records.append(record)
            f.language('Unclassified', records)
            image = records[0]['sections'][0]['blocks'][0]['spans'][0].pop('image')
            records[0]['media'] = [dict(file=image['file'],kind='image')]
            data = bz2.compress(('<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
                '<siteinfo><dbname>chrwiktionary</dbname></siteinfo>' + ''.join(pages) + '</mediawiki>').encode())
            dump = out / source.CHR_BODY_IMAGE_MEMBER
            dump.write_bytes(data)
            oracle_path = out / 'body-images.json'
            oracle_path.write_text(json.dumps(oracle))
            oracle_digest = audit.file_sha256(oracle_path)
            members = {p.relative_to(f.root).as_posix(): dict(size=p.stat().st_size, sha256=audit.file_sha256(p))
                       for p in f.root.rglob('*') if p.is_file()}
            (f.root/'complete.json').write_text(json.dumps(dict(edition='chrwiktionary',date='20261001',
                publication_files=members, build_inputs=dict(files=[['chrwiktionary','20261001',dump.name,len(data),hashlib.sha1(data).hexdigest()]]))))
            binary = out/'dict'
            binary.touch()
            report = out/'report.json'
            checkpoint = out/'source.sqlite'
            base = ['verify_presentation.py','--root',str(f.root),'--binary',str(binary),
                    '--definition-dump',str(dump),'--report',str(report),'--summary-json']
            def invoke(query, *options):
                with (mock.patch.object(source,'chr_body_image_member',return_value=True),
                      mock.patch.object(source,'CHR_BODY_IMAGE_ORACLE',oracle_path),
                      mock.patch.object(source,'CHR_BODY_IMAGE_ORACLE_SHA256',oracle_digest),
                      mock.patch.object(audit,'cli_query',side_effect=query), mock.patch('sys.argv',base+list(options)),
                      mock.patch('builtins.print') as output):
                    code = audit.main()
                    return code, json.loads(report.read_bytes()), json.loads(output.call_args.args[0])
            def query(_binary,_root,*parts):
                return f.query(*parts)
            options = ('--checkpoint',str(checkpoint))
            code, failure, summary = invoke(query,*options)
            self.assertEqual(code,1,failure.get('error'))
            self.assertTrue(failure['scan_complete'])
            score = failure['reviewed_body_images']
            self.assertEqual((score['eligible'],score['matched'],score['unmatched']),(18,17,1))
            self.assertEqual(summary['reviewed_body_images'],score)
            bad, = (case for case in score['cases'] if not case['matched'])
            self.assertEqual([bad[k] for k in ('records','sections','file_actions','images','matches')],[1,1,1,0,0])
            self.assertEqual(failure['source_definitions']['eligible'],0)
            with mock.patch.object(source.SourceDefinitions,'_read_pages',side_effect=AssertionError('XML reindexed')):
                self.assertEqual(invoke(query,*options)[1]['reviewed_body_images'],score)
            oracle_path.write_text(oracle_path.read_text()+'\n')
            code, changed, _ = invoke(query,*options)
            self.assertEqual(code,2,changed)
            self.assertIn('checkpoint inputs',changed['error'])
            oracle_path.write_text(json.dumps(oracle))
            records[0]['sections'][0]['blocks'][0]['spans'][0]['image'] = image
            code, fixed, _ = invoke(query)
            self.assertEqual(code,0,fixed.get('error'))
            self.assertEqual(fixed['reviewed_body_images']['matched'],18)
            with (mock.patch.object(source,'chr_body_image_member',return_value=True),
                  mock.patch.object(source,'CHR_BODY_IMAGE_ORACLE',oracle_path),
                  mock.patch.object(source,'CHR_BODY_IMAGE_ORACLE_SHA256',oracle_digest),
                  closing(source.SourceDefinitions('',f.root,[dump])) as review):
                entry = records[0]
                for wrong in (dict(entry, kind='alias'), dict(entry, redirect={'followed':True}),
                              dict(entry, alias={})):
                    review.observe(wrong)
                def observed():
                    return next(case for case in review.report()['reviewed_body_images']['cases']
                                if case['title'] == entry['title'])
                self.assertEqual(observed()['records'],0)
                review.observe(dict(entry, language='Translingual', language_code='mul'))
                self.assertTrue(observed()['matched'])
                review.observe(entry)
                self.assertEqual(observed()['records'],2)
                self.assertFalse(observed()['matched'])


class BatchExportBoundaryTests(unittest.TestCase):
    @mock.patch.object(audit.os, 'pidfd_open', side_effect=OSError, create=True)
    def test_previous_decoded_response_is_released_before_next_native_or_fallback_response(self, _pidfd):
        import weakref
        original_loads = json.loads
        class Response(dict):
            pass
        for fallback in (False, True):
            refs = []
            queries = ['a' * 65537, 'b' * 65537] if fallback else ['one', 'two']
            def observe(value):
                if refs:
                    self.assertIsNone(refs[-1](), 'previous decoded response overlaps the next response')
                answer = Response(value)
                refs.append(weakref.ref(answer))
                return answer
            def decode(line):
                return observe(original_loads(line))
            def single(*parts):
                return observe(dict(query=parts[-1], entries=[]))
            class Child:
                pid = 123
                def __init__(self, argv, **kw):
                    for title in queries:
                        row = dict(schema='dict.results.v1', operation='lookup', query=title,
                                   match_mode='exact-utf8', entries=[])
                        kw['stdout'].write(json.dumps(row).encode() + b'\n')
                def wait(self, timeout=None): return 0
            with mock.patch.object(audit.subprocess, 'Popen', Child), mock.patch.object(audit, 'process_birth', return_value=42), \
                 mock.patch.object(audit.json, 'loads', side_effect=decode), mock.patch.object(audit, 'cli_query', side_effect=single):
                stream = audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title=q) for q in queries], 2, lambda: None)
                first = next(stream); self.assertEqual(queries[0], first['query']); del first
                second = next(stream); self.assertEqual(queries[1], second['query']); del second
                with self.assertRaises(StopIteration): next(stream)
                self.assertIsNone(refs[-1]())
                self.assertEqual(2, len(refs))

    def test_guard_refuses_member_replacement_edit_symlink_swap_and_membership(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d) / 'root'; root.mkdir()
            data = root / 'a.wikblb'; data.write_bytes(b'first')
            before = audit.dictionary_snapshot(root)
            data.write_bytes(b'other')
            self.assertNotEqual(before, audit.dictionary_snapshot(root))
            data.unlink(); data.write_bytes(b'first')
            self.assertNotEqual(before, audit.dictionary_snapshot(root))
            link = root / 'link'; link.symlink_to(data)
            current = audit.dictionary_snapshot(root)
            link.unlink(); link.symlink_to('a.wikblb')
            self.assertNotEqual(current, audit.dictionary_snapshot(root))
            current = audit.dictionary_snapshot(root)
            (root / '.incomplete').write_bytes(b'')
            self.assertNotEqual(current, audit.dictionary_snapshot(root))

    def test_shared_ancestor_replaced_during_walk_rejects_same_target(self):
        with tempfile.TemporaryDirectory() as d:
            parent = Path(d)
            real = parent / 'real'
            (real / 'edition').mkdir(parents=True)
            (real / 'edition' / 'entry').write_bytes(b'unchanged')
            link = parent / 'current'
            link.symlink_to(real, target_is_directory=True)
            replacement = parent / 'replacement'
            replacement.symlink_to(real, target_is_directory=True)
            root = link / 'edition'
            listdir = audit.os.listdir

            def list_and_replace(path):
                names = listdir(path)
                if Path(path) == root:
                    replacement.replace(link)
                return names

            with mock.patch.object(audit.os, 'listdir', list_and_replace):
                with self.assertRaisesRegex(audit.ScanError, 'ancestor changed'):
                    audit.dictionary_snapshot(root)

    def test_prepared_derived_index_writes_do_not_change_published_source_snapshot(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d); (root/'a.wikblb').write_bytes(b'source')
            audit.prepare_index_directories(root)
            before = audit.dictionary_snapshot(root)
            (root/'.dict-cache'/'a.idx').write_bytes(b'derived')
            self.assertEqual(before, audit.dictionary_snapshot(root))

    @mock.patch.object(audit.os, 'pidfd_open', side_effect=OSError, create=True)
    def test_batch_stream_retains_duplicate_unicode_dash_queries_and_rejects_extra(self, _pidfd):
        responses = [dict(schema='dict.results.v1', operation='lookup', query=q,
                          match_mode='exact-utf8', entries=[dict(title=q)]) for q in ['猫', '-dash', '猫']]
        class Child:
            pid = 123
            def __init__(self, argv, **kw):
                self.argv = argv
                self.spool = kw['stdout']
                self.spool.write(b''.join(json.dumps(x, ensure_ascii=False).encode()+b'\n' for x in responses))
            def wait(self, timeout=None): return 0
        with mock.patch.object(audit.subprocess, 'Popen', Child), mock.patch.object(audit, 'process_birth', return_value=42):
            got = list(audit.batch_exports(Path('/binary'), Path('/root'), ['--kind','language'],
                       [dict(title=x) for x in ['猫','-dash','猫']], 3, lambda: None))
            self.assertEqual(responses, got)
            with self.assertRaises(audit.ScanError):
                list(audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title='猫')], 1, lambda: None))

    def test_compressed_batch_roundtrips_in_memory_and_after_spill(self):
        line = 'paalunan (BH) 猫\n'.encode()
        payload = line * 50000
        command = [sys.executable, '-c', f'import sys; sys.stdout.buffer.write({line!r} * 50000)']
        spool = tempfile.SpooledTemporaryFile
        for codec in {audit.zstd, None}:
            for limit in (64, len(payload)):
                with self.subTest(codec=codec, limit=limit), spool(max_size=limit) as storage:
                    with mock.patch.object(audit, 'zstd', codec), mock.patch.object(audit.tempfile, 'SpooledTemporaryFile', return_value=storage):
                        with audit.checked_export_stream(command) as result:
                            self.assertEqual(payload, result.read())
                            self.assertEqual(limit == 64, storage._rolled)
                            self.assertLess(storage.tell(), len(payload) // 10)

    def test_export_session_retains_small_frames_and_compresses_large_frames(self):
        for codec in {audit.zstd, None}:
            for length in (0, 128 * 1024 + 1, 256 * 1024, 256 * 1024 + 1):
                with self.subTest(codec=codec, length=length):
                    # For a full-size read, the next chunk may start with the
                    # record's newline. Only a separate blank line ends the batch.
                    body = b'x' * (length - 1) + b'\n' if length else b''
                    child = mock.Mock(stdin=io.BytesIO(), stdout=io.BytesIO(body + b'\nnext\n'))
                    with io.BytesIO() as storage, mock.patch.object(audit, 'zstd', codec):
                        with audit.exchange_export_batch(child, ['x'], None, storage) as frame:
                            self.assertEqual(frame.read(), body)
                        self.assertEqual(bool(storage.getvalue()), length > 256 * 1024)
                    self.assertEqual(child.stdout.read(), b'next\n')

    def test_export_session_reuses_child_and_frames_long_records(self):
        child = '''
import struct, sys
r, w = sys.stdin.buffer, sys.stdout.buffer
number = 0
while count := r.read(1):
    number += 1
    hints = r.read(1)[0]
    assert hints == (0 if number == 1 else int(sys.argv[1]))
    if hints:
        assert r.read(count[0] * 64) == b'0' * (count[0] * 64)
    for _ in range(count[0]):
        length, = struct.unpack('<I', r.read(4))
        title = r.read(length)
        w.write(str(number).encode() + title + b'x' * (128 * 1024) + b'\\n')
    w.write(b'\\n')
    w.flush()
'''
        for mode in (1, 2):
            with audit.checked_export_session([sys.executable, '-c', child, str(mode)], alias_references=mode == 2) as request:
                for number, title, hints in ((1, '猫', None), (2, '-dash', ['0' * 64])):
                    with request([title], hints) as result:
                        self.assertEqual(str(number).encode() + title.encode() + b'x' * (128 * 1024) + b'\n',
                                         result.read())

    def test_browse_session_and_export_share_request_boundaries(self):
        child = r'''
import struct, sys
r, w = sys.stdin.buffer, sys.stdout.buffer
for offset in (0, 1000, 2**34):
    assert struct.unpack('<BQ', r.read(9)) == (0, offset)
    w.write(b'{\n  "offset": ' + str(offset).encode() + b'\n}\n\n')
    w.flush()
    assert r.read(7) == b'\x01\x00\x01\x00\x00\x00x'
    w.write(b'{}\n\n')
    w.flush()
assert r.read() == b''
'''
        with audit.checked_export_session([sys.executable, '-c', child]) as request:
            for offset in (0, 1000, 2**34):
                with request([], None, browse_offset=offset) as response:
                    self.assertEqual({'offset': offset}, json.load(response))
                with request(['x'], None) as response:
                    self.assertEqual({}, json.load(response))

    def test_export_session_never_yields_uncommitted_or_failed_output(self):
        for code, message in ((0, 'without completing the batch'), (3, 'status 3')):
            child = ("import sys; sys.stdin.buffer.read(9); "
                     "sys.stdout.write('partial\\n'); " + f"sys.exit({code})")
            with self.subTest(code=code), self.assertRaisesRegex(audit.ScanError, message):
                with audit.checked_export_session([sys.executable, '-c', child]) as request:
                    with request(['cat'], None):
                        self.fail('Failed request yielded a body')

    def test_export_session_closes_the_request_pipe_on_unproved_birth(self):
        child = 'import sys; sys.stdin.buffer.read()'
        with (mock.patch.object(audit, 'process_birth', side_effect=OSError('birth unavailable')),
              mock.patch.object(audit.subprocess.Popen, 'kill') as kill,
              self.assertRaisesRegex(OSError, 'birth unavailable')):
            with audit.checked_export_session([sys.executable, '-c', child]):
                self.fail('Session proceeded without its child birth')
        kill.assert_not_called()

    @mock.patch.object(audit.os, 'pidfd_open', side_effect=OSError, create=True)
    def test_failed_and_truncated_batch_never_yields_a_success(self, _pidfd):
        class Child:
            pid = 123
            def __init__(self, argv, **kw): pass
            def wait(self, timeout=None): return 1
        with mock.patch.object(audit.subprocess, 'Popen', Child), mock.patch.object(audit, 'process_birth', return_value=42):
            with self.assertRaisesRegex(audit.ScanError, 'status 1'):
                list(audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title='missing')], 1, lambda: None))
        Child.wait = lambda self, timeout=None: 0
        with mock.patch.object(audit.subprocess, 'Popen', Child), mock.patch.object(audit, 'process_birth', return_value=42):
            with self.assertRaisesRegex(audit.ScanError, 'incomplete'):
                list(audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title='missing')], 1, lambda: None))

    def test_source_guard_failure_happens_before_any_child_launch(self):
        def changed(): raise audit.ScanError('changed')
        with mock.patch.object(audit.subprocess, 'Popen') as spawn:
            with self.assertRaisesRegex(audit.ScanError, 'changed'):
                list(audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title='cat')], 1, changed))
            spawn.assert_not_called()

    @mock.patch.object(audit.os, 'pidfd_open', side_effect=OSError, create=True)
    def test_timeout_signals_only_same_birth_owned_child_and_waits(self, _pidfd):
        class Child:
            pid = 123
            def __init__(self, argv, **kw): self.calls = 0; self.killed = False
            def wait(self, timeout=None):
                self.calls += 1
                if self.calls == 1: raise subprocess.TimeoutExpired('export', 60)
                return -9
            def poll(self): return None
            def kill(self): self.killed = True
        child = Child([])
        with mock.patch.object(audit.subprocess, 'Popen', return_value=child), mock.patch.object(audit, 'process_birth', return_value=42):
            with self.assertRaises(subprocess.TimeoutExpired):
                list(audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title='cat')], 1, lambda: None))
        self.assertTrue(child.killed)
        self.assertEqual(child.calls, 2)
        child = Child([])
        with mock.patch.object(audit.subprocess, 'Popen', return_value=child), mock.patch.object(audit, 'process_birth', side_effect=[42,43]):
            with self.assertRaisesRegex(audit.ScanError, 'identity changed'):
                list(audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title='cat')], 1, lambda: None))
        self.assertFalse(child.killed)
        self.assertEqual(child.calls, 2)

    @unittest.skipUnless(hasattr(audit.select, 'poll'), 'poll is unavailable')
    def test_pidfd_wait_uses_deadline_and_reaps_signed_status(self):
        child = mock.Mock(pid=123, args=['export'])
        child.wait.return_value = -9
        child.poll.return_value = None
        with (mock.patch.object(audit.os, 'pidfd_open', return_value=73, create=True) as pidfd,
              mock.patch.object(audit.select, 'poll') as poll,
              mock.patch.object(audit.os, 'close') as close):
            poller = poll.return_value
            poller.poll.return_value = [(73, audit.select.POLLIN)]
            self.assertEqual(audit.wait_export_child(child, 60), -9)
            pidfd.assert_called_once_with(123)
            poller.register.assert_called_once_with(73, audit.select.POLLIN)
            poller.poll.assert_called_once_with(60000)
            child.wait.assert_called_once_with()
            close.assert_called_once_with(73)

            poller.poll.return_value = []
            with self.assertRaises(subprocess.TimeoutExpired) as error:
                audit.wait_export_child(child, 60)
            self.assertEqual(error.exception.timeout, 60)
            child.wait.assert_called_once_with()
            self.assertEqual(close.call_args_list, [mock.call(73), mock.call(73)])

    def test_guard_rejects_file_edit_then_restore_and_directory_link_retarget(self):
        with tempfile.TemporaryDirectory() as d:
            parent = Path(d); a = parent/'a'; b = parent/'b'; a.mkdir(); b.mkdir()
            (a/'entry.wikblb').write_bytes(b'first'); (b/'entry.wikblb').write_bytes(b'first')
            root = parent/'view'; root.symlink_to(a, target_is_directory=True)
            before = audit.dictionary_snapshot(root)
            (a/'entry.wikblb').write_bytes(b'other'); (a/'entry.wikblb').write_bytes(b'first')
            self.assertNotEqual(before, audit.dictionary_snapshot(root))
            before = audit.dictionary_snapshot(root)
            root.unlink(); root.symlink_to(b, target_is_directory=True)
            self.assertNotEqual(before, audit.dictionary_snapshot(root))

    @mock.patch.object(audit.os, 'pidfd_open', side_effect=OSError, create=True)
    def test_birth_read_failures_always_join_without_unproved_signal(self, _pidfd):
        class Child:
            pid = 123
            def __init__(self): self.waits = 0; self.killed = False
            def wait(self, timeout=None):
                self.waits += 1
                if timeout is not None: raise subprocess.TimeoutExpired('export', timeout)
                return 0
            def poll(self): return None
            def kill(self): self.killed = True
        for births, waits in [([OSError('initial birth unavailable')], 1),
                              ([42, OSError('timeout birth unavailable')], 2)]:
            child = Child()
            with mock.patch.object(audit.subprocess, 'Popen', return_value=child), mock.patch.object(audit, 'process_birth', side_effect=births):
                with self.assertRaisesRegex(OSError, 'birth unavailable'):
                    list(audit.batch_exports(Path('/binary'), Path('/root'), [], [dict(title='cat')], 1, lambda: None))
            self.assertEqual(child.waits, waits)
            self.assertFalse(child.killed)


    def test_transient_published_members_and_cache_routes_cannot_evade_guard(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d); (root/'a.wikblb').write_bytes(b'source')
            audit.prepare_index_directories(root)
            before = audit.dictionary_snapshot(root)
            member = root/'aliases.wikblb'; member.write_bytes(b'transient'); member.unlink()
            self.assertNotEqual(before, audit.dictionary_snapshot(root))
            before = audit.dictionary_snapshot(root)
            cache = root/'.dict-cache'; cache.rmdir(); cache.symlink_to(root, target_is_directory=True)
            with self.assertRaises(audit.ScanError): audit.dictionary_snapshot(root)

    def test_cache_preparation_rejects_foreign_routes_and_allows_readonly_no_cache(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            cache = root/'.dict-cache'; cache.write_bytes(b'not a directory')
            with self.assertRaises(audit.ScanError): audit.prepare_index_directories(root)
            cache.unlink(); cache.symlink_to(root, target_is_directory=True)
            with self.assertRaises(audit.ScanError): audit.prepare_index_directories(root)
            cache.unlink()
            with mock.patch.object(Path, 'mkdir', side_effect=PermissionError('read only')):
                audit.prepare_index_directories(root)
            self.assertFalse(cache.exists())
            self.assertEqual(audit.dictionary_snapshot(root), audit.dictionary_snapshot(root))


    def test_batch_scan_retains_alias_owner_pagination_report_and_strictness(self):
        with Fixture() as f:
            target = f.entry('destination', '__NOEDITSECTION__', language='English')
            alias = dict(target, redirect=dict(source_title='-alias', target_title='destination', fragment='', followed=True))
            f.language('English', [target], aliases={'-alias': alias})
            f.language('French', [f.entry('destination', 'Lua error', language='French')])
            f.feature('supplemental', [f.entry('Appendix:X', 'plain', kind='supplemental')])
            f.page_size = 1
            ordinary = audit.scan(f.root, f.query)
            def pages(selection, matches):
                for match in matches:
                    yield f.query('export', *selection, '--case-sensitive', '--', match['title'])
            self.assertEqual(ordinary, audit.scan(f.root, f.query, pages))
            self.assertEqual(ordinary['alias_views'], 1)
            self.assertEqual(ordinary['duplicate_destinations'], 1)
            def foreign(selection, matches):
                for response in pages(selection, matches):
                    yield dict(response, language='foreign')
            with self.assertRaisesRegex(audit.ScanError, 'selection owner mismatch'):
                audit.scan(f.root, f.query, foreign)
            def extra(selection, matches):
                yield from pages(selection, matches)
                yield {}
            with self.assertRaisesRegex(audit.ScanError, 'extra batch export'):
                audit.scan(f.root, f.query, extra)

    def test_missing_target_reference_preserves_ordinary_alias_report(self):
        with Fixture() as f:
            token = 'e' * 64
            edge = dict(source_title='old', target_title='other', fragment='sense', followed=False)
            record = dict(f.entry('old', '__NOTOC__', kind='alias'), redirect=edge)
            for owner in ('Dutch', 'French'):
                f.language(owner, [], aliases={'old': record})
            expected = audit.scan(f.root, f.query)

            def exports(mode):
                def run(selection, matches):
                    for match in matches:
                        value = f.query('export', *selection, '--case-sensitive', '--', match['title'])
                        value['audit_reference'] = token
                        if selection[-1] == 'French':
                            reused = dict(kind='alias', title='old', redirect=dict(edge))
                            if mode == 'followed': reused['redirect']['followed'] = True
                            if mode == 'unseen': value['audit_reference'] = 'f' * 64
                            value.update(entries=[], audit_reused=reused)
                        yield value
                return run

            actual = audit.scan(f.root, f.query, exports('valid'), audit_references=True, audit_alias_references=True)
            self.assertEqual(expected, actual)
            self.assertEqual((1, 1, 2), (actual['records'], actual['duplicate_destinations'], actual['alias_views']))
            for mode, enabled in [('valid', False), ('followed', True), ('unseen', True)]:
                with self.subTest(mode=mode), self.assertRaises(audit.ScanError):
                    audit.scan(f.root, f.query, exports(mode), audit_references=True, audit_alias_references=enabled)

    def test_confirmed_feature_reference_preserves_report_and_refuses_conflicts(self):
        with Fixture() as f:
            token = 'a' * 64
            target = f.entry('Appendix:X', '__NOEDITSECTION__', kind='supplemental')
            edge = dict(source_title='alias', target_title='Appendix:X', fragment='section', followed=True)
            alias = dict(target, redirect=edge)
            for owner in ('English', 'French'):
                f.language(owner, [f.entry('word', 'plain', language=owner)], aliases={'alias': alias})
            f.feature('supplemental', [target])
            expected = audit.scan(f.root, f.query)

            def exports(mode):
                def run(selection, matches):
                    for match in matches:
                        title = match['title']
                        response = f.query('export', *selection, '--case-sensitive', '--', title)
                        if title == 'alias':
                            response = dict(response, audit_reference=token)
                            if selection[-1] == 'French':
                                if mode == 'conflict':
                                    response['audit_reference'] = 'b' * 64
                                    response['entries'] = [dict(alias, title=target['title'], preamble_spans=[])]
                                else:
                                    response['audit_reference'] = 'b' * 64 if mode == 'unknown' else token
                                    response['entries'] = []
                                    response['audit_reused'] = dict(kind='supplemental', title=target['title'], redirect=edge)
                                    if mode == 'missing': response['total_matches'] = 0
                        yield response
                return run

            self.assertEqual(expected, audit.scan(f.root, f.query, exports('good'), audit_references=True))
            with self.assertRaisesRegex(audit.ScanError, 'unknown or conflicting destination reference'):
                audit.scan(f.root, f.query, exports('unknown'), audit_references=True)
            with self.assertRaisesRegex(audit.ScanError, 'conflicting duplicate destination'):
                audit.scan(f.root, f.query, exports('conflict'), audit_references=True)

            with self.assertRaisesRegex(audit.ScanError, 'invalid export count metadata'):
                audit.scan(f.root, f.query, exports('missing'), audit_references=True)


class DisposableIndexTests(unittest.TestCase):
    index_body = b'DIXIDX04' + b'\0' * 120

    def test_report_cannot_replace_reader_or_definition_inputs_without_checkpoint(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            stage = base / 'dictionary'
            stage.mkdir(mode=0o700)
            binary, dump, registry = [base / name for name in ('reader', 'dump', 'registry')]
            for path in (binary, dump, registry):
                path.write_bytes(b'original input')
            for report in (binary, dump, registry, stage / 'report.json'):
                argv = ['verify_presentation.py', '--root', str(stage), '--binary', str(binary),
                        '--definition-dump', str(dump), '--definition-registry', str(registry),
                        '--report', str(report), '--discard-new-indexes']
                with self.subTest(report=report), mock.patch('sys.argv', argv), mock.patch('sys.stderr'):
                    with self.assertRaises(SystemExit) as error:
                        audit.main()
                    self.assertEqual(error.exception.code, 2)
                for path in (binary, dump, registry):
                    self.assertEqual(path.read_bytes(), b'original input')
                self.assertFalse((stage / '.dict-cache').exists())

    def run_stage(self, base, *, complete=True, status='passed', checkpoint=False,
                  preexisting=False, unexpected=None, report_error=False):
        stage = base / 'dictionary'
        stage.mkdir(mode=0o700, exist_ok=True)
        source = stage / 'thesaurus.wikblb'
        if not source.exists():
            source.write_bytes(b'published source')
            (stage / 'complete.json').write_text(json.dumps(dict(publication_files={
                source.name: dict(size=source.stat().st_size, sha256=hashlib.sha256(source.read_bytes()).hexdigest())})))
        binary = base / 'reader'
        if not binary.exists():
            binary.write_bytes(b'frozen reader')
        cache = stage / '.dict-cache'
        if preexisting:
            cache.mkdir(exist_ok=True)
            (cache / 'kept.idx').write_bytes(b'preexisting cache evidence')
        report = base / 'report.json'
        argv = ['verify_presentation.py', '--root', str(stage), '--binary', str(binary),
                '--report', str(report), '--discard-new-indexes', '--summary-json']
        if checkpoint:
            argv += ['--checkpoint', str(base / 'checkpoint.sqlite')]
        snapshots = []

        def scan(*_args, **_kwargs):
            snapshots.append(audit.dictionary_snapshot(stage))
            (cache / 'thesaurus.wikblb.idx').write_bytes(self.index_body)
            if unexpected:
                unexpected(cache)
            if status == 'error':
                raise audit.ScanError('reader failed')
            return dict(status=status, scan_complete=complete, semantic_acceptance=False,
                        records=1, issues=[], view_count=1, commands=1)

        with (mock.patch('sys.argv', argv), mock.patch.object(audit, 'scan', side_effect=scan),
              mock.patch('builtins.print') as printed, ExitStack() as resources):
            if report_error:
                resources.enter_context(mock.patch.object(audit, 'write_report', side_effect=OSError('report failed')))
            code = audit.main()
        self.assertEqual(snapshots[-1], audit.dictionary_snapshot(stage))
        return code, json.loads(report.read_text()), cache, printed

    def test_complete_audit_discards_new_indexes_after_durable_report(self):
        for checkpoint in (False, True):
            for status, expected in [('passed', 0), ('failed', 1)]:
                with self.subTest(checkpoint=checkpoint, status=status), tempfile.TemporaryDirectory() as d:
                    code, report, cache, printed = self.run_stage(Path(d), checkpoint=checkpoint, status=status)
                    self.assertEqual(code, expected)
                    self.assertEqual(report['status'], status)
                    self.assertTrue(report['scan_complete'])
                    self.assertEqual(list(cache.iterdir()), [])
                    self.assertTrue(cache.is_dir())
                    cleanup = [call.args[0] for call in printed.call_args_list if call.kwargs.get('file') is sys.stderr]
                    self.assertEqual(len(cleanup), 1)
                    self.assertEqual(json.loads(cleanup[0].split(' ', 1)[1])['files'], 1)
                    if checkpoint:
                        self.assertTrue(Path(d, 'checkpoint.sqlite').is_file())

    def test_existing_cache_and_resume_keep_every_index(self):
        with tempfile.TemporaryDirectory() as d:
            code, _, cache, _ = self.run_stage(Path(d), preexisting=True)
            self.assertEqual(code, 0)
            self.assertEqual((cache / 'kept.idx').read_bytes(), b'preexisting cache evidence')
            self.assertEqual((cache / 'thesaurus.wikblb.idx').read_bytes(), self.index_body)
        with tempfile.TemporaryDirectory() as d:
            self.run_stage(Path(d), checkpoint=True, complete=False)
            code, report, cache, _ = self.run_stage(Path(d), checkpoint=True)
            self.assertEqual(code, 0)
            self.assertTrue(report['scan_complete'])
            self.assertEqual((cache / 'thesaurus.wikblb.idx').read_bytes(), self.index_body)

    def test_incomplete_and_error_audits_preserve_generated_indexes(self):
        for kwargs in ({'complete': False}, {'status': 'error'}):
            with self.subTest(kwargs=kwargs), tempfile.TemporaryDirectory() as d:
                code, report, cache, _ = self.run_stage(Path(d), **kwargs)
                self.assertFalse(report['scan_complete'])
                self.assertEqual(code, 2 if kwargs.get('status') == 'error' else 0)
                self.assertEqual((cache / 'thesaurus.wikblb.idx').read_bytes(), self.index_body)

    def test_report_failure_preserves_indexes(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaisesRegex(OSError, 'report failed'):
                self.run_stage(Path(d), report_error=True)
            self.assertEqual(Path(d, 'dictionary/.dict-cache/thesaurus.wikblb.idx').read_bytes(), self.index_body)

    def test_unknown_partial_hardlinked_or_symlinked_files_refuse_cleanup(self):
        def hardlink(cache):
            os.link(cache / 'thesaurus.wikblb.idx', cache.parent.parent / 'borrowed.idx')
        def symlink(cache):
            (cache / 'thesaurus.wikblb.idx').unlink()
            (cache / 'thesaurus.wikblb.idx').symlink_to(cache.parent / 'thesaurus.wikblb')
        mutations = [lambda cache: (cache / 'unknown.idx').write_bytes(self.index_body),
                     lambda cache: (cache / 'thesaurus.wikblb.idx').write_bytes(b'partial'), hardlink, symlink]
        for change in mutations:
            with self.subTest(change=change), tempfile.TemporaryDirectory() as d:
                code, report, cache, _ = self.run_stage(Path(d), unexpected=change)
                self.assertEqual(code, 2)
                self.assertTrue(report['scan_complete'])
                self.assertTrue((cache / 'thesaurus.wikblb.idx').exists())

    def test_replaced_cache_is_not_removed(self):
        with tempfile.TemporaryDirectory() as d, ExitStack() as resources:
            root = Path(d)
            (root / 'a.wikblb').write_bytes(b'source')
            indexes = audit.DisposableIndexes(root, resources)
            before = audit.dictionary_snapshot(root)
            cache = root / '.dict-cache'
            cache.rename(root / 'saved-cache')
            cache.mkdir()
            (cache / 'a.wikblb.idx').write_bytes(self.index_body)
            with self.assertRaisesRegex(audit.ScanError, 'cache directory replaced'):
                indexes.discard(before)
            self.assertEqual((cache / 'a.wikblb.idx').read_bytes(), self.index_body)

    def test_public_or_redirected_stage_is_rejected(self):
        with tempfile.TemporaryDirectory() as d, ExitStack() as resources:
            root = Path(d) / 'stage'
            root.mkdir()
            # The outer TemporaryDirectory remains private. Model this test
            # case explicitly even when the runner inherits umask 077.
            root.chmod(0o755)
            with self.assertRaisesRegex(audit.ScanError, 'private real stage'):
                audit.DisposableIndexes(root, resources)
            root.chmod(0o700)
            link = Path(d) / 'link'
            link.symlink_to(root, target_is_directory=True)
            with self.assertRaisesRegex(audit.ScanError, 'private real stage'):
                audit.DisposableIndexes(link, resources)
            (root / 'languages').symlink_to(Path(d), target_is_directory=True)
            with self.assertRaisesRegex(audit.ScanError, 'redirected source directory'):
                audit.DisposableIndexes(root, resources)


if __name__ == '__main__':
    unittest.main()
