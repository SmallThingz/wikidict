"""Private compressed fixtures for multipart schema-affecting boundaries."""
import bz2
import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from compression import zstd

import build_wiktionaries as build
import index_original_dump as original
from page_index_audit import FramePageMarkers, check_source_repack
from xml_frame_boundaries import RootTagBoundary


ROOT11 = b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
ROOT10 = b'<mediawiki version="0.10">'
CLOSE = b'</mediawiki>'
COMMENT = b"<!-- <mediawiki x=' -->"
PI = b"<?note <mediawiki bad=' ?>"
CDATA = ROOT10 + b"<siteinfo><![CDATA[ <mediawiki bad=' ]]></siteinfo>" + CLOSE


def page(number):
    return (f'<page><title>P{number}</title><ns>0</ns><id>{number}</id>'
            f'<revision><id>{number}</id><timestamp>2026-10-01T00:00:00Z</timestamp>'
            '<model>wikitext</model><format>text/x-wiki</format>'
            '<text bytes="3" xml:space="preserve">é&amp;</text></revision></page>').encode()


class RepackRootBoundaries(unittest.TestCase):
    def test_pending_root_grammar(self):
        cases = [ROOT11, CLOSE, b'<mediawiki data="a>b" other=\'x>y\' />']
        for tag in cases:
            for n in range(1, len(tag)):
                with self.subTest(prefix=tag[:n]):
                    self.assertTrue(build.XmlFrames._has_partial_root_tag(bytearray(b'prefix' + tag[:n])))
            self.assertFalse(build.XmlFrames._has_partial_root_tag(bytearray(tag)))
        for suffix in (b'<mediawikiExtra', b'<mediawiki:other', b'<mediawiki-foo',
                       b'</mediawiki >', b'</mediawikiExtra', b'&lt;mediawiki',
                       b'<mediawiki\x00', b'<mediawiki\xff'):
            with self.subTest(suffix=suffix):
                self.assertFalse(build.XmlFrames._has_partial_root_tag(bytearray(suffix)))
        for boundary in (b' ', b'/', b'\t', b'\n', b'\v', b'\f', b'\r'):
            self.assertTrue(build.XmlFrames._has_partial_root_tag(bytearray(b'<mediawiki' + boundary)))

    def test_decoder_chunks_are_not_writer_boundaries(self):
        for tag in (ROOT11, CLOSE, b"""<mediawiki quoted="a>b" more='x>y'>"""):
            for split in range(1, len(tag)):
                for cross in (False, True):
                    scanner = RootTagBoundary()
                    accepted = all(scanner.feed(bytes([char]), split if cross and i >= split else 0)
                                   for i, char in enumerate(tag))
                    self.assertEqual(accepted, not cross, (tag, split))
        scanner = RootTagBoundary()
        self.assertTrue(scanner.feed(b'<mediawiki field="'))
        for i in range(100):
            self.assertTrue(scanner.feed(b'>' * 4096))
            self.assertFalse(scanner.tail)
        self.assertFalse(scanner.feed(b'">', scanner.at))

    def test_ordered_page_markers_across_decoder_chunks(self):
        for body, valid in [(b'<page>a</page><page>b</page>', True),
                            (b'</page><page></page><page>', False),
                            (b'<page><page></page></page>', False)]:
            for n in range(1, 10):
                markers = FramePageMarkers()
                for i in range(0, len(body), n):
                    markers.feed(body[i:i+n])
                if valid:
                    self.assertEqual(markers.finish(0), 2)
                else:
                    with self.assertRaisesRegex(ValueError, 'out-of-order'):
                        markers.finish(0)

    def test_delimited_regions_across_decoder_chunks(self):
        second = page(1).replace(b'P1', b"Mary's hat") + CLOSE
        for prefix in (COMMENT, PI, CDATA):
            for split in (7, len(ROOT11)):
                first = prefix + ROOT11[:split]
                last = ROOT11[split:] + second
                for width in range(1, len(prefix) + 1):
                    with self.subTest(prefix=prefix, split=split, width=width):
                        scanner = RootTagBoundary()
                        self.assertTrue(all(scanner.feed(first[i:i+width])
                                            for i in range(0, len(first), width)))
                        self.assertEqual(scanner.pending, split != len(ROOT11))
                        self.assertEqual(all(scanner.feed(last[i:i+width], len(first))
                                             for i in range(0, len(last), width)),
                                         split == len(ROOT11))

    def test_ordinary_region_delimiters_are_not_root_splits(self):
        for opening, closing in ((b'<!--', b'-->'), (b'<?', b'?>'), (b'<![CDATA[', b']]>')):
            raw = opening + b"Mary's hat and ordinary > text" + closing + b'<metadata/>'
            for split in range(1, len(raw)):
                with self.subTest(opening=opening, split=split):
                    scanner = RootTagBoundary()
                    self.assertTrue(scanner.feed(raw[:split]))
                    self.assertTrue(scanner.feed(raw[split:], split))
                    self.assertFalse(scanner.pending)

    def test_reuse_checks_physical_roots_against_joined_source(self):
        # Two ordinary physical members; count, ordinals, hashes and joined
        # XML all match. Only a split in a *real* root tag must fail.
        suffix = page(1) + CLOSE
        for first, second, invalid in [
                (ROOT11[:7], ROOT11[7:] + suffix, True),
                (ROOT11[:26], ROOT11[26:] + suffix, True),
                (COMMENT + ROOT11[:7], ROOT11[7:] + suffix, True),
                (PI + ROOT11[:7], ROOT11[7:] + suffix, True),
                (CDATA + ROOT11[:7], ROOT11[7:] + suffix, True),
                (ROOT11 + page(1) + CLOSE[:9], CLOSE[9:], True),
                (ROOT11 + b'<media', b'meta/>' + suffix, False),
                (COMMENT + ROOT11, suffix, False),
                (COMMENT + ROOT11, suffix.replace(b'P1', b"Mary's hat"), False),
                (PI + ROOT11, suffix.replace(b'P1', b"Mary's hat"), False),
                (CDATA + ROOT11, suffix.replace(b'P1', b"Mary's hat"), False),
                (ROOT11, suffix, False)]:
            with self.subTest(first=first), TemporaryDirectory() as tmp:
                root = Path(tmp)
                dump, index = root / 'pages.xml.zst', root / 'pages-index.txt.bz2'
                a, b = zstd.compress(first), zstd.compress(second)
                dump.write_bytes(a + b)
                index.write_bytes(bz2.compress(f'0:1:member0\n{len(a)}:2:member1\n'.encode()))
                raw = first + second
                census = dict(pages=1, decoded_xml_sha256=hashlib.sha256(raw).hexdigest())
                record = dict(source_pages=1, dump_sha256=build.sha256_file(dump), index_sha256=build.sha256_file(index))
                if invalid:
                    with self.assertRaisesRegex(ValueError, 'splits an XML root tag'):
                        check_source_repack(dump, index, record, census, len(raw), 1)
                else:
                    check_source_repack(dump, index, record, census, len(raw), 1)

    @staticmethod
    def archives(root, parts):
        wiki, date = 'testwiktionary', '20261001'
        folder = root / wiki / date
        folder.mkdir(parents=True)
        items = []
        for ordinal, raw in enumerate(parts, 1):
            name = f'{wiki}-{date}-pages-meta-current1.xml-p{ordinal}p{ordinal}.bz2'
            packed = bz2.compress(raw)
            (folder / name).write_bytes(packed)
            items.append(dict(wiki=wiki, date=date, name=name, size=len(packed),
                              sha1=hashlib.sha1(packed).hexdigest()))
        return items

    @staticmethod
    def frames(root, items, name):
        scratch = root / name
        scratch.mkdir()
        metadata = {}
        with patch.object(build, 'STAGE_TARGET_BYTES', 1):
            dump = build.stage_seekable_dump(items, root, scratch, metadata, workers=1)
        packed = dump.read_bytes()
        offsets = [int(row.partition(b':')[0]) for row in bz2.decompress(
            (scratch / 'pages-index.txt.bz2').read_bytes()).splitlines()] + [len(packed)]
        frames = [zstd.decompress(packed[a:b]) for a, b in zip(offsets, offsets[1:])]
        return frames, metadata['source_pages']

    def test_split_root_retries_staging_but_preserves_single_pass_raw_census(self):
        p1, p2 = page(1), page(2)
        for tag, parts, old_frames in (
            (ROOT11, [ROOT11[:24], ROOT11[24:] + p1 + CLOSE + ROOT10 + p2 + CLOSE],
             [ROOT11[:24], ROOT11[24:] + p1, CLOSE + ROOT10 + p2, CLOSE]),
            (CLOSE, [ROOT11 + p1 + CLOSE[:6], CLOSE[6:] + ROOT10 + p2 + CLOSE],
             [ROOT11 + p1, CLOSE[:6], CLOSE[6:] + ROOT10 + p2, CLOSE]),
        ):
            with self.subTest(tag=tag), TemporaryDirectory() as temporary:
                root = Path(temporary)
                items = self.archives(root, parts)
                with patch.object(build.XmlFrames, '_has_partial_root_tag', return_value=False):
                    old, old_pages = self.frames(root, items, 'old')
                new, pages = self.frames(root, items, 'new')
                self.assertEqual(b''.join(old), b''.join(parts))
                self.assertEqual(b''.join(new), b''.join(parts))
                self.assertEqual(old, old_frames)
                self.assertEqual(new, [ROOT11 + p1, CLOSE + ROOT10 + p2, CLOSE])
                self.assertEqual((old_pages, pages), (2, 2))
                with patch.object(original, '_index_part', wraps=original._index_part) as scan:
                    census = original.index_parts(items, root, workers=1, count_pages=True)
                self.assertEqual(census['source_pages'], 2)
                self.assertEqual(census['xml_bytes'], sum(map(len, parts)))
                self.assertEqual([call.args[0].name for call in scan.call_args_list],
                                 [items[0]['name'], items[1]['name']])

    def test_delimited_regions_do_not_allow_a_split_root_in_fresh_frames(self):
        p1 = page(1)
        for prefix in (COMMENT, PI, CDATA):
            for split in (7, len(ROOT11)):
                with self.subTest(prefix=prefix, split=split), TemporaryDirectory() as temporary:
                    root = Path(temporary)
                    items = self.archives(root, [prefix + ROOT11[:split], ROOT11[split:] + p1 + CLOSE])
                    expected = ([prefix + ROOT11, p1, CLOSE] if split == len(ROOT11)
                                else [prefix + ROOT11 + p1, CLOSE])
                    self.assertEqual(self.frames(root, items, 'fresh'), (expected, 1))

    def test_intact_comment_and_root_do_not_hold_the_next_frame(self):
        first = COMMENT + ROOT11
        second = page(1).replace(b'P1', b"Mary's hat") + CLOSE
        for width in range(1, len(first) + 1):
            scanner = RootTagBoundary()
            for start, frame in ((0, first), (len(first), second)):
                for i in range(0, len(frame), width):
                    self.assertTrue(scanner.feed(frame[i:i+width], start), width)
            self.assertFalse(scanner.pending)
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            items = self.archives(root, [first, second])
            self.assertEqual(self.frames(root, items, 'fresh'),
                             ([first, second[:-len(CLOSE)], CLOSE], 1))

    def test_intact_envelope_only_frames_keep_part_layout(self):
        parts = [ROOT11, page(1), CLOSE, ROOT10, page(2), CLOSE]
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            items = self.archives(root, parts)
            with patch.object(build, '_stage_seekable_dump_serial', wraps=build._stage_seekable_dump_serial) as serial:
                self.assertEqual(self.frames(root, items, 'intact'), (parts, 2))
            serial.assert_not_called()
            with patch.object(original, '_index_part', wraps=original._index_part) as scan:
                self.assertEqual(original.index_parts(items, root, workers=1, count_pages=True)['source_pages'], 2)
            self.assertEqual(scan.call_count, len(parts))


if __name__ == '__main__':
    unittest.main()
