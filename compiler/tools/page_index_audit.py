"""Read the compiler's existing raw/bz2/zstd page index without copying its rows; optionally check raw source extents in place."""
from array import array
from contextlib import contextmanager
import bz2
import hashlib
import os
import re
import stat
import struct

from xml_frame_boundaries import RootTagBoundary
from module_source_audit import match_indexed_module, verify_module_extent
from raw_export_extents import TextRangeSum, ExtentOwners, decode_extent, observe_current_revision, read_extent_chunks

ZSTD_HEADER = b'# dict-page-index-v3\tmultistream-zstd'
HEADERS = {b'# dict-page-index-v2\tmultistream-bz2', ZSTD_HEADER}
MAX_LINE_BYTES = 1024 * 1024  # Same limit, including LF, as the compiler shard index.


def stream_declaration(comment, offset):
    if not comment.startswith(b'# dict-page-index-'):
        return False
    if offset or comment not in HEADERS:
        raise ValueError('Unexpected producer page index header')
    return True


def index_uint(raw, bits, ordinal):
    # Native page coordinates and identities are unsigned. Do not let an
    # unsampled or non-main row escape validation when building the census.
    if not raw.isdigit():
        if not re.fullmatch(rb'\+?[0-9]+(?:_[0-9]+)*', raw):
            raise ValueError(f'Invalid unsigned index field at ordinal {ordinal}')
        raw = raw.removeprefix(b'+').replace(b'_', b'')
    if len(raw) > (10 if bits == 32 else 20):
        raw = raw.lstrip(b'0') or b'0'
        if len(raw) > (10 if bits == 32 else 20):
            raise ValueError(f'Index field out of range at ordinal {ordinal}')
    n = int(raw)
    if n.bit_length() > bits:
        raise ValueError(f'Index field out of range at ordinal {ordinal}')
    return n


def split_index_row(raw, ordinal):
    # Metadata comes from XML. In particular, NUL cannot be part of a title:
    # compiled lookup keys are NUL-terminated. Check before sampling any rows.
    if b'\0' in raw:
        raise ValueError(f'NUL in index text at ordinal {ordinal}')
    # The extractor forbids CR in every title, redirect and revision metadata
    # field. Matching corrupt operands are not evidence of compiler output.
    if b'\r' in raw:
        raise ValueError(f'Carriage return in index at ordinal {ordinal}')
    if not raw.isascii():
        try:
            raw.decode('utf-8')
        except UnicodeDecodeError as exc:
            raise ValueError(f'Invalid UTF-8 index text at ordinal {ordinal}') from exc
    return raw.split(b'\t', 15)


def page_fields(fields, ordinal, dump_size=None):
    if len(fields) not in (12, 14):
        raise ValueError(f'Invalid index at ordinal {ordinal}')
    offset = index_uint(fields[0], 64, ordinal)
    length = index_uint(fields[1], 64, ordinal)
    # The index is already being streamed. Check every extent against
    # the bound raw dump, even when neither engine will read that row.
    if dump_size is not None and (offset > dump_size or length > dump_size - offset):
        raise ValueError(f'Raw source extent outside dump at ordinal {ordinal}')
    page_id = index_uint(fields[4], 64, ordinal)
    revision = index_uint(fields[5], 64, ordinal)
    namespace = index_uint(fields[9], 32, ordinal)
    if len(fields) == 14:
        proof, size = fields[12:]
        if (proof != b'mw-export-0.11-single-main-wikitext-v1'
                or fields[8] != b'wikitext' or fields[10] != b'1'
                or len(size) > 20 or not size.isdigit()
                or (len(size) > 1 and size.startswith(b'0'))):
            raise ValueError(f'Invalid revision size proof at ordinal {ordinal}')
        # Even for compressed inputs this extent is in-stream XML, not the
        # compressed member. Standard XML character/entity references cannot
        # grow in UTF-8 on decode. In-range escaped sizes still need XML proof.
        size = int(size)
        if size >= 1 << 64 or (size and not length):
            raise ValueError(f'Invalid revision size proof at ordinal {ordinal}')
        if fields[11] == b'0' and length != size:
            raise ValueError(f'Inconsistent literal revision size at ordinal {ordinal}')
        if size > length:
            raise ValueError(f'Proved revision size exceeds source extent at ordinal {ordinal}')
    # These fields are mandatory even on unsampled rows. Filtering
    # first can silently remove a damaged entry from the population.
    if (not fields[2] or not fields[6] or not fields[8]
            or fields[10] not in (b'0', b'1') or fields[11] not in (b'0', b'1')):
        raise ValueError(f'Invalid page metadata at ordinal {ordinal}')
    # All producer layouts take the extent from text_raw or the empty
    # slice, and set needs_decode by scanning those same bytes for '&'.
    # Keep genuine stored zero-byte text distinct from unavailable source.
    if (length and fields[10] == b'0') or (not length and fields[11] == b'1'):
        raise ValueError(f'Producer source flags contradict extent at ordinal {ordinal}')
    return offset, length, page_id, revision, namespace


def mark_page_id(masks, key, page_id, source='producer'):
    if not page_id:
        raise ValueError('Invalid zero page ID in producer index')
    mask = masks.get(key, 0)
    bit = 1 << (page_id & 1023)
    if mask & bit:
        raise ValueError(f'Duplicate {source} page ID {page_id}')
    masks[key] = mask | bit
    return bit


# Only the spelling, not calendar/timezone equivalence, is part of the
# producer input. The 14 fixed-width digits fit in a uint64 losslessly.
_STAMP = re.compile(rb'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z')


def _stamp(timestamp):
    return int(timestamp.translate(None, b'-T:Z')) if _STAMP.fullmatch(timestamp) else None


class _PageBand:
    """Revisions packed by ascending page ID, not by the maximum ID in the wiki."""
    __slots__ = ('ids', 'owners', 'models', 'revisions', 'timestamps', 'contributors', 'size_ids', 'sizes')

    def __init__(self):
        self.ids = 0
        self.owners = {}
        self.models = {}
        self.revisions = array('Q')
        self.timestamps = array('Q')
        self.contributors = array('I')
        self.size_ids = 0
        self.sizes = None

    def add_size(self, bit, size):
        # Allocate only for proof-bearing rows. Ordinary 32-bit byte counts
        # cost 4 bytes; an exceptional wider claim widens just this band.
        if self.sizes is None:
            self.sizes = array('I')
        if size > 0xffffffff and self.sizes.typecode == 'I':
            self.sizes = array('Q', self.sizes)
        self.sizes.insert((self.size_ids & (bit-1)).bit_count(), size)
        self.size_ids |= bit


def _id_title_hash(page_id, title):
    return int.from_bytes(hashlib.sha256(page_id.to_bytes(8, 'big') + title).digest(), 'big')


