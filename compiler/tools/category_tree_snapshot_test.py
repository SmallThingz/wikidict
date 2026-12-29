import argparse
import bz2
import contextlib
import gzip
import hashlib
import json
import io
import itertools
import re
import tempfile
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.dont_write_bytecode = True
from category_tree_snapshot import build, rows
import category_tree_snapshot as snapshot
import prepare_auxiliary_snapshots as preparer


def sql_dump(path, table, columns, records):
    def literal(value):
        if isinstance(value, int):
            return str(value).encode()
        return b"'" + value.replace(b"\\", b"\\\\").replace(b"'", b"\\'").replace(b"\n", b"\\n").replace(b"\0", b"\\0") + b"'"

    with gzip.open(path, "wb") as out:
        out.write(b"CREATE TABLE `" + table.encode() + b"` (\n")
        for column in columns:
            out.write(b"  `" + column.encode() + b"` blob,\n")
        out.write(b");\nINSERT INTO `" + table.encode() + b"` VALUES\n")
        for index, record in enumerate(records):
            out.write(b"(" + b",".join(map(literal, record)) + b")" + (b";\n" if index == len(records) - 1 else b",\n"))


class CategorySnapshotTest(unittest.TestCase):
    def test_sql_mirror_transport_preserves_only_the_known_category_producer(self):
        key = 'download_wiktionaries.py'
        current = {key: 'f432bf071d54933aa365817503eb60251dc71179c818d2d36db619a70a0ecbc8',
                   'prepare_auxiliary_snapshots.py': 'new', 'category_tree_snapshot.py': 'writer'}
        old = {**current, key: 'd29c38550b57b92810aae1ff85f29f3b8bd8a65dc1c9f5e1228ad2c2bc95cf86',
               'prepare_auxiliary_snapshots.py': '326b5ddffbb701a8a61a5805ddb760261731effb3dcaf08a506dd4a6d55cf2e8'}
        self.assertTrue(preparer.compatible_producer(old, current))
        for name in old:
            self.assertFalse(preparer.compatible_producer({**old, name: 'other'}, current))
        self.assertFalse(preparer.compatible_producer(old, {**current, key: 'other'}))

    def setUp(self):
        self.scratch = Path(__file__).resolve().parents[2] / '.tmp'
        self.scratch.mkdir(exist_ok=True)

    def test_binary_order_namespace_filter_and_limit(self):
        with tempfile.TemporaryDirectory(dir=self.scratch) as directory:
            root = Path(directory)
            args = argparse.Namespace(**{name: root / name for name in (
                "xml", "page", "linktarget", "categorylinks", "database", "output")})
            args.xml.write_text('<mediawiki><siteinfo><namespaces><namespace key="0" />'
                                '<namespace key="1">Talk</namespace><namespace key="14">Category</namespace>'
                                '</namespaces></siteinfo></mediawiki>')
            pages = [(1, 14, b"Parent"), (2, 14, b"Empty"), (3, 14, b"Unlinked"),
                     (4, 14, b"Child"), (5, 1, b"Talk_member")]
            pages += [(100 + i, 0, f"word_{i:03}".encode()) for i in range(205)]
            sql_dump(args.page, "page", ("page_id", "page_namespace", "page_title"), pages)
            sql_dump(args.linktarget, "linktarget", ("lt_id", "lt_namespace", "lt_title"),
                     [(10, 14, b"Parent"), (11, 14, b"Empty"), (12, 0, b"ignored")])
            # Talk sorts first, but must not consume a main-namespace limit slot.
            members = [(5, b"\0'\\()\n", b"page", 10), (4, b"AAA", b"subcat", 10)]
            members += [(100 + i, f"key{i:03}".encode(), b"page", 10) for i in reversed(range(205))]
            sql_dump(args.categorylinks, "categorylinks", ("cl_from", "cl_sortkey", "cl_type", "cl_target_id"), members)
            self.assertEqual(next(rows(args.categorylinks, ("cl_sortkey",)))[0], b"\0'\\()\n")
            with contextlib.redirect_stdout(io.StringIO()):
                build(args)
            result = {}
            for line in args.output.read_text().splitlines():
                if line.startswith("#"):
                    continue
                category, scope, *titles = line.split("\t")
                result[category, scope] = titles
            self.assertEqual(result["Parent", "main"], [f"word {i:03}" for i in range(200)])
            self.assertEqual(result["Parent", "pages"], ["Talk:Talk member"] + [f"word {i:03}" for i in range(199)])
            self.assertEqual(result["Empty", "main"], [])
            self.assertEqual(result["Unlinked", "pages"], [])
            self.assertNotIn(("ignored", "main"), result)


    def test_localized_multibyte_category_prefix_uses_original_database_key(self):
        for prefix in ("Catégorie", "分类", "Категория"):
            with self.subTest(prefix=prefix),tempfile.TemporaryDirectory(dir=self.scratch) as directory:
                root=Path(directory)
                args=argparse.Namespace(**{name:root/name for name in ("xml","page","linktarget","categorylinks","database","output")})
                args.xml.write_text('<mediawiki><siteinfo><namespaces><namespace key="0" />'+
                                    '<namespace key="14">'+prefix+'</namespace></namespaces></siteinfo></mediawiki>')
                sql_dump(args.page,"page",("page_id","page_namespace","page_title"),
                         [(1,14,b"Parent"),(2,14,"Élément_vide".encode()),(3,0,b"word")])
                sql_dump(args.linktarget,"linktarget",("lt_id","lt_namespace","lt_title"),[(10,14,b"Parent")])
                sql_dump(args.categorylinks,"categorylinks",("cl_from","cl_sortkey","cl_type","cl_target_id"),[(3,b"word",b"page",10)])
                with contextlib.redirect_stdout(io.StringIO()):build(args)
                lines=[line.split('\t') for line in args.output.read_text().splitlines() if not line.startswith('#')]
                self.assertEqual(len(lines),4)
                self.assertIn(['Parent','main','word'],lines)
                self.assertIn(['Élément_vide','main'],lines)
                self.assertIn(['Élément_vide','pages'],lines)


    def test_tree_receipts_count_scope_pairs_without_rewriting_older_provenance(self):
        header = b"# CategoryTree v2: category_db_key\tscope(main|pages)\tmember_titles...\n"
        producer = {p.name: preparer.sha(p) for p in map(Path, (preparer.__file__, snapshot.__file__))}
        filename = Path(preparer.__file__).name
        identity = dict(wiki='aswiktionary', date='20261001', producer=producer)
        with tempfile.TemporaryDirectory(dir=self.scratch) as directory:
            out = Path(directory)/'category-tree.tsv'
            manifest = Path(directory)/'category-tree.manifest.json'
            for records in [b'', 'শব্দ\tmain\nশব্দ\tpages\tনাম\n'.encode()]:
                raw = header + records
                out.write_bytes(raw)
                rows = records.count(b'\n')
                expected = dict(scope_rows=rows, scope_rows_format='data-records-v1',
                                output_bytes=len(raw), output_sha256=hashlib.sha256(raw).hexdigest())
                self.assertEqual(preparer.measure_category_tree(out), expected)
                for legacy in [False, True]:
                    receipt = {**identity, **expected}
                    if legacy:
                        receipt.pop('scope_rows_format')
                        receipt['producer'] = {**producer, filename:preparer._PREVIOUS_PREPARERS[-1]}
                        receipt['scope_rows'] = rows + 1
                    encoded = json.dumps(receipt).encode()
                    manifest.write_bytes(encoded)
                    before = manifest.stat().st_mtime_ns
                    self.assertEqual(preparer.checked_tree_receipt(out, manifest, identity), expected)
                    self.assertEqual((manifest.read_bytes(), manifest.stat().st_mtime_ns), (encoded, before))
                    for mutation in [dict(scope_rows=rows + (0 if legacy else 1)),
                                     dict(scope_rows=bool(rows + legacy)), dict(output_bytes=len(raw) + 1),
                                     dict(output_sha256='0'*64), dict(scope_rows_format='unrecognized'),
                                     dict(producer={**receipt['producer'], 'category_tree_snapshot.py':'0'*64}),
                                     dict(date='20260901')]:
                        with self.subTest(legacy=legacy, rows=rows, mutation=mutation):
                            manifest.write_text(json.dumps({**receipt, **mutation}))
                            with self.assertRaisesRegex(ValueError, 'category tree'):
                                preparer.checked_tree_receipt(out, manifest, identity)
                self.assertEqual(out.read_bytes(), raw)

    def test_tree_header_and_paired_scopes_are_required_even_with_matching_line_counts(self):
        header = preparer._TREE_HEADER
        with tempfile.TemporaryDirectory(dir=self.scratch) as directory:
            path = Path(directory)/'category-tree.tsv'
            for raw in [b'', b'# other\n', header+b'A\tmain\n', header+b'A\tmain\nB\tpages\n',
                        header+b'A\tpages\nA\tmain\n', header+b'A\tmains\nA\tpages\n',
                        header+b'A\tmain\nA\tpages', header+b'A\tmain\r\nA\tpages\n',
                        header+b'\tmain\n\tpages\n']:
                with self.subTest(raw=raw):
                    path.write_bytes(raw)
                    with self.assertRaisesRegex(ValueError, '(?i)category tree'):
                        preparer.measure_category_tree(path)

    def test_dump_member_and_retained_header_have_identical_localized_namespaces(self):
        xml = ('<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/"><siteinfo>'
               '<namespaces><namespace key="0" /><namespace key="14">শ্ৰেণী</namespace>'
               '</namespaces></siteinfo></mediawiki>').encode()
        with tempfile.TemporaryDirectory(dir=self.scratch) as directory:
            for name, data in (("header.xml", xml), ("dump.xml.bz2", bz2.compress(xml)),
                               ("retained.response", bz2.compress(xml))):
                with self.subTest(name=name):
                    path = Path(directory) / name
                    path.write_bytes(data)
                    self.assertEqual(snapshot.namespaces(path), {0: b"", 14: "শ্ৰেণী".encode()})

    def test_provider_refuses_misidentified_sql_even_with_the_expected_columns(self):
        schemas = {
            "page": (("page_id", "page_namespace", "page_title"), [(1, 0, b"Word")]),
            "linktarget": (("lt_id", "lt_namespace", "lt_title"), [(2, 14, b"Kind")]),
            "categorylinks": (("cl_from", "cl_sortkey", "cl_type", "cl_target_id"),
                              [(1, b"word", b"page", 2)]),
        }
        for role in schemas:
            with self.subTest(role=role), tempfile.TemporaryDirectory(dir=self.scratch) as directory:
                root = Path(directory)
                args = argparse.Namespace(**{name: root / name for name in
                                             ("xml", "database", "output", *schemas)})
                args.xml.write_bytes(b"<mediawiki><siteinfo><namespaces><namespace key='0'/>"
                                     b"</namespaces></siteinfo></mediawiki>")
                for name, (columns, values) in schemas.items():
                    sql_dump(getattr(args, name), "other" if name == role else name, columns, values)
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(
                        ValueError, "Unexpected SQL schema"):
                    build(args)
                self.assertFalse(args.output.exists())

    def test_quoted_run_patterns_preserve_row_and_field_match_boundaries(self):
        prior_row = re.compile(rb"\(((?:'(?:[^'\\]|\\.)*'|[^'()])*)\)")
        prior_field = re.compile(rb"'(?:[^'\\]|\\.)*'|[^,]+")
        samples = [b"(1,6,'a\\\'b,()\\\\tail')", b"(1,6,'')", b"(1,NULL,'a\\0b\\n\\Z\\q')",
            b"(1,6,'a' 'b')", b"(1,6,'missing", b"(1,6,'tail\\')", b"(1,6,'tail\\\n')",
            b"(1,6,'"+b"long_unescaped_title_"*4096+b"')",
            b"(1,6,'"+b"\\\'\\\\"*4096+b"')", b"(1,6,'"+b"x"*65536]
        samples.extend(b"("+bytes(value)+b")" for size in range(6)
            for value in itertools.product(b"a'\\,()\n0", repeat=size))
        for value in samples:
            expected = [(m.span(), m.span(1), m[1]) for m in prior_row.finditer(value)]
            self.assertEqual([(m.span(), m.span(1), m[1]) for m in snapshot.ROW.finditer(value)], expected)
            self.assertEqual(snapshot.FIELD.findall(value), prior_field.findall(value))

    def test_quoted_run_parser_preserves_values_prefix_and_late_error_semantics(self):
        prior_row = re.compile(rb"\(((?:'(?:[^'\\]|\\.)*'|[^'()])*)\)")
        prior_field = re.compile(rb"'(?:[^'\\]|\\.)*'|[^,]+")
        header = b"CREATE TABLE `linktarget` (\n  `lt_id` bigint,\n  `lt_namespace` int,\n  `lt_title` blob,\n);\n"
        good = b"INSERT INTO `linktarget` VALUES (1,6,'comma,paren()quote\\\'slash\\\\'),(2,0,'\\0\\n\\r\\t\\Z\\q'),(3,6,NULL);\n"
        variants = [header+good, header+good+b"INSERT INTO `linktarget` VALUES (4,6,'unterminated);\n",
            header+good+b"INSERT INTO `linktarget` VALUES (4,6);\n",
            header+good+b"INSERT INTO `linktarget` VALUES (4,6,'ok') trailing;\n",
            header+good+b"INSERT INTO `linktarget` VALUES (bad,6,'ok');\n",
            header+good+b"INSERT INTO `linktarget` VALUES (4,6,'ok'),\n",
            good, header[:-3]]
        def result(path, previous):
            values = []
            try:
                with contextlib.ExitStack() as stack:
                    if previous:
                        stack.enter_context(patch.object(snapshot, 'ROW', prior_row))
                        stack.enter_context(patch.object(snapshot, 'FIELD', prior_field))
                    values.extend(rows(path, ('lt_id', 'lt_namespace', 'lt_title')))
            except Exception as error:
                return values, type(error), str(error)
            return values, None, None
        with tempfile.TemporaryDirectory(dir=self.scratch) as directory:
            path = Path(directory)/'linktarget.sql.gz'
            for index, value in enumerate(variants):
                path.write_bytes(gzip.compress(value, mtime=0))
                before = path.read_bytes()
                old = result(path, True); current = result(path, False)
                with self.subTest(index=index):
                    self.assertEqual(current, old)
                    self.assertEqual(path.read_bytes(), before)
                    if index == 0:
                        self.assertIsNone(current[1])
                        self.assertEqual(current[0], [(1,6,b"comma,paren()quote'slash\\"), (2,0,b"\0\n\r\t\x1aq"), (3,6,None)])
                    else:
                        self.assertIsNotNone(current[1])
                        if index < 6: self.assertEqual(current[0][:3], [(1,6,b"comma,paren()quote'slash\\"), (2,0,b"\0\n\r\t\x1aq"), (3,6,None)])


    def test_unquoted_runs_preserve_empty_boundaries_numeric_null_and_late_errors(self):
        previous = re.compile(rb"\(((?:'[^'\\]*(?:\\.[^'\\]*)*'|[^'()])*)\)")
        samples = [b'', b'()', b'()()', b'(NULL)', b'(0,-1,NULL)', b"('')", b"(''0''NULL'')",
            b"(1,6,'comma,paren()quote\\\'slash\\\\')", b"(1,6,'\\0\\n\\r\\t\\Z\\q')",
            b'(1,,2)', b'(,)', b'(1) trailing (2)', b'((1,2))', b"(1,'tail\\')", b"(1,'tail\\\n')",
            b"(1,'unterminated", b"(1,'a' 'b')", b'('+b'1234567890,NULL,'*8192+b"'end')",
            b'('+b'1234567890,NULL,'*8192+b"'unterminated", b'('+b'1234567890,NULL,'*8192]
        samples.extend(b'('+bytes(value)+b')' for size in range(5)
            for value in itertools.product(b"0,'()\\N ", repeat=size))
        for sample in samples:
            expected = [(m.span(), m.span(1), m[1]) for m in previous.finditer(sample)]
            self.assertEqual([(m.span(), m.span(1), m[1]) for m in snapshot.ROW.finditer(sample)], expected)
        header = b'CREATE TABLE `linktarget` (\n  `lt_id` bigint,\n  `lt_namespace` int,\n  `lt_title` blob,\n);\n'
        good = b"INSERT INTO `linktarget` VALUES (18446744073709551615,-2,'a\\\'b'),(0,6,''),(3,NULL,NULL);\n"
        tails = [b'', b"INSERT INTO `linktarget` VALUES ();\n", b"INSERT INTO `linktarget` VALUES (4,,NULL);\n",
            b"INSERT INTO `linktarget` VALUES (4,6,'unterminated);\n", b"INSERT INTO `linktarget` VALUES (4,6,'ok'),\n",
            b"INSERT INTO `linktarget` VALUES (bad,6,'ok');\n", b"INSERT INTO `linktarget` VALUES (4,6,'ok') garbage;\n"]
        def outcome(path, old):
            values = []
            try:
                with patch.object(snapshot, 'ROW', previous if old else snapshot.ROW):
                    values.extend(rows(path, ('lt_id', 'lt_namespace', 'lt_title')))
            except Exception as error:
                return values, type(error), str(error)
            return values, None, None
        with tempfile.TemporaryDirectory(dir=self.scratch) as directory:
            path = Path(directory) / 'linktarget.sql.gz'
            for number, tail in enumerate(tails):
                path.write_bytes(gzip.compress(header+good+tail, mtime=0))
                with self.subTest(tail=number):
                    expected = outcome(path, True)
                    self.assertEqual(outcome(path, False), expected)
                    self.assertEqual(expected[0][:3], [(18446744073709551615,-2,b"a'b"),(0,6,b''),(3,None,None)])
                    self.assertEqual(expected[1] is None, number == 0)


if __name__ == "__main__":
    unittest.main()
