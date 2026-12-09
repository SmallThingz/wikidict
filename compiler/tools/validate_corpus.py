#!/usr/bin/env python3
"""Encode and verify a whole corpus using an already compiled native expander.

The output is published only after every indexed page is selected and the blob
verifier passes. Failed/interrupted builds remain in a marked staging directory.
"""

import argparse
import bz2
import datetime
import hashlib
import json
import re
import stat
import subprocess
from collections import Counter
from pathlib import Path

from audit_checkpoint import file_binding
from build_disk_limits import XZ_LIST_BATCH, indexed_blob_sizes
from module_source_audit import ModuleRedirects, read_module_inventory, require_module_files_unchanged, verify_module_files
from template_source_audit import TemplateInputs, optional_binding
from build_wiktionaries import (DUMP_STAGING_VERSION, dump_input_fingerprint, stage_part_order, index_identity, open_fallback_report, read_namespace_coverage,
                                read_namespace_routes, shard_blob_paths, validate_namespace_coverage_routes, validate_page_coverage)
from edition_publication import (FALLBACK_GZIP_NAME, FALLBACK_REPORT_NAME, check_language_member_names,
                                fallback_record_counts, read_language_catalog, read_language_registry, registry_content_language, require_dated_member, verify_reviewed_namespaces)
from page_index_audit import PageIdMembership, check_stream_table, selected_index_census, verify_source_page_sql
from raw_export_extents import OriginalTextSlices
from reviewed_nonlexical import require_no_review_file, require_unreviewed_coverage


# Keys shared by the writer's final summary and the deep blob verifier. A
# language page may emit several records, so page counts are not a substitute.
RECORD_COUNTS = frozenset(b'language_blobs language_records thesaurus citations reconstruction rhymes sign_gloss supplemental alias_records'.split())


def counters(line, names):
    values = {}
    for field in line.split():
        key, _, raw = field.partition(b'=')
        if key not in names:
            continue
        key = key.decode('ascii')
        if key in values or not raw.isdigit() or len(raw) > 20 or (value := int(raw)) >= 1 << 64:
            raise ValueError('Invalid or repeated output counter: ' + key)
        values[key] = value
    return values


def encoded_page_counts(log_path):
    pattern = re.compile(rb"^pages=(\d+) main_pages=(\d+)(?:\s|$)")
    summary = None
    with log_path.open("rb") as stream:
        for line in stream:
            match = pattern.match(line)
            if match is None:
                continue
            if summary is not None:
                raise ValueError("Encoder reported multiple corpus summaries")
            counts = counters(line, RECORD_COUNTS | {b'pages', b'main_pages', b'pages_with_diagnostics'})
            pages, main = counts.pop('pages'), counts.pop('main_pages')
            diagnostics = counts.pop('pages_with_diagnostics', None)
            if main > pages or (diagnostics is not None and diagnostics > pages):
                raise ValueError("Invalid encoder page counts")
            summary = pages, main, diagnostics, counts
    return summary or (None, None, None, {})


def check_main_pages(main, census, coverage):
    # main_pages counts processed namespace-zero sources, not emitted language
    # records: multilingual pages count once, compile-only namespaces never do.
    maximum = census['namespace_rows'].get('0', 0) - census['rows_without_source'].get('0', 0)
    minimum = 0
    if coverage is not None:
        row = next((r for r in coverage['namespaces'] if r['id'] == 0), None)
        if row is not None:
            minimum = row['expanded_pages'] + row['fallback_pages'] + row.get('site_metadata_rows', 0) + row.get('reviewed_nonlexical_rows', 0)
    if not minimum <= main <= maximum:
        raise ValueError(f'Encoder main page count differs from selected input: expected {minimum}..{maximum}, got {main}')


def record_counter(kind):
    return kind + '_records' if kind in ('language', 'alias') else kind


def compare_namespace_records(expected, summary, member_counts):
    if expected is None:
        return  # Older reports need not split redirects out of their source namespaces.
    for kind in sorted(expected.keys() | member_counts.keys()):
        # A missing file cannot contribute any records. A selected file
        # without a corresponding measured count is unknown, not empty.
        actual = (summary or {}).get(record_counter(kind)) if member_counts[kind] else 0
        wanted = expected.get(kind, 0)
        if actual is None:
            raise ValueError(f'Missing verifier record count for namespace kind {kind}')
        if actual < wanted or (kind != 'language' and actual > wanted):
            relation = 'at least' if kind == 'language' else 'exactly'
            raise ValueError(f'Namespace record count differs for {kind}: expected {relation} {wanted}, got {actual}')


