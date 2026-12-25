"""Verify dictionary member selection and source-page accounting for a finished edition."""
from collections import defaultdict
from contextlib import nullcontext
import gzip
import hashlib
import io
import json
import os
import re
import stat
import zlib
from pathlib import Path

from build_disk_limits import FEATURE_MEMBER_KINDS
from page_index_audit import (HEADERS as STREAM_INDEX_HEADERS, MAX_LINE_BYTES, consume_fallback_title,
                              index_uint, require_fallback_titles_matched)


REVIEWED_SOURCE_PAGE_COUNTS = Path(__file__).with_name('reviewed_source_page_counts.json')
MAX_LANGUAGE_CATALOG_BYTES = 16 * 1024 * 1024  # frontend/languages.zig and the native language API
MAX_PAGE_COVERAGE_BYTES = 64 * 1024
MAX_NAMESPACE_COVERAGE_BYTES = 8 * 1024 * 1024


def read_language_registry(path):
    """Use the same input size ceiling as blob_build.loadLanguageRegistry."""
    limit = 32 * 1024 * 1024
    size = path.stat().st_size
    if size > limit:
        raise ValueError('Oversized language registry')
    with path.open('rb') as f:
        data = f.read(size + 1)
    if len(data) != size:
        raise ValueError('Changed language registry size')
    return data


def registry_content_language(raw, expected, *, required=False):
    # Registry.addTsv recognizes an optional, unique LF-delimited ASCII
    # comment. Other line separators and indented lookalikes are not markers.
    language = None
    for row in re.finditer(rb'^# content-language\t([^\n]*)', raw, re.MULTILINE):
        code = row[1]
        if language is not None or not re.fullmatch(rb'[A-Za-z0-9-]+', code):
            raise ValueError('Invalid or repeated language registry content language')
        language = code.decode('ascii')
    if (required and language is None) or (language is not None and expected is not None and language != expected):
        raise ValueError('Selected language registry content language differs from its authority')
    return language


def validate_page_coverage_record(record, root, *, start=0, limit=None, expected=None, offset=0,
                                  source_pages=None, require_total=False):
    if not isinstance(record,dict) or type(record.get('version')) is not int or record['version']!=1:
        raise ValueError(f'Invalid page coverage version: {root}')
    required={'version','start_page','requested_limit','pages_seen','index_byte_offset','page_index_identity'}
    if not required.issubset(record):
        raise ValueError(f'Missing required page coverage fields: {root}')
    for key in ('start_page','pages_seen','index_byte_offset'):
        if type(record.get(key)) is not int or record[key]<0:
            raise ValueError(f'Invalid page coverage {key}: {root}')
    identity=record.get('page_index_identity')
    if not isinstance(identity,dict) or any(type(identity.get(k)) is not int for k in ('device_major','device_minor','inode','size','mtime_ns')):
        raise ValueError(f'Invalid page index identity: {root}')
    if 'page_index_sha256' in record:
        digest = record['page_index_sha256']
        if not isinstance(digest, str) or not re.fullmatch('[a-f0-9]{64}', digest):
            raise ValueError(f'Invalid page index digest: {root}')
        if expected is not None and 'sha256' in expected and digest != expected['sha256']:
            raise ValueError(f'Page index digest mismatch: {root}')
    requested=record.get('requested_limit')
    if requested is not None and (type(requested) is not int or requested<0):
        raise ValueError(f'Invalid requested page limit: {root}')
    if record['start_page']!=start or requested!=limit or record['index_byte_offset']!=offset:
        raise ValueError(f'Page selection mismatch: {root}')
    count=limit if limit is not None else (expected['rows'] if expected is not None else source_pages)
    if count is not None and record['pages_seen']!=count:
        raise ValueError(f'Incomplete page coverage: {root}')
    if expected is not None and identity!=expected['identity']:
        raise ValueError(f'Page index identity mismatch: {root}')
    if require_total:
        total=record.get('expected_input_pages')
        if type(total) is not int or total<0 or record['pages_seen']!=total:
            raise ValueError(f'Unverified total page coverage: {root}')
        if 'page_index_rows' in record and (type(record['page_index_rows']) is not int or record['page_index_rows']!=total):
            raise ValueError(f'Inconsistent index page total: {root}')
    return record


def _inventory_digest(rows):
    return hashlib.sha256(json.dumps(sorted(rows), separators=(',', ':')).encode('ascii')).hexdigest()


def require_dated_member(wiki, date, name):
    # Undated legacy names don't declare an identity. A dated name does,
    # independently of the edition/date columns and their inventory digest.
    # Page dump names also declare their project when it is not a Wiktionary.
    # Dated Wikimedia SQL table names do too (e.g. commonswiki image SQL).
    # Do not interpret arbitrary local archive aliases as Wikimedia dump names.
    dated = (re.match(r'^([a-z0-9_-]+wiktionary)-([0-9]{8})-', name)
             or re.match(r'^([A-Za-z0-9_-]+)-([0-9]{8})-pages-[A-Za-z0-9-]+\.xml(?:[.-]|$)', name)
             or re.fullmatch(r'([a-z0-9_-]*wiki[a-z]*)-([0-9]{8})-[a-z][a-z0-9_]*\.sql\.gz', name))
    if dated and dated.groups() != (wiki, date):
        raise ValueError('Dump filename differs from the selected edition or generation')


def selected_page_ranges(names):
    """Reject duplicate XML coverage declared by member names; holes are legal."""
    names = frozenset(names)
    bounds = {}
    for name in names:
        match = re.fullmatch(r'(.*-pages-meta-current)([0-9]*)\.xml(?:-p([0-9]+)p([0-9]+))?\.bz2', name)
        if not match:
            continue
        stem, part, low, high = match.groups()
        # A complete dump and its partitions are alternative representations,
        # as are a complete numbered part and ranges of that particular part.
        if (part and stem + '.xml.bz2' in names) or (low is not None and stem + part + '.xml.bz2' in names):
            raise ValueError(f'Selected XML includes a complete member and its partition: {name}')
        if low is not None:
            bounds[name] = int(low), int(high)
    previous = -1
    for low, high in sorted(bounds.values()):
        if low > high or low <= previous:
            raise ValueError(f'Invalid or overlapping selected XML page ranges: {low}..{high}')
        previous = high
    return bounds


def _verify_source_files(manifest, inputs, expected):
    rows = inputs.get('files') if isinstance(inputs, dict) else None
    if not isinstance(rows, list) or not rows:
        raise ValueError('Publication has no source inventory')
    names = set()
    for row in rows:
        if (not isinstance(row, list) or len(row) != 5 or row[:2] != [manifest.get('edition'), manifest.get('date')]
                or not isinstance(row[2], str) or not re.fullmatch(r'[A-Za-z0-9_.-]+', row[2]) or row[2] in ('.', '..')
                or type(row[3]) is not int or row[3] <= 0 or not isinstance(row[4], str)
                or not re.fullmatch(r'[a-f0-9]{40}', row[4]) or row[2] in names):
            raise ValueError('Invalid publication source inventory row')
        require_dated_member(row[0], row[1], row[2])
        names.add(row[2])
    if _inventory_digest(rows) != expected:
        raise ValueError('Publication source inventory differs from discovery')
    return names


def valid_auxiliary_digests(mapping):
    return isinstance(mapping, dict) and all(role and isinstance(value, str) and re.fullmatch('[0-9a-f]{64}', value)
                                             for role, value in mapping.items())