class PageIdMembership:
    """Transient exact (page ID, namespace) membership for a paired XML audit.

    Only occupied 1024-ID bands cost memory. Two packed uint64s per row
    preserve the revision ID and literal timestamp without a second index or disk join. Size
    claims occupy only their packed ranks. One mask per model in each band binds
    the Writer's interpretation to the page. Only redirect rows retain titles and targets,
    released as their XML pages arrive. Only bands with unavailable source
    need a second mask. For ordinary titles, compare the same authenticated
    population in any traversal order, without retaining every title.
    This fingerprint supplements (does not replace) exact ID membership.
    """
    def __init__(self, *, retain_xml=True, track_sql_titles=False, namespace_registry=None, track_redirect_targets=False, track_route_pages=False):
        if namespace_registry is not None and not track_sql_titles:
            raise ValueError('Namespace prefix comparison needs page SQL title identities')
        if track_route_pages and (namespace_registry is None or not track_redirect_targets):
            raise ValueError('Redirect routing needs the selected registry and redirect targets')
        # Only exceptional namespace spellings cost per-page memory. Normal
        # literal titles can be recovered from the already-checked page SQL.
        self._prefixes = {ns:name.encode() for ns,(name,_) in namespace_registry.routes.items()} if track_route_pages else None
        self._prefix_overrides = {}
        self.registry = namespace_registry
        self.registered_prefixes = self.other_prefixes = 0
        self.retain_xml = retain_xml
        self._sql_titles = 0 if track_sql_titles else None
        self.track_redirect_targets = track_redirect_targets
        self.bands = {}
        self.redirects = {}
        self.unavailable = {}
        self.index_sha256 = None
        self._ordinary_titles = 0
        self._other_stamps = {}
        self._contributors = {}
        self.matched_contributors = 0
        self.matched_timestamps = 0
        self.matched_models = self.matched_revisions = self.matched_sizes = self.size_proof_rows = 0

    identity_source = 'producer'

    def _observe_title(self, page_id, title):
        # Each side supplies each wiki-wide ID exactly once. Bind the literal
        # UTF-8 to its fixed-width ID so exchanging two titles changes the
        # fingerprint even if the complete bag of spellings is unchanged.
        self._ordinary_titles ^= _id_title_hash(page_id, title)

    def add(self, page_id, ns, title, target=None, *, revision, content_model, timestamp, contributor=b'', has_source=True, revision_size=None):
        if not page_id:
            raise ValueError('Invalid zero page ID in producer index')
        band = page_id >> 10
        part = self.bands.get(band)
        if part is None:
            part = self.bands[band] = _PageBand()
        bit = 1 << (page_id & 1023)
        if part.ids & bit:
            raise ValueError(f'Duplicate {self.identity_source} page ID {page_id}')
        # In source order this is usually an append; a disordered row shifts
        # at most one band. The stable mask gives exact ranks in either pass.
        rank = (part.ids & (bit - 1)).bit_count()
        part.revisions.insert(rank, revision)
        if revision_size is not None:
            part.add_size(bit, revision_size)
            self.size_proof_rows += 1
        part.ids |= bit
        part.owners[ns] = part.owners.get(ns, 0) | bit
        part.models[content_model] = part.models.get(content_model, 0) | bit
        if self._sql_titles is not None:
            # DB keys exclude a non-main namespace prefix. Its numeric ID is
            # matched separately. A colon in a main-namespace title is literal.
            local = title
            if ns:
                prefix, sep, local = title.partition(b':')
                if not prefix or not sep or not local:
                    raise ValueError(f'Producer title has no local name in namespace {ns} at page ID {page_id}')
                if self.registry is not None:
                    if ns not in self.registry.routes:
                        raise ValueError(f'Unregistered producer namespace {ns} at page ID {page_id}')
                    if self._prefixes is not None and prefix != self._prefixes[ns]:
                        self._prefix_overrides[page_id] = prefix
                    owner = self.registry.prefix_ids.get(prefix)
                    if owner is None:
                        # Writer handles normalized/case variants. An unlisted
                        # literal is neither exact spelling evidence nor proof
                        # of a bad title; do not emulate its Unicode tables.
                        self.other_prefixes += 1
                    elif owner != ns:
                        raise ValueError(f'Producer namespace prefix belongs to {owner}, not {ns}, at page ID {page_id}')
                    else:
                        self.registered_prefixes += 1
            self._sql_titles ^= _id_title_hash(page_id, local)
        if not has_source and (self.retain_xml or self._prefixes is not None):
            self.unavailable[band] = self.unavailable.get(band, 0) | bit
        if not self.retain_xml:
            # Page SQL alone needs just the flag. Retain the target only for
            # the optional redirect-table comparison, not ordinary titles.
            if target is not None:
                self.redirects[page_id] = (title, target) if self.track_redirect_targets else None
            return
        stamp = _stamp(timestamp)
        if stamp is None:
            # Noncanonical literals (including legacy fixture values) do not
            # alias canonical stamps or one another. Intern only those outliers.
            stamp = self._other_stamps.setdefault(timestamp, 10**14 + len(self._other_stamps))
        part.timestamps.insert(rank, stamp)
        # One ephemeral ID per distinct spelling across parts, not one copy
        # per revision. Old/partial XML can still be audited without claiming
        # that its optional contributor metadata was authentic.
        actor = self._contributors.setdefault(contributor, len(self._contributors))
        if actor > 0xffffffff and part.contributors.typecode == 'I':
            part.contributors = array('Q', part.contributors)
        part.contributors.insert(rank, actor)
        if target is None:
            self._observe_title(page_id, title)
        else:
            self.redirects[page_id] = (title, target)

    def seal(self, index_sha256):
        self.index_sha256 = index_sha256

    def compare_page_sql(self, records, *, observe_page=None):
        """Compare, but do not consume, a sealed index before any XML pass."""
        if self.index_sha256 is None or self._sql_titles is None:
            raise ValueError('Page SQL requires a sealed producer index with local title identities')
        return dict(self._compare_sql_rows(records, observe_page, 'producer'), page_index_sha256=self.index_sha256)

    def _compare_sql_rows(self, records, observe_page, owner):
        if observe_page is not None and self._prefixes is None:
            raise ValueError('Cannot derive redirect routing without original title prefixes and source availability')
        seen = {}
        matched = models = sizes = 0
        titles = 0
        for page_id, ns, rev, redirect, model, size, key in records:
            if (any(type(n) is not int or n < 0 for n in (page_id, ns, rev, redirect, size))
                    or not isinstance(key, bytes) or not key or not page_id or redirect not in (0, 1) or (model is not None and not isinstance(model, bytes))):
                raise ValueError(f'Invalid page SQL metadata at page ID {page_id}')
            band = page_id >> 10
            bit = mark_page_id(seen, band, page_id, 'SQL')
            part = self.bands.get(band)
            if part is None or not (part.owners.get(ns, 0) & bit):
                raise ValueError(f'Page SQL ID {page_id} in namespace {ns} absent from {"producer index" if owner == "producer" else owner}')
            local = key.replace(b'_', b' ')
            titles ^= _id_title_hash(page_id, local)
            if observe_page is not None:
                title = (self._prefix_overrides.get(page_id, self._prefixes[ns]) + b':' + local) if ns else local
                observe_page(title, ns, not (self.unavailable.get(band, 0) & bit))
            if rev != part.revisions[(part.ids & (bit - 1)).bit_count()]:
                raise ValueError(f'Page SQL latest revision differs at page ID {page_id}')
            if bool(redirect) != (page_id in self.redirects):
                raise ValueError(f'Page SQL redirect flag differs at page ID {page_id}')
            if model is not None:
                if not (part.models.get(model, 0) & bit):
                    raise ValueError(f'Page SQL content model differs at page ID {page_id}')
                models += 1
            if part.size_ids & bit:
                if size != part.sizes[(part.size_ids & (bit - 1)).bit_count()]:
                    raise ValueError(f'Page SQL single-slot size differs at page ID {page_id}')
                sizes += 1
            matched += 1
        for band, part in self.bands.items():
            missing = part.ids & ~seen.get(band, 0)
            if missing:
                raise ValueError(f'Page ID {(band << 10) + missing.bit_length() - 1} from {owner} absent from page SQL')
        if titles != self._sql_titles:
            raise ValueError(f'Page SQL local titles differ for matched {owner} page IDs')
        proof = dict(matched_pages=matched, matched_local_titles=matched,
                     matched_explicit_models=models, matched_single_slot_sizes=sizes)
        if self.registry is not None:
            proof['namespace_prefixes'] = dict(registry_sha256=self.registry.sha256,
                                               exact=self.registered_prefixes, other=self.other_prefixes)
        return proof

    def take(self, page_id, ns, title, target=None, *, revision=None, content_model=None, timestamp=None, contributor=None, verify_size=False, revision_size=None):
        """Consume this exact identity and return the row's producer has_source bit."""
        band = page_id >> 10
        part = self.bands.get(band)
        mask = part.owners.get(ns, 0) if part is not None else 0
        bit = 1 << (page_id & 1023)
        if not mask & bit:
            raise ValueError(f'XML page ID {page_id} in namespace {ns} absent or already consumed in producer index')
        if self.redirects.get(page_id) != ((title, target) if target is not None else None):
            raise ValueError(f'XML redirect differs from producer index at page ID {page_id} in namespace {ns}')
        rank = (part.ids & (bit - 1)).bit_count()
        if revision is not None:
            expected = part.revisions[rank]
            if revision != expected:
                raise ValueError(f'XML revision ID differs from producer index at page ID {page_id}: {revision} != {expected}')
        if timestamp is not None:
            stamp = _stamp(timestamp)
            if stamp is None:
                stamp = self._other_stamps.get(timestamp)
            if stamp != part.timestamps[rank]:
                raise ValueError(f'XML revision timestamp differs from producer index at page ID {page_id}')
        if contributor is not None and self._contributors.get(contributor) != part.contributors[rank]:
            raise ValueError(f'XML revision contributor differs from producer index at page ID {page_id}')
        if verify_size and part.size_ids & bit:
            expected = part.sizes[(part.size_ids & (bit - 1)).bit_count()]
            if revision_size != expected:
                raise ValueError(f'Unmatched producer revision size at page ID {page_id}: index {expected}, XML {revision_size}')
            self.matched_sizes += 1
        if content_model is not None:
            if not part.models.get(content_model, 0) & bit:
                raise ValueError(f'XML content model differs from producer index at page ID {page_id}: {content_model!r}')
            self.matched_models += 1
        if timestamp is not None:
            self.matched_timestamps += 1
        if contributor is not None:
            self.matched_contributors += 1
        if revision is not None:
            self.matched_revisions += 1
        if target is None:
            self._observe_title(page_id, title)
        else:
            del self.redirects[page_id]
        if mask != bit:
            part.owners[ns] = mask ^ bit
        else:
            del part.owners[ns]
            if not part.owners:
                del self.bands[band]

        unavailable = self.unavailable.get(band, 0)
        if unavailable & bit:
            if unavailable == bit:
                del self.unavailable[band]
            else:
                self.unavailable[band] = unavailable ^ bit
            return False
        return True

    def finish(self):
        if self.bands:
            band, part = next(iter(self.bands.items()))
            ns, mask = next(iter(part.owners.items()))
            raise ValueError(f'Producer page ID {(band << 10) + mask.bit_length() - 1} in namespace {ns} absent from XML')
        if self._ordinary_titles:
            raise ValueError('XML page titles differ from producer index for the matched ordinary page IDs')
        self._contributors.clear()
        return self.index_sha256


