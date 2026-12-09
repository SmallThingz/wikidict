"""Check the current revision metadata of every page in the reviewed empty-edition XML inputs.

Read the existing ZIP or directory in place. JSON lines describe original source
bytes, never a compiler generation, a native run, or dictionary content parity.
"""
import argparse
import bz2
from collections import Counter
from contextlib import ExitStack
import json
from pathlib import Path
import xml.etree.ElementTree as ET
import zipfile
import zlib

from prepare_page_redirects import source_records
from source_redirect_graph import SourceRedirectGraph

from source_definition_audit import CompressedDigestReader, RevisionDifferences, RevisionMetadataMismatch, SourcePageAudit


REVIEW = Path(__file__).resolve().parents[1] / 'docs/empty-source-audit-2026-11-26.json'


def audit_member(stream, review, source, graph=None):
    pages = SourcePageAudit()
    issues, ids, revisions = RevisionDifferences(), {}, {}
    reader = CompressedDigestReader(stream, sha256=True)
    with bz2.BZ2File(reader) as xml:
        try:
            pages.read_member(xml, review['edition'], id_masks=ids, revision_bands=revisions,
                              measure_original=True, on_revision_mismatch=issues.record, redirect_graph=graph)
        except RevisionMetadataMismatch as error:
            if error.issue is not None or not issues.pages:
                raise
    # Do not attribute any findings to this edition unless the full member
    # (including its last compressed block) matches the independent review.
    if stream.tell() != source['bytes'] or reader.strong.hexdigest() != source['sha256']:
        raise ValueError('Compressed XML differs from reviewed archive')
    n = sum(pages.namespace_rows.values())
    if (pages.namespace_rows != review['namespace_counts'] or n != review['total_pages'] or
            any(sum(bits.bit_count() for bits in bands.values()) != n for bands in (ids, revisions))):
        raise ValueError('XML page or current revision population differs from dated review')
    stored = pages.main_text_rows.keys() <= {'stored'}
    status = 'source-mismatch' if issues.pages else 'checked' if stored else 'source-unavailable'
    return dict(edition=review['edition'], status=status,
                main_text_rows=pages.main_text_rows, all_main_bodies_stored=stored,
                xml_sha256=source['sha256'], xml_sha1=reader.digest.hexdigest(), compressed_bytes=source['bytes'],
                pages=n, distinct_current_revisions=n, source_availability=pages.source_availability,
                matched_slot_sha1=pages.matched_main_text_sha1_rows, matched_revision_sha1=pages.matched_revision_sha1_rows,
                **issues.summary())


def audit_selection(path, reviews, *, redirects=False):
    with ExitStack() as stack:
        archive = None if path.is_dir() else stack.enter_context(zipfile.ZipFile(path))
        names = Counter(archive.namelist()) if archive else None
        def selected(row, suffix):
            edition = row['edition']
            name = f'data/inputs/dumps/{edition}/20261001/{edition}-20261001-{suffix}'
            source, = [s for s in row['sources'] if s['path'] == name]
            if archive:
                if names[name] != 1 or archive.getinfo(name).file_size != source['bytes']:
                    raise ValueError('Missing, ambiguous or wrong-sized selected member: '+name)
                return source, archive.open(name)
            member = path / name
            if member.stat().st_size != source['bytes']:
                raise ValueError('Wrong selected member size: '+name)
            return source, member.open('rb')

        for row in reviews:
            edition = row['edition']
            try:
                if row['status'] != 'EXACT_DATED_SOURCE_JOIN_PASS' or row['xml_eof'] is not True:
                    raise ValueError('Not a complete original source review')
                graph = None
                if redirects:
                    sql, stream = selected(row, 'redirect.sql.gz')
                    with stream:
                        reader = CompressedDigestReader(stream, sha256=True)
                        graph = SourceRedirectGraph(source_records(reader))
                        if stream.tell() != sql['bytes'] or reader.strong.hexdigest() != sql['sha256']:
                            raise ValueError('Compressed redirect SQL differs from reviewed archive')
                source, stream = selected(row, 'pages-meta-current.xml.bz2')
                with stream:
                    result = audit_member(stream, row, source, graph)
                if graph is not None:
                    result['source_redirect_graph'] = dict(graph.summary(), redirect_sql_sha256=sql['sha256'])
            except (EOFError, OSError, ValueError, ET.ParseError, zipfile.BadZipFile, zlib.error) as err:
                result = dict(edition=edition,status='not-verified',error=str(err))
            yield result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inputs', type=Path, help='Original dated XML collection (ZIP or directory containing data/inputs/dumps)')
    parser.add_argument('--redirects', action='store_true', help='Compare every XML redirect to the original SQL and trace all local chains in the same XML pass')
    args = parser.parse_args()
    review = json.loads(REVIEW.read_bytes())
    if review['schema'] != 'wikidict.dated-empty-source-audit.v1':
        raise ValueError('Unknown dated review')
    statuses = Counter()
    for result in audit_selection(args.inputs, review['editions'], redirects=args.redirects):
        statuses[result['status']] += 1
        print(json.dumps(result,separators=(',',':')))
    return 0 if statuses and set(statuses) == {'checked'} else 2


if __name__ == '__main__':
    raise SystemExit(main())