def check_record_extent(name, kind, metrics):
    """Reject impossible native verifier measurements without reading the member again."""
    fields = ('header_bytes', 'native_index_bytes', 'largest_record_bytes')
    if not any(key in metrics for key in fields):
        return  # Older envelopes reported only totals.

    def invalid(reason):
        raise ValueError(f'Invalid verifier record extent for {name}: {reason}')

    for key in fields:
        if key in metrics and (type(metrics[key]) is not int or not 0 <= metrics[key] < 1 << 64):
            invalid(f'invalid {key}')
    size, count = metrics['logical_bytes'], metrics['records']
    # WIKBLB08 + kind; languages additionally have code/NUL and nonempty heading/NUL.
    fixed = kind != 'language'
    min_header = 9 if fixed else 12
    header = metrics.get('header_bytes', min_header)
    if not min_header <= header <= size or (fixed and header != min_header):
        invalid('header does not fit the member kind or length')

    # Native index: 16 bytes per record plus its nonempty key and NUL.
    index = metrics.get('native_index_bytes')
    keys = 2 * count if index is None else index - 16 * count
    largest = metrics.get('largest_record_bytes')
    if count == 0:
        if keys or largest or ((fixed or 'header_bytes' in metrics) and header != size):
            invalid('empty member has record bytes')
        return
    if keys < 2 * count:
        invalid('native index cannot hold every key')

    # Every verified payload begins with at least a four-byte magic. Each is
    # preceded by its canonical unsigned varint length. Unknown header/key
    # sizes give only an upper bound on the available payload space.
    available = size - header - keys
    framed_largest = 5 if largest is None else largest + (largest.bit_length() + 6) // 7
    if (largest is not None and largest < 4) or available < framed_largest + 5 * (count - 1):
        invalid('record lengths exceed available space')
    if (largest is not None and index is not None and (fixed or 'header_bytes' in metrics)
            and available > count * framed_largest):
        invalid('largest payload leaves record bytes unaccounted for')