def consume_fallback_title(pending, ns, raw_title):
    # Both normal and redirect diagnostics use the original title, not a
    # normalized lookup key or a redirect destination.
    titles = pending.get(ns)
    if titles:
        title = raw_title.decode('utf-8')
        if title in titles:
            titles.remove(title)
            return 1
    return 0


def require_fallback_titles_matched(pending, source):
    for ns, titles in pending.items():
        if titles:
            raise ValueError(f'Fallback page absent from {source} index: {ns}:{min(titles)!r}')


class ReviewedPageIdentities:
    """Compare logical rows, not XML or index order. Used only for reviewed sources."""
    header = struct.Struct('>QQI')

    def __init__(self, census):
        self.expected = census['page_identities_sha256']
        self.limit = census['pages']
        self.rows = []

    def observe(self, page_id, revision, namespace, fields):
        if len(self.rows) >= self.limit:
            raise ValueError('Producer page identities exceed reviewed XML row count')
        # XML text cannot contain NUL. Page/revision IDs are u64, namespace
        # u32; the title, XML redirect destination and model are literal UTF-8.
        h = hashlib.sha256(self.header.pack(page_id, revision, namespace))
        h.update(b'\0'.join((fields[2], fields[3], fields[8])))
        self.rows.append(h.digest())

    def finish(self):
        if len(self.rows) != self.limit:
            raise ValueError('Producer page identities do not cover reviewed XML')
        self.rows.sort()
        digest = hashlib.sha256()
        for row in self.rows:
            digest.update(row)
        sha = digest.hexdigest()
        if sha != self.expected:
            raise ValueError('Producer page identities differ from reviewed XML')
        return sha


class ReviewedMainRedirects:
    """A complete literal source edge set, including the known-empty case."""
    def __init__(self, targets):
        self.edges = {k.encode(): v.encode() for k, v in targets.items()}
        self.pending = set(self.edges)

    def observe(self, title, target, page_id):
        if target != self.edges.get(title, b'') or (target and title not in self.pending):
            raise ValueError(f'Producer main redirect differs from reviewed XML at page {page_id}: {title!r}')
        if target:
            self.pending.remove(title)

    def finish(self):
        if self.pending:
            raise ValueError(f'Reviewed XML main redirect absent from producer index: {min(self.pending)!r}')
        return len(self.edges)


