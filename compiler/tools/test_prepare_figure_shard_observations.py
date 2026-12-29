import tempfile
import unittest
from pathlib import Path

import build_wiktionaries as builder
import prepare_figure_shard_observations as parts
import prepare_figure_page_observations as primary

FIXTURE = Path(__file__).resolve().parent / 'testdata' / 'figure-page-observations' / 'hsb-two-pages'


class FigureShards(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        doc = primary.decode((FIXTURE / primary.SNAPSHOT).read_bytes())
        self.selection = doc['wiki'], doc['date']
        self.pages = doc['pages']
        self.books = {}
        for ordinal, page in enumerate(self.pages):
            path = self.root / str(ordinal)
            path.write_bytes(primary.encoded(dict(doc, pages=[page])))
            self.books[ordinal] = path
        self.index = self.root / 'index'
        self.path = self.root / 'pack' / parts.SNAPSHOT

    def pack(self):
        return parts.pack(self.books, 1, FIXTURE / 'namespace-registry.tsv',
                          FIXTURE / 'figure-siteinfo.raw.json', self.path.parent)

    def bind(self, record, pages, interval=1):
        rows = [f"0\t0\t{p['title']}\t\t{p['page_id']}\t{p['revision_id']}\t2026-10-01T00:00:00Z\t\twikitext\t{p['namespace_id']}\t0\t0\n" for p in pages]
        self.index.write_bytes(''.join(rows).encode())
        index = builder.inspect_page_index(self.index, shard_pages=interval)
        return parts.bind(self.path, record['output_sha256'], interval, (self.index, index), *self.selection)

    def test_selection_and_coverage(self):
        record = self.pack()
        bound, inventory = builder.validated_auxiliary_capture(parts.ROLE, self.path, *self.selection)
        self.assertEqual(bound, record)
        pinned = builder.pinned_auxiliary_snapshots({parts.ROLE: self.path}, {parts.ROLE: record['output_sha256']},
            self.root / 'pinned', {parts.ROLE: inventory[parts.MANIFEST]},
            {parts.ROLE: builder.auxiliary_artifact_digest(inventory)})
        self.path = pinned[parts.ROLE]
        books = self.bind(record, self.pages)
        self.assertEqual(set(books), {0, 1})
        for i, (book, sha) in books.items():
            observed = dict(figure_page_observations_snapshot=dict(path=str(book), sha256=sha))
            self.assertEqual(parts.check_coverage(books, i, observed), observed)
            for wrong in (1-i, 2):
                with self.assertRaises(ValueError):
                    parts.check_coverage(books, wrong, observed)
            with self.assertRaises(ValueError):
                parts.check_coverage(books, i, {})

    def test_crossed_or_changed_books(self):
        record = self.pack()
        with self.assertRaises(ValueError):
            self.bind(record, self.pages[::-1])
        with self.assertRaises(ValueError):
            self.bind(record, self.pages, 2)
        self.path.with_name(parts.part_name(0)).write_bytes(self.books[1].read_bytes())
        with self.assertRaises(ValueError):
            self.bind(record, self.pages)

    def test_duplicate_page(self):
        self.books[1] = self.books[0]
        with self.assertRaisesRegex(ValueError, 'Duplicate'):
            self.pack()

    def test_unobserved_runs_preserve_all_book_boundaries(self):
        self.assertEqual(parts.shard_limits(0, 29, 2, {4, 6, 24}, 8),
                         {0: 4, 4: 2, 6: 2, 8: 8, 16: 8, 24: 2, 26: 3})
        self.assertEqual(parts.shard_limits(6, 11, 2, {8}, 2), {6: 2, 8: 2, 10: 1})
        for interval in (1, 2, 32):
            for end in range(1, 260):
                books = set(range(0, end, 3 * interval))
                plan = parts.shard_limits(0, end, interval, books, 4 * interval)
                self.assertEqual(list(plan), [0] + [a + b for a, b in list(plan.items())[:-1]])
                self.assertEqual(sum(plan.values()), end)
                for start in books:
                    self.assertEqual(plan[start], min(interval, end - start))

    def test_unobserved_interval_is_pinned(self):
        record = parts.pack(self.books, 1, FIXTURE / 'namespace-registry.tsv',
                            FIXTURE / 'figure-siteinfo.raw.json', self.path.parent, unobserved_shard_pages=4)
        books = self.bind(record, self.pages)
        index = builder.inspect_page_index(self.index, shard_pages=1)
        args = (self.path, record['output_sha256'], 1, (self.index, index), *self.selection)
        self.assertEqual(parts.bind_plan(*args), (books, 4))
        source = primary.decode(self.path.read_bytes())
        for size in (0, True, 1, 100001, 3.5):
            with self.assertRaisesRegex(ValueError, 'unobserved'):
                parts.replay(self.path.parent, dict(source, unobserved_shard_pages=size))
        with self.assertRaisesRegex(ValueError, 'unobserved'):
            parts.replay(self.path.parent, dict(source, shard_pages=2, unobserved_shard_pages=3))
        self.path.write_bytes(primary.encoded(dict(source, unobserved_shard_pages=8)))
        with self.assertRaises(ValueError):
            parts.bind_plan(*args)

    def test_aggregate_page_bound(self):
        from unittest.mock import patch
        self.pack()
        source = primary.decode(self.path.read_bytes())
        base = primary.decode(self.books[0].read_bytes())

        def book(start, count):
            return dict(base, pages=[dict(self.pages[0], page_id=i, title=str(i)) for i in range(start, start + count)])

        first = [book(1, 256), book(257, 256)]
        with patch.object(primary, 'validate_document', side_effect=first):
            parts.replay(self.path.parent, source)
        (self.path.parent / parts.part_name(2)).write_bytes(self.books[0].read_bytes())
        source['books'].append(dict(source['books'][0], start=2))
        with patch.object(primary, 'validate_document', side_effect=first + [book(513, 1)]):
            with self.assertRaisesRegex(ValueError, 'excessive'):
                parts.replay(self.path.parent, source)