def compare_verified_counts(log_path, start, written, root, files, *, minimum_records=None, by_kind=None):
    # Read only the verifier's output: a prefix in the encoder log (including
    # a dictionary diagnostic) cannot witness a verifier result.
    summary = None
    pending = {}
    xz_measurements = []
    member_counts = Counter()
    # file_binding pins the target's dev, ino, mode, size, mtime and ctime.
    # Use the pre-verifier snapshot, not another stat of a path in staging.
    def bound_size(name):
        return files[name][-1][3]

    for name in files:
        if name.endswith(('.wikblb', '.wikblb.xz')):
            owner = name.removesuffix('.xz')
            kind = 'language' if '/' in owner else owner.removesuffix('.wikblb').replace('-', '_')
            if kind == 'aliases':
                kind = 'alias'
            pending[str(root / owner)] = (kind, name)
            member_counts[kind] += 1
    total = len(pending)
    observed = {}
    # The native verifier permits a missing code only on this exact heading.
    # Its presence alone does not establish that the code was actually absent.
    reserved_path = str(root / 'languages' / (hashlib.sha256(b'Unclassified').hexdigest() + '.wikblb'))
    has_reserved = reserved_path in pending
    reserved_records = None
    reserved_uncoded = None
    unresolved = None
    unresolved_prefix = b'unverified language data: '
    envelope = b'BLOB_READER_ENVELOPE '
    prefix = b'verified compiled blobs: '
    with log_path.open('rb') as stream:
        stream.seek(start)
        for line in stream:
            if line.startswith(envelope):
                row = json.loads(line[len(envelope):])
                if not isinstance(row, dict) or row.get('schema') != 'wikidict.verified-blob-reader-envelope.v1':
                    raise ValueError('Invalid verifier member envelope')
                name, kind, metrics = row.get('path'), row.get('kind'), row.get('measurements')
                member = pending.pop(name, None) if isinstance(name, str) else None
                if member is None or kind != member[0]:
                    raise ValueError('Unexpected or repeated verifier member: ' + str(name))
                records = metrics.get('records') if isinstance(metrics, dict) else None
                if type(records) is not int or not 0 <= records < 1 << 64:
                    raise ValueError('Invalid record count in verifier member: ' + name)
                # v1 reports logical (decoded) bytes. The pinned physical
                # length is comparable only for raw members, never for XZ.
                physical = member[1]
                raw_size = None if physical.endswith('.xz') else bound_size(physical)
                for field, expected in (('logical_bytes', raw_size), ('catalog_bytes', bound_size('languages.tsv'))):
                    value = metrics.get(field)
                    if type(value) is not int or not 0 < value < 1 << 64 or (expected is not None and value != expected):
                        raise ValueError(f'Invalid verifier {field} for {name}: {value!r}'
                                         + (f' (expected {expected})' if expected is not None else ''))
                check_record_extent(name, kind, metrics)
                if raw_size is None:
                    xz_measurements.append((physical, metrics['logical_bytes']))
                if name == reserved_path:
                    reserved_records = records
                    if 'header_bytes' in metrics:
                        # Exact known heading. In WIKBLB08 the only remaining
                        # header field is the NUL-terminated language code.
                        code_bytes = metrics['header_bytes'] - len(b'WIKBLB08\x01\0Unclassified\0')
                        if code_bytes < 0:
                            raise ValueError('Invalid reserved language header length')
                        reserved_uncoded = code_bytes == 0
                if kind == 'language':
                    # A header alone is a valid blob-format observation, but
                    # both the native installer and Web reader refuse it.
                    if records == 0:
                        raise ValueError('Verifier found an empty named language member: ' + name)
                    observed['language_blobs'] = observed.get('language_blobs', 0) + 1
                key = record_counter(kind)
                observed[key] = observed.get(key, 0) + records
            elif line.startswith(unresolved_prefix):
                if unresolved is not None:
                    raise ValueError('Verifier reported multiple unresolved-language summaries')
                unresolved = counters(line[len(unresolved_prefix):], {b'blobs', b'records'})
                if unresolved.keys() != {'blobs', 'records'}:
                    raise ValueError('Incomplete unresolved-language summary')
            elif line.startswith(prefix):
                if summary is not None:
                    raise ValueError('Verifier reported multiple record summaries')
                summary = counters(line[len(prefix):], RECORD_COUNTS)
                if not summary:
                    raise ValueError('Verifier summary has no record counts')
    if written:
        if summary is None:
            raise ValueError('Missing verifier record counts for encoder output')
        for key, expected in written.items():
            if summary.get(key) != expected:
                raise ValueError(f'Verified {key} differs from encoder: expected {expected}, got {summary.get(key)}')
    if summary:
        # Older verifiers emit totals without per-member envelopes. There
        # may be zero records in an existing member, but there cannot be
        # records in a kind that the selected physical catalog doesn't own.
        if 'language_blobs' in summary and summary['language_blobs'] != member_counts['language']:
            raise ValueError('Verifier language blob count differs from the published catalog')
        for key, count in summary.items():
            if key != 'language_blobs' and count and not member_counts[key.removesuffix('_records')]:
                raise ValueError('Verifier counted records without a published member: ' + key)
        if minimum_records:
            # Only sum a complete population. Older summaries may omit a
            # selected kind; an unreported counter is not a measured zero.
            needed = {record_counter(kind) for kind in member_counts}
            if needed <= summary.keys() and sum(summary[k] for k in needed) < minimum_records:
                raise ValueError('Verified record count is smaller than the number of completed source pages')
    if observed:
        if pending:
            raise ValueError('Missing verifier member: ' + min(pending))
        if (not summary or not observed.keys() <= summary.keys()
                or any(observed.get(key, 0) != count for key, count in summary.items())):
            raise ValueError('Verifier member record counts differ from its summary')
    if unresolved is not None:
        blobs, records = unresolved['blobs'], unresolved['records']
        if not summary or not {'language_blobs', 'language_records'} <= summary.keys():
            raise ValueError('Unresolved-language counts have no language totals')
        if blobs > 1 or (blobs and not has_reserved) or (not blobs and records):
            raise ValueError('Unresolved-language counts disagree with the reserved member')
        if (blobs > summary['language_blobs'] or records > summary['language_records']
                or (blobs == summary['language_blobs'] and records != summary['language_records'])):
            raise ValueError('Unresolved-language counts disagree with language totals')
        # Every named collection must open. Even without member envelopes,
        # the reserved subset cannot be empty or use another heading's last row.
        if records < blobs or summary['language_records'] - records < summary['language_blobs'] - blobs:
            raise ValueError('Unresolved-language split implies an empty named language member')
        if reserved_uncoded is not None and blobs != int(reserved_uncoded):
            raise ValueError('Unresolved-language count differs from the reserved language header')
        if blobs and reserved_records is not None and records != reserved_records:
            raise ValueError('Unresolved-language count differs from the reserved member envelope')
    compare_namespace_records(by_kind, summary, member_counts)
    # A summary alone cannot identify the empty file, but sometimes proves
    # one must exist. Never use alias or fixed-kind records to fill this gap.
    if summary and 'language_records' in summary and summary['language_records'] < member_counts['language']:
        raise ValueError('Verifier totals imply an empty named language member')
    # Bind the logical measurement independently for compressed members too.
    # One metadata listing per bounded batch; no re-decoding and no raw copy.
    for start in range(0, len(xz_measurements), XZ_LIST_BATCH):
        batch = xz_measurements[start:start + XZ_LIST_BATCH]
        sizes = indexed_blob_sizes([(root/name, tuple(files[name][-1])) for name, _ in batch])
        for (name, reported), size in zip(batch, sizes, strict=True):
            if reported != size:
                raise ValueError(f'Invalid verifier logical_bytes for {name}: {reported} (XZ index: {size})')
    return summary, total if observed else None, unresolved


# The deep verifier walks the catalog and these optional fixed owners. It
# selects raw before xz; two representations do not mean two checked files.
FIXED_BLOBS = {name + '.wikblb' for name in
               ('thesaurus', 'citations', 'reconstruction', 'rhymes', 'sign-gloss', 'supplemental', 'aliases')}