class TextFrameMap:
    """Translate the selected Writer frame's local offsets into the original XML."""
    def __init__(self, xml_bytes):
        self.xml_bytes = xml_bytes
        self.ends = array('Q')

    def append(self, start, size):
        if (type(start) is not int or type(size) is not int or
                start != (self.ends[-1] if self.ends else 0) or
                not 0 <= size <= CompressedTextRanges.LIMIT or (self.xml_bytes is not None and start + size > self.xml_bytes)):
            raise ValueError('Invalid reviewed XML frame map')
        self.ends.append(start + size)

    def finish(self):
        if not self.ends or (self.xml_bytes is not None and self.ends[-1] != self.xml_bytes):
            raise ValueError('Frames do not cover the complete reviewed XML')
        return self

    def absolute(self, sid, offset, length):
        if sid >= len(self.ends):
            raise ValueError('Indexed text selects absent reviewed XML frame')
        start = self.ends[sid-1] if sid else 0
        if start + offset + length > self.ends[sid]:
            raise ValueError('Indexed text exceeds reviewed XML frame')
        return start + offset


def staged_text_frame_map(dump, table, xml_bytes, *, original_archive=False):
    frames = TextFrameMap(xml_bytes)
    if original_archive:
        # The selected original block directory, already authenticated by
        # validated_original_archive, is the map the native SourceReader uses.
        import json
        with dump.open('rb') as f:
            data = f.read(64 * 1024 * 1024 + 1)
        if len(data) > 64 * 1024 * 1024:
            raise ValueError('Oversized original block directory')
        bridge = json.loads(data).get('zstd_frame_bridge')
        if not isinstance(bridge, dict) or not isinstance(bridge.get('frames'), list):
            raise ValueError('Stream-relative reviewed XML requires its original frame bridge')
        for row in bridge['frames']:
            if not isinstance(row,list) or len(row) != 2:
                raise ValueError('Invalid reviewed XML frame bridge')
            frames.append(*row)
    else:
        from compression import zstd
        # The repack retains original byte order. Read only each ordinary
        # frame header in the selected dump; do not inflate or copy the XML.
        with dump.open('rb') as stream:
            class HeaderMap:
                def member(self, sid, offset, length):
                    if not sid and offset != 0:
                        raise ValueError('Reviewed XML frames must start at the beginning of the dump')
                    stream.seek(offset)
                    header = stream.read(min(18, length))
                    if not header.startswith(b'\x28\xb5\x2f\xfd'):
                        raise ValueError('Missing ordinary Zstd frame in reviewed XML map')
                    try:
                        info = zstd.get_frame_info(header)
                    except zstd.ZstdError as exc:
                        raise ValueError('Invalid Zstd frame header in reviewed XML map') from exc
                    if info.dictionary_id:
                        raise ValueError('Unexpected dictionary in reviewed XML frame')
                    frames.append(frames.ends[-1] if frames.ends else 0, info.decompressed_size)

                def summary(self):
                    return {'declared_bytes':frames.ends[-1] if frames.ends else 0}
            check_stream_table(table, os.fstat(stream.fileno()).st_size, -1, frame_check=HeaderMap())
    return frames.finish()


class ReviewedTextRanges:
    def __init__(self, expected):
        self.expected = expected
        self.observed = TextRangeSum()

    def observe(self, page, rev, fields, start, length, *, absolute):
        if absolute and start + length > self.expected['xml_bytes']:
            raise ValueError(f'Text range outside reviewed XML at page ID {page}')
        self.observed.observe(page, rev, start if absolute else 0, length,
                              fields[10] == b'1', fields[11] == b'1')

    def finish(self, *, absolute):
        key = 'absolute_sum256' if absolute else 'shape_sum256'
        observed = self.observed.hexdigest()
        if self.expected[key] != observed:
            raise ValueError(f'Producer text ranges differ from reviewed XML ({key})')
        return {key: observed}


def reviewed_index_checks(census):
    if census is None:
        return None, None, None
    return (ReviewedMainRedirects(census['main_redirect_targets']) if 'main_redirect_targets' in census else None,
            ReviewedPageIdentities(census) if 'page_identities_sha256' in census else None,
            ReviewedTextRanges(census['original_text_ranges']) if 'original_text_ranges' in census else None)


def producer_census(path, coverage, *, page_ids=None, fallback_titles=None, reviewed_exclusions=(), reviewed_xml=None):
    """Compare the retained physical index with *this* generation's sealed whole-page report.

    Stream coordinates are parsed, not dereferenced. This attests the input to
    the compiler; it is not an independent XML census or a Reader result.
    """
    if not coverage or not coverage.get('page_index_sha256'):
        raise ValueError('Publication has no sealed producer page index digest')
    return _scan_producer_index(path, coverage, page_ids, fallback_titles, reviewed_exclusions=reviewed_exclusions,
                                reviewed_xml=reviewed_xml)


def selected_index_census(path, *, page_ids=None, dump_size=None, raw_dump=None, whole_raw_export=False, expected_database=None, templates=None, modules=None, module_redirects=None, zstd_table=None, stage_offsets=False, original_slices=None, reviewed_xml=None):
    """Inspect the input before encoding, optionally binding an entire raw export."""
    if expected_database is not None and not whole_raw_export:
        raise ValueError('A raw XML database check requires a whole raw export')
    if whole_raw_export and raw_dump is None:
        raise ValueError('Missing complete raw XML input')
    owners = ExtentOwners() if whole_raw_export else None
    if zstd_table is not None and (raw_dump is None or dump_size is None):
        raise ValueError('Zstd frame check requires the selected physical source')
    ranges = CompressedTextRanges() if zstd_table is not None else None
    # If the physical frame table is supplied, reconcile offsets even in a
    # compressed index. Read the already requested frame bytes only once.
    text_frames = None
    selected_ranges = (reviewed_xml or {}).get('original_text_ranges')
    if ranges is not None and (selected_ranges is not None or original_slices is not None):
        text_frames = TextFrameMap(selected_ranges['xml_bytes'] if selected_ranges is not None else None)
        pinned_digest = (reviewed_xml or {}).get('decoded_xml_sha256')
        checker = ZstdFrameCheck(raw_dump, ranges, stage_offsets=stage_offsets, text_frames=text_frames,
                                 hash_xml=original_slices is not None or pinned_digest is not None,
                                 count_pages=pinned_digest is not None)
        stream_table = check_stream_table(zstd_table, dump_size, -1, frame_check=checker)
        text_frames.finish()
        if pinned_digest is not None:
            checker.verify_original(reviewed_xml)
    result = _scan_producer_index(path, None, page_ids, None, dump_size, raw_dump, owners, templates, modules,
                                  module_redirects=module_redirects, zstd_ranges=ranges, original_slices=original_slices, reviewed_xml=reviewed_xml, text_frames=text_frames)
    if ranges is not None:
        if 'highest_stream_id' not in result:
            raise ValueError('Zstd frame check requires a v3 selected index')
        if text_frames is not None:
            # absolute() checked every selected ID and its local bounds.
            stream_table['highest_selected_id'] = result['highest_stream_id']
            result['selected_stream_table'] = stream_table
        else:
            result['selected_stream_table'] = check_stream_table(zstd_table, dump_size, result['highest_stream_id'],
                frame_check=ZstdFrameCheck(raw_dump, ranges, stage_offsets=stage_offsets))
    if owners is not None:
        raw_dump.seek(0)
        result['raw_xml_extent_owners'] = owners.compare_export(raw_dump, expected_database)
        if expected_database is not None:
            result['raw_xml_database'] = expected_database
    return result