# State and build identities retain full native role/source authority. Use the
# existing prepared-seal metadata ceiling, not the small snapshot bound.
BUILD_ENVELOPE_MAX_BYTES = 64 * 1024 * 1024
NATIVE_ROLE_DETAILS_NAME = '.native-tool-roles.json.gz'
NATIVE_ROLE_DETAILS_KEY = 'native_tool_roles_details'


def _native_role_summary(roles):
    if not isinstance(roles, dict) or not all(isinstance(row, dict) for row in roles.values()):
        raise ValueError('Invalid native role provenance')
    return {name: {key: value for key, value in row.items()
                   if key not in ('source_paths', 'source_payload_files')}
            for name, row in roles.items()}


def _read_native_role_details(root, reference, max_bytes):
    keys = {'version', 'member', 'size', 'sha256', 'decoded_size', 'decoded_sha256'}
    if (not isinstance(reference, dict) or set(reference) != keys
            or type(reference['version']) is not int or reference['version'] != 1
            or reference['member'] != NATIVE_ROLE_DETAILS_NAME
            or any(type(reference[key]) is not int or not 0 < reference[key] <= BUILD_ENVELOPE_MAX_BYTES
                   for key in ('size', 'decoded_size'))
            or reference['decoded_size'] > max_bytes or reference['size'] > max_bytes
            or any(not isinstance(reference[key], str) or not re.fullmatch('[0-9a-f]{64}', reference[key])
                   for key in ('sha256', 'decoded_sha256'))):
        raise ValueError('Invalid native role detail reference')
    path = Path(root) / NATIVE_ROLE_DETAILS_NAME
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as source:
        before = os.fstat(source.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_size != reference['size']:
            raise ValueError('Invalid native role detail member')
        encoded = source.read(reference['size'] + 1)
        after = os.fstat(source.fileno())
    fields = ('st_dev', 'st_ino', 'st_mode', 'st_size', 'st_mtime_ns', 'st_ctime_ns')
    linked = path.lstat()
    if (any(getattr(before, key) != getattr(after, key) or getattr(after, key) != getattr(linked, key)
            for key in fields) or len(encoded) != reference['size']
            or hashlib.sha256(encoded).hexdigest() != reference['sha256']):
        raise ValueError('Native role detail member changed')
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(encoded), mode='rb') as source:
            decoded = source.read(reference['decoded_size'] + 1)
    except (EOFError, OSError, zlib.error) as error:
        raise ValueError('Invalid native role detail encoding') from error
    if (len(decoded) != reference['decoded_size']
            or hashlib.sha256(decoded).hexdigest() != reference['decoded_sha256']):
        raise ValueError('Native role detail decoded identity differs')
    return json.loads(decoded.decode('utf-8'))


def restore_publication_build_identity(root, identity, *, max_bytes=BUILD_ENVELOPE_MAX_BYTES):
    """Recover full producing authority; runtime and state identities stay full."""
    if not isinstance(identity, dict) or NATIVE_ROLE_DETAILS_KEY not in identity:
        return identity
    roles = _read_native_role_details(root, identity[NATIVE_ROLE_DETAILS_KEY], max_bytes)
    if not same_build_value(identity.get('native_tool_roles'), _native_role_summary(roles)):
        raise ValueError('Native role detail summary differs')
    restored = dict(identity, native_tool_roles=roles)
    del restored[NATIVE_ROLE_DETAILS_KEY]
    return restored


def verify_source_inventory(manifest, expected, *, root=None):
    inputs = manifest.get('build_inputs') if isinstance(manifest, dict) else None
    names = _verify_source_files(manifest, inputs, expected)
    # The persisted compiler envelope and the embedded publication identity
    # must independently describe the selected dump files. Native role detail
    # compaction does not change the source inventory in either representation.
    sidecar = '.build-inputs.json'
    files = manifest.get('publication_files')
    if root is not None and isinstance(files, dict) and sidecar in files:
        saved = read_sealed_report(root/sidecar, files[sidecar], 64*1024*1024)
        _verify_source_files(manifest, saved, expected)
        for key in ('source', 'zig_sha256'):
            if key in inputs or key in saved:
                actual = saved.get(key)
                if not isinstance(actual, str) or not re.fullmatch('[a-f0-9]{64}', actual) or inputs.get(key) != actual:
                    raise ValueError('Saved compiler identity differs from publication: '+key)
        # The same dump bytes can compile with different routing providers.
        # These small fields are not affected by native tool-role compaction.
        for key in ('interwiki_map_sha256', 'auxiliary_snapshot_sha256'):
            if key not in inputs and key not in saved:
                continue
            actual = saved.get(key)
            valid = (valid_auxiliary_digests(actual) if key == 'auxiliary_snapshot_sha256' else
                     actual is None or isinstance(actual, str) and re.fullmatch('[0-9a-f]{64}', actual))
            if key not in saved or key not in inputs or not valid or actual != inputs[key]:
                raise ValueError('Saved routing inputs differ from publication: '+key)
        # Both callers supply the raw on-disk complete.json (before role
        # expansion), so compare even compact references and future recipe
        # fields. The file inventory alone is intentionally order independent.
        if saved.keys() != inputs.keys() or any(
                not same_build_value(value, inputs[key]) for key, value in saved.items() if key != 'files'):
            raise ValueError('Saved execution recipe differs from publication')
    if root is not None and (NATIVE_ROLE_DETAILS_KEY in inputs or
                             isinstance(files, dict) and NATIVE_ROLE_DETAILS_NAME in files):
        ref = inputs.get(NATIVE_ROLE_DETAILS_KEY)
        if (not isinstance(files, dict) or sidecar not in files or not isinstance(ref, dict)
                or not same_build_value(files.get(NATIVE_ROLE_DETAILS_NAME),
                                        {'size':ref.get('size'), 'sha256':ref.get('sha256')})):
            raise ValueError('Unbound native role detail publication member')
        restore_publication_build_identity(root, inputs)
    rows = inputs['files']
    # Dated WMF inputs declare their roles; pages-articles, for example, is
    # not a full-namespace source. Legacy inventories can name an XML directly.
    prefix = f"{manifest['edition']}-{manifest['date']}-"
    def page_input(name):
        if name.startswith(prefix):
            return re.fullmatch(r'pages-meta-current[0-9]*\.xml(?:-p[0-9]+p[0-9]+)?\.bz2', name[len(prefix):])
        return re.fullmatch(r'.+\.xml(?:(?:-p[0-9]+p[0-9]+)?\.bz2)?', name)
    if not any(map(page_input, names)):
        raise ValueError('Publication source inventory has no current XML page input')
    selected_page_ranges(names)
    review = reviewed_page_index(manifest, expected)
    for key, label in [('source_marker_cohort','source marker cohort'), ('direct_noun_lists','direct noun lists'),
                       ('word_class_senses','word class senses')]:
        if review and (scope := review.get(key)):
            current = f"{manifest['edition']}-{manifest['date']}-pages-meta-current.xml.bz2"
            if not any(name == current and sha1 == scope['xml_sha1'] for _, _, name, _, sha1 in rows):
                raise ValueError(f'Reviewed {label} differs from selected XML')
    if review and (scope := review.get('main_redirect_fragments')):
        name = f"{manifest['edition']}-{manifest['date']}-redirect.sql.gz"
        if not any(r[2] == name and r[4] == scope['redirect_sql_sha1'] for r in rows):
            raise ValueError('Reviewed redirect fragments differ from selected SQL')
    return review


