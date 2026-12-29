#!/usr/bin/env python3
"""Check the original XML or an existing producer page index against dated page SQL before a build.

Offline and read-only. Needs neither a Reader executable nor an output
publication. A passing source comparison is not a compiled-edition result.
"""
import argparse
import bz2
from collections import Counter
from contextlib import nullcontext
from itertools import islice
import hashlib
import json
import os
import prepare_page_redirects as redirects
from source_redirect_graph import SourceRedirectGraph, target_name
import re
import stat
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path

from category_tree_snapshot import rows as sql_rows
from audit_checkpoint import file_binding
from download_wiktionaries import JOBS, files_from_status, read_saved_status, source_inventory_sha256
from edition_publication import reviewed_xml_member, selected_page_ranges
from source_definition_audit import SourcePageAudit, RevisionDifferences, RevisionMetadataMismatch, CompressedDigestReader, check_site_namespaces
from raw_export_extents import EXPORT, OriginalTextSlices, TextRangeSum
from page_index_audit import ExportSqlRows, PageIdMembership, mark_page_id, selected_index_census, selected_sql_input, verify_source_page_sql


def selected_source_files(edition, date, inventory_sha256, dumpstatus):
    if not re.fullmatch(r'[a-f0-9]{64}', inventory_sha256):
        raise ValueError('Expected a lowercase SHA-256 pin')
    jobs = json.loads(read_saved_status(dumpstatus))['jobs']
    if not isinstance(jobs, dict):
        raise ValueError('Invalid saved dump status jobs')
    files = files_from_status(edition, date, JOBS, jobs)
    if not files or source_inventory_sha256(files) != inventory_sha256:
        raise ValueError('Dated dump status differs from selected source inventory')
    return [(f['wiki'], f['date'], f['name'], f['size'], f['sha1']) for f in files]


def read_site_namespaces(stream, registry):
    # Stop the parser on the closing siteinfo, before the first page, even if
    # both occur in one read. A header check must not inflate an entire dump.
    class HeaderComplete(Exception):
        pass

    class Header(ET.TreeBuilder):
        depth = 0

        def start(self, tag, attrs):
            if self.depth == 0 and (tag != f'{{{EXPORT}}}mediawiki' or attrs.get('version') != '0.11'):
                raise ValueError('Expected a MediaWiki 0.11 export')
            if self.depth == 1 and tag != f'{{{EXPORT}}}siteinfo':
                raise ValueError('Expected XML siteinfo before pages')
            self.depth += 1
            return super().start(tag, attrs)

        def end(self, tag):
            node = super().end(tag)
            self.depth -= 1
            if self.depth == 1:
                check_site_namespaces(node, registry)
                raise HeaderComplete
            return node

        def doctype(self, *args):
            raise ValueError('Unexpected XML document type')

    parser = ET.XMLParser(target=Header())
    remaining = 8 * 1024 * 1024
    try:
        while remaining:
            data = stream.read(min(32768, remaining))
            if not data:
                raise ValueError('Incomplete XML siteinfo')
            remaining -= len(data)
            parser.feed(data)
    except HeaderComplete:
        return
    raise ValueError('XML siteinfo exceeds the header size limit')


class MatchedWriterStream:
    """The raw dump given to the Writer must be the same bytes being audited."""
    def __init__(self, xml, staged):
        self.xml, self.staged = xml, staged

    def read(self, size):
        data = self.xml.read(size)
        if self.staged.read(size) != data:
            raise ValueError('Selected Writer dump differs from original XML bytes')
        return data


class HashedXML:
    """Hash exactly the original uncompressed bytes as the XML verifier consumes them."""
    def __init__(self, stream):
        self.stream = stream
        self.digest = hashlib.sha256()

    def read(self, size):
        data = self.stream.read(size)
        self.digest.update(data)
        return data