class CompressedTextRanges:
    # wikimedia_dump's bzip2/Zstd member decoders both cap the decoded XML
    # at 128 MiB. InputPages.next takes each page's own text_raw slice.
    LIMIT = 128 * 1024 * 1024

    def __init__(self):
        self.ends = {}
        self.empty_ends = {}
        self.unordered = {}
        self.nonempty = self.text_bytes = 0

    def observe(self, member, start, length, ordinal):
        end = start + length
        if end > self.LIMIT:
            raise ValueError(f'Page text exceeds decoded member limit in stream {member} at ordinal {ordinal}')
        if not length:
            # No ownership/overlap. Retain unusual nonzero empty coordinates
            # separately: SourceReader also bounds an empty slice.
            if start > self.empty_ends.get(member, 0):
                self.empty_ends[member] = start
            return
        self.nonempty += 1
        self.text_bytes += length
        last = self.ends.get(member, 0)
        if start < last:
            # Some genuine source slices are not in physical order. Falling
            # below a watermark is not itself proof that two extents overlap.
            if member not in self.unordered:
                self.unordered[member] = array('Q')
        if end > last:
            self.ends[member] = end

    def finish(self, stream, size):
        if self.unordered:
            # Normal Writer order needs no reread or per-page storage. Only
            # retain 8 bytes/range for ambiguous members in a reordered index.
            stream.seek(0)
            remaining = size
            shift = self.LIMIT.bit_length()
            while remaining:
                line = stream.readline(min(remaining, MAX_LINE_BYTES) + 1)
                if not line or len(line) > min(remaining, MAX_LINE_BYTES):
                    raise ValueError('Producer page index changed during range inspection')
                remaining -= len(line)
                raw = line.removesuffix(b'\n')
                if not raw or raw.startswith(b'#'):
                    continue
                sid, lo, count, _ = raw.split(b'\t', 3)
                ranges = self.unordered.get(index_uint(sid, 32, size-remaining))
                if ranges is not None:
                    length = index_uint(count, 64, size-remaining)
                    if length:
                        start = index_uint(lo, 64, size-remaining)
                        if start + length > self.LIMIT:
                            raise ValueError('Page text exceeds decoded member limit during range inspection')
                        ranges.append((start << shift) | (start + length))
            mask = (1 << shift) - 1
            for member, ranges in self.unordered.items():
                last = 0
                for span in sorted(ranges):
                    if span >> shift < last:
                        raise ValueError(f'Pages have overlapping text ranges in compressed stream {member}')
                    last = span & mask
        return dict(nonempty_rows=self.nonempty, members_with_text=len(self.ends), text_bytes=self.text_bytes,
                    largest_end=max(self.ends.values(), default=0))


class FramePageMarkers:
    """Count the Writer's literal page delimiters inside one physical member.

    PageIterator starts fresh for each member; a hash of the concatenated XML
    alone cannot tell whether that iterator would ever see a whole page.
    """
    _markers = re.compile(b'</?page>')

    def __init__(self):
        self.closed = 0
        self.inside = self.invalid = False
        self.tail = b''

    def _observe(self, match):
        closing = match.end()-match.start() == len(b'</page>')
        if self.inside != closing:
            self.invalid = True
        self.inside = not closing
        self.closed += closing

    def feed(self, chunk):
        # Only the overlap can complete a delimiter started by the previous
        # decoder chunk. Don't copy a large chunk just to prepend six bytes.
        n = len(self.tail)
        bridge = self.tail + chunk[:6]
        for match in self._markers.finditer(bridge):
            if match.start() < n < match.end():
                self._observe(match)
        for match in self._markers.finditer(chunk):
            self._observe(match)
        self.tail = chunk[-6:] if len(chunk) >= 6 else bridge[-6:]

    def finish(self, sid):
        if self.invalid or self.inside:
            raise ValueError(f'Staged Zstd stream {sid} splits an XML page or has out-of-order page delimiters')
        return self.closed


class ZstdFrameCheck:
    """Check SourceReader framing; optionally hash decoded XML without staging it."""
    def __init__(self, dump, ranges, *, stage_offsets=False, text_frames=None, hash_xml=False, count_pages=False, xml_byte_limit=None):
        try:
            from compression import zstd
        except ImportError as error:
            raise RuntimeError('Zstd frame verification requires Python compression.zstd') from error
        self.zstd, self.dump, self.ranges = zstd, dump, ranges
        self.text_frames = text_frames
        self.xml_byte_limit = xml_byte_limit
        self.xml_hash = hashlib.sha256() if hash_xml else None
        self.frame_sizes = hashlib.sha256() if hash_xml else None
        self.pages = 0 if count_pages else None
        self.root_tags = RootTagBoundary() if count_pages else None
        self.start = None
        self.compressed = self.declared = 0
        self.digest = hashlib.sha256()
        self.offset_digest = hashlib.sha256() if stage_offsets else None
        self.offset_bytes = 0

    def member(self, sid, offset, length):
        if not 6 <= length <= self.ranges.LIMIT + 1024 * 1024:
            raise ValueError(f'Invalid Zstd member length in stream {sid}')
        if self.start is None:
            self.start = offset
            self.dump.seek(offset)
        # The checked table is contiguous. Bound memory to one physical member;
        # get_frame_size rejects truncation and identifies a second frame/tail.
        frame = self.dump.read(length)
        if len(frame) != length or not frame.startswith(b'\x28\xb5\x2f\xfd'):
            raise ValueError(f'Invalid ordinary Zstd frame in stream {sid}')
        try:
            info = self.zstd.get_frame_info(frame)
            size = info.decompressed_size
            # The staged Writer emits dictionary-free ordinary frames and the
            # native SourceReader supplies no Zstd dictionary to its decoder.
            if (info.dictionary_id or size is None or not 0 <= size <= self.ranges.LIMIT or
                    self.zstd.get_frame_size(frame) != length):
                raise ValueError(f'Invalid Zstd frame bounds in stream {sid}')
        except self.zstd.ZstdError as error:
            raise ValueError(f'Invalid Zstd frame in stream {sid}') from error
        if self.xml_byte_limit is not None and self.declared + size > self.xml_byte_limit:
            raise ValueError('Decoded repack differs from original XML size')
        if self.text_frames is not None:
            if not sid and offset != 0:
                raise ValueError('Reviewed XML frames must start at the beginning of the dump')
            self.text_frames.append(self.declared, size)
        if max(self.ranges.ends.get(sid, 0), self.ranges.empty_ends.get(sid, 0)) > size:
            raise ValueError(f'Indexed page text exceeds declared Zstd frame size in stream {sid}')
        if self.offset_digest is not None:
            # The repacker uses frame ordinals, not XML page IDs or titles.
            row = f'{offset}:{sid+1}:member{sid}\n'.encode('ascii')
            self.offset_digest.update(row)
            self.offset_bytes += len(row)
        # Frame bounds alone do not validate the compressed payload or its
        # checksum. Decode even if there is no reviewed XML digest to compare.
        # Do not allocate a second whole decoded member, even for a large page.
        decoder = self.zstd.ZstdDecompressor()
        markers = FramePageMarkers() if self.pages is not None else None
        data, decoded = frame, 0
        try:
            while not decoder.eof:
                chunk = decoder.decompress(data, 1024 * 1024)
                data = b''
                if self.xml_hash is not None:
                    self.xml_hash.update(chunk)
                if markers is not None:
                    markers.feed(chunk)
                    if not self.root_tags.feed(chunk, self.declared):
                        raise ValueError(f'Staged Zstd stream {sid} splits an XML root tag')
                decoded += len(chunk)
                if decoded > size or (not decoder.eof and decoder.needs_input):
                    raise ValueError(f'Incomplete or oversized Zstd XML frame at stream {sid}')
        except self.zstd.ZstdError as exc:
            raise ValueError(f'Cannot decode selected Zstd XML frame at stream {sid}') from exc
        if decoded != size or decoder.unused_data:
            raise ValueError(f'Zstd XML frame length differs at stream {sid}')
        if markers is not None:
            self.pages += markers.finish(sid)
        if self.frame_sizes is not None:
            self.frame_sizes.update(size.to_bytes(8, 'big'))
        self.digest.update(frame)
        self.compressed += length
        self.declared += decoded  # measured and matched to the frame declaration

    def verify_original(self, census):
        if self.xml_hash.hexdigest() != census['decoded_xml_sha256']:
            raise ValueError('Decoded repack differs from original XML')
        if self.pages != census['pages']:
            raise ValueError('Frame-local page count differs from original XML')

    def summary(self):
        return dict(start=self.start, compressed_bytes=self.compressed, declared_bytes=self.declared, decoded_bytes=self.declared,
                    sha256=self.digest.hexdigest(),
                    **({'frame_local_pages':self.pages} if self.pages is not None else {}),
                    **({'decoded_xml_sha256':self.xml_hash.hexdigest()} if self.xml_hash is not None else {}),
                    **(dict(offset_rows_bytes=self.offset_bytes,
                    offset_rows_sha256=self.offset_digest.hexdigest()) if self.offset_digest is not None else {}))


