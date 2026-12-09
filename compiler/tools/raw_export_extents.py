"""Bind raw page-index offsets to physical main text in a single 0.11 export."""
import hashlib
import re
import struct
from xml.parsers import expat

EXPORT = 'http://www.mediawiki.org/xml/export-0.11/'
_ROW = struct.Struct('>QQQQ')
_IDENTITY = struct.Struct('>QQ')
_CONTEXT = struct.Struct('>QQQ')  # page, revision, byte length of the following model
_SIZE = struct.Struct('>QQQ')  # page, revision, claimed decoded size
_ROUTE = struct.Struct('>QIQ')  # page, namespace, byte length of the following title
_MASK = (1 << 256) - 1


def observe_current_revision(bands, revision, *, source, require_unique=True):
    """Record a known positive wiki-wide ID without allocating up to its numeric value."""
    band, bit = revision >> 10, 1 << (revision & 1023)
    mask = bands.get(band, 0)
    if require_unique and mask & bit:
        raise ValueError(f'Duplicate {source} current revision ID {revision}')
    bands[band] = mask | bit


def read_extent_chunks(stream, length, label):
    while length:
        data = stream.read(min(length, 65536))
        if not data:
            raise ValueError(f'Truncated {label}')
        length -= len(data)
        yield data


def decode_extent(stream, length, consume, label, *, needs_decode=True):
    # Like the index Writer, decode only the XML references and preserve
    # literal CR bytes. Never allow an XML subtree to discard a page suffix.
    parser = expat.ParserCreate('UTF-8')
    parser.Parse(b'<text>', False)
    def markup(*_):
        raise ValueError(f'Unexpected XML markup inside {label}')
    parser.StartElementHandler = parser.EndElementHandler = parser.CommentHandler = markup
    parser.ProcessingInstructionHandler = parser.StartCdataSectionHandler = markup
    if consume is not None:
        parser.CharacterDataHandler = lambda text: consume(text.encode())
    escaped = False
    try:
        for data in read_extent_chunks(stream, length, label):
            escaped = escaped or b'&' in data
            if escaped and not needs_decode:
                raise ValueError(f'Indexed decode flag disagrees with {label}')
            parser.Parse(data.replace(b'\r', b'&#13;') if consume is not None else data, False)
        parser.EndElementHandler = None
        parser.Parse(b'</text>', True)
    except expat.ExpatError as e:
        raise ValueError(f'Invalid XML in {label}') from e
    if escaped != needs_decode:
        raise ValueError(f'Indexed decode flag disagrees with {label}')


def canonical_slot_size(value):
    if value and len(value) <= 20 and value.isascii() and value.isdigit() and (value == '0' or value[0] != '0'):
        size = int(value)
        if size < 1 << 64:
            return size
    return None


def writer_newline(parser, chunk, offset):
    # Expat reports literal CR, CRLF and LF as LF. The Writer decodes XML
    # references but preserves physical newlines. Never rewrite &#10;.
    if offset < 0:  # the CR was the last byte of a previous feed
        chunk, offset = parser.GetInputContext(), 0
        if not chunk:
            raise ValueError('Missing raw XML input bytes for main text measurement')
    if chunk.startswith(b'\r', offset):
        return '\r\n' if chunk.startswith(b'\r\n', offset) else '\r'
    return '\n'


def require_text_digest(claim, actual, label, page_id):
    if not re.fullmatch('[0-9a-z]{1,31}', claim) or int(claim, 36) != actual:
        raise ValueError(f'Stored {label} SHA-1 differs in raw XML at page ID {page_id}')


class TextRangeSum:
    """Order-independent receipt for unique current page/revision owners.

    A stream-relative index without a frame map can attest only the length and
    flags, not the position. Both sides use start=0 for that weaker check.
    Empty text has no first byte (and is distinct from an unavailable body).
    """
    row = struct.Struct('>QQQQBB')

    def __init__(self):
        self.value = 0

    def observe(self, page, revision, start, length, stored, decode):
        row = self.row.pack(page, revision, start if length else 0, length, stored, decode)
        self.value += int.from_bytes(hashlib.sha256(row).digest(), 'big')

    def hexdigest(self):
        return f'{self.value & _MASK:064x}'