def reviewed_xml_member(manifest, reviews=None):
    """A complete XML census is independent of SQL sidecars, not of other XML parts."""
    inputs = manifest.get('build_inputs')
    files = inputs.get('files') if isinstance(inputs, dict) else None
    if not isinstance(files, list) or not files:
        return None
    member = None
    for row in files:
        if not isinstance(row, list) or len(row) != 5 or not isinstance(row[2], str):
            return None
        if not row[2].endswith('.sql.gz'):
            if member is not None:
                return None
            member = row
    name = f"{manifest.get('edition')}-{manifest.get('date')}-pages-meta-current.xml.bz2"
    if member is None or member[:3] != [manifest.get('edition'), manifest.get('date'), name]:
        return None
    if reviews is None:
        reviews = json.loads(REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())
    census = reviews['single_xml_members'].get(name)
    return census if census and member[3:] == [census['size'], census['sha1']] else None


def reviewed_archive_census(items):
    if len(items) != 1:
        return None
    item = items[0]
    files = [[item[k] for k in ('wiki', 'date', 'name', 'size', 'sha1')]]
    census = reviewed_xml_member(dict(edition=item['wiki'], date=item['date'], build_inputs=dict(files=files)))
    return census if census and 'decoded_xml_sha256' in census else None


def verify_main_source_availability(census, unavailable):
    # Only individually measured standard main-namespace wikitext bodies,
    # with matching size and both original SHA-1s, establish this floor.
    limit = census['namespace_rows'].get('0', 0) - census['verified_main_wikitext_pages']
    if unavailable > limit:
        raise ValueError(f'Published main source availability differs from reviewed XML: at most {limit} unavailable, got {unavailable}')


def verify_xml_page_total(manifest, census):
    if 'input_pages' in manifest and (type(manifest['input_pages']) is not int or manifest['input_pages'] != census['pages']):
        raise ValueError(f"Publication input pages differ from reviewed XML: expected {census['pages']}, got {manifest['input_pages']}")


def reviewed_page_index(manifest, inventory_digest=None):
    """Look up independent counts after the caller has authenticated the selected inputs."""
    if inventory_digest is None:
        inventory_digest = _inventory_digest(manifest['build_inputs']['files'])
    reviews = json.loads(REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())
    review = reviews.get(inventory_digest)
    if review is not None:
        if (manifest['edition'], manifest['date']) != (review['edition'], review['date']):
            raise ValueError('Reviewed page index belongs to a different source generation')
        total = sum(review['namespace_rows'].values())
        if 'input_pages' in manifest and manifest['input_pages'] != total:
            raise ValueError(f'Publication input pages differ from reviewed source index: expected {total}, got {manifest["input_pages"]}')
    if 'input_pages' in manifest and (census := reviewed_xml_member(manifest, reviews)):
        verify_xml_page_total(manifest, census)
    return review


def read_reviewed_input(review, name):
    file = Path(__file__).with_name('testdata') / review[name]
    raw = file.read_bytes()
    if hashlib.sha256(raw).hexdigest() != review[name + '_sha256']:
        raise ValueError(f'Changed language record review: {file.name}')
    return raw


def match_fallback_index(stream, pending, source):
    """Consume unique (namespace, original title) witnesses on source-present rows."""
    remaining = sum(map(len, pending.values()))
    streamed = 0
    number = 0
    while remaining:
        line = stream.readline(MAX_LINE_BYTES + 1)
        if not line:
            break
        if len(line) > MAX_LINE_BYTES:
            raise ValueError(f'Oversized row in {source} index')
        raw = line.removesuffix(b'\n')
        if number == 0:
            streamed = int(raw in STREAM_INDEX_HEADERS)
        number += 1
        if not raw or raw.startswith(b'#'):
            continue
        fields = raw.split(b'\t', 11 + streamed)
        if len(fields) < 12 + streamed:
            raise ValueError(f'Invalid row in {source} index: {number}')
        ns = index_uint(fields[9 + streamed], 32, number)
        if fields[10 + streamed] == b'1':
            remaining -= consume_fallback_title(pending, ns, fields[2 + streamed])
    if remaining:
        require_fallback_titles_matched(pending, source)


def verify_fallback_sources(review, pending):
    """Consume the caller's unique fallback titles against the separately pinned index."""
    if pending and review and 'page_index' in review:
        with io.BytesIO(read_reviewed_input(review, 'page_index')) as stream:
            match_fallback_index(stream, pending, 'reviewed source')


def reviewed_language_records(review, *, sole_owners=None, main_sources=None, main_fragments=None, include_source_cohort=False):
    """Named owners in the reviewed compiler cases for this exact source."""
    if not review or 'language_cases' not in review:
        return None

    pages = {}
    fragments = review.get('main_redirect_fragments', {}).get('by_page_id')
    matched_ids = set()
    for line in read_reviewed_input(review, 'page_index').decode('utf-8').split('\n'):
        if line:
            row = line.split('\t')
            if row[9] == '0' and row[10] == '1':
                if main_sources is not None:
                    if row[2] in main_sources:
                        raise ValueError(f'Ambiguous reviewed main source: {row[2]!r}')
                    main_sources[row[2]] = row[3]
                if main_fragments is not None and fragments is not None and row[3]:
                    page_id = row[4]
                    if (page_id in matched_ids or not isinstance(fragments.get(page_id), str)
                            or row[2] in main_fragments):
                        raise ValueError('Dated main redirect differs from reviewed SQL page IDs')
                    main_fragments[row[2]] = (int(page_id), fragments[page_id])
                    matched_ids.add(page_id)
                if not row[3]:
                    pages[row[2]] = row
    if main_fragments is not None and fragments is not None and matched_ids != fragments.keys():
        raise ValueError('Reviewed SQL redirect absent from dated main pages')
    records = {}
    # Some compiler cases share one reviewed owner across all their pages.
    # Keep their original source files intact and still require each literal declaration.
    groups = [review]
    if 'single_owner_cases' in review:
        groups.append(review['single_owner_cases'])
    for group in groups:
        for case in json.loads(read_reviewed_input(group, 'language_cases')):
            title = case['title']
            page = pages[title]
            if len(case['raw'].encode()) != int(page[13]):
                raise ValueError(f'Source page differs: {title}')
            lines = set(case['raw'].split('\n'))
            owners = [(group['heading'], group['code'])] if group is not review else [(o['key'], o['code']) for o in case['records']]
            for heading, code in owners:
                if not code:
                    continue
                if '{{=' + code + '=}}' not in lines:
                    raise ValueError(f'Missing reviewed source heading: {title}')
                titles = records.setdefault(heading, {})
                if title in titles:
                    raise ValueError(f'Duplicate reviewed record: {heading}:{title}')
                titles[title] = (code, int(page[4]), int(page[5]))
                if group is not review and sole_owners is not None:
                    # These complete source cases have exactly one compiled
                    # language owner (not merely one reviewed sense).
                    sole_owners[title] = heading
    # A complete, separately reviewed source-marker cohort supplies positive
    # owner requirements only. A page may also belong to another language.
    if include_source_cohort and (cohort := review.get('source_marker_cohort')):
        ids = cohort['page_ids']
        if not ids or any(type(n) is not int or n <= 0 for n in ids) or ids != sorted(set(ids)):
            raise ValueError('Invalid source marker cohort IDs')
        pending = set(ids)
        titles = records.setdefault(cohort['heading'], {})
        for title, row in pages.items():
            page_id = int(row[4])
            if page_id in pending:
                item = (cohort['code'],page_id,int(row[5]))
                if titles.setdefault(title,item) != item:
                    raise ValueError(f'Contradictory source marker cohort at {title!r}')
                pending.remove(page_id)
        if pending:
            raise ValueError(f'Missing main source marker cohort page ID {min(pending)}')
    return records


