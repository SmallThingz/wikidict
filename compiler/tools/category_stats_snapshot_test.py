import argparse
import gzip
import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
from category_stats_snapshot import build


def fixture(root, insert_table=b"category"):
    wiki, date = "enwiktionary", "20260901"
    source = root / f"{wiki}-{date}-category.sql.gz"
    with gzip.open(source, "wb") as out:
        out.write(b"CREATE TABLE `category` (\n")
        for field in ("cat_id", "cat_title", "cat_pages", "cat_subcats", "cat_files"):
            out.write(f"  `{field}` blob,\n".encode())
        out.write(b");\nINSERT INTO `" + insert_table + b"` VALUES\n")
        out.write(b"(1,'English_words',17,2,1),\n")
        out.write(b"(2,'A\\'s_words',3,0,0);\n")
    raw = source.read_bytes()
    manifest = root / "downloads.json"
    manifest.write_text(json.dumps({"files": [{
        "wiki": wiki, "date": date, "name": source.name,
        "url": f"https://dumps.wikimedia.org/{wiki}/{date}/{source.name}",
        "size": len(raw), "sha1": hashlib.sha1(raw).hexdigest(),
    }]}))
    args = argparse.Namespace(
        category_sql=source, download_manifest=manifest, wiki=wiki, date=date,
        output=root / "category-stats.tsv",
        output_manifest=root / "category-stats.manifest.json",
    )
    return args


class CategoryStatsSnapshotTest(unittest.TestCase):
    def test_exact_counts_provenance_and_no_extra_rows(self):
        with tempfile.TemporaryDirectory() as directory:
            args = fixture(Path(directory))
            build(args)
            output = args.output.read_bytes()
            self.assertEqual(output, b"English_words\t17\t2\t1\nA's_words\t3\t0\t0\n")
            metadata = json.loads(args.output_manifest.read_text())
            self.assertEqual(metadata["rows"], 2)
            self.assertEqual(metadata["output_sha256"], hashlib.sha256(output).hexdigest())
            self.assertEqual(metadata["source_sha1"], hashlib.sha1(args.category_sql.read_bytes()).hexdigest())

    def test_reject_unverified_source_without_publishing(self):
        with tempfile.TemporaryDirectory() as directory:
            args = fixture(Path(directory))
            with args.category_sql.open("ab") as out:
                out.write(b"corruption")
            with self.assertRaisesRegex(ValueError, "does not match"):
                build(args)
            self.assertFalse(args.output.exists())
            self.assertFalse(args.output_manifest.exists())

    def test_reject_insert_for_another_table_even_when_input_hash_matches(self):
        with tempfile.TemporaryDirectory() as directory:
            args = fixture(Path(directory), insert_table=b"other")
            with self.assertRaisesRegex(ValueError, "Unexpected SQL insert table"):
                build(args)
            self.assertFalse(args.output.exists())
            self.assertFalse(args.output_manifest.exists())
            self.assertFalse(args.output.with_name(args.output.name + ".incomplete").exists())

    def test_reject_impossible_counts(self):
        with tempfile.TemporaryDirectory() as directory:
            args = fixture(Path(directory))
            with gzip.open(args.category_sql, "wb") as out:
                out.write(b"CREATE TABLE `category` (\n")
                for field in ("cat_id", "cat_title", "cat_pages", "cat_subcats", "cat_files"):
                    out.write(f"  `{field}` blob,\n".encode())
                out.write(b");\nINSERT INTO `category` VALUES\n(1,'Bad',1,1,1);\n")
            raw = args.category_sql.read_bytes()
            manifest = json.loads(args.download_manifest.read_text())
            manifest["files"][0]["size"] = len(raw)
            manifest["files"][0]["sha1"] = hashlib.sha1(raw).hexdigest()
            args.download_manifest.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "Invalid category counts"):
                build(args)
            self.assertFalse(args.output.exists())
            self.assertFalse(args.output_manifest.exists())
            self.assertFalse(args.output.with_name(args.output.name + ".incomplete").exists())