def staging_offset_chunks(source, packed):
    """The repacker writes exactly one bzip2 stream, with no trailing data."""
    decoder = bz2.BZ2Decompressor()
    while not decoder.eof:
        data = b''
        if decoder.needs_input:
            data = source.read(64 * 1024)
            if not data:
                raise ValueError('Incomplete staging offset index')
            packed.update(data)
        try:
            chunk = decoder.decompress(data, max_length=64 * 1024)
        except OSError as exc:
            raise ValueError('Invalid compressed staging offset index') from exc
        yield chunk
    if decoder.unused_data or source.read(1):
        raise ValueError('Trailing data in staging offset index')


def check_reviewed_repack(dump, index, record, census):
    """Check actual frame bytes, not the repacker's self-reported hashes.

    Only for a single exact reviewed archive. Inspect the normal physical
    operands once; never write an inflated XML or a translated frame table.
    """
    check_source_repack(dump, index, record, census, census['original_text_ranges']['xml_bytes'], 1)


def check_source_repack(dump, index, record, census, xml_bytes, parts):
    """Check the indexed frames that the Writer opens, not just a joined Zstd stream."""
    pages = census['pages']
    if record.get('source_pages') != pages or type(record['source_pages']) is not int:
        raise ValueError('Repack page count differs from original XML')
    index_hash = hashlib.sha256()
    with dump.open('rb') as source, index.open('rb') as offsets:
        dump_size = os.fstat(source.fileno()).st_size
        checker = ZstdFrameCheck(source, CompressedTextRanges(), hash_xml=True, count_pages=True, xml_byte_limit=xml_bytes)
        previous, count, tail = None, 0, b''
        for chunk in staging_offset_chunks(offsets, index_hash):
            lines = (tail + chunk).split(b'\n')
            tail = lines.pop()
            # Parallel parts can each end with their own page-free envelope.
            # The first field is u64, followed by two copies of the ordinal.
            if len(tail) > 80 or count + len(lines) > pages + parts:
                raise ValueError('Oversized staging offset rows for original XML')
            for line in lines:
                offset, sep, rest = line.partition(b':')
                if (not sep or not 1 <= len(offset) <= 20 or not offset.isdigit() or
                        rest != f'{count+1}:member{count}'.encode()):
                    raise ValueError('Invalid staging offset row')
                start = int(offset)
                if (str(start).encode() != offset or start >= dump_size or
                        (start != 0 if previous is None else start <= previous)):
                    raise ValueError('Invalid staging frame offset')
                if previous is not None:
                    checker.member(count-1, previous, start-previous)
                previous = start
                count += 1
        if tail or previous is None:
            raise ValueError('Incomplete staging offset rows')
        checker.member(count-1, previous, dump_size-previous)
        if checker.declared != xml_bytes:
            raise ValueError('Decoded repack differs from original XML size')
        if (checker.digest.hexdigest() != record.get('dump_sha256') or
                index_hash.hexdigest() != record.get('index_sha256')):
            raise ValueError('Staged input identity or bytes differ')
        if 'frame_sizes_sha256' in record and checker.frame_sizes.hexdigest() != record['frame_sizes_sha256']:
            raise ValueError('Repack frame sizes differ from measured Zstandard frames')
        checker.verify_original(census)


def check_stream_table(path, dump_size, highest_id, *, frame_check=None):
    """Check the Writer's physical member map, optionally binding the frames it addresses."""
    limit = 64 * 1024 * 1024  # wikimedia_dump.loadStreamTable
    header = b'# dict-dump-streams-v1'
    digest = hashlib.sha256()
    streams = 0
    previous_end = None
    with path.open('rb') as table:
        size = os.fstat(table.fileno()).st_size
        if size > limit:
            raise ValueError('Oversized dump stream table')
        line = table.readline(len(header) + 2)
        if line.removesuffix(b'\n') != header:
            raise ValueError('Invalid dump stream table header')
        digest.update(line)
        remaining = size - len(line)
        while remaining > 0:
            line = table.readline(remaining + 1)
            if not line or len(line) > remaining:
                raise ValueError('Changed dump stream table size')
            remaining -= len(line)
            digest.update(line)
            row = line.removesuffix(b'\n')
            if not row:
                continue
            try:
                raw_id, raw_offset, raw_length = row.split(b'\t', 2)
                stream_id = index_uint(raw_id, 32, streams)
                offset = index_uint(raw_offset, 64, streams)
                length = index_uint(raw_length, 64, streams)
            except ValueError as error:
                raise ValueError(f'Invalid dump stream table row {streams}') from error
            if stream_id != streams or not length or offset > dump_size or length > dump_size - offset:
                raise ValueError(f'Invalid dump stream table member {streams}')
            # StreamIterator takes adjacent offsets from the original index
            # and extends its final member to EOF. The first offset need
            # not be zero, and a trailing member need not own a page row.
            if previous_end is not None and offset != previous_end:
                raise ValueError(f'Noncontiguous dump stream table at member {streams}')
            if frame_check is not None:
                frame_check.member(streams, offset, length)
            previous_end = offset + length
            streams += 1
    if previous_end != dump_size:
        raise ValueError('Incomplete dump stream table at end of selected source')
    if highest_id >= streams:
        raise ValueError(f'Page index selects stream {highest_id} outside dump stream table ({streams} members)')
    return dict(streams=streams, highest_selected_id=highest_id, sha256=digest.hexdigest(),
                **({'zstd_frames':frame_check.summary()} if frame_check is not None else {}))