def verify_whole_page_coverage(root, manifest):
    if 'input_pages' not in manifest and 'page_coverage_report' not in manifest:
        return  # Older output inventories can identify members without a source-page claim.
    name = 'page-coverage.json'
    total = manifest.get('input_pages')
    entry = manifest['publication_files'].get(name)
    if (manifest.get('page_coverage_report', name) != name or type(total) is not int
            or total < 0 or not isinstance(entry, dict)):
        raise ValueError('Publication has no matching whole-edition page coverage')
    report = read_sealed_report(root / name, entry, MAX_PAGE_COVERAGE_BYTES)
    validate_page_coverage_record(report, root, source_pages=total, require_total=True)
    verify_index_text_ranges(report, manifest)
    return report


def verify_index_text_ranges(report, manifest):
    if 'reviewed_text_ranges' not in report:
        return  # Older outputs did not retain this build observation.
    receipt = report['reviewed_text_ranges']
    census = reviewed_xml_member(manifest)
    expected = (census or {}).get('original_text_ranges')
    if (not expected or not report.get('page_index_sha256') or not isinstance(receipt,dict)
            or len(receipt) != 1 or not receipt.keys() <= {'shape_sum256','absolute_sum256'}
            or any(value != expected[key] for key,value in receipt.items())
            or report['pages_seen'] != census['pages']):
        raise ValueError('Published index text ranges differ from reviewed XML')


def _sealed_bytes(path, entry, limit):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise ValueError(f'Invalid publication report size or file type: {path.name}')
        data = stream.read(info.st_size + 1)
    if (len(data) != info.st_size or not isinstance(entry, dict) or type(entry.get('size')) is not int or entry['size'] != len(data)
            or hashlib.sha256(data).hexdigest() != entry.get('sha256')):
        raise ValueError(f'Coverage report differs from publication inventory: {path.name}')
    return data


def read_sealed_report(path, entry, limit):
    return json.loads(_sealed_bytes(path, entry, limit))


def same_build_value(left, right):
    # Do not coerce JSON booleans to integer counts or native option values.
    # Walk once without rendering two potentially large canonical envelopes.
    if type(left) is not type(right):
        return False
    if isinstance(left, dict):
        return left.keys() == right.keys() and all(same_build_value(value, right[key]) for key, value in left.items())
    if isinstance(left, list):
        return len(left) == len(right) and all(same_build_value(a, b) for a, b in zip(left, right))
    return left == right


def read_matching_build_inputs(path, entry, expected, limit):
    recorded = read_sealed_report(path, entry, limit)
    if not isinstance(recorded, dict) or not same_build_value(recorded, expected):
        raise ValueError('Publication differs from its stored build envelope')
    return recorded


def namespace_totals(report, expected_rows, *, expected_routes=None, fallback_counts=None):
    if type(expected_rows) is not int or expected_rows < 0:
        raise ValueError('Missing expected namespace row count')
    if (not isinstance(report, dict) or type(report.get('version')) is not int
            or report['version'] not in (1, 2) or not isinstance(report.get('namespaces'), list)):
        raise ValueError('Invalid namespace coverage')
    rows = report['namespaces']
    if any(not isinstance(row, dict) for row in rows):
        raise ValueError('Invalid namespace coverage row')
    counters = ['input_rows', 'compile_only_rows', 'source_unavailable_rows', 'dispatched_rows',
                'expanded_pages', 'fallback_pages', 'duplicate_rows']
    if report['version'] == 2:
        counters.append('reviewed_nonlexical_rows')
    elif any('reviewed_nonlexical_rows' in row for row in rows):
        raise ValueError('Unexpected reviewed coverage')
    for key, schema in [('alias_pages', 'alias'), ('site_metadata_rows', 'site metadata')]:
        if any(key in row for row in rows):
            if not all(key in row for row in rows):
                raise ValueError(f'Mixed {schema} coverage schema')
            counters.append(key)
    totals = dict.fromkeys(counters, 0)
    seen = set()
    for row in rows:
        ns, name, kind = row.get('id'), row.get('name'), row.get('kind')
        if type(ns) is not int or not 0 <= ns < 2**32 or ns in seen or not isinstance(name, str):
            raise ValueError('Invalid namespace coverage identity')
        if 'kind' not in row or kind not in (None, 'language', 'thesaurus', 'citations', 'reconstruction', 'rhymes', 'sign_gloss', 'supplemental'):
            raise ValueError('Invalid namespace coverage routing')
        if expected_routes is not None and expected_routes.get(ns) != (name, kind):
            raise ValueError('Namespace coverage routing differs from registry')
        seen.add(ns)
        for key in counters:
            value = row.get(key)
            if type(value) is not int or not 0 <= value < 2**64:
                raise ValueError('Invalid namespace coverage counter')
            totals[key] += value
        classified = (row['compile_only_rows'] + row['source_unavailable_rows'] + row.get('site_metadata_rows', 0)
                      + row.get('reviewed_nonlexical_rows', 0) + row['dispatched_rows'])
        completed = row['expanded_pages'] + row['fallback_pages']
        if row['input_rows'] != classified or row['dispatched_rows'] != completed + row['duplicate_rows']:
            raise ValueError('Incomplete namespace coverage')
        if row.get('site_metadata_rows', 0) and (ns != 0 or kind != 'language'):
            raise ValueError('Invalid site metadata coverage disposition')
        if row.get('reviewed_nonlexical_rows', 0) and (ns != 0 or kind != 'language'):
            raise ValueError('Invalid reviewed coverage count')
        if row.get('alias_pages', 0) > completed or (kind is None and row.get('alias_pages', 0)):
            raise ValueError('Invalid alias coverage subset')
        if row['compile_only_rows'] != (row['input_rows'] if kind is None else 0):
            raise ValueError('Invalid namespace coverage disposition')
        if (kind == 'language') != (ns == 0) or (ns == 0) != (name == ''):
            raise ValueError('Invalid main namespace coverage')
    if fallback_counts is not None:
        verify_namespace_fallback_counts(rows, fallback_counts)
    if totals['input_rows'] != expected_rows:
        raise ValueError('Namespace coverage does not match selected rows')
    return totals


def verify_namespace_fallback_counts(rows, counts):
    accounted = 0
    for row in rows:
        ns = row['id']
        if row['fallback_pages'] != counts.get(ns, 0):
            raise ValueError(f'Namespace fallback counts differ from fallback report: {ns}')
        accounted += ns in counts
    if accounted != len(counts):
        raise ValueError('Fallback report names namespace absent from coverage')


def verify_namespace_inputs(report, totals, manifest):
    registry = report.get('registry_sha256')
    site_info = report.get('site_info_sha256')
    uses_site_info = totals.get('site_metadata_rows', 0) > 0
    if registry is not None and (not isinstance(registry, str) or not re.fullmatch('[0-9a-f]{64}', registry)):
        raise ValueError('Invalid namespace registry digest')
    if uses_site_info:
        if not isinstance(site_info, str) or not re.fullmatch('[0-9a-f]{64}', site_info):
            raise ValueError('Missing site metadata coverage digest')
    elif site_info is not None:
        raise ValueError('Unused site metadata authority')
    for source in (manifest, manifest.get('build_inputs', {})):
        if not isinstance(source, dict):
            raise ValueError('Invalid publication build inputs')
        pins = source.get('auxiliary_snapshot_sha256', {})
        if not isinstance(pins, dict):
            raise ValueError('Invalid publication auxiliary snapshot hashes')
        if 'namespace-registry' in pins and (registry is None or pins['namespace-registry'] != registry):
            raise ValueError('Namespace coverage registry mismatch')
        if uses_site_info and 'site-info' in pins and pins['site-info'] != site_info:
            raise ValueError('Site metadata coverage authority differs')

    # A valid total does not prove the Writer routed all namespaces intact.
    if census := reviewed_xml_member(manifest):
        verify_xml_page_total(manifest, census)
        verify_namespace_input_rows(report['namespaces'], census['namespace_rows'], 'reviewed XML',
                                    redirect_rows=census['redirect_rows'])
        for row in report['namespaces']:
            if row['id'] == 0:
                verify_main_source_availability(census, row['source_unavailable_rows'])
                break