def verifier_inputs(root, *, check_catalog):
    # This invocation never supplies --reviewed-nonlexical. Check absence
    # both before the verifier opens the bundle and before publication.
    require_no_review_file(root)
    if (root / 'languages').is_symlink():
        raise ValueError('Linked language directory in corpus output')
    paths = {}
    logical = set()
    for path in shard_blob_paths(root):
        name = path.relative_to(root).as_posix()
        owner = name.removesuffix('.xz')
        if not owner.endswith('.wikblb') or ('/' not in owner and owner not in FIXED_BLOBS):
            raise ValueError('Unselectable corpus output: ' + name)
        if owner in logical:
            raise ValueError('Multiple representations in corpus output: ' + owner)
        logical.add(owner)
        paths[name] = file_binding(path)
    for name in ('languages.tsv', 'namespace-coverage.json', FALLBACK_REPORT_NAME, FALLBACK_GZIP_NAME):
        path = root / name
        try:
            mode = path.lstat().st_mode
        except FileNotFoundError:
            if name != 'languages.tsv':
                continue
            raise ValueError('Missing verifier language catalog') from None
        if not stat.S_ISREG(mode):
            raise ValueError('Invalid verifier input: ' + name)
        paths[name] = file_binding(path)
    if check_catalog:
        check_language_member_names(read_language_catalog(root / 'languages.tsv'), logical)
    return paths


def check_dispositions(root, files, pages, main, diagnostics, index_path, source_census, authority, site_info):
    # A readable fallback is not necessarily a usable compilation. The
    # regular edition publisher rejects operational failures in these reports.
    reports = [name for name in (FALLBACK_REPORT_NAME, FALLBACK_GZIP_NAME) if name in files]
    if len(reports) > 1:
        raise ValueError('Multiple representations of the fallback report')
    checked = reasons = None
    counts = {}
    if reports:
        path = root / reports[0]
        with open_fallback_report(path, 'rt') as lines:
            counts, reasons = fallback_record_counts(lines, path, max_pages=pages if diagnostics is None else diagnostics,
                                                     producer_index=index_path)
        checked = sum(counts.values())
    if diagnostics and checked is None:
        raise ValueError('Encoder reported diagnostic pages without a fallback report')
    if diagnostics is not None and checked is not None and diagnostics != checked:
        raise ValueError('Fallback report page count differs from encoder')
    minimum = by_kind = coverage = None
    if 'namespace-coverage.json' in files:
        coverage = read_namespace_coverage(root)
        if authority is None and coverage.get('registry_sha256') is not None:
            raise ValueError('Missing selected namespace registry')
        totals = validate_namespace_coverage_routes(coverage, pages, authority, counts, site_info)
        require_unreviewed_coverage(coverage)
        verify_reviewed_namespaces(coverage, source_census, 'selected producer index')
        if 'alias_pages' in totals:
            by_kind = Counter(alias=totals['alias_pages'])
            for row in coverage['namespaces']:
                if row['kind'] is not None:
                    by_kind[row['kind']] += row['expanded_pages'] + row['fallback_pages'] - row['alias_pages']
        # Counts dispositioned as skipped, metadata or duplicate are not
        # output pages. Each completed page needs at least one record; a
        # multi-language page can supply more, and a redirect supplies an alias.
        minimum = totals['expanded_pages'] + totals['fallback_pages']
        if minimum and not any(name.endswith(('.wikblb', '.wikblb.xz')) for name in files):
            raise ValueError('No dictionary member for completed source pages')
    elif authority is not None:
        raise ValueError('Missing namespace coverage for the selected registry')
    check_main_pages(main, source_census, coverage)
    return checked, reasons, minimum, by_kind


def check_site_identity(path, authority):
    # loadSiteMainPage ignores a missing/unversioned legacy object. If v2 is
    # selected, Writer binds this identity even when it encounters no mainpage.
    with path.open('rb') as f:
        raw = f.read(1024 * 1024 + 1)
    if len(raw) > 1024 * 1024:
        raise ValueError('Oversized namespace site input')
    site = json.loads(raw)
    if not isinstance(site, dict):
        raise ValueError('Invalid namespace site input')
    if site.get('schema') != 'wikidict.site-info.v2':
        return
    query = site.get('query')
    general = query.get('general') if isinstance(query, dict) else None
    if (not isinstance(general, dict) or general.get('wikiid') != authority.wiki
            or general.get('lang') != authority.language or site.get('wiki') != authority.wiki
            or site.get('date') != authority.date or site.get('content_language') != authority.language
            or site.get('namespace_registry_sha256') != authority.sha256):
        raise ValueError('Selected namespace site identity differs from registry')


def selected_language_input(path, expected_language):
    """Bind the exact Writer language table, including its optional fallback code."""
    raw = read_language_registry(path)
    return dict(content_language=registry_content_language(raw, expected_language),
                sha256=hashlib.sha256(raw).hexdigest())


def bounded_receipt(path, limit, label):
    def unique(pairs):
        record = dict(pairs)
        if len(record) != len(pairs):
            raise ValueError(f'Duplicate {label} field')
        return record

    with path.open('rb') as source:
        raw = source.read(limit + 1)
    if len(raw) > limit:
        raise ValueError(f'Oversized {label} receipt')
    try:
        return json.loads(raw, object_pairs_hook=unique), hashlib.sha256(raw).hexdigest()
    except (ValueError, RecursionError) as error:
        raise ValueError(f'Invalid {label} receipt') from error