def check_raw_extent(stream, offset, length, fields, ordinal, page_id):
    """Bind the decode bit, and any claimed UTF-8 size, to the Writer's input bytes."""
    if not length:
        return False  # page_fields already checked the zero-length flags and size.
    stream.seek(offset)
    return check_indexed_payload(stream, length, fields, f'raw source at ordinal {ordinal} (page ID {page_id})')


def check_indexed_payload(stream, length, fields, label, *, full_read=False):
    declared_escape = fields[11] == b'1'
    if declared_escape and len(fields) == 14:
        # A number within the encoded extent is not proof. Decode just once,
        # preserving literal CR bytes; do not allocate the whole page or seek
        # a second time to check its escape flag.
        size = 0
        def count(data):
            nonlocal size
            size += len(data)
        decode_extent(stream, length, count, label)
        if size != int(fields[13]):
            raise ValueError(f'Producer decoded revision size differs from {label}')
    elif full_read:
        # The selected template store already requires every byte for its digest.
        # Validate even a legacy row without a decoded-size proof; never materialize its text.
        decode_extent(stream, length, None, label, needs_decode=declared_escape)
    else:
        # For a literal proof page_fields already matched size to length.
        escaped = False
        for block in read_extent_chunks(stream, length, label):
            if b'&' in block:
                escaped = True
                break
        if escaped != declared_escape:
            raise ValueError(f'Producer XML decode flag differs from {label}')
    return declared_escape


def _scan_producer_index(path, coverage, page_ids, fallback_titles, dump_size=None, raw_dump=None, extent_owners=None, templates=None, modules=None, *, reviewed_exclusions=(), module_redirects=None, zstd_ranges=None, original_slices=None, reviewed_xml=None, text_frames=None):
    expected = coverage['pages_seen'] if coverage is not None else None
    digest = hashlib.sha256()
    rows, redirects, absent, absent_redirects = {}, {}, {}, {}
    # Without an XML join we only need wiki-wide uniqueness, not a title or
    # namespace per page. Allocate one integer per occupied 1024-ID band.
    seen_bands = {} if page_ids is None else None
    # Two distinct pages can agree with the XML on the same revision ID.
    # Raw and compressed preflight both reject a second positive owner. An
    # unpaired historical seal may report only the observed count, without
    # retaining rows or allocating up to the highest revision ID.
    revision_bands = {}
    # reviewed_nonlexical.Review.rowIndex checks a collision on either the
    # page ID or the literal title. Keep the title keys after a match so a
    # second, differently numbered row cannot reuse an already consumed name.
    review_by_id = {r['page_id']: r['revision_id'] for r in reviewed_exclusions}
    review_by_title = {r['title'].encode(): r['page_id'] for r in reviewed_exclusions}
    # Literal titles from the exact dated XML; zero edges is a positive census.
    # Do not retain ordinary page titles or consume the caller's source table.
    edges, identities, text_ranges = reviewed_index_checks(reviewed_xml)
    matched_reviews = 0
    remaining = sum(map(len, fallback_titles.values())) if fallback_titles else 0
    ordinal = consumed = checked_extents = escaped_extents = checked_sizes = 0
    module_count = module_proofs = module_raw_rows = 0
    streamed = False
    highest_stream_id = -1
    compressed_ranges = None
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        size = info.st_size
        if not stat.S_ISREG(info.st_mode) or (coverage is not None and size != coverage['page_index_identity']['size']):
            raise ValueError('Producer page index differs in size or type')
        while line := stream.readline(MAX_LINE_BYTES + 1):
            if len(line) > MAX_LINE_BYTES or len(line) > size - consumed:
                raise ValueError('Producer page index exceeds sealed size or row limit')
            digest.update(line)
            raw = line.removesuffix(b'\n')
            offset_in_index = consumed
            consumed += len(line)
            if zstd_ranges is not None and offset_in_index == 0 and raw != ZSTD_HEADER:
                raise ValueError('Zstd frame check requires a v3 selected index')
            if not raw or raw.startswith(b'#'):
                if stream_declaration(raw, offset_in_index):
                    streamed = True
                    compressed_ranges = zstd_ranges if zstd_ranges is not None else CompressedTextRanges()
                    if extent_owners is not None or (original_slices is not None and text_frames is None):
                        raise ValueError('Stream-relative page index cannot attest to complete raw XML coordinates')
                continue
            if ordinal == expected:
                raise ValueError('Producer page index exceeds sealed row count')
            fields = split_index_row(raw, ordinal)
            if streamed:
                stream_id = index_uint(fields.pop(0), 32, ordinal)
                if stream_id > highest_stream_id:
                    highest_stream_id = stream_id
            offset, length, page_id, revision, ns = page_fields(fields, ordinal, None if streamed else dump_size)
            if identities is not None:
                identities.observe(page_id, revision, ns, fields)
            location = text_frames.absolute(stream_id, offset, length) if text_frames is not None else offset
            if text_ranges is not None:
                text_ranges.observe(page_id, revision, fields, location, length, absolute=not streamed or text_frames is not None)
            if ns == 0 and edges is not None:
                edges.observe(fields[2], fields[3], page_id)
            if original_slices is not None:
                original_slices.observe(page_id, revision, location, length, fields[11] == b'1')
            if streamed:
                compressed_ranges.observe(stream_id, offset, length, ordinal)
            if review_by_id:
                owner = review_by_title.get(fields[2])
                if owner is not None or page_id in review_by_id:
                    if ns != 0 or fields[10] != b'1' or owner != page_id or review_by_id[page_id] != revision:
                        raise ValueError(f'Reviewed exclusion identity differs in sealed producer index at ordinal {ordinal}')
                    matched_reviews += 1  # All page IDs also pass the normal uniqueness check.
            if extent_owners is not None:
                extent_owners.add(page_id, revision, offset, length, has_source=fields[10] == b'1',
                                  proved_size=int(fields[13]) if len(fields) == 14 else None)
                extent_owners.add_route(page_id, ns, fields[2], fields[3])
                extent_owners.add_context(page_id, revision, fields[8], fields[6], fields[7])
            if module_redirects is not None and ns == 828 and fields[3]:
                module_redirects.add(fields[2], fields[3])
            via_template = templates is not None and templates.check(
                ordinal, fields, page_id, revision, ns, offset, length, None if streamed else raw_dump)
            via_module = False
            if modules is not None and ns == 828 and fields[10] == b'1' and fields[8] == b'Scribunto':
                proof = match_indexed_module(modules, page_id, revision, fields[2].decode())
                module_count += 1
                if proof is not None:
                    source = None if streamed else raw_dump
                    verify_module_extent(source, page_id, offset, length, fields[11] == b'1', proof)
                    module_proofs += 1
                    via_module = source is not None
                    module_raw_rows += via_module
            if raw_dump is not None and not streamed and length:
                escaped_extents += (fields[11] == b'1' if via_template or via_module else
                                    check_raw_extent(raw_dump, offset, length, fields, ordinal, page_id))
                checked_extents += 1
            if raw_dump is not None and not streamed and len(fields) == 14:
                # page_fields also requires a canonical zero on zero-length extents.
                checked_sizes += 1
            if page_ids is not None:
                page_ids.add(page_id, ns, fields[2], fields[3] or None, revision=revision, content_model=fields[8],
                             timestamp=fields[6], contributor=fields[7], has_source=fields[10] == b'1', revision_size=int(fields[13]) if len(fields) == 14 else None)
            else:
                mark_page_id(seen_bands, page_id >> 10, page_id)
            if revision:
                observe_current_revision(revision_bands, revision, source='producer', require_unique=coverage is None or page_ids is not None)
            if remaining and fields[10] == b'1':
                remaining -= consume_fallback_title(fallback_titles, ns, fields[2])
            rows[ns] = rows.get(ns, 0) + 1
            if fields[3]:
                redirects[ns] = redirects.get(ns, 0) + 1
            if fields[10] == b'0':
                absent[ns] = absent.get(ns, 0) + 1
                if fields[3]:
                    absent_redirects[ns] = absent_redirects.get(ns, 0) + 1
            ordinal += 1
        range_counts = compressed_ranges.finish(stream, size) if streamed else None
        current = path.lstat()
        if not os.path.samestat(info, current) or (info.st_size, info.st_ctime_ns, info.st_mtime_ns) != (
                current.st_size, current.st_ctime_ns, current.st_mtime_ns):
            raise ValueError('Producer page index changed during inspection')
    if modules:
        raise ValueError(f'Module manifest has no stored Scribunto index row for page {next(iter(modules))}')
    if consumed != size:
        raise ValueError('Producer page index size changed during inspection')
    if coverage is not None and (ordinal != expected or digest.hexdigest() != coverage['page_index_sha256']):
        raise ValueError('Producer page index differs from sealed whole-edition coverage')
    if matched_reviews != len(reviewed_exclusions):
        raise ValueError('Reviewed exclusion absent from sealed producer index')
    if remaining:
        require_fallback_titles_matched(fallback_titles, 'sealed producer')
    if page_ids is not None:
        page_ids.seal(digest.hexdigest())
    return dict(page_index_sha256=digest.hexdigest(), input_pages=ordinal,
                **({'reviewed_xml_main_redirects':edges.finish()} if edges is not None else {}),
                **({'reviewed_page_identities_sha256':identities.finish()} if identities is not None else {}),
                **({'reviewed_text_ranges':text_ranges.finish(absolute=not streamed or text_frames is not None)} if text_ranges is not None else {}),
                distinct_revision_id_rows=sum(bits.bit_count() for bits in revision_bands.values()),
                **({'module_source':dict(matched_rows=module_count, declared_digests=module_proofs,
                                        raw_dump_digests_checked=module_raw_rows)} if modules is not None else {}),
                **({'module_redirects':module_redirects.finish()} if module_redirects is not None else {}),
                **({'template_source':templates.finish(size, digest.digest())} if templates is not None else {}),
                **({'compressed_text_ranges':range_counts} if streamed else {}),
                **({'highest_stream_id':highest_stream_id} if streamed and coverage is None else {}),
                **({'raw_source_extents_checked':checked_extents, 'raw_escaped_extents_checked':escaped_extents,
                    'raw_revision_sizes_checked':checked_sizes}
                   if raw_dump is not None and not streamed else {}),
                **({'revision_size_proof_rows':page_ids.size_proof_rows} if page_ids is not None else {}),
                namespace_rows={str(k):v for k,v in rows.items()},
                redirect_rows={str(k):v for k,v in redirects.items()},
                rows_without_source={str(k):v for k,v in absent.items()},
                redirect_rows_without_source={str(k):v for k,v in absent_redirects.items()})