class RedirectDestinations:
    """Join local redirect destinations, not every source title, to the visited XML/index pages."""
    def __init__(self):
        self.local = {}
        self.interwiki = 0

    def mention(self, title, ns, interwiki):
        if interwiki:
            self.interwiki += 1
            return
        # Distinct source pages can point to the same literal. Count rows, but
        # store one target. Namespace disagreement matters if this page exists.
        target = self.local.get(title)
        if target is None:
            self.local[title] = [ns, 1, None]
        else:
            if target[0] != ns:
                target[0] = None
            target[1] += 1

    def page(self, title, ns, has_source):
        target = self.local.get(title)
        if target is None:
            return
        if ns != target[0]:
            raise ValueError(f'Redirect SQL namespace differs from local target page: {title!r} (page namespace {ns})')
        if target[2] is None:
            target[2] = has_source
        elif target[2] != has_source:
            # XML visitation order need not be the Writer's first ordinal.
            target[2] = 'ambiguous'

    def reader_kind(self, title, routes):
        ns, _, available = self.local[title]
        if available == 'ambiguous':
            raise ValueError(f'Ambiguous source availability for redirect target: {title!r}')
        return routes[ns][1] if available else None

    def summary(self, registry):
        counts = dict(reader_kind_rows=0, compile_only_rows=0, unavailable_source_rows=0,
                      missing_local_rows=0, ambiguous_availability_rows=0, interwiki_rows=self.interwiki)
        for ns, n, present in self.local.values():
            if present is None:
                key = 'missing_local_rows'
            elif present == 'ambiguous':
                key = 'ambiguous_availability_rows'
            elif not present:
                key = 'unavailable_source_rows'
            else:
                key = 'reader_kind_rows' if registry.routes[ns][1] is not None else 'compile_only_rows'
            counts[key] += n
        return dict(distinct_local_titles=len(self.local), **counts)


def verify_source_xml(paths, source_files, registry, page_ids=None, **checks):
    # Discovery selected these files, not a filename glob.
    selected = {name:(size, sha1) for _, _, name, size, sha1 in source_files if name.endswith('.bz2')}
    edition, = {wiki for wiki, _, _, _, _ in source_files}
    return _verify_xml_members(paths, edition, selected, registry, page_ids, **checks)