def verify_namespace_input_rows(rows, counts, source, *, redirect_rows=None, availability=None, absent_redirects=None):
    expected = {int(ns): count for ns, count in counts.items()}
    observed = {row['id']: row['input_rows'] for row in rows}
    for ns in sorted(expected.keys() | observed.keys()):
        want, got = expected.get(ns, 0), observed.get(ns, 0)
        if want != got:
            raise ValueError(f'Namespace {ns} differs from {source}: expected {want}, got {got}')
    if availability is not None:
        for row in rows:
            if row['kind'] is None:  # the writer classifies compile-only before unavailable
                continue
            ns = row['id']
            present, lo = availability.get(str(ns), (0, 0))
            hi = row['input_rows'] - present
            if not lo <= row['source_unavailable_rows'] <= hi:
                raise ValueError(f"Namespace {ns} source availability differs from {source}: expected {lo}..{hi}, got {row['source_unavailable_rows']}")
    if redirect_rows is not None:
        for row in rows:
            if 'alias_pages' not in row and not row.get('site_metadata_rows'):
                continue
            ns = row['id']
            redirects = redirect_rows.get(str(ns), 0)
            done = row['expanded_pages'] + row['fallback_pages']
            # Skips/duplicates can come from either class. When every page
            # completes the interval collapses to the exact source redirect count.
            eligible = row['input_rows']
            if absent_redirects is not None and row['kind'] is not None:
                # Source-unavailable rows never dispatch, even if their index
                # row names a redirect target. Do not spend them on either side.
                eligible -= row['source_unavailable_rows']
                redirects -= absent_redirects.get(str(ns), 0)
            # A nonredirect terminates on itself. Only the one canonical home
            # page can qualify directly; all other site-metadata rows must
            # resolve there via a redirect and cannot also emit an alias.
            site_redirects = max(0, row.get('site_metadata_rows', 0) - 1)
            if site_redirects > redirects:
                raise ValueError(f'Namespace {ns} site metadata exceeds redirects in {source}')
            if 'alias_pages' not in row:
                continue
            lo, hi = max(0, done - (eligible - redirects)), min(done, redirects - site_redirects)
            if not lo <= row['alias_pages'] <= hi:
                raise ValueError(f"Namespace {ns} redirect count differs from {source}: expected {lo}..{hi}, got {row['alias_pages']}")


def verify_reviewed_namespaces(report, source_review, source='reviewed source index'):
    if source_review is None:
        return
    verify_namespace_input_rows(report['namespaces'], source_review['namespace_rows'], source,
                                redirect_rows=source_review.get('redirect_rows'),
                                absent_redirects=source_review.get('redirect_rows_without_source'))
    # The compiler counts an unavailable source only on a routed row.
    for row in report['namespaces']:
        ns = row['id']
        unavailable = source_review['rows_without_source'].get(str(ns), 0) if row['kind'] is not None else 0
        if row['source_unavailable_rows'] != unavailable:
            raise ValueError(f'Namespace {ns} source availability differs from {source}: expected {unavailable}, got {row["source_unavailable_rows"]}')


FALLBACK_REPORT_NAME = 'fallback-pages.jsonl'
FALLBACK_GZIP_NAME = FALLBACK_REPORT_NAME + '.gz'


def published_fallback_report(metadata):
    name = metadata.get('fallback_report')
    decoded = metadata.get('fallback_report_decoded')
    if name == FALLBACK_REPORT_NAME and 'fallback_report_decoded' not in metadata:
        return name, None
    if (name == FALLBACK_GZIP_NAME and isinstance(decoded, dict) and set(decoded) == {'size', 'sha256'}
            and type(decoded['size']) is int and decoded['size'] > 0
            and isinstance(decoded['sha256'], str) and re.fullmatch('[0-9a-f]{64}', decoded['sha256'])):
        return name, decoded
    raise ValueError('Invalid publication fallback report declaration')


MISSING_EXPANSION_INPUT_ERRORS = (
    'FileMetadataSnapshotMissing', 'FileMetadataMediaTypeMissing', 'FileMetadataCanonicalTitleMissing',
    'InterfaceMessageSnapshotMissing', 'LanguageNameSnapshotMissing', 'CommonsDataSnapshotMissing',
    'CategoryStatisticsFormatSnapshotMissing',
)


# The expand-stage infrastructure failures rejected by bundle_expander.operationalFailure.
# A sealed report is not evidence that a failed worker produced a semantic fallback.
INFRASTRUCTURE_EXPANSION_ERRORS = frozenset((
    'BundleRootChanged', 'BundleDumpChanged', 'BundleTimeChanged', 'InvalidPageIndex',
    'InvalidPageTitleIndex', 'NamespaceTitleCollision', 'NamespaceTitleMismatch', 'InvalidNamespace',
    'UnsupportedStoredInterwikiNamespace', 'UnsupportedStoredLocalInterwiki', 'InvalidStoredRedirectTarget',
    'PageIndexChanged', 'InvalidProgramMetadata', 'InvalidPoemMetadata', 'MissingPoemMetadata',
    'OrphanPoemMarker', 'FrameTooLarge',
))


def _fallback_record_titles(lines, path, *, max_pages=None):
    reasons_seen = {}
    titles_by_namespace = defaultdict(set)
    for line_number, line in enumerate(lines, 1):
        if max_pages is not None and line_number > max_pages:
            raise ValueError('Fallback page count exceeds publication')
        try:
            record = json.loads(line)
        except json.JSONDecodeError as error:
            if not line.strip():
                raise ValueError(f'Blank fallback report record at {path}:{line_number}') from None
            raise ValueError(f'Invalid fallback report JSON at {path}:{line_number}: {error.msg}') from None
        if not isinstance(record, dict):
            raise ValueError(f'Invalid fallback page identity at {path}:{line_number}')
        namespace = record.get('namespace')
        title = record.get('title')
        if type(namespace) is not int or namespace < 0 or not isinstance(title, str):
            raise ValueError(f'Invalid fallback page identity at {path}:{line_number}')
        reasons = record.get('reasons')
        if not isinstance(reasons, list) or not reasons:
            raise ValueError(f'Invalid fallback reasons at {path}:{line_number}')
        for reason in reasons:
            if not isinstance(reason, str) or not reason:
                raise ValueError(f'Invalid fallback reasons at {path}:{line_number}')
            previous = reasons_seen.get(reason, 0)
            reasons_seen[reason] = previous + 1
            if previous or not reason.startswith('expansion_error:'):
                continue
            parts = reason.split(':')
            if len(parts) in (2, 3) and parts[-1] in ('Timeout', 'OutOfMemory'):
                kind = 'timeout' if parts[-1] == 'Timeout' else 'out of memory'
                raise ValueError(f'Operational expansion {kind} at {path}:{line_number}; rebuild this output')
            if (len(parts) == 3 and parts[1] != 'expand' or
                    len(parts) in (2, 3) and parts[-1] in INFRASTRUCTURE_EXPANSION_ERRORS):
                raise ValueError(f'Infrastructure expansion failure {reason} at {path}:{line_number}; rebuild this output')
            if len(parts) in (2, 3) and parts[-1] in MISSING_EXPANSION_INPUT_ERRORS:
                raise ValueError(f'Missing expansion input {parts[-1]} for {title!r} at {path}:{line_number}; rebuild with the required snapshot')
        if len(reasons) > 1 and len(set(reasons)) != len(reasons):
            raise ValueError(f'Duplicate fallback reason at {path}:{line_number}')
        titles = titles_by_namespace[namespace]
        if title in titles:
            raise ValueError(f'Duplicate fallback page at {path}:{line_number}: {namespace}:{title}')
        titles.add(title)
    return titles_by_namespace, reasons_seen


