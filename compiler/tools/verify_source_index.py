#!/usr/bin/env python3
"""Check an existing producer page index against dated source SQL before a build.

Offline and read-only. Needs neither a Reader executable nor an output
publication. A passing source comparison is not a compiled-edition result.
"""
import argparse
import json
import re
import sys
import zlib
from pathlib import Path

from audit_checkpoint import file_binding
from download_wiktionaries import JOBS, files_from_status, read_saved_status, source_inventory_sha256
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


def verify(edition, date, inventory_sha256, dumpstatus, page_sql, index, index_sha256=None,
           *, namespace_registry=None, registry_sha256=None):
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
    membership = PageIdMembership(retain_xml=False, track_sql_titles=True, namespace_registry=registry)
    census = selected_index_census(index, page_ids=membership)
    if index_sha256 is not None and census['page_index_sha256'] != index_sha256:
        raise ValueError('Producer index differs from selected digest')
    proof = verify_source_page_sql(page_sql, edition, date, rows, membership)
    if file_binding(index) != before:
        raise ValueError('Producer index changed during source comparison')
    return dict(scope='source-index-vs-page-sql', edition=edition, date=date,
                source_inventory_sha256=inventory_sha256, producer_page_index=dict(census, source_page_sql=proof))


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
    args = parser.parse_args(argv)
    try:
        result = verify(args.edition, args.date, args.source_inventory_sha256, args.dumpstatus,
                        args.source_page_sql, args.producer_page_index, args.page_index_sha256,
                        namespace_registry=args.namespace_registry, registry_sha256=args.namespace_registry_sha256)
    except (ValueError, OSError, EOFError, zlib.error, KeyError, TypeError) as error:
        parser.exit(1, f'Source comparison failed: {error}\n')
    print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    main()