def _verify_xml_members(paths, edition, selected, registry, page_ids=None, *, original_slices=None, writer_dump=None, decoded_writer_sha256=None,
                        redirect_destinations=None, collect_sql_rows=None, xml_only=False, redirect_graph=None,
                        disputed_lengths=None, archive_sha256=False, review_text_ranges=False):
    # The original HTTP capture can retain its transport suffix. Read that
    # same file in place; the selected name, range, size and digest still bind it.
    members = {p.name.removesuffix('.response') if xml_only else p.name:p for p in paths}
    if not selected or len(paths) != len(selected) or members.keys() != selected.keys():
        raise ValueError('Expected every selected XML member exactly once')
    if page_ids is not None and (not page_ids.retain_xml or page_ids.index_sha256 is None or
            page_ids.registry is None or page_ids.registry.sha256 != registry.sha256):
        raise ValueError('Whole XML comparison requires the selected registry and sealed producer identities')
    if original_slices is not None and (page_ids is None or len(paths) != 1 or
            not paths[0].name.endswith('-pages-meta-current.xml.bz2')):
        raise ValueError('Absolute source coordinates require one entire original XML member')
    if decoded_writer_sha256 is not None and (writer_dump is not None or original_slices is None):
        raise ValueError('Decoded frame comparison requires original XML text coordinates')
    if writer_dump is not None and original_slices is None:
        raise ValueError('A raw Writer dump comparison requires absolute original coordinates')
    if redirect_destinations is not None and page_ids is None:
        raise ValueError('Redirect destination comparison requires all XML/index pages')
    if collect_sql_rows is not None and page_ids is not None:
        raise ValueError('Original XML rows and producer index rows require separate comparisons')
    if xml_only and (page_ids is not None or collect_sql_rows is not None):
        raise ValueError('XML-only diagnostics cannot attest an index or SQL comparison')
    if review_text_ranges and (not xml_only or len(selected) != 1 or
            not next(iter(selected)).endswith('-pages-meta-current.xml.bz2')):
        raise ValueError('Reviewed text ranges require a single complete original XML')
    review_sums = (TextRangeSum(), TextRangeSum()) if review_text_ranges else None
    issues = RevisionDifferences() if xml_only else None
    def record_difference(issue):
        issues.record(issue)
        if disputed_lengths is not None and issue['field'] == 'bytes':
            disputed_lengths[issue['page_id']] = (issue['namespace'], issue['revision_id'],
                                                  int(issue['declared']), issue['observed'])

    ids = {} if xml_only else None
    measure_original = xml_only or collect_sql_rows is not None
    measured = OriginalTextSlices() if original_slices is not None else None
    pages = SourcePageAudit(page_ids) if page_ids is not None or measure_original else None
    revision_bands = {} if measure_original else None
    if measure_original:
        pages.namespace_authority = registry
    if registry is not None and registry.wiki != edition:
        raise ValueError('XML inventory and namespace registry select different editions')
    ranges = selected_page_ranges(selected)
    member_sha1 = {}
    for name, path in members.items():
        size, digest = selected[name]
        before = file_binding(path)
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size != size or not os.path.samestat(info, path.lstat()):
                raise ValueError(f'XML member size or type differs: {path.name}')
            try:
                if pages is None:
                    if hashlib.file_digest(stream, 'sha1').hexdigest() != digest:
                        raise ValueError('XML member digest differs')
                    member_sha1[name] = digest
                    stream.seek(0)
                    with bz2.BZ2File(stream) as xml:
                        read_site_namespaces(xml, registry)
                else:
                    # The complete scan reads every compressed byte anyway.
                    # Only return evidence after checking all digests and membership.
                    reader = CompressedDigestReader(stream, sha256=archive_sha256)
                    with bz2.BZ2File(reader) as xml, (writer_dump.open('rb') if writer_dump is not None else nullcontext()) as staged:
                        source = MatchedWriterStream(xml, staged) if staged is not None else xml
                        if decoded_writer_sha256 is not None or review_sums is not None:
                            source = HashedXML(xml)
                        try:
                            pages.read_member(source, edition, ranges.get(name), id_masks=ids, original_slices=measured, review_sums=review_sums,
                                revision_bands=revision_bands, collect_sql_rows=collect_sql_rows, measure_original=measure_original, redirect_graph=redirect_graph,
                                on_revision_mismatch=record_difference if xml_only else None,
                                indexed_page=redirect_destinations.page if redirect_destinations is not None else None)
                        except RevisionMetadataMismatch as error:
                            if not xml_only or error.issue is not None or not issues.pages:
                                raise
                            # The diagnostic callback saw every discrepancy; the member
                            # still must reach EOF and match its selected compressed digest.
                        if review_sums is not None:
                            xml_bytes = xml.tell()
                        if measured is not None:
                            coordinates = measured.compare(original_slices, xml.tell())
                            if decoded_writer_sha256 is not None:
                                if source.digest.hexdigest() != decoded_writer_sha256:
                                    raise ValueError('Decoded Writer frames differ from original XML bytes')
                                coordinates.update(matched_writer_dump_bytes=xml.tell(), decoded_xml_sha256=decoded_writer_sha256)
                            if staged is not None:
                                coordinates['matched_writer_dump_bytes'] = xml.tell()
                    member_sha1[name] = reader.digest.hexdigest()
                    if (reader.strong.hexdigest() if archive_sha256 else member_sha1[name]) != digest:
                        raise ValueError('XML member digest differs')
            except (OSError, EOFError, ET.ParseError, ValueError) as error:
                raise ValueError(f'{path.name}: {error}') from error
            if file_binding(path) != before:
                raise ValueError(f'XML member changed during comparison: {path.name}')
    result = {}
    if registry is not None:
        result['source_xml_namespace_headers'] = dict(registry_sha256=registry.sha256,
            namespaces_per_member=len(registry.routes), member_sha1=member_sha1)
    if xml_only:
        result['revision_differences'] = issues.summary()
    if measure_original:
        result['original_xml_revisions'] = dict(member_sha1=member_sha1, namespace_rows=pages.namespace_rows,
            main_text_rows=pages.main_text_rows, all_main_bodies_stored=pages.main_text_rows.keys() <= {'stored'},
            stored_main_bytes=pages.stored_main_text_bytes,
            measured_main_size_rows=pages.matched_main_text_size_rows, measured_main_bytes=pages.matched_main_text_bytes,
            redirect_rows=pages.redirect_rows, wikitext_availability=pages.source_availability,
            distinct_current_revisions=sum(mask.bit_count() for mask in revision_bands.values()),
            matched_main_text_sha1=pages.matched_main_text_sha1_rows, matched_revision_sha1=pages.matched_revision_sha1_rows,
            matched_non_wikitext_revision_sha1=pages.matched_non_wikitext_revision_sha1_rows)
    if measured is not None:
        result['source_xml_text_slices'] = coordinates
    if review_sums is not None:
        result['decoded_xml_sha256'] = source.digest.hexdigest()
        result['original_text_ranges'] = dict(xml_bytes=xml_bytes, shape_sum256=review_sums[0].hexdigest(),
                                             absolute_sum256=review_sums[1].hexdigest())
    if page_ids is not None:
        result['source_xml_pages'] = dict(page_index_sha256=page_ids.finish(), namespace_rows=pages.namespace_rows,
            redirect_rows=pages.redirect_rows, matched_revision_ids=page_ids.matched_revisions,
            matched_models=page_ids.matched_models, matched_timestamps=page_ids.matched_timestamps,
            matched_contributors=page_ids.matched_contributors, matched_single_slot_sizes=page_ids.matched_sizes,
            wikitext_availability=pages.source_availability, matched_other_model_availability=pages.xml_other_model_source_rows,
            matched_main_text_sha1=pages.matched_main_text_sha1_rows, matched_revision_sha1=pages.matched_revision_sha1_rows)
    if redirect_destinations is not None:
        result['source_xml_redirect_destinations'] = redirect_destinations.summary(registry)
    return result