class OriginalTextSlices:
    """Compare absolute Writer slices with an original XML stream, not staged frames.

    Both sides already enforce unique page and revision IDs. Keep a fingerprint
    per occupied 1024-ID band, not another per-page table or an unpacked dump.
    """
    def __init__(self):
        self.bands = {}
        self.max_end = self.nonempty = self.escaped = self.empty = 0

    def observe(self, page, revision, start, length, decode):
        self.max_end = max(self.max_end, start + length)
        # Empty slices can use any in-bounds sentinel. There is no first byte.
        row = _ROW.pack(page, revision, start if length else 0, length) + bytes((decode,))
        band = page >> 10
        self.bands[band] = self.bands.get(band, 0) ^ int.from_bytes(hashlib.sha256(row).digest(), 'big')
        self.nonempty += bool(length)
        self.empty += not length
        self.escaped += decode

    def compare(self, index, xml_size):
        if index.max_end > xml_size:
            raise ValueError('Producer extent is outside the original XML')
        if self.bands != index.bands:
            band = next(k for k in self.bands.keys() | index.bands.keys() if self.bands.get(k) != index.bands.get(k))
            raise ValueError(f'Original XML text coordinates or decode flags differ in page IDs {band<<10}–{(band<<10)+1023}')
        return dict(nonempty=self.nonempty, zero_length=self.empty, needs_decode=self.escaped, xml_bytes=xml_size)


class ExtentOwners:
    """Order-independent fingerprint; no second page table or copy of the dump."""
    def __init__(self):
        self.count = self.total = self.empty_count = self.empty_total = 0
        self.measured_slots = self.measured_bytes = 0
        self.main_text_digests = self.single_main_digests = 0
        self.routes = self.redirects = self.route_sum = 0
        self.absent_count = self.absent_total = 0
        self.contexts = self.context_sum = self.contributor_sum = 0

        # Only proof-bearing index rows need a size comparison. One bit per
        # such ID in each occupied band; never keep a second page/size table.
        self.size_pages = {}
        self.sizes = self.size_sum = 0

    def add_size(self, page_id, revision, size):
        digest = hashlib.sha256(_SIZE.pack(page_id, revision, size)).digest()
        self.size_sum = (self.size_sum + int.from_bytes(digest, 'big')) & _MASK
        self.sizes += 1

    def add(self, page_id, revision, start, length, *, has_source=True, proved_size=None):
        if proved_size is not None:
            band = page_id >> 10
            self.size_pages[band] = self.size_pages.get(band, 0) | (1 << (page_id & 1023))
            self.add_size(page_id, revision, proved_size)
        if length:
            value = hashlib.sha256(_ROW.pack(page_id, revision, start, length)).digest()
            self.total = (self.total + int.from_bytes(value, 'big')) & _MASK
            self.count += 1
        else:
            # There is no byte to address. Empty sentinels can use different
            # in-range offsets; bind the page/revision, not a fictitious slice.
            value = int.from_bytes(hashlib.sha256(_IDENTITY.pack(page_id, revision)).digest(), 'big')
            self.empty_total = (self.empty_total + value) & _MASK
            self.empty_count += 1
            if not has_source:
                self.absent_total = (self.absent_total + value) & _MASK
                self.absent_count += 1

    def add_route(self, page_id, namespace, title, target):
        # Separately frame the title: ("ab","c") must not equal ("a","bc").
        h = hashlib.sha256(_ROUTE.pack(page_id, namespace, len(title)))
        h.update(title)
        h.update(target)
        self.route_sum = (self.route_sum + int.from_bytes(h.digest(), 'big')) & _MASK
        self.routes += 1
        self.redirects += bool(target)

    def add_context(self, page_id, revision, model, timestamp, contributor):
        h = hashlib.sha256(_CONTEXT.pack(page_id, revision, len(model)))
        h.update(model)
        h.update(timestamp)
        self.context_sum = (self.context_sum + int.from_bytes(h.digest(), 'big')) & _MASK
        # Keep the existing model/stamp receipt stable. Never retain or print
        # contributors: hash the exact Writer field with its revision owner.
        user = hashlib.sha256(_IDENTITY.pack(page_id, revision))
        user.update(contributor)
        self.contributor_sum = (self.contributor_sum + int.from_bytes(user.digest(), 'big')) & _MASK
        self.contexts += 1

    def match(self, index):
        if (self.count, self.total) != (index.count, index.total):
            raise ValueError(f'Producer index differs from raw XML main text extent owners '
                             f'(XML {self.count}, index {index.count} nonempty)')
        if (self.empty_count, self.empty_total) != (index.empty_count, index.empty_total):
            raise ValueError(f'Producer index differs from raw XML zero-length page/revision owners '
                             f'(XML {self.empty_count}, index {index.empty_count})')
        if (self.absent_count, self.absent_total) != (index.absent_count, index.absent_total):
            raise ValueError(f'Producer index differs from raw XML source availability '
                             f'(XML {self.absent_count}, index {index.absent_count} unavailable)')
        if (self.routes, self.redirects, self.route_sum) != (index.routes, index.redirects, index.route_sum):
            raise ValueError(f'Producer index differs from raw XML page routes '
                             f'(XML {self.routes} pages/{self.redirects} redirects, index {index.routes}/{index.redirects})')
        if (self.contexts, self.context_sum) != (index.contexts, index.context_sum):
            raise ValueError(f'Producer index differs from raw XML revision context '
                             f'(XML {self.contexts}, index {index.contexts} rows)')
        if self.contributor_sum != index.contributor_sum:
            raise ValueError('Producer index differs from raw XML revision contributor')
        if (self.sizes, self.size_sum) != (index.sizes, index.size_sum):
            raise ValueError('Producer index differs from raw XML revision size declarations')
        return self.count

    def compare_export(self, stream, expected_database):
        physical = export_extents(stream, expected_database=expected_database, page_routes=True,
                                  size_pages=self.size_pages)
        physical.match(self)
        return dict(physical.receipt(), distinct_current_revision_ids=physical.count + physical.empty_count)

    def receipt(self):
        receipt = dict(nonempty=self.count, sha256_sum_be_u64x4=f'{self.total:064x}',
                       zero_length_rows=self.empty_count, zero_length_sha256_sum_be_u64x2=f'{self.empty_total:064x}',
                       stored_empty_rows=self.empty_count-self.absent_count, unavailable_rows=self.absent_count,
                       unavailable_sha256_sum_be_u64x2=f'{self.absent_total:064x}')
        if self.single_main_digests:
            receipt['matched_single_main_revision_sha1_rows'] = self.single_main_digests
        if self.measured_slots:
            receipt.update(matched_main_text_size_rows=self.measured_slots, matched_main_text_bytes=self.measured_bytes)
        if self.main_text_digests:
            receipt['matched_main_text_sha1_rows'] = self.main_text_digests
        if self.routes:
            receipt.update(matched_page_routes=self.routes, redirect_routes=self.redirects, page_route_sha256_sum=f'{self.route_sum:064x}')
        if self.contexts:
            receipt.update(matched_revision_contexts=self.contexts, revision_context_sha256_sum=f'{self.context_sum:064x}',
                           revision_contributor_sha256_sum=f'{self.contributor_sum:064x}')
        if self.sizes:
            receipt.update(matched_size_declarations=self.sizes, size_declaration_sha256_sum=f'{self.size_sum:064x}')
        return receipt