def selected_staging_offsets(path, record, frames, streams):
    """Bind the repacker's physical offset file and its decoded rows in one bounded pass."""
    expected = record.get('index_size')
    if (path.is_symlink() or type(expected) is not int or expected != path.stat().st_size or
            not isinstance(record.get('index_sha256'), str) or not re.fullmatch('[a-f0-9]{64}', record['index_sha256'])):
        raise ValueError('Invalid staging offset index identity')
    packed, plain = hashlib.sha256(), hashlib.sha256()
    decoder = bz2.BZ2Decompressor()
    decoded = 0
    chunk = 64 * 1024
    with path.open('rb') as source:
        while not decoder.eof:
            data = b''
            if decoder.needs_input:
                data = source.read(chunk)
                if not data:
                    raise ValueError('Incomplete staging offset index')
                packed.update(data)
            try:
                rows = decoder.decompress(data, max_length=chunk)
            except OSError as error:
                raise ValueError('Invalid compressed staging offset index') from error
            decoded += len(rows)
            if decoded > frames['offset_rows_bytes']:
                raise ValueError('Oversized staging offset index rows')
            plain.update(rows)
        if decoder.unused_data or source.read(1):
            raise ValueError('Trailing data in staging offset index')
    if (packed.hexdigest() != record['index_sha256'] or decoded != frames['offset_rows_bytes']
            or plain.hexdigest() != frames['offset_rows_sha256']):
        raise ValueError('Selected staging offset index differs from marker or measured frames')
    return dict(bytes=expected, sha256=packed.hexdigest(), matched_stream_offsets=streams)


def selected_staging_dump(path, frames, pages, *, offsets=None, streams=None, source_files=None):
    """Compare the repacker marker to the selected dump and any retained offset index."""
    if path.is_symlink():
        raise ValueError('Unsafe staging marker')
    record, digest = bounded_receipt(path, 64 * 1024, 'staging')
    if (not isinstance(record, dict) or record.get('version') != DUMP_STAGING_VERSION
            or record.get('dump_codec') != 'zstd' or record.get('dump_stream_kind') != 'multistream-zstd'
            or frames['start'] != 0 or type(record.get('dump_size')) is not int
            or record['dump_size'] != frames['compressed_bytes'] or record.get('dump_sha256') != frames['sha256']
            or type(record.get('source_pages')) is not int or record['source_pages'] != pages
            or not isinstance(record.get('input_sha256'), str) or not re.fullmatch('[a-f0-9]{64}', record['input_sha256'])):
        raise ValueError('Selected frames or indexed pages differ from staging marker')
    # input_sha256 is the marker's claim. This check has not opened or
    # authenticated the original upstream parts.
    proof = dict(marker_sha256=digest, recorded_input_sha256=record['input_sha256'],
                 source_pages=pages, dump_sha256=frames['sha256'])
    if source_files is not None:
        # Discovery already validated every member's role and name. Only the
        # compressed XML parts (not auxiliary SQL) enter the repacker identity.
        xml = [dict(wiki=wiki, date=date, name=name, size=size, sha1=sha1)
               for wiki, date, name, size, sha1 in source_files if name.endswith('.bz2')]
        if dump_input_fingerprint(xml, part_order=stage_part_order(record)) != record['input_sha256']:
            raise ValueError('Selected staging recipe differs from the pinned XML inventory')
        proof['matched_xml_inventory_parts'] = len(xml)
    if offsets is not None:
        proof['offset_index'] = selected_staging_offsets(offsets, record, frames, streams)
    return proof


def selected_stream_completion(path, streams, pages):
    """Compare producer consumption (including the page-less footer) to the entire census."""
    proof, digest = bounded_receipt(path, 4096, 'stream completion')
    expected = dict(schema='wikidict.extraction-completion.v1', version=1,
                    expected_stream_count=streams, consumed_stream_count=streams, pages=pages)
    if proof != expected or any(type(proof[key]) is not int for key in expected if key != 'schema'):
        raise ValueError('Selected stream completion differs from the dump table or indexed page count')
    return dict(streams=streams, pages=pages, sha256=digest)