def verify_source_redirect_sql(path, edition, date, files, page_ids, *, writer_wire=None, observe_target=None, destinations=None, observe_route=None):
    """Compare the exact Snapshot.lookup target, retaining SQL-only fragments as separate evidence."""
    if (page_ids.index_sha256 is None or page_ids.registry is None or
            not (page_ids.track_redirect_targets or page_ids.retain_xml)):
        raise ValueError('Redirect comparison requires indexed targets and the dated namespace registry')
    proof = _compare_redirect_sql(path, edition, date, files, page_ids, owner='producer index', writer_wire=writer_wire,
                                  observe_target=observe_target, destinations=destinations, observe_route=observe_route)
    return dict(proof, page_index_sha256=page_ids.index_sha256)


def _compare_redirect_sql(path, edition, date, files, page_ids, *, owner, writer_wire=None, observe_target=None,
                          destinations=None, observe_route=None):
    names = {ns:route[0].encode() for ns,route in page_ids.registry.routes.items()}
    seen = {}
    count = remote = fragments = nonmain = 0

    def compare(record):
        nonlocal count, remote, fragments, nonmain
        key, ns, local, interwiki, fragment = record
        indexed = page_ids.redirects.get(key)
        if indexed is None:
            label = 'a producer redirect' if owner == 'producer index' else 'an original XML redirect'
            raise ValueError(f'Redirect SQL page {key} is not {label}')
        mark_page_id(seen, key >> 10, key, 'redirect SQL')
        if ns not in names:
            raise ValueError(f'Unknown redirect target namespace {ns} at page ID {key}')
        # The XML target is prefixed, localized and uses spaces for DB-key
        # underscores. The SQL fragment is NOT part of the XML target string.
        target = target_name(names, ns, local, interwiki)
        if target != indexed[1]:
            raise ValueError(f'Redirect SQL target differs from {owner} at page ID {key}')
        if destinations is not None:
            destinations.mention(indexed[1], ns, interwiki)
        if observe_target is not None or observe_route is not None:
            bit = 1 << (key & 1023)
            source_ns = next(ns for ns, mask in page_ids.bands[key >> 10].owners.items() if mask & bit)
            if observe_target is not None:
                observe_target(source_ns, indexed[0], indexed[1], fragment)
            if observe_route is not None:
                observe_route(source_ns, indexed[0], indexed[1], fragment, ns if not interwiki and ns >= 0 else None)
        count += 1
        remote += bool(interwiki)
        fragments += bool(fragment)
        nonmain += ns != 0

    wire_proof = None
    with selected_sql_input(path, edition, date, files, 'redirect', wire_digest=True,
                            size_limit=redirects.MAX_SQL_BYTES) as (source, sha1, digest):
        expected = None
        if writer_wire is not None:
            binding = file_binding(writer_wire)
            wire = writer_wire.resolve(strict=True)
            initial = redirects.stamp(wire)
            if initial[2] > redirects.MAX_OUTPUT_BYTES:
                raise ValueError('Oversized derived redirect snapshot')
            identity = dict(schema=redirects.SCHEMA, source=dict(wiki=edition, date=date), sql_sha256=digest)
            header = redirects.header(identity)
            expected, length, previous = hashlib.sha256(header), len(header), 0
        for record in redirects.source_records(source):
            compare(record)
            if expected is not None:
                if record[0] > previous:
                    line = redirects.encode_checked(record)
                    expected.update(line)
                    length += len(line)
                    previous = record[0]
                else:
                    expected = None  # Valid SQL need not be ordered; use the maintained unordered join.
        if writer_wire is not None:
            if expected is None:
                source.seek(0)
                wire_proof = redirects.validate_wire(wire, identity, sql=source)
            else:
                # Sorted source rows define the exact provider stream. Hash the existing
                # file, not a regenerated sidecar; do not inflate and parse SQL a second time.
                footer = f'# end\t{count}\n'.encode()
                expected.update(footer)
                length += len(footer)
                if length != initial[2]:
                    raise ValueError('Derived redirect size differs from selected SQL')
                with os.fdopen(os.open(wire, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
                    st = os.fstat(stream.fileno())
                    if (not stat.S_ISREG(st.st_mode) or
                            (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns) != initial):
                        raise ValueError('Selected Writer redirect provider changed before hashing')
                    measured = hashlib.file_digest(stream, 'sha256').hexdigest()
                if measured != expected.hexdigest():
                    raise ValueError('Derived redirect differs from selected SQL')
                wire_proof = dict(row_count=count, output_bytes=length, output_sha256=measured)
            if file_binding(writer_wire) != binding:
                raise ValueError('Selected Writer redirect provider changed during validation')
    if count != len(page_ids.redirects):
        raise ValueError(f'Redirects from {owner} absent from selected redirect SQL')
    proof = dict(matched_targets=count, interwiki_rows=remote, nonmain_target_rows=nonmain,
                 sql_fragment_rows=fragments, redirect_sql_sha1=sha1, redirect_sql_sha256=digest,
                 namespace_registry_sha256=page_ids.registry.sha256)
    if wire_proof is not None:
        proof['writer_provider'] = wire_proof
    return proof


def explain_page_lengths(path, edition, date, files, wanted):
    """Join every disputed size, retaining no text and at most 20 output examples."""
    sample = dict.fromkeys(islice(wanted,20))
    counts = Counter()
    with selected_sql_input(path, edition, date, files, 'page') as (stream, sha1, _):
        if wanted:
            columns = ('page_id', 'page_namespace', 'page_latest', 'page_len')
            for pid, ns, rev, size in sql_rows(stream, columns, table=b'page'):
                if pid not in wanted:
                    continue
                entry = wanted[pid]
                if entry is None or (ns, rev) != entry[:2]:
                    raise ValueError(f'Disputed XML size has no unique matching SQL revision at page {pid}')
                if type(size) is not int or not 0 <= size <= 0xffffffff:
                    raise ValueError(f'Invalid SQL page length at page {pid}')
                _, _, declared, observed = entry
                agrees = 'delivered' if size == observed else 'declared' if size == declared else 'neither'
                counts[agrees] += 1
                wanted[pid] = None  # Detect repeated IDs, including rows outside the sample.
                if pid in sample:
                    sample[pid] = dict(page_id=pid, revision_id=rev, namespace=ns, page_len=size,
                                       xml_declared_bytes=declared, delivered_main_bytes=observed, agrees_with=agrees)
            if sum(counts.values()) != len(wanted):
                raise ValueError('Disputed XML page missing from selected page SQL')
    return dict(scope='disputed-main-byte-lengths-only', page_sql_sha1=sha1,
                compared_revisions=len(wanted), agrees_with=dict(counts), examples=list(sample.values()))


def verify(edition, date, inventory_sha256, dumpstatus, page_sql, index, index_sha256=None,
           *, namespace_registry=None, registry_sha256=None, source_xml=(), verify_xml_pages=False, verify_original_offsets=False,
           redirect_sql=None, writer_redirects=None, source_only=False, xml_only=False, explain_lengths=None,
           original_xml_sha256=None, original_xml_bytes=None, review_text_ranges=False, writer_zstd=None, writer_frame_table=None):
    if (writer_zstd is None) != (writer_frame_table is None) or (writer_zstd is not None and not verify_original_offsets):
        raise ValueError('Use --writer-zstd and --writer-frame-table together with --verify-original-offsets')
    if review_text_ranges and not xml_only:
        raise ValueError('Review original text ranges with --xml-only')
    if original_xml_sha256 is not None or original_xml_bytes is not None:
        # One independently identified complete archive is enough to examine its
        # revisions. It cannot speak for a publisher inventory, multipart source,
        # SQL table, compiled generation or index.
        if (not xml_only or source_only or verify_xml_pages or verify_original_offsets or
                any(value is not None for value in (inventory_sha256, dumpstatus, page_sql, index, index_sha256,
                    namespace_registry, registry_sha256, redirect_sql, writer_redirects, explain_lengths))):
            raise ValueError('An original XML pin supports only a standalone --xml-only check')
        if (not re.fullmatch(r'[a-z0-9_]+wiktionary', edition) or not re.fullmatch(r'[0-9]{8}', date)
                or not re.fullmatch(r'[a-f0-9]{64}', original_xml_sha256 or '')
                or type(original_xml_bytes) is not int or original_xml_bytes <= 0):
            raise ValueError('Expected dated edition, original XML SHA-256 and positive archive byte count')
        name = f'{edition}-{date}-pages-meta-current.xml.bz2'
        xml = _verify_xml_members(source_xml, edition, {name:(original_xml_bytes, original_xml_sha256)},
                                  None, xml_only=True, archive_sha256=True, review_text_ranges=review_text_ranges)
        return dict(scope='pinned-monolithic-xml-only', edition=edition, date=date,
                    original_archive=dict(name=name, bytes=original_xml_bytes, sha256=original_xml_sha256), **xml)
    if inventory_sha256 is None or dumpstatus is None:
        raise ValueError('Select the discovery inventory pin and its saved dump status')
    if index_sha256 is not None and not re.fullmatch(r'[a-f0-9]{64}', index_sha256):
        raise ValueError('Expected a lowercase SHA-256 pin')
    rows = selected_source_files(edition, date, inventory_sha256, dumpstatus)
    if (namespace_registry is None) != (registry_sha256 is None):
        raise ValueError('Select both namespace registry and its SHA-256 pin')
    registry = None
    if namespace_registry is not None:
        from build_wiktionaries import read_pinned_namespace_routes
        registry = read_pinned_namespace_routes(namespace_registry, registry_sha256, edition, date)
    if explain_lengths is not None and not xml_only:
        raise ValueError('Explaining source byte discrepancies requires --xml-only')
    if xml_only and (source_only or page_sql is not None):
        raise ValueError('XML-only verification cannot also compare page SQL')
    if not xml_only and page_sql is None:
        raise ValueError('Selected page SQL is required for a table comparison')
    if source_only or xml_only:
        if (index is not None or index_sha256 is not None or verify_xml_pages or verify_original_offsets
                or writer_redirects is not None):
            raise ValueError('Source-only verification cannot attest a producer index, offsets or redirect provider')
        if xml_only:
            graph = None
            if redirect_sql is not None:
                with selected_sql_input(redirect_sql, edition, date, rows, 'redirect', wire_digest=True,
                                        size_limit=redirects.MAX_SQL_BYTES) as (stream, sha1, digest):
                    graph = SourceRedirectGraph(redirects.source_records(stream))
            disputed = {} if explain_lengths is not None else None
            result = dict(scope='original-xml-only' if graph is None else 'original-xml-vs-redirect-sql',
                          edition=edition, date=date, source_inventory_sha256=inventory_sha256,
                          **verify_source_xml(source_xml, rows, registry, xml_only=True, redirect_graph=graph, disputed_lengths=disputed,
                                              review_text_ranges=review_text_ranges))
            if graph is not None:
                result['source_redirect_graph'] = dict(graph.summary(), redirect_sql_sha1=sha1, redirect_sql_sha256=digest)
            if explain_lengths is not None:
                result['disputed_page_lengths'] = explain_page_lengths(explain_lengths, edition, date, rows, disputed)
            return result
        if redirect_sql is not None and registry is None:
            raise ValueError('Redirect SQL comparison requires the dated namespace registry')
        export_rows = ExportSqlRows(registry, compare_redirects=redirect_sql is not None)
        xml = verify_source_xml(source_xml, rows, registry, collect_sql_rows=export_rows)
        destinations = None
        if redirect_sql is not None:
            destinations = RedirectDestinations()
            xml['source_redirect_sql'] = _compare_redirect_sql(redirect_sql, edition, date, rows, export_rows,
                                                               owner='original XML', destinations=destinations)
        page_check = verify_source_page_sql(page_sql, edition, date, rows, export_rows,
                                            observe_page=destinations.page if destinations is not None else None)
        if destinations is not None:
            xml['source_xml_redirect_destinations'] = destinations.summary(registry)
        return dict(scope='original-xml-vs-page-and-redirect-sql' if redirect_sql is not None else 'original-xml-vs-page-sql',
                    edition=edition, date=date,
                    source_inventory_sha256=inventory_sha256, source_page_sql=page_check, **xml)
    if index is None:
        raise ValueError('Producer verification requires the selected page index')
    before = file_binding(index)
    if source_xml and registry is None:
        raise ValueError('XML header verification requires the pinned namespace registry')
    if redirect_sql is not None and registry is None:
        raise ValueError('Redirect SQL comparison requires the dated namespace registry')
    if writer_redirects is not None and redirect_sql is None:
        raise ValueError('Writer redirect provider requires selected redirect SQL')
    original_slices = OriginalTextSlices() if verify_original_offsets else None
    verify_xml_pages = verify_xml_pages or verify_original_offsets
    if verify_xml_pages and not source_xml:
        raise ValueError('Whole XML page verification requires all original --source-xml inputs')
    xml = verify_source_xml(source_xml, rows, registry) if source_xml and not verify_xml_pages else {}
    membership = PageIdMembership(retain_xml=verify_xml_pages, track_sql_titles=True, namespace_registry=registry,
                                  track_redirect_targets=redirect_sql is not None)
    reviewed = reviewed_xml_member(dict(edition=edition, date=date, build_inputs={'files':list(map(list,rows))}))
    physical = [file_binding(p) for p in (writer_zstd, writer_frame_table)] if writer_zstd is not None else None
    with writer_zstd.open('rb') if physical else nullcontext() as staged:
        census = selected_index_census(index, page_ids=membership, original_slices=original_slices, reviewed_xml=reviewed,
            raw_dump=staged, dump_size=os.fstat(staged.fileno()).st_size if physical else None, zstd_table=writer_frame_table)
    if index_sha256 is not None and census['page_index_sha256'] != index_sha256:
        raise ValueError('Producer index differs from selected digest')
    proof = verify_source_page_sql(page_sql, edition, date, rows, membership)
    destinations = RedirectDestinations() if verify_xml_pages and redirect_sql is not None else None
    redirects_proof = (verify_source_redirect_sql(redirect_sql, edition, date, rows, membership, writer_wire=writer_redirects, destinations=destinations)
                       if redirect_sql is not None else None)
    if verify_xml_pages:
        xml = verify_source_xml(source_xml, rows, registry, membership, original_slices=original_slices, redirect_destinations=destinations,
            decoded_writer_sha256=census['selected_stream_table']['zstd_frames']['decoded_xml_sha256'] if physical else None)
    if physical and [file_binding(p) for p in (writer_zstd, writer_frame_table)] != physical:
        raise ValueError('Selected Writer frames changed during source comparison')
    if file_binding(index) != before:
        raise ValueError('Producer index changed during source comparison')
    result = dict(scope='source-index-vs-page-sql', edition=edition, date=date,
                  source_inventory_sha256=inventory_sha256, producer_page_index=dict(census, source_page_sql=proof))
    if redirects_proof is not None:
        result['source_redirect_sql'] = redirects_proof
    result.update(xml)
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--edition', required=True)
    parser.add_argument('--date', required=True)
    authority = parser.add_mutually_exclusive_group(required=True)
    authority.add_argument('--original-xml-sha256', help='Independent pin for one complete dated monolithic archive; --xml-only with --original-xml-bytes, no dumpstatus or SQL')
    parser.add_argument('--original-xml-bytes', type=int, help='Independently recorded compressed length with --original-xml-sha256')
    authority.add_argument('--source-inventory-sha256', help='Original discovery inventory pin, not a hash of the index')
    parser.add_argument('--dumpstatus', type=Path, help='Saved dumpstatus.json or dumpstatus.json.gz; required with the discovery inventory pin')
    parser.add_argument('--source-page-sql', type=Path, help='Required for producer and source-only table comparisons')
    selection = parser.add_mutually_exclusive_group(required=True)
    selection.add_argument('--producer-page-index', type=Path)
    selection.add_argument('--source-only', action='store_true',
                           help='Before compilation, compare all selected original XML revisions with page SQL. Does not verify an index, compiled edition or Reader.')
    selection.add_argument('--xml-only', action='store_true', help='Audit every current revision against its original XML declarations without a local SQL table or index')
    parser.add_argument('--explain-page-lengths', type=Path, metavar='PAGE_SQL',
                        help='In --xml-only mode, compare every XML byte-count discrepancy with page_len for the same dated SQL revisions; does not clear errors')
    parser.add_argument('--page-index-sha256', help='Also require an independently retained exact index digest')
    parser.add_argument('--namespace-registry', type=Path, help='Compare literal non-main title prefixes with the dated Writer registry')
    parser.add_argument('--namespace-registry-sha256', help='Required independent pin with --namespace-registry')
    parser.add_argument('--source-xml', action='append', type=Path, default=[], help='Repeat for every selected original .xml*.bz2 to compare dated siteinfo namespace IDs, names and case with the pinned registry')
    parser.add_argument('--verify-xml-pages', action='store_true',
                        help='Also stream every original XML page against the selected index; no unpacked copy or compiled output')
    parser.add_argument('--writer-zstd', type=Path, help='Existing Writer Zstd repack to compare in place against the original with --verify-original-offsets')
    parser.add_argument('--writer-frame-table', type=Path, help='Selected dump-streams.tsv accompanying --writer-zstd')
    parser.add_argument('--review-text-ranges', action='store_true',
                        help='With --xml-only, fingerprint original main-text coordinates and storage flags in the same XML pass')
    parser.add_argument('--verify-original-offsets', action='store_true',
                        help='Implies --verify-xml-pages. Compare main-text coordinates and decode flags with one original XML. For a v3 index, supply its Writer Zstd dump and frame table')
    parser.add_argument('--source-redirect-sql', type=Path, help='Compare dated redirect IDs and targets to the selected index or to original XML; --xml-only also traces chains without a page table')
    parser.add_argument('--writer-redirects', type=Path, help='Also compare every existing provider row, including SQL-only fragments; requires --source-redirect-sql')
    args = parser.parse_args(argv)
    try:
        result = verify(args.edition, args.date, args.source_inventory_sha256, args.dumpstatus,
                        args.source_page_sql, args.producer_page_index, args.page_index_sha256,
                        namespace_registry=args.namespace_registry, registry_sha256=args.namespace_registry_sha256,
                        source_xml=args.source_xml, verify_xml_pages=args.verify_xml_pages, verify_original_offsets=args.verify_original_offsets,
                        redirect_sql=args.source_redirect_sql, writer_redirects=args.writer_redirects, source_only=args.source_only, xml_only=args.xml_only,
                        explain_lengths=args.explain_page_lengths, original_xml_sha256=args.original_xml_sha256,
                        original_xml_bytes=args.original_xml_bytes, review_text_ranges=args.review_text_ranges,
                        writer_zstd=args.writer_zstd, writer_frame_table=args.writer_frame_table)
    except (ValueError, OSError, EOFError, zlib.error, KeyError, TypeError) as error:
        parser.exit(1, f'Source comparison failed: {error}\n')
    print(json.dumps(result, sort_keys=True))
    if args.xml_only and result['revision_differences']['mismatched_pages']:
        return 2
    if (args.source_only or args.xml_only) and not result['original_xml_revisions']['all_main_bodies_stored']:
        return 2  # Metadata matched, but unavailable bodies cannot certify compile inputs.
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