def verify_excluded_fallbacks(titles, excluded):
    # An excluded main page returns before the compiler's expansion dispatch.
    # Check both authenticated title lists, not only their additive counters.
    main = titles.get(0, ())
    for row in excluded:
        if row['title'] in main:
            raise ValueError(f'Reviewed exclusion also appears in fallback report: {row["title"]!r}')


def fallback_record_counts(lines, path, *, max_pages=None, source_review=None, excluded=(), producer_index=None):
    titles, reasons = _fallback_record_titles(lines, path, max_pages=max_pages)
    counts = {ns: len(names) for ns, names in titles.items()}
    verify_excluded_fallbacks(titles, excluded)
    if producer_index is not None and titles:
        # Only two independent inputs need a second set. The normal corpus
        # build consumes its existing title set and writes no auxiliary index.
        pending = ({ns: names.copy() for ns, names in titles.items()}
                   if source_review and 'page_index' in source_review else titles)
        with producer_index.open('rb') as stream:
            match_fallback_index(stream, pending, 'selected producer')
    verify_fallback_sources(source_review, titles)
    return counts, reasons


def verify_declared_fallback(root, manifest, source_review, *, xml_titles=None, excluded=()):
    if not any(k in manifest for k in ('fallback_report', 'fallback_report_decoded', 'fallback_reason_counts')):
        return None  # Older inventories do not declare a fallback report.
    name, decoded = published_fallback_report(manifest)
    pages = manifest.get('fallback_pages')
    if type(pages) is not int or pages < 0:
        raise ValueError('Invalid fallback page count')
    files = manifest['publication_files']
    stored = files.get(name)
    if (not isinstance(stored, dict) or type(stored.get('size')) is not int or stored['size'] < 0
            or not isinstance(stored.get('sha256'), str) or not re.fullmatch('[a-f0-9]{64}', stored['sha256'])):
        raise ValueError('Missing or invalid stored fallback report descriptor')
    other = FALLBACK_REPORT_NAME if decoded else FALLBACK_GZIP_NAME
    if other in files:
        raise ValueError('Ambiguous fallback report')
    try:
        (root / other).lstat()
    except FileNotFoundError:
        pass
    else:
        raise ValueError('Ambiguous fallback report')
    path = root / name
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), 'rb') as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size != stored['size']:
            raise ValueError('Stored fallback report size differs')
        stored_hash = hashlib.sha256()

        class PackedInput:
            # GzipFile only reads forward. Bind the compressed bytes it consumed,
            # not a second open of the pathname or a decoded copy on disk.
            def read(self, size):
                block = source.read(size)
                stored_hash.update(block)
                return block

        def lines(stream):
            expected = decoded or stored
            digest = hashlib.sha256() if decoded else stored_hash
            total = 0
            row_limit = 8 * 1024 * 1024  # corpus content review bound
            while block := stream.readline(min(row_limit, expected['size'] - total) + 1):
                total += len(block)
                if total > expected['size'] or len(block) > row_limit:
                    raise ValueError('Decoded fallback report exceeds size or row bound')
                digest.update(block)
                yield block.decode('utf-8')
            if total != expected['size'] or digest.hexdigest() != expected['sha256']:
                raise ValueError('Decoded fallback report differs from publication')

        try:
            with (gzip.GzipFile(fileobj=PackedInput(), mode='rb') if decoded else nullcontext(source)) as stream:
                titles, reasons = _fallback_record_titles(lines(stream), path, max_pages=pages)
        except (gzip.BadGzipFile, EOFError, zlib.error) as error:
            raise ValueError('Invalid compressed fallback report') from error
        if decoded and stored_hash.hexdigest() != stored['sha256']:
            raise ValueError('Stored fallback report digest differs')
        current = path.lstat()
        if not os.path.samestat(info, current) or (info.st_size, info.st_ctime_ns, info.st_mtime_ns) != (
                current.st_size, current.st_ctime_ns, current.st_mtime_ns):
            raise ValueError('Fallback report changed during verification')
    counts = {ns: len(names) for ns, names in titles.items()}
    if sum(counts.values()) != pages:
        raise ValueError('Fallback page count differs from publication')
    verify_fallback_reason_counts(manifest, reasons)
    verify_excluded_fallbacks(titles, excluded)
    if source_review and 'page_index' in source_review:
        verify_fallback_sources(source_review, titles if xml_titles is None else
                                {ns: names.copy() for ns, names in titles.items()})
    if xml_titles is not None:
        xml_titles.update(titles)
    return counts


def verify_fallback_reason_counts(manifest, reasons):
    if 'fallback_reason_counts' in manifest:
        claimed = manifest['fallback_reason_counts']
        if not isinstance(claimed, dict) or any(type(n) is not int for n in claimed.values()) or claimed != reasons:
            raise ValueError('Fallback reason counts differ from publication')


def verify_namespace_dispositions(root, manifest, *, verify_execution_review=False, source_review=None, xml_titles=None, producer_index=None):
    totals, report = read_namespace_dispositions(root, manifest, verify_execution_review=verify_execution_review,
                                                 source_review=source_review, xml_titles=xml_titles)
    if report is not None:
        verify_reviewed_namespaces(report, producer_index, 'sealed producer page index')
    return totals


def read_namespace_dispositions(root, manifest, *, verify_execution_review=False, source_review=None, xml_titles=None):
    """Return the checked totals and their authenticated rows, without a second report read."""
    if 'namespace_coverage_totals' not in manifest and 'namespace_coverage_report' not in manifest:
        inputs = manifest.get('build_inputs') or {}
        if ('reviewed-nonlexical.json' in manifest.get('publication_files', {}) or
                any(inputs.get(key) is not None for key in ('reviewed_nonlexical_sha256', 'reviewed_nonlexical_source_review_sha256')) or
                os.path.lexists(root / 'reviewed-nonlexical.json')):
            raise ValueError('Reviewed publication requires namespace coverage')
        verify_declared_fallback(root, manifest, source_review, xml_titles=xml_titles)
        return None, None
    name = 'namespace-coverage.json'
    entry = manifest['publication_files'].get(name)
    if manifest.get('namespace_coverage_report') != name or not isinstance(entry, dict):
        raise ValueError('Missing publication namespace coverage')
    report = read_sealed_report(root / name, entry, MAX_NAMESPACE_COVERAGE_BYTES)
    totals = validate_namespace_dispositions(report, manifest)
    verify_reviewed_namespaces(report, source_review)
    excluded = [] if report['version'] == 2 and 'fallback_report' in manifest else None
    if verify_execution_review or excluded is not None:
        import reviewed_nonlexical
        reviewed_nonlexical.check_publication(root, coverage=report, complete=manifest, collect_rows=excluded)
    fallback_counts = verify_declared_fallback(root, manifest, source_review, xml_titles=xml_titles, excluded=excluded or ())
    if fallback_counts is not None:
        verify_namespace_fallback_counts(report['namespaces'], fallback_counts)
    return totals, report