def validate(args):
    sql = getattr(args, 'source_page_sql', None)
    redirect_sql = getattr(args, 'source_redirect_sql', None)
    if redirect_sql is not None and sql is None:
        raise ValueError('Dated redirect SQL requires --source-page-sql and its original inventory')
    dumpstatus = getattr(args, 'dumpstatus', None)
    pin = getattr(args, 'source_inventory_sha256', None)
    if any(arg is not None for arg in (sql, dumpstatus, pin)) and not all((sql, dumpstatus, pin)):
        raise ValueError('Dated SQL verification requires --source-page-sql, --dumpstatus and --source-inventory-sha256 together')
    xml = getattr(args, 'source_xml', ())
    original_slices = OriginalTextSlices() if getattr(args, 'verify_original_offsets', False) else None
    verify_xml_pages = original_slices is not None or getattr(args, 'verify_xml_pages', False)
    if verify_xml_pages and not xml:
        raise ValueError('Whole XML page verification requires all original --source-xml inputs')
    if xml and sql is None:
        raise ValueError('Source XML header verification requires the dated source inventory and page SQL')
    staging = args.output.with_name("." + args.output.name + ".building")
    if args.output.exists() or staging.exists():
        raise ValueError("Output and staging directories must not exist")
    args.report.mkdir(parents=True, exist_ok=True)
    log_path = args.report / "full-corpus.log"
    with log_path.open("x") as log:
        staging.mkdir(parents=True)
        marker = staging / ".incomplete"
        marker.write_text("Whole-corpus validation has not passed.\n")
        status = {"state": "running", "stage": "index", "output": str(args.output),
                  "staging": str(staging), "log": str(log_path), "workers": args.workers}

        def report():
            status["updated_utc"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
            (args.report / "status.json").write_text(json.dumps(status, indent=2) + "\n")

        report()
        try:
            index_path = args.expander_root / "page-index.tsv"
            inputs = (args.dump, index_path, sql, dumpstatus, *xml) if sql is not None else (args.dump, index_path)
            if redirect_sql is not None:
                redirect_wire = args.expander_root / 'page-redirects.tsv'
                inputs += (redirect_sql, redirect_wire)
            original = [file_binding(p) for p in inputs]
            # These are route and language inputs opened by the Writer under
            # --expander-root. Preserve absence as well as identity until rename.
            routing = [args.expander_root/name for name in ('namespace-registry.tsv','namespace-siteinfo.raw.json','language-registry.tsv')]
            routing_bindings = [optional_binding(p) for p in routing]
            registry, site_info, language_registry = (p if binding is not None else None for p,binding in zip(routing,routing_bindings))

            stream_table = args.expander_root / "dump-streams.tsv"
            stream_completion = args.expander_root / "extraction-completion.json"
            stream_binding = completion_binding = None
            strict_frames = getattr(args, 'verify_zstd_frames', False)
            staging_marker = None
            marker_binding = offset_path = offset_binding = None
            if strict_frames:
                selected_dump = args.dump.resolve(strict=True)
                if selected_dump.name == 'pages.xml.zst':
                    staging_marker = selected_dump.with_name('.complete.json')
                    marker_binding = optional_binding(staging_marker)
                    if marker_binding is not None:
                        offset_path = selected_dump.with_name('pages-index.txt.bz2')
                        offset_binding = optional_binding(offset_path)
                stream_binding = optional_binding(stream_table)
                if stream_binding is None:
                    raise ValueError('Missing selected Zstd dump stream table')
            template_inputs = TemplateInputs(args.expander_root)
            manifest_path = args.expander_root / 'manifest.jsonl'
            manifest_binding = optional_binding(manifest_path)
            modules, manifest_sha = read_module_inventory(manifest_path) if manifest_binding is not None else (None, None)

            redirects_path = args.expander_root / 'module-redirects.tsv'
            redirects_binding = optional_binding(redirects_path)
            strict_modules = getattr(args, 'verify_module_files', False)
            redirects = ModuleRedirects(redirects_path, redirects_binding) if redirects_binding is not None or strict_modules else None
            module_files, file_counts = {}, {}
            if strict_modules:
                module_files, file_counts = verify_module_files(args.expander_root, modules)

            def require_original_inputs():
                if staging_marker is not None and optional_binding(staging_marker) != marker_binding:
                    raise ValueError('Selected staging marker changed during whole-corpus validation')
                if offset_path is not None and optional_binding(offset_path) != offset_binding:
                    raise ValueError('Selected staging offset index changed during whole-corpus validation')
                require_module_files_unchanged(module_files)
                if optional_binding(redirects_path) != redirects_binding:
                    raise ValueError('Selected module redirects changed during whole-corpus validation')
                if optional_binding(manifest_path) != manifest_binding:
                    raise ValueError('Selected module manifest changed during whole-corpus validation')
                if template_inputs.changed():
                    raise ValueError('Selected template source changed during whole-corpus validation')
                if [file_binding(p) for p in inputs] != original:
                    raise ValueError("Dump or page index changed during whole-corpus validation" if sql is None else
                                     "Selected source input changed during whole-corpus validation")
                if stream_binding is not None and optional_binding(stream_table) != stream_binding:
                    raise ValueError("Selected dump stream table changed during whole-corpus validation")
                if stream_binding is not None and optional_binding(stream_completion) != completion_binding:
                    raise ValueError("Selected stream completion changed during whole-corpus validation")
                if [optional_binding(p) for p in routing] != routing_bindings:
                    raise ValueError("Namespace routing input changed during whole-corpus validation")

            authority = read_namespace_routes(registry) if registry is not None else None
            source_files = sql_ids = reviewed_xml = None
            if sql is not None:
                from verify_source_index import RedirectDestinations, selected_source_files, verify_source_xml, verify_source_redirect_sql
                if authority is None:
                    raise ValueError('Dated page SQL needs the selected namespace registry to identify the Writer edition')
                source_files = selected_source_files(authority.wiki, authority.date, pin, dumpstatus)
                from edition_publication import reviewed_xml_member
                reviewed_xml = reviewed_xml_member(dict(edition=authority.wiki,date=authority.date,
                    build_inputs={'files':list(map(list,source_files))}))
                if xml and not verify_xml_pages:
                    status.update(verify_source_xml(xml, source_files, authority))
                sql_ids = PageIdMembership(retain_xml=verify_xml_pages, track_sql_titles=True, namespace_registry=authority,
                                           track_redirect_targets=redirect_sql is not None)
            if authority is not None:
                # Prepared dumps may use an undated local name. Neither a dated
                # operand nor its resolved original may contradict the registry.
                for name in {args.dump.name, args.dump.resolve(strict=True).name}:
                    require_dated_member(authority.wiki, authority.date, name)
                if site_info is not None:
                    check_site_identity(site_info, authority)
            if language_registry is not None:
                status['selected_language_input'] = selected_language_input(language_registry, authority.language if authority else None)
            # Gather namespace and redirect populations in the same pass that
            # counts and hashes the selection. Keep compact ID bands only for the optional SQL join.
            whole_raw = getattr(args, 'whole_raw_export', False)
            with args.dump.open('rb') as raw_dump, template_inputs.open() as templates:
                census = selected_index_census(index_path.resolve(strict=True), dump_size=args.dump.stat().st_size,
                                               raw_dump=raw_dump, whole_raw_export=whole_raw,
                                               expected_database=authority.wiki if whole_raw and authority else None, templates=templates, modules=modules,
                                               module_redirects=redirects, zstd_table=stream_table if strict_frames else None,
                                               stage_offsets=offset_binding is not None, page_ids=sql_ids, original_slices=original_slices, reviewed_xml=reviewed_xml)
            if sql_ids is not None:
                proof = verify_source_page_sql(sql, authority.wiki, authority.date, source_files, sql_ids)
                status['selected_page_sql'] = dict(proof, source_inventory_sha256=pin)
                targets = RedirectDestinations() if verify_xml_pages and redirect_sql is not None else None
                if redirect_sql is not None:
                    status['selected_redirect_sql'] = verify_source_redirect_sql(redirect_sql, authority.wiki, authority.date,
                                                                                 source_files, sql_ids, writer_wire=redirect_wire, destinations=targets)
                if verify_xml_pages:
                    status.update(verify_source_xml(xml, source_files, authority, sql_ids, original_slices=original_slices,
                                                    writer_dump=args.dump if original_slices is not None and not strict_frames else None,
                                                    decoded_writer_sha256=(census['selected_stream_table']['zstd_frames']['decoded_xml_sha256']
                                                        if strict_frames and original_slices is not None else None), redirect_destinations=targets))
                del targets
                del sql_ids  # Never keep the join in memory across the Writer.
            for key in ('reviewed_text_ranges','reviewed_page_identities_sha256','reviewed_xml_main_redirects'):
                if key in census:
                    status[key] = census[key]
            if 'module_source' in census:
                status['selected_module_manifest'] = dict(**census['module_source'], sha256=manifest_sha, **file_counts)
            if 'distinct_revision_id_rows' in census:
                status['distinct_current_revisions'] = census['distinct_revision_id_rows']
            if 'module_redirects' in census:
                status['selected_module_redirects'] = census['module_redirects']
            if 'template_source' in census:
                status['selected_template_source'] = census['template_source']
            if 'raw_xml_database' in census:
                status['raw_xml_database'] = census['raw_xml_database']
            if 'raw_xml_extent_owners' in census:
                status['raw_xml_extent_owners'] = census['raw_xml_extent_owners']
            if 'raw_source_extents_checked' in census:
                status.update(raw_source_extents_checked=census['raw_source_extents_checked'],
                              raw_escaped_extents_checked=census['raw_escaped_extents_checked'],
                              raw_revision_sizes_checked=census['raw_revision_sizes_checked'])
            if authority is not None:
                for ns in census['namespace_rows']:
                    if int(ns) not in authority.routes:
                        raise ValueError('Producer index selects unregistered namespace ' + ns)
                status['selected_namespace_input'] = dict(wiki=authority.wiki, date=authority.date,
                                                          sha256=authority.sha256)
            if 'highest_stream_id' in census:
                status['compressed_text_ranges'] = census['compressed_text_ranges']
                if strict_frames:
                    table = census['selected_stream_table']
                    if marker_binding is not None:
                        status['selected_staging_dump'] = selected_staging_dump(staging_marker, table['zstd_frames'], census['input_pages'],
                            offsets=offset_path if offset_binding is not None else None, streams=table['streams'], source_files=source_files)
                else:
                    stream_binding = optional_binding(stream_table)
                    if stream_binding is None:
                        raise ValueError('Missing selected dump stream table')
                    table = check_stream_table(stream_table, args.dump.stat().st_size, census['highest_stream_id'])
                status['selected_stream_table'] = table
                completion_binding = optional_binding(stream_completion)
                if completion_binding is not None:
                    status['selected_stream_completion'] = selected_stream_completion(
                        stream_completion, table['streams'], census['input_pages'])
            index = dict(rows=census['input_pages'], sha256=census['page_index_sha256'],
                         identity=index_identity(index_path.stat()))
            require_original_inputs()
            status.update(expected_pages=index['rows'], page_index_sha256=index['sha256'])
            if not status["expected_pages"]:
                raise ValueError("Empty corpus index")
            status["stage"] = "encode"
            report()
            subprocess.run([str(args.builder), str(args.dump), str(staging),
                            "--expander-root", str(args.expander_root), "--workers", str(args.workers)],
                           stdout=log, stderr=subprocess.STDOUT, check=True)
            log.flush()
            selected, main, diagnostics, written = encoded_page_counts(log_path)
            if selected != status["expected_pages"]:
                raise ValueError("Encoder did not report the complete indexed corpus")
            # The summary alone cannot distinguish a limited selection or a
            # different same-length index. Check the actual writer's selection.
            require_original_inputs()
            coverage_path = staging / "page-coverage.json"
            if coverage_path.is_symlink() or not coverage_path.is_file():
                raise ValueError("Missing or invalid encoder page coverage")
            coverage_binding = file_binding(coverage_path)
            validate_page_coverage(staging, expected=index)
            status.update(selected_pages=selected, encoder_main_pages=main, pages_with_diagnostics=diagnostics,
                          verification_scope="whole-index-selection-and-blob-verifier")
            status["stage"] = "verify"
            report()
            # The verifier rejects marked bundles; this directory remains hidden
            # and is never the published output until verification succeeds.
            reader_files = verifier_inputs(staging, check_catalog=True)
            checked, reasons, minimum, by_kind = check_dispositions(
                staging, reader_files, selected, main, diagnostics, index_path, census, authority, site_info)
            status.update(checked_fallback_pages=checked, fallback_reason_counts=reasons,
                          minimum_completed_page_records=minimum, namespace_input_rows_checked='namespace-coverage.json' in reader_files,
                          namespace_registry_checked=registry is not None)
            verifier_start = log.tell()
            marker.unlink()
            subprocess.run([str(args.verifier), str(staging)], stdout=log, stderr=subprocess.STDOUT, check=True)
            log.flush()
            verified, observed, unresolved = compare_verified_counts(
                log_path, verifier_start, written, staging, reader_files, minimum_records=minimum, by_kind=by_kind)
            status.update(verified_record_counts=verified, compared_writer_counts=written or None,
                          unverified_language_data=unresolved, namespace_record_kinds_checked=by_kind is not None)
            require_original_inputs()
            if file_binding(coverage_path) != coverage_binding:
                raise ValueError("Encoder page coverage changed during blob verification")
            if verifier_inputs(staging, check_catalog=False) != reader_files:
                raise ValueError("Reader files or reports changed during whole-corpus verification")
            if args.output.exists():
                raise ValueError("Output appeared during validation; refusing to replace it")
            staging.rename(args.output)
            status.update(state="passed", stage="complete",
                          bound_blob_files=sum(name.endswith(('.wikblb', '.wikblb.xz')) for name in reader_files),
                          observed_verifier_blob_files=observed)
            report()
        except BaseException as error:
            if staging.exists():
                marker.write_text("Whole-corpus validation failed or was interrupted.\n")
            status.update(state="failed", error=str(error))
            report()
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("builder", "verifier", "dump", "expander-root", "output", "report"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--source-redirect-sql", type=Path,
                        help="Bind all selected index redirects and the actual Writer page-redirects.tsv (including fragments) to the dated SQL")
    parser.add_argument("--source-page-sql", type=Path,
                        help="Before launching the Writer, reconcile all page SQL rows with its selected index in the same index pass")
    parser.add_argument("--dumpstatus", type=Path, help="Original dated dump status for --source-page-sql")
    parser.add_argument("--source-inventory-sha256", help="Original discovery pin for --source-page-sql")
    parser.add_argument("--source-xml", type=Path, action="append",
                        help="Repeat for all original XML members to authenticate their namespace declarations against Writer routing before encoding",
                        default=[])
    parser.add_argument("--verify-original-offsets", action="store_true",
                        help="Bind index coordinates and decode flags to one complete original XML; with --verify-zstd-frames compare all decoded frame bytes too")
    parser.add_argument("--verify-xml-pages", action="store_true",
                        help="Compare every original XML page and current revision with the producer index before encoding")
    parser.add_argument("--whole-raw-export", action="store_true",
                        help="Check every raw 0.11 page/revision and main-text range before encoding, including the site database when namespace routes are selected")
    parser.add_argument("--verify-zstd-frames", action="store_true",
                        help="Before encoding a v3 selection, bind every table member to one Zstd frame and check all page ranges against its declared size; check the staging marker and any retained repacker offset index against those frames. Only --verify-original-offsets also decodes the XML")
    parser.add_argument("--verify-module-files", action="store_true",
                        help="Check every manifest Lua file and require the compiler redirect map to match indexed module redirects; does not attest to machine code")
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()
    if args.workers < 1:
        parser.error("--workers must be positive")
    # Absolute executable paths also handle commands supplied without a slash.
    args.builder = args.builder.resolve()
    args.verifier = args.verifier.resolve()
    validate(args)
