#!/usr/bin/env python3
"""Prepare one edition's verified metadata and print builder flags as the final JSON line.

Use a completed download directory. Only missing dump status, current siteinfo and
Figure API metadata are requested. No XML, SQL or program source is downloaded.
Run under the same resource envelope as other corpus metadata jobs.
"""
import argparse
import bz2
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import urllib.parse
import xml.etree.ElementTree as ET

import build_wiktionaries as builder
import download_wiktionaries as dumps
import namespace_registry_snapshot as namespaces
import prepare_auxiliary_snapshots as auxiliary
import prepare_figure_metadata as figures
import prepare_file_metadata as evidence
import prepare_site_info as info
import site_info_snapshot as site

PROJECT = builder.PROJECT
STATUS = 'pagetable-dumpstatus.raw.json'
HEADER = 'dump-siteinfo.xml'
MARKER = 'capture.complete.json'


def local(path):
    path = PROJECT / path
    if not path.is_relative_to(PROJECT) or path.resolve() != path:
        raise ValueError(f'Expected a checkout-local path without symlinks: {path}')
    return path


def dated_header(path, wiki):
    with bz2.open(path) as stream:
        prefix, end, _ = stream.read(1024 * 1024).partition(b'</siteinfo>')
    if not end:
        raise ValueError('Missing or oversized XML site header')
    header = prefix + end + b'\n</mediawiki>\n'
    element = ET.fromstring(header).find('{*}siteinfo')
    if element is None or element.findtext('{*}dbname') != wiki:
        raise ValueError('XML edition mismatch')
    inventory = [{'id': int(row.attrib['key']), 'name': row.text or '', 'case': row.attrib['case']}
                 for row in element.findall('{*}namespaces/{*}namespace')]
    return header, inventory


def namespace_capture(root, source, files):
    xml = next((row for row in files if row['name'].endswith('.bz2')), None)
    if xml is None:
        raise ValueError('Missing dated XML input')
    wiki, date = xml['wiki'], xml['date']
    header, inventory = dated_header(source / xml['name'], wiki)
    query = dict(action='query', meta='siteinfo', siprop='general|namespaces|namespacealiases|interwikimap',
                 format='json', formatversion=2, maxlag=5)
    url = dumps.wiktionary_api(wiki) + '?' + urllib.parse.urlencode(query)
    identity = dict(wiki=wiki, date=date, source_xml=xml, dump_namespace_inventory=inventory,
                    page_table_files=[row for row in files if row['name'].endswith('-page.sql.gz')],
                    namespace_mismatches=[], siteinfo_source_url=url)
    marker = root / MARKER
    if marker.exists():
        record = builder.read_small_json(marker, site.MAX_BYTES)
        if not isinstance(record, dict) or any(record.get(key) != value for key, value in identity.items()):
            raise ValueError('Saved namespace capture differs from selected edition')
        builder.validate_capture_artifacts(root, record, (HEADER, STATUS, site.SNAPSHOT_NAME))
        if site.read_capture_bytes(root / HEADER) != header:
            raise ValueError('Changed dated header')
        dumps.check_saved_status(files, dumps.JOBS, root / STATUS, record['artifacts'][STATUS])
    else:
        if any((root / name).exists() for name in (HEADER, STATUS, site.SNAPSHOT_NAME)):
            raise ValueError('Uncommitted namespace capture')
        saved = local(source / STATUS)
        status = (evidence.small(saved, dumps.MAX_DISCOVERY_BYTES) if saved.exists()
                  else dumps.fetch(f'{dumps.BASE}/{wiki}/{date}/dumpstatus.json').encode())
        observed = dumps.files_from_status(wiki, date, dumps.JOBS, json.loads(status)['jobs'])
        if dumps.source_inventory_sha256(observed) != dumps.source_inventory_sha256(files):
            raise ValueError('Dated dump status differs from manifest')
        raw = dumps.fetch(url).encode()
        retrieved = evidence.utc()
        response = evidence.decode(raw)
        if (not isinstance(response, dict) or not isinstance(response.get('query'), dict)
                or any(key in response for key in ('errors', 'error', 'warnings', 'continue'))):
            raise ValueError('Incomplete namespace response')
        namespaces.render(wiki, date, response['query'], inventory)
        dumps.render_interwiki_map(response)
        artifacts = {site.SNAPSHOT_NAME: raw, HEADER: header, STATUS: status}
        record = dict(identity, retrieved_utc=retrieved,
                      siteinfo_temporal_scope='current at retrieval; not historical API state',
                      artifacts={key: evidence.digest(data) for key, data in artifacts.items()})
        for name, data in artifacts.items():
            auxiliary.put(root / name, data)
        auxiliary.document(marker, record)
    namespaces.build(root)
    site.validate_snapshot(root / site.SNAPSHOT_NAME, wiki, date)
    return record