def validate_namespace_dispositions(report, manifest, *, fallback_counts=None):
    """Reconcile the contents of the authenticated report with its generation."""
    claimed = manifest.get('namespace_coverage_totals')
    if not isinstance(claimed, dict):
        raise ValueError('Missing publication namespace coverage')
    totals = namespace_totals(report, manifest.get('input_pages'), fallback_counts=fallback_counts)
    verify_namespace_inputs(report, totals, manifest)
    if report['version'] == 2:
        review_hash = report.get('reviewed_nonlexical_sha256')
        identity = manifest.get('build_inputs')
        member = manifest['publication_files'].get('reviewed-nonlexical.json')
        if (not isinstance(review_hash, str) or not re.fullmatch('[0-9a-f]{64}', review_hash)
                or not isinstance(identity, dict) or identity.get('reviewed_nonlexical_sha256') != review_hash
                or not isinstance(member, dict) or member.get('sha256') != review_hash):
            raise ValueError('Reviewed namespace coverage identity differs')
        ids = report.get('reviewed_nonlexical_page_ids')
        if (not isinstance(ids, list) or len(ids) != totals['reviewed_nonlexical_rows']
                or any(type(page) is not int or not 0 < page < 2**64 for page in ids)
                or any(ids[i - 1] >= ids[i] for i in range(1, len(ids)))):
            raise ValueError('Reviewed namespace coverage page IDs differ')
    if any(type(count) is not int for count in claimed.values()) or claimed != totals:
        raise ValueError('Namespace totals differ from publication')
    if 'fallback_pages' in manifest and (type(manifest['fallback_pages']) is not int
                                         or manifest['fallback_pages'] != totals['fallback_pages']):
        raise ValueError('Namespace fallback total differs from publication')
    return totals


def _alternate(name):
    if name.endswith('.wikblb.xz'):
        return name[:-3]
    if name.endswith('.wikblb'):
        return name + '.xz'
    return None


def language_headings(data, *, published=False):
    # blob_catalog.Iterator splits only at LF. CR, U+2028, BOM and spaces
    # inside a heading are part of the key that selects its hashed filename.
    header, *headings = data.removesuffix(b'\n').decode('utf-8').split('\n')
    # dict-blob-verify consumes a strictly increasing UTF-8 catalogue. For
    # validated UTF-8, Python scalar order is also the bytewise order.
    if header != 'heading':
        raise ValueError('Invalid authenticated language inventory')
    if published:
        previous = ''
        for heading in headings:
            if heading <= previous:
                raise ValueError('Invalid authenticated language inventory: headings not in strict UTF-8 order')
            previous = heading
    elif not all(headings) or len(set(headings)) != len(headings):
        raise ValueError('Invalid authenticated language inventory')
    return headings