class AuxiliaryStatsReuseTest(unittest.TestCase):
    def run_prepared(self, variant):
        import contextlib
        import io
        from unittest.mock import patch
        import prepare_auxiliary_snapshots as prep

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            capture = root/'capture'
            capture.mkdir()
            args = fixture(capture)
            if variant == 'empty-source':
                sql = gzip.decompress(args.category_sql.read_bytes()).split(b'INSERT INTO', 1)[0]
                args.category_sql.write_bytes(gzip.compress(sql))
                inventory = json.loads(args.download_manifest.read_bytes())
                content = args.category_sql.read_bytes()
                inventory['files'][0].update(size=len(content),sha1=hashlib.sha1(content).hexdigest())
                args.download_manifest.write_text(json.dumps(inventory))
            build(args)  # Controlled two-row auxiliary input, not a dictionary build.
            downloaded = root/args.wiki/args.date/args.category_sql.name
            downloaded.parent.mkdir(parents=True)
            args.category_sql.rename(downloaded)
            inventory = json.loads(args.download_manifest.read_bytes())
            category = inventory['files'][0]

            def archive(wiki, date):
                name = f'{wiki}-{date}-pages-meta-current.xml.bz2'
                return dict(wiki=wiki, date=date, name=name, size=31, sha1='e'*40,
                            url=f'https://dumps.wikimedia.org/{wiki}/{date}/{name}')

            xml = archive(args.wiki,args.date)
            other = archive('frwiktionary',args.date) if variant=='foreign-xml' else archive(args.wiki,'20261001')
            inventory.update(auxiliary_capture_roots={args.wiki:'capture'})
            inventory['files'].extend([xml,other])
            if variant=='duplicate-xml':
                inventory['files'].append(dict(xml,sha1='0'*40))
            args.download_manifest.write_text(json.dumps(inventory))
            dbname = 'frwiktionary' if variant=='foreign-header' else args.wiki
            db = f'<dbname>{dbname}</dbname>'
            if variant=='ambiguous-header': db += db
            if variant=='foreign-db-node': db = db.replace('<dbname>', '<dbname xmlns="urn:other">')
            header = f'<mediawiki><siteinfo>{db}</siteinfo></mediawiki>'.encode()
            raw = json.dumps(dict(query=dict(general=dict(wikiid=args.wiki),interwikimap=[dict(prefix='w',url='https://example.test/$1')]))).encode()
            (capture/'dump-siteinfo.xml').write_bytes(header)
            (capture/'namespace-siteinfo.raw.json').write_bytes(raw)
            parent = dict(wiki=args.wiki,date=args.date,retrieved_utc='2026-10-01T00:00:00Z',
                siteinfo_source_url=f'https://{args.wiki}/w/api.php',
                source_xml=other if variant in ('foreign-xml','wrong-xml-date') else category if variant=='sql-for-xml' else xml,
                artifacts={'dump-siteinfo.xml':hashlib.sha256(header).hexdigest(),
                           'namespace-siteinfo.raw.json':hashlib.sha256(raw).hexdigest()})
            (capture/'capture.complete.json').write_text(json.dumps(parent))
            tree_case = variant.startswith('tree-')
            if tree_case:
                from category_tree_snapshot_test import sql_dump
                tables = {
                    'page': (('page_id','page_namespace','page_title'), [(1,0,b'Word')]),
                    'linktarget': (('lt_id','lt_namespace','lt_title'), [(2,14,b'Glossary')]),
                    'categorylinks': (('cl_from','cl_sortkey','cl_type','cl_target_id'), [(1,b'w',b'page',2)]),
                }
                sources = {}
                for role,(columns,rows) in tables.items():
                    path = downloaded.with_name(f'{args.wiki}-{args.date}-{role}.sql.gz')
                    sql_dump(path, role, columns, rows)
                    raw_sql = path.read_bytes()
                    item = {**category, 'name':path.name, 'url':category['url'].replace(category['name'], path.name),
                            'size':len(raw_sql), 'sha1':hashlib.sha1(raw_sql).hexdigest()}
                    inventory['files'].append(item)
                    sources[role] = {**item, 'sha256':hashlib.sha256(raw_sql).hexdigest()}
                args.download_manifest.write_text(json.dumps(inventory))
                tree = capture/'category-tree.tsv'
                tree.write_bytes(prep._TREE_HEADER + b'Glossary\tmain\tWord\nGlossary\tpages\tWord\n')
                producer = {path.name:prep.sha(path) for path in (
                    Path(prep.__file__), Path(prep.tree.__file__), Path(prep.stats.__file__),
                    Path(prep.__file__).with_name('download_wiktionaries.py'))}
                metadata = dict(wiki=args.wiki, date=args.date, sources=sources, producer=producer,
                    dump_siteinfo_sha256=parent['artifacts']['dump-siteinfo.xml'],
                    ordering_policy='target,kind,sortkey,from_id; first 200 per main/pages scope',
                    input_rows=dict(pages=1,targets=1,links=1), **prep.measure_category_tree(tree))
                if variant == 'tree-legacy':
                    producer[Path(prep.__file__).name] = prep._PREVIOUS_PREPARERS[-1]
                    metadata.pop('scope_rows_format')
                    metadata['scope_rows'] = 3
                elif variant == 'tree-wrong-count':
                    metadata['scope_rows'] = 3
                tree_manifest = capture/'category-tree.manifest.json'
                tree_manifest.write_text(json.dumps(metadata))
                tree_original = tree_manifest.read_bytes()

            manifest = json.loads(args.output_manifest.read_bytes())
            changes = {'wiki':{'wiki':'frwiktionary'},'date':{'date':'20261001'},'url':{'source_url':other['url']},
                       'file':{'source':other['name']},'size':{'source_bytes':category['size']+1},
                       'sha1':{'source_sha1':'d'*40},'output':{'output':'other.tsv'},'outsize':{'output_bytes':0},
                       'rows':{'rows':1},'bool':{'rows':True},'columns':{'columns':list(reversed(manifest['columns']))}}
            actual = args.output.read_bytes()
            first, *rest = actual.splitlines(keepends=True) or [b'']
            altered = {'cached-prefix':first, 'cached-empty':b'',
                       'cached-extra':actual+first, 'cached-reordered':b''.join(rest)+first,
                       'cached-count':actual.replace(b'17',b'18'), 'cached-title':actual.replace(b'A\'s',b'B\'s')}
            if variant in altered:
                data = altered[variant]
                args.output.write_bytes(data)
                manifest.update(rows=data.count(b'\n'), output_bytes=len(data), output_sha256=hashlib.sha256(data).hexdigest())
            manifest.update(changes.get(variant,{}))
            args.output_manifest.write_text(json.dumps(manifest))
            before = (args.output.read_bytes(),args.output_manifest.read_bytes())
            scratch = root/'scratch'
            marker = capture/('auxiliary-all.complete.json' if tree_case else 'auxiliary-basic.complete.json')
            check = prep.checked_category_stats
            def measured(*args):
                proof = check(*args)
                if variant=='changed-sql':
                    downloaded.write_bytes(downloaded.read_bytes()+b'!')
                return proof
            with patch.object(sys,'argv',['prepare_auxiliary_snapshots','--project',str(root),'--downloads',str(root),
                    '--manifest',str(args.download_manifest),'--scratch',str(scratch)]+(['--category-tree'] if tree_case else [])), \
                    patch.object(prep.stats,'build',side_effect=AssertionError('rebuilt selected input')), \
                    patch.object(prep,'checked_category_stats',side_effect=measured), \
                    contextlib.redirect_stdout(io.StringIO()):
                if tree_case:
                    check_tree = prep.checked_tree_receipt
                    def checked_tree(*args):
                        measurement = check_tree(*args)
                        if variant == 'tree-changed':
                            tree.write_bytes(tree.read_bytes().replace(b'Word', b'Bird'))
                        return measurement
                    with patch.object(prep.subprocess, 'run', side_effect=AssertionError('regenerated cached tree')), \
                            patch.object(prep, 'checked_tree_receipt', side_effect=checked_tree):
                        if variant in ('tree-wrong-count', 'tree-changed'):
                            with self.assertRaises(SystemExit): prep.main()
                            self.assertFalse(marker.exists())
                        else:
                            prep.main()
                            self.assertEqual(json.loads(marker.read_bytes())['artifacts'][tree.name], prep.sha(tree))
                    report = json.loads((scratch/'all-results.json').read_bytes())['results'][0]
                    if variant in ('tree-wrong-count', 'tree-changed'):
                        self.assertEqual(report['status'], 'failed')
                        self.assertIn('scope_rows differs' if variant == 'tree-wrong-count'
                                      else 'changed during preparation', report['error'])
                    else:
                        self.assertEqual((report['status'], report['category_tree_scope_rows']), ('complete', 2))
                    self.assertEqual(tree_manifest.read_bytes(), tree_original)
                elif variant in ('matched','empty-source','legacy','legacy-second','different-producer'):
                    prep.main()
                    self.assertEqual(json.loads((scratch/'basic-results.json').read_bytes())['results'][0]['category_rows'],0 if variant=='empty-source' else 2)
                    self.assertEqual(json.loads(marker.read_bytes())['artifacts']['category-stats.tsv'],hashlib.sha256(before[0]).hexdigest())
                    if variant in ('legacy','legacy-second','different-producer'):
                        prior=json.loads(marker.read_bytes())
                        prior['producer']['prepare_auxiliary_snapshots.py']=prep._PREVIOUS_PREPARERS[1 if variant=='legacy-second' else 0]
                        if variant=='different-producer':
                            prior['producer']['category_stats_snapshot.py']='f'*64
                        marker.write_text(json.dumps(prior,indent=2,sort_keys=True)+'\n')
                        original=marker.read_bytes(),marker.stat().st_mtime_ns
                        sys.argv[sys.argv.index('--scratch')+1]=str(root/'resume-report')
                        if variant=='different-producer':
                            with self.assertRaises(SystemExit): prep.main()
                        else:
                            prep.main()
                        self.assertEqual((marker.read_bytes(),marker.stat().st_mtime_ns),original)
                else:
                    with self.assertRaises(SystemExit): prep.main()
                    self.assertFalse(marker.exists())
                    result = json.loads((scratch/'basic-results.json').read_bytes())['results'][0]
                    self.assertEqual(result['status'],'failed')
                    if variant=='changed-sql':
                        self.assertIn('changed during preparation',result['error'])
                    else:
                        self.assertIn('XML' if variant in ('foreign-xml','wrong-xml-date','sql-for-xml','duplicate-xml','foreign-header','ambiguous-header','foreign-db-node') else 'category stats',result['error'])

            self.assertEqual((args.output.read_bytes(),args.output_manifest.read_bytes()),before)

    def test_retained_chinese_and_malayalam_captures_do_not_exchange_xml_ownership(self):
        import prepare_auxiliary_snapshots as prep
        fixtures = Path(__file__).with_name('testdata')
        zh = fixtures/'category-tree-siteinfo-element'
        selected = []
        for path,digest in [(zh/'capture.complete.json','731e1e2f6b15598687538aa035bb05378f1dc959dbefa1e45852ecef128990f1'),
                            (fixtures/'ml-raw-transclusion'/'namespace-capture.complete.json',
                             '4256826536b8eb517b13764857fbfa9806cd7e5d67694ccf088a5157b36bad78')]:
            self.assertEqual(prep.sha(path),digest)
            selected.append(json.loads(path.read_bytes()))
        files = [c['source_xml'] for c in selected]
        for i, capture in enumerate(selected):
            prep.require_selected_xml(capture,files)
            with self.assertRaisesRegex(ValueError,'unique selected edition/date XML'):
                prep.require_selected_xml(dict(capture,source_xml=files[1-i]),files)
        header = zh/'dump-siteinfo.xml'
        self.assertEqual(prep.checked_header(header,selected[0]),'c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07')
        # A correct digest cannot turn the dated Chinese namespace header into Malayalam.
        with self.assertRaisesRegex(ValueError,'XML database'):
            prep.checked_header(header,dict(selected[0],wiki=selected[1]['wiki']))

    def test_resumed_category_tree_reports_data_rows_and_preserves_both_manifest_formats(self):
        for variant in ('tree-current', 'tree-legacy', 'tree-wrong-count', 'tree-changed'):
            with self.subTest(variant=variant): self.run_prepared(variant)

    def test_resuming_category_stats_binds_source_and_measured_rows_without_regeneration(self):
        for variant in ('matched','legacy','legacy-second','different-producer','wiki','date','url','file','size','sha1','output','outsize','rows','bool','columns','changed-sql'):
            with self.subTest(variant=variant): self.run_prepared(variant)

    def test_self_consistent_cached_rows_must_match_each_selected_sql_tuple(self):
        for variant in ('cached-prefix','cached-empty','cached-extra','cached-count','cached-title',
                        'cached-reordered','empty-source'):
            with self.subTest(variant=variant): self.run_prepared(variant)

    def test_mixed_download_inventory_cannot_lend_a_different_capture_its_source_member(self):
        for variant in ('foreign-xml','wrong-xml-date','sql-for-xml','duplicate-xml','foreign-header','ambiguous-header','foreign-db-node'):
            with self.subTest(variant=variant): self.run_prepared(variant)


if __name__ == "__main__":
    unittest.main()
