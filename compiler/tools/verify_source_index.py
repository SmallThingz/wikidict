#!/usr/bin/env python3
"""Check an existing producer page index against dated source SQL before a build.

Offline and read-only. Needs neither a Reader executable nor an output
publication. A passing source comparison is not a compiled-edition result.
"""
import argparse
import bz2
import hashlib
import json
import os
import re
import stat
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path

from audit_checkpoint import file_binding
from download_wiktionaries import JOBS, files_from_status, read_saved_status, source_inventory_sha256
from raw_export_extents import EXPORT
from page_index_audit import PageIdMembership, selected_index_census, verify_source_page_sql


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


def check_site_namespaces(site, registry):
    """Compare only declarations owned by the dated XML, never API aliases or roles."""
    prefix = '{' + EXPORT + '}'

    def child(owner, name):
        matches = [el for el in owner if el.tag.rpartition('}')[2] == name]
        if len(matches) != 1 or matches[0].tag != prefix + name:
            raise ValueError('Missing or ambiguous XML siteinfo ' + name)
        return matches[0]

    database = child(site, 'dbname')
    if len(database) or database.text != registry.wiki:
        raise ValueError('XML site database differs from selected edition')
    seen = set()
    for row in child(site, 'namespaces'):
        key = row.get('key', '')
        if (row.tag != prefix + 'namespace' or len(row)
                or not re.fullmatch(r'0|-?[1-9][0-9]{0,9}', key)):
            raise ValueError('Invalid XML namespace declaration')
        ns = int(key)
        if (ns in seen or ns not in registry.routes or registry.routes[ns][0] != (row.text or '')
                or row.get('case') != registry.case_by_id[ns]):
            raise ValueError(f'XML namespace {ns} differs from selected registry or is repeated')
        seen.add(ns)
    if seen != registry.routes.keys():
        raise ValueError('XML namespace declarations omit selected registry IDs')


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


def verify_source_headers(paths, source_files, registry):
    # Discovery has already validated every member name and role: only
    # metacurrentdump may end in .bz2. Do not infer completeness from a glob.
    selected = {name:(size, sha1) for _, _, name, size, sha1 in source_files if name.endswith('.bz2')}
    if not selected or len(paths) != len(selected) or {p.name for p in paths} != selected.keys():
        raise ValueError('Expected every selected XML member exactly once')
    for path in paths:
        size, digest = selected[path.name]
        before = file_binding(path)
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size != size or not os.path.samestat(info, path.lstat()):
                raise ValueError(f'XML member size or type differs: {path.name}')
            if hashlib.file_digest(stream, 'sha1').hexdigest() != digest:
                raise ValueError(f'XML member digest differs: {path.name}')
            stream.seek(0)
            try:
                with bz2.BZ2File(stream) as xml:
                    read_site_namespaces(xml, registry)
            except (OSError, EOFError, ET.ParseError, ValueError) as error:
                raise ValueError(f'{path.name}: {error}') from error
            if file_binding(path) != before:
                raise ValueError(f'XML member changed during comparison: {path.name}')
    return dict(registry_sha256=registry.sha256, namespaces_per_member=len(registry.routes),
                member_sha1={name:digest for name, (_, digest) in selected.items()})


def verify(edition, date, inventory_sha256, dumpstatus, page_sql, index, index_sha256=None,
           *, namespace_registry=None, registry_sha256=None, source_xml=()):
    if index_sha256 is not None and not re.fullmatch(r'[a-f0-9]{64}', index_sha256):
        raise ValueError('Expected a lowercase SHA-256 pin')
    rows = selected_source_files(edition, date, inventory_sha256, dumpstatus)
    before = file_binding(index)
    if (namespace_registry is None) != (registry_sha256 is None):
        raise ValueError('Select both namespace registry and its SHA-256 pin')
    registry = None
    if namespace_registry is not None:
        from build_wiktionaries import read_pinned_namespace_routes
        registry = read_pinned_namespace_routes(namespace_registry, registry_sha256, edition, date)
    if source_xml and registry is None:
        raise ValueError('XML header verification requires the pinned namespace registry')
    headers = verify_source_headers(source_xml, rows, registry) if source_xml else None
    membership = PageIdMembership(retain_xml=False, track_sql_titles=True, namespace_registry=registry)
    census = selected_index_census(index, page_ids=membership)
    if index_sha256 is not None and census['page_index_sha256'] != index_sha256:
        raise ValueError('Producer index differs from selected digest')
    proof = verify_source_page_sql(page_sql, edition, date, rows, membership)
    if file_binding(index) != before:
        raise ValueError('Producer index changed during source comparison')
    result = dict(scope='source-index-vs-page-sql', edition=edition, date=date,
                  source_inventory_sha256=inventory_sha256, producer_page_index=dict(census, source_page_sql=proof))
    if headers is not None:
        result['source_xml_namespace_headers'] = headers
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--edition', required=True)
    parser.add_argument('--date', required=True)
    parser.add_argument('--source-inventory-sha256', required=True, help='Original discovery inventory pin, not a hash of the index')
    parser.add_argument('--dumpstatus', type=Path, required=True, help='Saved dumpstatus.json or dumpstatus.json.gz')
    parser.add_argument('--source-page-sql', type=Path, required=True)
    parser.add_argument('--producer-page-index', type=Path, required=True)
    parser.add_argument('--page-index-sha256', help='Also require an independently retained exact index digest')
    parser.add_argument('--namespace-registry', type=Path, help='Compare literal non-main title prefixes with the dated Writer registry')
    parser.add_argument('--namespace-registry-sha256', help='Required independent pin with --namespace-registry')
    parser.add_argument('--source-xml', action='append', type=Path, default=[], help='Repeat for every selected original .xml*.bz2 to compare dated siteinfo namespace IDs, names and case with the pinned registry')
    args = parser.parse_args(argv)
    try:
        result = verify(args.edition, args.date, args.source_inventory_sha256, args.dumpstatus,
                        args.source_page_sql, args.producer_page_index, args.page_index_sha256,
                        namespace_registry=args.namespace_registry, registry_sha256=args.namespace_registry_sha256, source_xml=args.source_xml)
    except (ValueError, OSError, EOFError, zlib.error, KeyError, TypeError) as error:
        parser.exit(1, f'Source comparison failed: {error}\n')
    print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    main()