def read_language_catalog(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_LANGUAGE_CATALOG_BYTES:
            raise ValueError('Invalid language catalog size or file type')
        data = stream.read(info.st_size + 1)
    if len(data) != info.st_size:
        raise ValueError('Language inventory changed while reading')
    return data


def require_completed_page_members(totals, members, rows=None, *, empty_members=()):
    """Check necessary Reader files before accepting an edition or retiring its shards."""
    if not isinstance(totals, dict) or not all(type(n) is int and n >= 0 for n in
            (totals.get('expanded_pages'), totals.get('fallback_pages'), totals.get('alias_pages', 0))):
        raise ValueError('Invalid completed page counters')
    has_aliases = ('aliases.wikblb' in members or 'aliases.wikblb.xz' in members) and 'aliases.wikblb' not in empty_members
    aliases = totals.get('alias_pages')
    if aliases and not has_aliases:
        raise ValueError('Reported alias pages require aliases.wikblb in the publication inventory')
    completed = totals['expanded_pages'] + totals['fallback_pages']
    # A legacy report may count all completed pages in the redirect store.
    # Do not require direct records unless the selected reports imply them.
    if (aliases is None and has_aliases) or completed <= (aliases or 0):
        return
    kinds = set()
    for name in members:
        raw = name.removesuffix('.xz')
        if raw in empty_members:
            continue
        if raw in FEATURE_MEMBER_KINDS and raw != 'aliases.wikblb':
            kinds.add(raw.removesuffix('.wikblb').replace('-', '_'))
        elif re.fullmatch(r'languages/[0-9a-f]{64}\.wikblb', raw):
            kinds.add('language')
    if not kinds:
        raise ValueError('Completed pages require an ordinary dictionary member')
    # An ordinary file proves nothing about *other* source routes. The report
    # is already validated; several namespaces may share one fixed-kind store.
    for row in rows or ():
        if row['expanded_pages'] + row['fallback_pages'] > row.get('alias_pages', 0) and row['kind'] not in kinds:
            raise ValueError(f"Completed pages require a dictionary member of kind {row['kind']} (namespace {row['id']})")


def check_language_members(root, files):
    path = root / 'languages.tsv'
    expected = files[path.name]
    data = read_language_catalog(path)
    if (not isinstance(expected, dict) or type(expected.get('size')) is not int or expected['size'] != len(data)
            or hashlib.sha256(data).hexdigest() != expected.get('sha256')):
        raise ValueError('Language inventory changed while reading')
    check_language_member_names(data, files)


def check_language_member_names(data, files):
    selected = {'languages/' + hashlib.sha256(heading.encode()).hexdigest() + '.wikblb'
                for heading in language_headings(data, published=True)}
    declared = {name.removesuffix('.xz') for name in files
                if name.startswith('languages/') and name.endswith(('.wikblb', '.wikblb.xz'))}
    if selected != declared:
        missing = selected - declared
        detail = 'missing ' + min(missing) if missing else 'unselected ' + min(declared - selected)
        raise ValueError('Language catalog and publication members differ: ' + detail)


# Writer identity sidecars are optional on legacy editions, but an existing
# root record may not be dropped from the authenticated file inventory.
WRITER_IDENTITY_FILES = frozenset(('.build-inputs.json', '.build-now-unix.json',
                                   '.interwiki-map.sha256', '.auxiliary-snapshots.sha256.json',
                                   NATIVE_ROLE_DETAILS_NAME))


def _reject_compression_partial(member):
    # Produced only during Writer publication. A digest can authenticate these
    # bytes but cannot turn an unfinished representation into a finished one.
    if member.endswith('.wikblb.xz.part') or member == 'fallback-pages.jsonl.gz.part':
        raise ValueError(f'Unfinished publication compression: {member}')


def _check_reader_directory(directory, prefix, files, empty):
    names = set()
    with os.scandir(directory) as entries:
        for entry in entries:
            names.add(entry.name)
            member = prefix + entry.name
            _reject_compression_partial(member)
            if member in files or member == 'complete.json':
                if not entry.is_file(follow_symlinks=False):
                    raise ValueError(f'Expected regular publication file: {member}')
                continue
            if member in WRITER_IDENTITY_FILES:
                raise ValueError(f'Unlisted Writer identity file: {member}')
            alternate = _alternate(member)
            if alternate is None:
                continue
            if alternate in files:
                raise ValueError(f'Unlisted dictionary representation: {member}')
            if empty:
                raise ValueError(f'Empty publication contains a dictionary member: {directory / entry.name}')
            raise ValueError(f'Unlisted dictionary member: {member}')
    return names


def _check_empty_catalog(root, files, names):
    if 'languages.tsv' not in files:
        if 'languages.tsv' in names:
            raise ValueError('Empty publication has an unlisted language catalog')
        return
    path = root / 'languages.tsv'
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError(f'Invalid language catalog: {path}')
        # blob_catalog.Iterator accepts the final header with or without LF.
        header = stream.read(len(b'heading\n') + 1)
    if header not in (b'heading', b'heading\n'):
        raise ValueError('Empty publication requires a header-only language catalog')
    expected = files['languages.tsv']
    if (not isinstance(expected, dict) or expected.get('size') != len(header)
            or expected.get('sha256') != hashlib.sha256(header).hexdigest()):
        raise ValueError('Empty language catalog differs from selected inventory')


WIKIBASE_PROVIDER_ROLES = frozenset(('wikibase-entities', 'wikibase-entity-terms'))


def require_matching_wikibase_captures(by_role):
    # Both manifests cover the complete logical capture. Compare inventories
    # (or their digests), never storage paths or the two distinct TSV hashes.
    if WIKIBASE_PROVIDER_ROLES <= by_role.keys() and by_role['wikibase-entities'] != by_role['wikibase-entity-terms']:
        raise ValueError('Selected entity and term roles belong to different Wikibase captures')


def _check_published_wikibase_capture(manifest):
    inputs = manifest.get('build_inputs')
    if not isinstance(inputs, dict):
        return
    captures = ('auxiliary_capture_sha256', 'auxiliary_capture_artifact_sha256')
    if not any(key in inputs for key in captures):
        return  # Older manifests with output hashes alone do not attest a capture.
    outputs = inputs.get('auxiliary_snapshot_sha256')
    manifests, inventories = (inputs.get(key) for key in captures)
    tables = [outputs, manifests, inventories]
    has_published = 'auxiliary_snapshot_sha256' in manifest
    if has_published:
        tables.append(manifest['auxiliary_snapshot_sha256'])
    for role in WIKIBASE_PROVIDER_ROLES:
        if not any(isinstance(table, dict) and role in table for table in tables):
            continue
        for table in tables:
            value = table.get(role) if isinstance(table, dict) else None
            if not isinstance(value, str) or not re.fullmatch('[0-9a-f]{64}', value):
                raise ValueError('Incomplete Wikibase capture identity: '+role)
        if has_published and outputs[role] != manifest['auxiliary_snapshot_sha256'][role]:
            raise ValueError('Published Wikibase output differs from build inputs: '+role)
    if isinstance(inventories, dict):
        require_matching_wikibase_captures(inventories)


def _check_auxiliary_identity(manifest):
    inputs = manifest.get('build_inputs')
    if not isinstance(inputs, dict):
        return
    outputs_key = 'auxiliary_snapshot_sha256'
    outputs = inputs.get(outputs_key)
    captures, inventories = 'auxiliary_capture_sha256', 'auxiliary_capture_artifact_sha256'
    if captures in inputs or inventories in inputs:
        # The Writer projects both maps in one loop over verified captures.
        # Some selected outputs have no capture, but never the reverse.
        _check_published_wikibase_capture(manifest)
        manifests, artifacts = inputs.get(captures), inputs.get(inventories)
        if (not all(valid_auxiliary_digests(t) for t in (manifests, artifacts, outputs))
                or manifests.keys() != artifacts.keys() or not manifests.keys() <= outputs.keys()):
            raise ValueError('Incomplete auxiliary capture identity')
    if outputs_key in inputs and outputs_key in manifest and (
            not valid_auxiliary_digests(outputs) or outputs != manifest[outputs_key]):
        raise ValueError('Published auxiliary routing inputs differ from build inputs')


NOW_UNIX_NAME = '.build-now-unix.json'


def validate_now_unix(value):
    if value is not None and (type(value) is not int or not 0 < value <= (1 << 63) - 1):
        raise ValueError('Build time must be a positive signed 64-bit Unix timestamp')
    return value


def verify_publication_build_time(root, manifest, files):
    # The Writer omits now_unix in complete.json for a null clock. Older
    # inventories need not include the separate expansion-time record.
    published = validate_now_unix(manifest.get('now_unix'))
    if NOW_UNIX_NAME in files:
        data = _sealed_bytes(root/NOW_UNIX_NAME, files[NOW_UNIX_NAME], 64)
        recorded = validate_now_unix(json.loads(data.decode('utf-8')))
        if recorded != published:
            raise ValueError('Publication build time differs from the stored expansion clock')


def verify_publication_routing_inputs(root, manifest, files):
    # These are independent Writer records of the inputs used to route links
    # and namespaces. Older output inventories need not declare either file.
    for name, key in (('.interwiki-map.sha256', 'interwiki_map_sha256'),
                      ('.auxiliary-snapshots.sha256.json', 'auxiliary_snapshot_sha256')):
        if name not in files:
            continue
        if key == 'interwiki_map_sha256':
            raw = _sealed_bytes(root/name, files[name], 65)
            if not re.fullmatch(rb'[0-9a-f]{64}\n', raw):
                raise ValueError('Invalid interwiki routing input digest')
            selected = raw[:-1].decode('ascii')
        else:
            selected = read_sealed_report(root/name, files[name], 64*1024)
            if not valid_auxiliary_digests(selected):
                raise ValueError('Invalid auxiliary routing input inventory')
        inputs = manifest.get('build_inputs')
        if (manifest.get(key) != selected or isinstance(inputs, dict)
                and key in inputs and inputs[key] != selected):
            raise ValueError('Published routing inputs disagree with '+name)


def validate_publication_inventory(root, manifest, *, require_count=True):
    _check_auxiliary_identity(manifest)
    files = manifest.get('publication_files')
    if not isinstance(files, dict) or '.incomplete' in files:
        raise ValueError('Invalid publication inventory')
    verify_publication_build_time(root, manifest, files)
    verify_publication_routing_inputs(root, manifest, files)
    blobs = 0
    physical_root = root.resolve(strict=True)
    for name in files:
        if not isinstance(name, str) or '\x00' in name or any(part in ('', '.', '..') for part in name.split('/')):
            raise ValueError(f'Invalid publication member path: {name!r}')
        _reject_compression_partial(name)
        nested = name.rpartition('/')[0] not in ('', 'languages')
        if nested:
            path = physical_root / name
            if path.resolve() != path:
                raise ValueError(f'Linked publication path: {name}')
        alternate = _alternate(name)
        if alternate is None:
            continue
        blobs += 1
        if alternate in files:
            raise ValueError(f'Publication declares both dictionary representations: {name} and {alternate}')
        # The two Reader directories are checked together below. Older manifests
        # can also declare members in other directories.
        if not nested:
            continue
        try:
            (root / alternate).lstat()
        except FileNotFoundError:
            continue
        raise ValueError(f'Unlisted dictionary representation: {alternate}')
    if require_count or 'blobs' in manifest:
        if (type(manifest.get('blobs')) is not int or manifest['blobs'] != blobs
                or manifest.get('status') != ('built' if blobs else 'empty')):
            raise ValueError('Publication blob count differs')
    elif blobs and manifest.get('status') == 'empty':
        raise ValueError('Empty publication declares a dictionary member')
    empty = not blobs and manifest.get('status') == 'empty'
    names = _check_reader_directory(root, '', files, empty)
    if '.incomplete' in names:
        raise ValueError('Unfinished publication')
    if 'languages' in names:
        directory = root / 'languages'
        if not stat.S_ISDIR(directory.lstat().st_mode):
            raise ValueError(f'Invalid language directory: {directory}')
        _check_reader_directory(directory, 'languages/', files, empty)
    if empty:
        _check_empty_catalog(root, files, names)
    elif 'blobs' in manifest and 'languages.tsv' in files:
        check_language_members(root, files)
    return blobs