@contextmanager
def selected_sql_input(path, edition, date, files, table, *, wire_digest=False, size_limit=None):
    """Yield the verified, rewound descriptor; bind its pathname until the last read."""
    import zlib
    from audit_checkpoint import file_binding
    label = table.capitalize() + ' SQL'
    name = f'{edition}-{date}-{table}.sql.gz'
    selected = [row for row in files if tuple(row[:3]) == (edition, date, name)]
    if path.name != name or len(selected) != 1:
        raise ValueError(f'{label} not selected by edition source inventory')
    size, sha1 = selected[0][3:]
    before = file_binding(path)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_size != size or not os.path.samestat(info, path.lstat())
                or (size_limit is not None and not 0 < size <= size_limit)):
            raise ValueError(f'{label} size or type differs from selected inventory')
        sha256 = None
        if wire_digest:
            source, wire = hashlib.sha1(), hashlib.sha256()
            while block := stream.read(1024 * 1024):
                source.update(block)
                wire.update(block)
            measured, sha256 = source.hexdigest(), wire.hexdigest()
        else:
            measured = hashlib.file_digest(stream, 'sha1').hexdigest()
        if measured != sha1:
            raise ValueError(f'{label} digest differs from selected inventory')
        stream.seek(0)
        try:
            yield stream, sha1, sha256
        except (EOFError, zlib.error) as error:
            raise ValueError(f'Invalid compressed {table} SQL') from error
        if file_binding(path) != before:
            raise ValueError(f'{label} changed during comparison')


class ExportSqlRows(PageIdMembership):
    """Packed identities supplied by the original XML, never a Writer index."""
    identity_source = 'XML'

    def __init__(self, registry=None, *, compare_redirects=False):
        super().__init__(retain_xml=False, track_sql_titles=True, namespace_registry=registry,
                         track_redirect_targets=compare_redirects, track_route_pages=compare_redirects)

    def compare_page_sql(self, records, *, observe_page=None):
        return self._compare_sql_rows(records, observe_page, 'original XML')


def verify_source_page_sql(path, edition, date, files, producer_ids, *, observe_page=None):
    import category_tree_snapshot
    with selected_sql_input(path, edition, date, files, 'page') as (stream, sha1, _):
        columns = ('page_id', 'page_namespace', 'page_latest', 'page_is_redirect', 'page_content_model', 'page_len', 'page_title')
        proof = producer_ids.compare_page_sql(category_tree_snapshot.rows(stream, columns, table=b'page'), observe_page=observe_page)
    return dict(proof, page_sql_sha1=sha1)