def export_extents(stream, *, expected_database=None, page_routes=False, size_pages=None):
    """Measure byte indices in the parser input, not decoded UTF-8 lengths.

    Only direct main revision text is indexed. A self-closing or empty tag
    supplies no physical payload; a side slot or external location cannot
    supply one on behalf of the main slot. With page_routes, bind each
    page ID to its own decoded title, namespace and redirect target, and
    its current revision to the model, timestamp and contributor. size_pages
    selects index rows that additionally claim a declared main wikitext size;
    read the direct XML fields for those rows, not every page with a size.
    In that same pass check each stored main slot's canonical text/@bytes
    and any nonempty direct text/@sha1, regardless of its content model.
    Only an independently matched single-main wikitext size declaration lets a direct revision digest vouch for that text.
    The index scan checks decoded payload lengths separately.
    """
    if size_pages and not page_routes:
        raise ValueError('Raw XML size declarations require revision context')
    prefix = EXPORT + '}'
    root_path = [prefix + 'mediawiki']
    site_path = root_path + [prefix + 'siteinfo']
    db_path = site_path + [prefix + 'dbname']
    page_path = root_path + [prefix + 'page']
    rev_path = page_path + [prefix + 'revision']
    pid_path = page_path + [prefix + 'id']
    rid_path = rev_path + [prefix + 'id']
    revision_bands = {}  # one mask per occupied band; do not retain pages or revision bodies
    text_path = rev_path + [prefix + 'text']
    contributor_path = rev_path + [prefix + 'contributor']
    name_path = contributor_path + [prefix + 'username']
    ip_path = contributor_path + [prefix + 'ip']
    actor_tags = {'username':name_path[-1], 'ip':ip_path[-1]}
    model_path = rev_path + [prefix + 'model']
    format_path = rev_path + [prefix + 'format']
    sha1_path = rev_path + [prefix + 'sha1']
    content_tag = prefix + 'content'
    space_attr = 'http://www.w3.org/XML/1998/namespace}space'
    check_size = eligible_size = seen_format = False
    declared_size = slot_size = None
    measured = 0
    stamp_path = rev_path + [prefix + 'timestamp']
    title_path = page_path + [prefix + 'title']
    ns_path = page_path + [prefix + 'ns']
    redirect_path = page_path + [prefix + 'redirect']
    route_tags = {'title':title_path[-1], 'ns':ns_path[-1], 'redirect':redirect_path[-1]}
    context_tags = {'model':model_path[-1], 'timestamp':stamp_path[-1], 'contributor':contributor_path[-1]}
    name = ip = None
    seen_contributor = withheld_contributor = False
    model = timestamp = title = namespace = target = None
    parser = expat.ParserCreate(namespace_separator='}')
    path = []
    owners = ExtentOwners()
    page_id = revision = start_byte = None
    materialized = False
    empty_size = None
    seen_revision = seen_text = False
    main_digest = declared_sha1 = stored_digest = revision_sha1 = None
    feed_start = 0
    field_parts = None
    seen_site = seen_db = False
    db_length = 0

    def database_chars(chars):
        nonlocal db_length
        if not expected_database.startswith(chars, db_length):
            raise ValueError(f'Raw source differs from selected raw XML database {expected_database!r}')
        db_length += len(chars)

    def first(*_):
        nonlocal start_byte
        start_byte = parser.CurrentByteIndex
        # Only the first event's byte position is needed, even on huge pages.
        parser.CharacterDataHandler = parser.DefaultHandler = None

    def measure_chars(chars):
        nonlocal start_byte, measured
        at = parser.CurrentByteIndex
        if start_byte is None:
            start_byte = at
        if chars == '\n':
            chars = writer_newline(parser, chunk, at - feed_start)
        if main_digest is None and chars.isascii():
            measured += len(chars)
        else:
            data = chars.encode('utf-8')
            measured += len(data)
            if main_digest is not None:
                main_digest.update(data)

    def measurement_markup(*_):
        raise ValueError('Unexpected markup in raw XML main text SHA-1 or size input')

    def revision_chars(chars):
        nonlocal revision_sha1
        if len(revision_sha1) + len(chars) > 31:
            raise ValueError('Oversized raw XML revision SHA-1')
        revision_sha1 += chars

    def opening(tag, attrs):
        nonlocal page_id, revision, start_byte, field_parts, seen_revision, seen_text, materialized
        nonlocal seen_site, seen_db, title, namespace, target, empty_size, model, timestamp
        nonlocal name, ip, seen_contributor, withheld_contributor
        nonlocal eligible_size, seen_format, declared_size, check_size, main_digest, declared_sha1
        nonlocal stored_digest, revision_sha1, slot_size, measured
        if expected_database is not None:
            if path == root_path and not seen_site and tag != site_path[-1]:
                raise ValueError('Missing initial raw XML site database')
            if path == root_path and tag.rpartition('}')[2] == 'siteinfo':
                if seen_site or tag != site_path[-1]:
                    raise ValueError('Ambiguous raw XML site database')
                seen_site = True
            elif path == site_path and tag.rpartition('}')[2] == 'dbname':
                if seen_db or tag != db_path[-1]:
                    raise ValueError('Ambiguous raw XML site database')
                seen_db = True
                parser.CharacterDataHandler = database_chars
            elif path == db_path:
                raise ValueError('Nested element in raw XML database')
        if check_size and path == sha1_path:
            raise ValueError('Nested raw XML revision SHA-1')
        if field_parts is not None:
            raise ValueError('Nested raw XML page or revision field')
        if page_routes and path == page_path and tag != route_tags.get(tag.rpartition('}')[2], tag):
            raise ValueError('Misowned raw XML page route field')
        if page_routes and path == rev_path and tag != context_tags.get(tag.rpartition('}')[2], tag):
            raise ValueError('Misowned raw XML revision context')
        if page_routes and path == contributor_path and tag != actor_tags.get(tag.rpartition('}')[2], tag):
            raise ValueError('Misowned raw XML revision contributor field')
        if page_routes and path == redirect_path:
            raise ValueError('Nested raw XML page redirect')
        if path == text_path:
            raise ValueError('Unexpected nested element in raw XML main text')
        if check_size and len(path) >= len(rev_path) and path[len(rev_path)-1] == rev_path[-1]:
            # The optional producer proof is for a single main slot, never a
            # side content element or fields supplied by a nested slot.
            if tag == content_tag or (tag in (text_path[-1], format_path[-1], model_path[-1]) and path != rev_path):
                eligible_size = False
        path.append(tag)
        if len(path) == 1:
            if path != root_path or attrs.get('version') != '0.11':
                raise ValueError('Expected a complete raw XML 0.11 export')
        elif path == page_path:
            page_id = revision = model = timestamp = title = namespace = target = None
            seen_revision = seen_text = materialized = seen_contributor = withheld_contributor = False
            name = ip = None
            empty_size = declared_size = stored_digest = revision_sha1 = None
            check_size = seen_format = False
            eligible_size = True
        elif path == rev_path:
            if seen_revision:
                raise ValueError('Multiple raw XML revisions in a current page')
            seen_revision = True
        elif path == pid_path or path == rid_path:
            if (page_id if path == pid_path else revision) is not None:
                raise ValueError('Duplicate raw XML page or revision ID')
            field_parts = []
            parser.CharacterDataHandler = field_parts.append
        elif page_routes and (path == title_path or path == ns_path):
            if (title if path == title_path else namespace) is not None:
                raise ValueError('Duplicate raw XML page route field')
            field_parts = []
            parser.CharacterDataHandler = field_parts.append
        elif page_routes and path == contributor_path:
            if seen_contributor:
                raise ValueError('Duplicate raw XML revision contributor')
            seen_contributor = True
            withheld_contributor = 'deleted' in attrs
        elif page_routes and (path == name_path or path == ip_path):
            if (name if path == name_path else ip) is not None:
                raise ValueError('Duplicate raw XML revision contributor field')
            field_parts = []
            parser.CharacterDataHandler = field_parts.append
        elif page_routes and (path == model_path or path == stamp_path):
            if (model if path == model_path else timestamp) is not None:
                raise ValueError('Duplicate raw XML revision context')
            field_parts = []
            parser.CharacterDataHandler = field_parts.append
        elif check_size and path == sha1_path:
            if revision_sha1 is not None:
                raise ValueError('Duplicate raw XML revision SHA-1')
            revision_sha1 = ''
            parser.CharacterDataHandler = None if 'deleted' in attrs else revision_chars
        elif check_size and path == format_path:
            eligible_size = eligible_size and not seen_format
            seen_format = True
            field_parts = []
            parser.CharacterDataHandler = field_parts.append
        elif page_routes and path == redirect_path:
            if target is not None or not attrs.get('title'):
                raise ValueError('Invalid raw XML page redirect target')
            target = attrs['title'].encode('utf-8')
        elif path == text_path:
            if seen_text:
                raise ValueError('Ambiguous raw XML main text owner')
            seen_text = True
            start_byte = slot_size = None
            measured = 0
            if 'deleted' not in attrs and 'location' not in attrs:
                slot_size = canonical_slot_size(attrs.get('bytes')) if page_routes else None
                if check_size and attrs.get(space_attr) == 'preserve':
                    declared_size = slot_size
                empty_size = attrs.get('bytes', '0')
                declared_sha1 = attrs.get('sha1') if page_routes else None
                if declared_sha1 or declared_size is not None:
                    main_digest = hashlib.sha1()
                if main_digest is not None or slot_size is not None:
                    parser.CharacterDataHandler = measure_chars
                    parser.DefaultHandler = measurement_markup
                else:
                    parser.CharacterDataHandler = parser.DefaultHandler = first

    def closing(tag):
        nonlocal start_byte, page_id, revision, field_parts, materialized, title, namespace, model, timestamp
        nonlocal name, ip, eligible_size, check_size, main_digest, stored_digest
        if expected_database is not None:
            if path == db_path:
                parser.CharacterDataHandler = None
                if db_length != len(expected_database):
                    raise ValueError(f'Short raw XML database, expected {expected_database!r}')
            elif (path == site_path and not seen_db) or (path == root_path and not seen_site):
                raise ValueError('Missing raw XML database')
        if path == text_path:
            parser.CharacterDataHandler = parser.DefaultHandler = None
            # A no-inline-bytes placeholder with positive declared size is
            # unavailable, not an authenticated empty article.
            if empty_size is not None and (start_byte is not None or not empty_size.strip('0')):
                if main_digest is not None:
                    stored_digest = int.from_bytes(main_digest.digest(), 'big')
                    if declared_sha1:
                        require_text_digest(declared_sha1, stored_digest, 'main text', page_id)
                        owners.main_text_digests += 1
                if slot_size is not None:
                    if measured != slot_size:
                        raise ValueError(f'Stored main text differs from raw XML revision size declaration at page ID {page_id}')
                    owners.measured_slots += 1
                    owners.measured_bytes += measured
            main_digest = None
            if start_byte is not None:
                if page_id is None or revision is None:
                    raise ValueError('Missing raw XML main text extent owner')
                owners.add(page_id, revision, start_byte, parser.CurrentByteIndex - start_byte)
                materialized = True
            start_byte = None
        elif path == page_path:
            if not materialized:
                if page_id is None or revision is None:
                    raise ValueError('Missing raw XML zero-length page/revision owner')
                # No direct text (or a suppressed/external slot) has no
                # stored source. A direct empty element can witness a real
                # empty page, but cannot supply a positive claimed byte size.
                if empty_size is not None and not (empty_size.isascii() and empty_size.isdigit()):
                    raise ValueError('Invalid raw XML byte size on empty main text')
                stored = empty_size is not None and not empty_size.strip('0')
                owners.add(page_id, revision, 0, 0, has_source=stored)
            if page_routes:
                if not title or namespace is None:
                    raise ValueError('Missing raw XML page route field')
                owners.add_route(page_id, namespace, title, target or b'')
                if not model or not timestamp:
                    raise ValueError('Missing raw XML revision context')
                # parsePageCapture selects username (including a present
                # empty one), then IP, then the empty string; not the ID.
                owners.add_context(page_id, revision, model, timestamp, name if name is not None else ip or b'')
                if check_size and eligible_size and seen_format and model == b'wikitext' and declared_size is not None:
                    owners.add_size(page_id, revision, declared_size)
                    if revision_sha1 and stored_digest is not None:
                        require_text_digest(revision_sha1, stored_digest, 'revision', page_id)
                        owners.single_main_digests += 1
        elif check_size and path == sha1_path:
            parser.CharacterDataHandler = None
        elif field_parts is not None:
            parser.CharacterDataHandler = None
            text = ''.join(field_parts)
            if path == title_path:
                title = text.encode('utf-8')
            elif path == name_path or path == ip_path:
                if withheld_contributor and text:
                    raise ValueError('Contradictory withheld raw XML revision contributor')
                if path == name_path: name = text.encode()
                else: ip = text.encode()
            elif path == format_path:
                eligible_size = eligible_size and text == 'text/x-wiki'
            elif path == model_path:
                model = text.encode('utf-8')
            elif path == stamp_path:
                timestamp = text.encode('utf-8')
            elif path == ns_path:
                value = text.strip(' \t\r\n')
                digits = value.lstrip('0') or '0'
                if not value.isascii() or not value.isdigit() or len(digits) > 10 or int(digits) >= 1 << 32:
                    raise ValueError('Invalid raw XML page namespace')
                namespace = int(digits)
            else:
                digits = text.strip(' \t\r\n').lstrip('0')
                if not digits.isascii() or not digits.isdigit() or len(digits) > 20 or int(digits) >= 1 << 64:
                    raise ValueError('Invalid raw XML page or revision ID')
                if path == pid_path:
                    page_id = int(digits)
                    check_size = bool(size_pages and size_pages.get(page_id >> 10, 0) & (1 << (page_id & 1023)))
                else:
                    revision = int(digits)
                    observe_current_revision(revision_bands, revision, source='raw XML')
            field_parts = None
        path.pop()

    def refuse_dtd(*_):
        raise ValueError('Unexpected DTD in raw XML export')

    parser.StartElementHandler = opening
    parser.EndElementHandler = closing
    parser.StartDoctypeDeclHandler = refuse_dtd
    try:
        while chunk := stream.read(65536):
            parser.Parse(chunk, False)
            feed_start += len(chunk)
        parser.Parse(b'', True)
    except expat.ExpatError as error:
        raise ValueError(f'Invalid raw XML export: {error}') from error
    return owners
