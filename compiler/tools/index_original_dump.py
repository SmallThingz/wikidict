"""Locate and verify independently decodable blocks in original Wikimedia XML parts."""
import bz2
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
import hashlib
import json
import os
import re
import tempfile
from pathlib import Path

from edition_publication import reviewed_archive_census, selected_page_ranges


BLOCK = 0x314159265359
END = 0x177245385090
CHUNK = 256 * 1024
MAX_PACKED_BLOCK = 4 * 1024 * 1024
MAX_RAW_BLOCK = 64 * 1024 * 1024


class AmbiguousBlockBoundary(ValueError):
    """A speculative block range needs the ordinary sequential boundary search."""


def _bits(data, start, length):
    end = start + length
    if start < 0 or length <= 0 or end > len(data) * 8:
        raise ValueError('Truncated bzip2 field')
    word = int.from_bytes(data[start // 8:(end + 7) // 8], 'big')
    return (word >> (-end % 8)) & ((1 << length) - 1)


# A non-byte-aligned marker contains five complete bytes. Native byte search
# finds those first, then the remaining eight bits distinguish actual markers.
def _needles():
    for marker in (BLOCK, END):
        yield marker, 0, marker.to_bytes(6, 'big')
        for shift in range(1, 8):
            yield marker, shift, (marker << (8 - shift)).to_bytes(7, 'big')[1:6]


NEEDLES = tuple(_needles())


def _markers(data, start):
    hits = []
    for marker, shift, needle in NEEDLES:
        at = start // 8
        while (at := data.find(needle, at)) >= 0:
            bit = (at - bool(shift)) * 8 + shift
            if bit >= start and bit + 48 <= len(data) * 8 and _bits(data, bit, 48) == marker:
                hits.append(bit)
            at += 1
    return sorted(hits)


def decode_block(packed, first_bit, length, level):
    """Rebuild only the bzip2 framing. libbz2 verifies the original block CRC."""
    if not 1 <= level <= 9 or not 80 <= length <= MAX_PACKED_BLOCK * 8 or _bits(packed, first_bit, 48) != BLOCK:
        raise ValueError('Invalid bzip2 block range')
    payload = _bits(packed, first_bit, length)
    crc = (payload >> (length - 80)) & 0xffffffff
    padding = -(length + 80) % 8
    bits = ((payload << 80) | (END << 32) | crc) << padding
    member = b'BZh' + bytes([ord('0') + level]) + bits.to_bytes((length + 80 + padding) // 8, 'big')
    decoder = bz2.BZ2Decompressor()
    raw = decoder.decompress(member, max_length=MAX_RAW_BLOCK + 1)
    if len(raw) > MAX_RAW_BLOCK or not decoder.eof or decoder.unused_data:
        raise ValueError('Invalid bzip2 block length or trailer')
    return raw


class _ArchiveWindow:
    def __init__(self, file):
        self.file = file
        self.data = bytearray()
        self.base = 0
        self.sha1 = hashlib.sha1()
        self.eof = False
        # Consuming a block slides the window; absolute offsets keep the remaining hits valid.
        self.marker_offsets = deque()
        self.next_marker_bit = 0

    def fill(self, minimum):
        while len(self.data) < minimum and not self.eof:
            chunk = self.file.read(CHUNK)
            if not chunk:
                self.eof = True
                break
            self.sha1.update(chunk)
            self.data.extend(chunk)
        return len(self.data) >= minimum

    def consume(self, count):
        del self.data[:count]
        self.base += count

    def next_block(self, bit, level, pool):
        first_end = bit + 80
        base_bit = self.base * 8
        while True:
            start = max(first_end, self.next_marker_bit - base_bit)
            window_bits = len(self.data) * 8
            if start + 48 <= window_bits:
                self.marker_offsets.extend(base_bit + at for at in _markers(self.data, start))
                # Markers crossing the end of this read need their first 47 bits on the next scan.
                self.next_marker_bit = base_bit + window_bits - 47
            while self.marker_offsets:
                end = self.marker_offsets.popleft() - base_bit
                if end < first_end:
                    continue
                if pool is not None:
                    packed = bytes(memoryview(self.data)[:(end + 7) // 8])
                    return end, pool.submit(decode_block, packed, bit, end - bit, level)
                try:
                    raw = decode_block(self.data, bit, end - bit, level)
                except (OSError, ValueError):
                    # A marker pattern can occur inside compressed data. Only a
                    # complete independently decoded block establishes a boundary.
                    continue
                return end, raw
            if self.eof or len(self.data) > MAX_PACKED_BLOCK + 7:
                raise ValueError('No valid end for bzip2 block')
            self.fill(len(self.data) + 1)


def _stamp(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def index_part(path, expected_size, expected_sha1, *, consume_xml=None):
    return _index_part(path, expected_size, expected_sha1, consume_xml, 1)


def _index_part(path, expected_size, expected_sha1, consume_xml, workers):
    with path.open('rb') as source:
        before = _stamp(os.fstat(source.fileno()))
        part = _scan_part(source, path.name, expected_size, expected_sha1, consume_xml, workers)
        if before != _stamp(os.fstat(source.fileno())) or before != _stamp(path.stat()):
            raise ValueError(f'Original archive changed during indexing: {path.name}')
        return part


def index_stream(source, name, expected_size, expected_sha1, *, consume_xml=None):
    """Inspect one original compressed member in place, including inside a bundle.

    Coordinates are relative to the first byte of this member. The caller
    supplies an independently bound length and digest and owns the stream.
    This does not create a directory of input files for a Writer.
    """
    return _scan_part(source, name, expected_size, expected_sha1, consume_xml, 1)


def _scan_part(source, name, expected_size, expected_sha1, consume_xml, workers):
    blocks = []
    pending = deque()
    xml_bytes = 0

    def consume(position, length, level, raw):
        nonlocal xml_bytes
        blocks.append([position, length, len(raw), level])
        xml_bytes += len(raw)
        if consume_xml is not None:
            consume_xml(raw)

    def drain_one():
        position, length, level, future = pending.popleft()
        try:
            raw = future.result()
        except (OSError, ValueError) as exc:
            raise AmbiguousBlockBoundary('Candidate block did not decode') from exc
        consume(position, length, level, raw)

    with (ThreadPoolExecutor(workers) if workers > 1 else nullcontext()) as pool:
        window = _ArchiveWindow(source)
        while window.fill(1):
            if not window.fill(4) or window.data[:3] != b'BZh' or not ord('1') <= window.data[3] <= ord('9'):
                raise ValueError(f'Invalid bzip2 stream header: {name}')
            level = window.data[3] - ord('0')
            window.consume(4)
            bit = combined_crc = 0
            while True:
                window.fill((bit + 80 + 7) // 8)
                marker = _bits(window.data, bit, 48)
                crc = _bits(window.data, bit + 48, 32)
                if marker == END:
                    # Validate speculative boundaries before trusting a new stream.
                    while pending:
                        drain_one()
                    if crc != combined_crc:
                        raise ValueError(f'Original bzip2 stream CRC differs: {name}')
                    window.consume((bit + 80 + 7) // 8)
                    break
                if marker != BLOCK:
                    while pending:
                        drain_one()
                    raise ValueError(f'Expected a bzip2 block: {name}')
                end, result = window.next_block(bit, level, pool)
                position = window.base * 8 + bit
                if pool is None:
                    consume(position, end - bit, level, result)
                else:
                    pending.append((position, end - bit, level, result))
                    if len(pending) >= workers:
                        drain_one()
                combined_crc = (((combined_crc << 1) & 0xffffffff) | (combined_crc >> 31)) ^ crc
                window.consume(end // 8)
                bit = end % 8
        if window.base == 0 or window.base != expected_size or window.sha1.hexdigest() != expected_sha1:
            raise ValueError(f'Original dump size or SHA-1 differs: {name}')
    return dict(name=name, size=expected_size, sha1=expected_sha1, xml_bytes=xml_bytes, blocks=blocks)


def ordered_parts(items):
    if not items:
        raise ValueError('Expected dated XML parts')
    items = sorted(items, key=lambda item: item['name'])
    if len({(item['wiki'], item['date']) for item in items}) != 1 or len({item['name'] for item in items}) != len(items):
        raise ValueError('Expected distinct parts from a single edition and date')
    for item in items:
        for key in ('wiki', 'date', 'name'):
            value = item[key]
            if not value or value in ('.', '..') or Path(value).name != value:
                raise ValueError('Expected a single path component')
    selected_page_ranges(item['name'] for item in items)
    return items


def page_range_order(items):
    """Order ranged Wikimedia parts by their first page ID; keep other inputs in manifest-name order."""
    ranges = []
    for item in items:
        match = re.search(r'-pages-meta-current\d*\.xml-p(\d+)p(\d+)\.bz2\Z', item['name'])
        if not match:
            return items
        ranges.append((int(match[1]), int(match[2])))
    return [item for _, item in sorted(zip(ranges, items), key=lambda row: row[0])]


def matches_archive_parts(items, parts, *, fresh, part_order=None):
    if not isinstance(parts, list) or any(not isinstance(p, dict) or type(p.get('size')) is not int for p in parts):
        return False
    manifest = ordered_parts(items)
    def identities(rows):
        return [(r.get('name'), r.get('size'), r.get('sha1')) for r in rows]
    actual = identities(parts)
    if part_order is not None:
        from build_wiktionaries import stage_part_items
        return actual == identities(stage_part_items(manifest,part_order))
    # Existing descriptors pin their exact coordinates. Historical frame bridges
    # reproduce the old filename order; only fresh indexes can use page ranges.
    return actual == identities(manifest) or (fresh and actual == identities(page_range_order(manifest)))


def frame_sizes_digest(bridge, xml_bytes):
    """Hash the ordered u64 lengths, after proving the starts are their prefix sums."""
    from build_wiktionaries import STAGE_MAX_MEMBER_BYTES

    rows = bridge.get('frames')
    if not isinstance(rows, list) or not rows or type(xml_bytes) is not int:
        raise ValueError('Missing virtual frame map or XML size')
    end = 0
    digest = hashlib.sha256()
    for row in rows:
        if (not isinstance(row, list) or len(row) != 2 or type(row[0]) is not int or row[0] != end or
                type(row[1]) is not int or not 0 <= row[1] <= STAGE_MAX_MEMBER_BYTES):
            raise ValueError('Invalid virtual frame coordinates')
        digest.update(row[1].to_bytes(8, 'big'))
        end += row[1]
    if end != xml_bytes:
        raise ValueError('Virtual frames do not cover the original XML')
    return digest.hexdigest()


def check_reviewed_archive_coordinates(items, directory, source_pages, *, stage=None):
    """Bind physical rows to the source, and virtual rows to the selected repack."""
    census = reviewed_archive_census(items)
    bridge = directory.get('zstd_frame_bridge')
    if isinstance(bridge, dict):
        # Historical markers predate the length digest. Only apply a reviewed
        # map to the exact packed stream: another valid recipe can split it differently.
        known = (census or {}).get('reviewed_zstd_stage')
        expected = []
        if known and known['dump_sha256'] == bridge.get('dump_sha256'):
            expected.append(known['frame_sizes_sha256'])
        if stage is not None and 'frame_sizes_sha256' in stage:
            expected.append(stage['frame_sizes_sha256'])
        if expected:
            measured = frame_sizes_digest(bridge, directory.get('xml_bytes'))
            if any(pin != measured for pin in expected):
                raise ValueError('Virtual frame coordinates differ from the selected Zstandard stage')
    if census is None:
        return
    part, = directory['parts']  # caller matched the selected parts in order
    size = census['original_text_ranges']['xml_bytes']
    if (type(source_pages) is not int or source_pages != census['pages'] or
            any(type(n) is not int or n != size for n in (part.get('xml_bytes'), directory.get('xml_bytes')))):
        raise ValueError('Original block directory totals differ from reviewed XML')
    # Same encoding as the block index producer; integer vs float, row order
    # and physical bit offsets are all significant. Exclude unrelated metadata.
    rows = json.dumps(part.get('blocks'), separators=(',', ':')).encode('ascii')
    if hashlib.sha256(rows).hexdigest() != census['original_bzip2_blocks_sha256']:
        raise ValueError('Original block coordinates differ from reviewed XML')


def index_parts(items, downloads, workers=1, *, count_pages=False):
    """Return a sidecar only after every selected compressed input authenticates."""
    from build_wiktionaries import SplitXmlPage, STAGE_MAX_MEMBER_BYTES, STAGE_TARGET_BYTES, XmlFrames

    if type(workers) is not int or workers < 1:
        raise ValueError('Expected a positive worker count')
    items = page_range_order(ordered_parts(items))
    slots = min(workers, len(os.sched_getaffinity(0)), 4)

    def scan(item, block_workers, framer):
        def observe(raw):
            # Count with ordinary XML boundaries without materializing discarded batches.
            for _ in framer.feed(raw):
                pass
        path = downloads / item['wiki'] / item['date'] / item['name']
        return _index_part(path, item['size'], item['sha1'], observe if framer is not None else None, block_workers)

    def independent(item, block_workers=None):
        if block_workers is None:
            block_workers = slots if len(items) == 1 else 1
        framer = XmlFrames(STAGE_TARGET_BYTES, STAGE_MAX_MEMBER_BYTES, item['name'],
                           part_boundary=len(items) > 1, materialize=False) if count_pages else None
        try:
            part = scan(item, block_workers, framer)
        except AmbiguousBlockBoundary:
            return independent(item, 1)  # Discard any XML counted before the false boundary.
        if framer is not None:
            for _ in framer.finish():
                pass
        return part, framer.pages if framer is not None else 0

    try:
        if len(items) > 1 and slots > 1:
            with ThreadPoolExecutor(max_workers=min(slots, len(items))) as pool:
                records = list(pool.map(independent, items))
        else:
            records = list(map(independent, items))
        parts = [part for part, _ in records]
        pages = sum(count for _, count in records)
    except SplitXmlPage:
        # One XML page can span physical parts. Retain only its unfinished bytes.
        framer = XmlFrames(STAGE_TARGET_BYTES, STAGE_MAX_MEMBER_BYTES, items[0]['name'], materialize=False)
        parts = []
        for item in items:
            framer.source = item['name']
            parts.append(scan(item, 1, framer))
        for _ in framer.finish():
            pass
        pages = framer.pages
    directory = dict(format='wikidict-bzip2-blocks-v1', xml_bytes=sum(part['xml_bytes'] for part in parts), parts=parts)
    if count_pages:
        directory['source_pages'] = pages
    return directory


def verified_frame_bridge(items, downloads, stage, page_index, *, workers=1, split_parts=True):
    from build_wiktionaries import (DUMP_STAGING_VERSION, STAGE_MAX_MEMBER_BYTES, STAGE_TARGET_BYTES,
                                    XmlFrames, consume_ordered_part_frames, dump_input_fingerprint, stage_part_items, stage_part_order)
    from compression import zstd

    if (stage.get('version') != DUMP_STAGING_VERSION or stage.get('dump_codec') != 'zstd'
            or stage.get('dump_stream_kind') != 'multistream-zstd'):
        raise ValueError('Unsupported historical staging recipe')
    if (type(page_index.get('bytes')) is not int or page_index['bytes'] <= 0
            or not re.fullmatch('[0-9a-f]{64}', page_index.get('sha256', ''))):
        raise ValueError('Expected a bound logical page-index identity')
    order=stage_part_order(stage)
    items = stage_part_items(ordered_parts(items),order)
    if stage.get('input_sha256') != dump_input_fingerprint(items,part_order=order):
        raise ValueError('Staging record belongs to a different set of original XML inputs')
    frames, parts = [], []
    xml_size = packed_size = index_size = pages = 0
    dump_hash, index_hash = hashlib.sha256(), hashlib.sha256()
    offset_encoder = bz2.BZ2Compressor(1)

    def store(frame):
        nonlocal xml_size, packed_size, index_size
        size = zstd.get_frame_info(frame).decompressed_size
        ordinal = len(frames)
        offsets = offset_encoder.compress(f'{packed_size}:{ordinal + 1}:member{ordinal}\n'.encode())
        index_hash.update(offsets)
        index_size += len(offsets)
        dump_hash.update(frame)
        packed_size += len(frame)
        frames.append([xml_size, size])
        xml_size += size

    per_part = split_parts and len(items) > 1
    framer = XmlFrames(STAGE_TARGET_BYTES, STAGE_MAX_MEMBER_BYTES, items[0]['name'], part_boundary=per_part)

    def read_part(item, state, consume):
        def observe(raw):
            for batch in state.feed(raw):
                consume(zstd.compress(batch, level=1))
        path = downloads / item['wiki'] / item['date'] / item['name']
        slots = min(workers, len(os.sched_getaffinity(0)), 4) if len(items) == 1 else 1
        return _index_part(path, item['size'], item['sha1'], observe, slots)

    def finish(state, consume):
        for batch in state.finish():
            consume(zstd.compress(batch, level=1))

    def produce(item, consume):
        state = XmlFrames(STAGE_TARGET_BYTES, STAGE_MAX_MEMBER_BYTES, item['name'], part_boundary=True)
        part = read_part(item, state, consume)
        finish(state, consume)
        return part, state.pages

    if per_part:
        # Only compressed frames cross threads. An unusually large single page
        # may occupy a queue alone, so it cannot wait forever for more space.
        slots = min(workers, len(items), len(os.sched_getaffinity(0)), 4)
        records = consume_ordered_part_frames(items, slots, produce, store, queue_bytes=8 * 1024 * 1024)
        parts = [part for part, _ in records]
        pages = sum(count for _, count in records)
    else:
        try:
            for item in items:
                framer.source = item['name']
                parts.append(read_part(item, framer, store))
        except AmbiguousBlockBoundary:
            # No bytes have been published. Recreate all frames, counters and
            # hashes so a partially consumed parallel prefix is never repeated.
            return verified_frame_bridge(items, downloads, stage, page_index, workers=1, split_parts=False)
        finish(framer, store)
        pages = framer.pages
    if not frames:
        store(zstd.compress(b'', level=1))
    offsets = offset_encoder.flush()
    index_hash.update(offsets)
    index_size += len(offsets)
    for key, actual in [('dump_size', packed_size), ('dump_sha256', dump_hash.hexdigest()),
                        ('index_size', index_size), ('index_sha256', index_hash.hexdigest()),
                        ('source_pages', pages)]:
        if stage.get(key) != actual:
            raise ValueError(f'Original input does not reproduce staged {key}')
    if sum(p['xml_bytes'] for p in parts) != xml_size:
        raise ValueError('Virtual frames do not cover the full original XML')
    bridge = dict(frames=frames, dump_bytes=packed_size, dump_sha256=dump_hash.hexdigest(),
                  offset_index_bytes=index_size, offset_index_sha256=index_hash.hexdigest(),
                  page_index_bytes=page_index['bytes'], page_index_sha256=page_index['sha256'])
    if 'frame_sizes_sha256' in stage and frame_sizes_digest(bridge, xml_size) != stage['frame_sizes_sha256']:
        raise ValueError('Original input does not reproduce staged frame_sizes_sha256')
    return dict(format='wikidict-bzip2-blocks-v1', xml_bytes=xml_size, parts=parts, zstd_frame_bridge=bridge)


def write_directory(items, downloads, output, workers=1, *, stage=None, page_index=None, count_pages=False):
    """Install one authenticated directory without replacing an earlier selection."""
    if os.path.lexists(output):
        raise FileExistsError(output)
    if type(workers) is not int or workers <= 0:
        raise ValueError('Expected a positive worker count')
    items = ordered_parts(items)
    paths = [downloads / item['wiki'] / item['date'] / item['name'] for item in items]
    before = [_stamp(path.stat()) for path in paths]
    if (stage is None) != (page_index is None):
        raise ValueError('The retained staging and page index identities must be provided together')
    if stage is None:
        result = index_parts(items, downloads, workers, count_pages=count_pages)
    else:
        from build_wiktionaries import SplitXmlPage
        try:
            result = verified_frame_bridge(items, downloads, stage, page_index, workers=workers)
        except SplitXmlPage:
            # Ordinary staging carries a partial page across archive parts.
            result = verified_frame_bridge(items, downloads, stage, page_index, split_parts=False)
    with tempfile.NamedTemporaryFile(mode='w', encoding='utf8', dir=output.parent) as temporary:
        json.dump(result, temporary, separators=(',', ':'))
        temporary.write('\n')
        temporary.flush()
        os.fsync(temporary.fileno())
        if before != [_stamp(path.stat()) for path in paths]:
            raise ValueError('Original archive selection changed during indexing')
        os.link(temporary.name, output)
    return result


def read_bound_json(path, expected_sha256):
    if not isinstance(expected_sha256, str) or not re.fullmatch('[0-9a-f]{64}', expected_sha256):
        raise ValueError('Expected a SHA-256 digest')
    path = path.absolute()
    if path.resolve(strict=True) != path or not path.is_file():
        raise ValueError(f'Expected a regular input file: {path}')
    with path.open('rb') as stream:
        stamp = _stamp(os.fstat(stream.fileno()))
        if not 0 < stamp[2] <= 64 * 1024 * 1024:
            raise ValueError(f'Unexpected metadata size: {path}')
        raw = stream.read(stamp[2] + 1)
        if (_stamp(os.fstat(stream.fileno())) != stamp or _stamp(path.stat()) != stamp
                or len(raw) != stamp[2] or hashlib.sha256(raw).hexdigest() != expected_sha256):
            raise ValueError(f'Metadata identity changed: {path}')
    return json.loads(raw), stamp


def prepare_build_input(root, output, block_sha256, items, downloads, stage=None, page_index=None):
    """Select an authenticated fresh or historically bridged archive directory."""
    from build_wiktionaries import dump_input_fingerprint,stage_part_order

    blocks, stamp = read_bound_json(output, block_sha256)
    items = ordered_parts(items)
    directory = (downloads / items[0]['wiki'] / items[0]['date']).resolve(strict=True)
    parts = [(item['name'], item['size'], item['sha1']) for item in items]
    if (blocks.get('format') != 'wikidict-bzip2-blocks-v1'
            or not matches_archive_parts(items, blocks.get('parts'), fresh=stage is None,part_order=stage_part_order(stage) if stage is not None else None)
            or any(not (directory / name).is_file() or (directory / name).stat().st_size != size
                   for name, size, _ in parts)):
        raise ValueError('Block directory differs from the official archive inventory')
    if (stage is None) != (page_index is None):
        raise ValueError('Select both the retained stage and its page index, or neither')
    marker = dict(input_sha256=dump_input_fingerprint(items), source_directory=str(directory),
                  block_directory=dict(path=str(output.absolute()), bytes=stamp[2], sha256=block_sha256))
    if stage is not None and stage_part_order(stage) is not None:
        marker['part_order']=stage_part_order(stage)
    if stage is None:
        pages = blocks.get('source_pages')
        if 'zstd_frame_bridge' in blocks or type(pages) is not int or pages < 0:
            raise ValueError('Fresh builds require a counted original XML block directory')
        marker.update(version='wikidict-original-bzip2-fresh-input-v1', source_pages=pages)
    else:
        marker = bridged_build_marker(marker, blocks.get('zstd_frame_bridge'), stage, page_index, items=items)
    check_reviewed_archive_coordinates(items, blocks, marker['source_pages'], stage=marker)
    root.mkdir(mode=0o700)
    try:
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf8', dir=root) as temporary:
            json.dump(marker, temporary, separators=(',', ':'))
            temporary.write('\n')
            temporary.flush()
            os.fsync(temporary.fileno())
            if _stamp(output.stat()) != stamp:
                raise ValueError('Block directory changed before selection')
            os.link(temporary.name, root / '.complete.json')
    except BaseException:
        # Never retire a file that a different writer placed in this directory.
        if not any(root.iterdir()):
            root.rmdir()
        raise
    return marker


def bridged_build_marker(base, bridge, stage, page_index, *, items=None):
    from build_wiktionaries import DUMP_STAGING_VERSION,dump_input_fingerprint,stage_part_order

    order=stage_part_order(stage)
    if stage_part_order(base)!=order or (order is not None and items is None):
        raise ValueError('Original index and retained stage select different part order')
    expected_input=(dump_input_fingerprint(items,part_order=order) if items is not None
                    else base['input_sha256'])

    if (not isinstance(bridge, dict) or stage.get('version') != DUMP_STAGING_VERSION
            or stage.get('input_sha256') != expected_input
            or stage.get('dump_codec') != 'zstd' or stage.get('dump_stream_kind') != 'multistream-zstd'
            or type(stage.get('source_pages')) is not int or stage['source_pages'] < 0
            or type(page_index.get('bytes')) is not int or page_index['bytes'] <= 0
            or not isinstance(page_index.get('sha256'), str) or not re.fullmatch('[0-9a-f]{64}', page_index['sha256'])
            or type(bridge.get('page_index_bytes')) is not int
            or bridge.get('page_index_bytes') != page_index['bytes']
            or bridge.get('page_index_sha256') != page_index['sha256']):
        raise ValueError('Original index and retained stage select different inputs')
    marker = dict(version='wikidict-original-bzip2-input-v1', source_pages=stage['source_pages'], **base)
    if 'frame_sizes_sha256' in stage:
        marker['frame_sizes_sha256'] = stage['frame_sizes_sha256']
    for role, byte_key, hash_key in [('dump', 'dump_bytes', 'dump_sha256'), ('index', 'offset_index_bytes', 'offset_index_sha256')]:
        size, digest = bridge[byte_key], bridge[hash_key]
        if (type(size) is not int or size <= 0 or not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest)
                or (size, digest) != (stage.get(role + '_size'), stage.get(role + '_sha256'))):
            raise ValueError(f'Retained {role} differs from the authenticated frame bridge')
        marker[role + '_size'], marker[role + '_sha256'] = size, digest
    return marker


def main():
    import argparse
    from download_wiktionaries import load_input_manifest, select_manifest_files

    parser = argparse.ArgumentParser(description='Index original Wiktionary bzip2 blocks without staging a copy of the XML')
    parser.add_argument('--downloads', type=Path, required=True)
    parser.add_argument('--manifest', type=Path, required=True)
    parser.add_argument('--manifest-sha256', required=True)
    parser.add_argument('--edition', required=True, help='Edition name, e.g. enwiktionary')
    parser.add_argument('--output', type=Path, required=True, help='Block directory JSON file to create or select by digest')
    parser.add_argument('--workers', type=int, choices=range(1, 5), default=4,
                        help='Concurrent archive parts, or bzip2 blocks for a single part')
    parser.add_argument('--stage-receipt', type=Path, help='Reproduce a retained Zstandard stage and its stream index in memory')
    parser.add_argument('--page-index-size', type=int, help='Authenticated uncompressed size of the retained page-index.tsv')
    parser.add_argument('--page-index-sha256', help='Authenticated SHA-256 of the retained page-index.tsv')
    parser.add_argument('--build-input-root', type=Path, help='Select fresh original XML or a retained logical stage in a new build-input directory')
    parser.add_argument('--existing-blocks-sha256', help='Reuse the exact block directory at --output when preparing a build input')
    parser.add_argument('--stage-receipt-sha256', help='Authenticated stage receipt digest, required for reuse of an existing index')
    args = parser.parse_args()
    bridge = (args.stage_receipt, args.page_index_size, args.page_index_sha256)
    if any(value is not None for value in bridge) and any(value is None for value in bridge):
        parser.error('--stage-receipt, --page-index-size and --page-index-sha256 belong together')
    if args.build_input_root and os.path.lexists(args.build_input_root):
        parser.error('--build-input-root requires an unused destination')
    if args.existing_blocks_sha256 and (not args.build_input_root or (args.stage_receipt and not args.stage_receipt_sha256)):
        parser.error('Reusing a block directory requires --build-input-root and a digest for any retained stage receipt')
    if args.stage_receipt_sha256 and not args.stage_receipt:
        parser.error('--stage-receipt-sha256 requires --stage-receipt')
    downloads = args.downloads.absolute()
    manifest = load_input_manifest(args.manifest.absolute(), args.manifest_sha256, downloads)
    items = [row for row in select_manifest_files(manifest, [args.edition]) if '-pages-meta-current' in row['name']
             and re.search(r'\.xml(?:-p[0-9]+p[0-9]+)?\.bz2$', row['name'])]
    stage = (read_bound_json(args.stage_receipt, args.stage_receipt_sha256)[0] if args.stage_receipt_sha256
             else json.loads(args.stage_receipt.read_bytes()) if args.stage_receipt else None)
    page_index = dict(bytes=args.page_index_size, sha256=args.page_index_sha256) if args.stage_receipt else None
    if not args.existing_blocks_sha256:
        result = write_directory(items, downloads, args.output, args.workers, stage=stage, page_index=page_index,
                                 count_pages=args.build_input_root is not None and stage is None)
        print(f'{args.edition}: indexed {len(result["parts"])} archive parts, {result["xml_bytes"]} XML bytes; directory {args.output.stat().st_size} bytes')
    if args.build_input_root:
        digest = args.existing_blocks_sha256 or hashlib.sha256(args.output.read_bytes()).hexdigest()
        marker = prepare_build_input(args.build_input_root, args.output, digest, items, downloads, stage, page_index)
        print(f'{args.edition}: selected {marker["source_pages"]} source pages in {args.build_input_root}')


if __name__ == '__main__':
    main()