def categories(root, manifest, downloads, wiki):
    # Keep the downloader's pinned manifest immutable. The category producer
    # consumes an additional mapping to the verified namespace capture.
    selected = root / 'manifest.json'
    auxiliary.document(selected, dict(manifest, auxiliary_capture_roots={wiki: str(root.relative_to(PROJECT))}))
    with tempfile.TemporaryDirectory(dir=PROJECT / '.tmp') as scratch:
        subprocess.run([sys.executable, '-B', auxiliary.__file__, '--project', str(PROJECT),
                        '--manifest', str(selected), '--downloads', str(downloads), '--scratch', scratch,
                        '--wikis', wiki, '--category-tree'], cwd=PROJECT, check=True)


def prepare(args):
    scratch = local('.tmp')
    scratch.mkdir(exist_ok=True)
    os.environ['TMPDIR'] = str(scratch)
    tempfile.tempdir = str(scratch)
    downloads = local(args.downloads)
    # The complete API and Scribunto sources are identical in these reviewed
    # deployments. Every response still selects its own revision and hashes.
    primary = local(args.primary_sources or 'compiler/tools/testdata/ab-site-statistics/normal-site-info')
    prefix = '' if args.primary_sources else 'site-info.source-'

    wiki = args.wiki
    manifest_path = local(downloads / 'manifest.json')
    manifest = dumps.load_input_manifest(manifest_path, args.sha256, downloads)
    files = dumps.select_manifest_files(manifest, [wiki])
    date = files[0]['date']
    if any(row['date'] != date for row in files):
        raise ValueError('Mixed dump dates')
    source = local(downloads / wiki / date)
    root = local(args.output / wiki / date)
    if root.is_relative_to(source) or source.is_relative_to(root):
        raise ValueError('Metadata must be separate from dump inputs')
    registries = dumps.selected_registry_rows(manifest, files)
    if len(registries) != 1:
        raise ValueError('Expected a pinned language registry')
    dumps.validate_registry_file(downloads, registries[0], manifest)
    info.primary_sources(primary, prefix)
    _, issues = dumps.check_local_inputs(source, files)
    if issues:
        raise ValueError('Unverified inputs: ' + '; '.join(issues))
    root.mkdir(parents=True, exist_ok=True)
    with builder.acquire_build_resource_lock(root / '.figure-inputs.lock'), figures.bind_inventory_downloads(downloads):
        for path in root.rglob('*'):
            if path.is_symlink() or not (path.is_dir() or path.is_file()):
                raise ValueError(f'Unsafe metadata path: {path}')
        record = namespace_capture(root, source, files)
        categories(root, manifest, downloads, wiki)
        namespace = root / 'namespace-registry.tsv'
        # Lua consumes the statistics profile. Image sizing has a separate
        # response with defaultoptions and its own receipt.
        for folder, profile in (('figure-defaults', info.FIGURE_PROFILE), ('site-info', info.PROFILE)):
            output = root / folder
            is_figure = profile == info.FIGURE_PROFILE
            if not output.exists():
                info.capture(argparse.Namespace(wiki=wiki, date=date, namespace_registry=namespace,
                                                primary_sources=primary, primary_sources_prefix=prefix,
                                                output=output, delay=1, wall_seconds=180, figure_defaults=is_figure))
            observed = info.validate_snapshot(output / info.SNAPSHOT, wiki, date, file_defaults=is_figure)
            if observed['profile'] != profile or observed['namespace_registry_sha256'] != auxiliary.sha(namespace):
                raise ValueError(f'{folder} profile or namespace mismatch')
            info.primary_sources(primary, prefix, core=observed['core'])
        snapshot = root / 'site-info' / info.SNAPSHOT
        snapshots = {'namespace-registry': namespace, 'site-info': snapshot,
                     'category-stats': root / 'category-stats.tsv', 'category-tree': root / 'category-tree.tsv'}
        complete = root / 'figure-inputs' / figures.COMPLETE
        snapshots.update(figures.prepare_for_build(root, manifest, files, downloads, namespace,
                                                   network=not complete.exists()))
        interwiki = root / 'interwiki-map.tsv'
        builder.validate_interwiki_provenance(interwiki, wiki, auxiliary.sha(interwiki))
        builder.resolve_edition_snapshot_options(manifest, {(wiki, date): files}, downloads, overrides=snapshots)
        builder.verified_auxiliary_hashes(snapshots, wiki, date, captured_selection=(record, files, root))
        if auxiliary.sha(manifest_path) != args.sha256:
            raise ValueError('Input manifest changed during metadata preparation')
        flags = ['--input-manifest', str(manifest_path.relative_to(PROJECT)), '--input-manifest-sha256', args.sha256]
        for role, path in {**snapshots, 'interwiki-map': interwiki}.items():
            flags.extend(['--' + role + '-snapshot', str(local(path).relative_to(PROJECT))])
        return flags


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('downloads', type=Path)
    parser.add_argument('wiki')
    parser.add_argument('sha256', help='Pinned SHA-256 of downloads/manifest.json')
    parser.add_argument('--output', type=Path, default=Path('data/metadata'))
    parser.add_argument('--primary-sources', type=Path, help='Override the checked-in reviewed site-info sources')
    args = parser.parse_args(argv)
    print(json.dumps(prepare(args)), flush=True)


if __name__ == '__main__':
    main()
