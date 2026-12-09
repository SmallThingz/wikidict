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

from source_definition_audit import CompressedDigestReader, RevisionMetadataMismatch, SourcePageAudit


REVIEW = Path(__file__).resolve().parents[1] / 'docs/empty-source-audit-2026-11-26.json'


def audit_member(stream, review, source):
    pages = SourcePageAudit()
    fields, ids, revisions = Counter(), {}, {}
    examples, previous, bad_pages = [], None, 0
    witnesses = Counter()

    def record(issue):
        nonlocal previous, bad_pages
        page, field = issue['page_id'], issue['field']
        for key in ('matching_body_sha1','without_final_lf_sha1'):
            if key in issue:
                witnesses[key] += 1
        fields[field] += 1
        if page != previous:
            previous = page
            bad_pages += 1
            if bad_pages <= 20:
                examples.append(dict(page_id=page, revision_id=issue['revision_id'], namespace=issue['namespace'], differences={}))
        if bad_pages <= 20:
            examples[-1]['differences'][field] = dict(declared=issue['declared'], observed=issue['observed'])
            for key in ('matching_body_sha1','without_final_lf_sha1'):
                if key in issue:
                    examples[-1][key] = issue[key]

    reader = CompressedDigestReader(stream, sha256=True)
    with bz2.BZ2File(reader) as xml:
        try:
            pages.read_member(xml, review['edition'], id_masks=ids, revision_bands=revisions, on_revision_mismatch=record)
        except RevisionMetadataMismatch:
            if not bad_pages:
                raise
    # Do not attribute any findings to this edition unless the full member
    # (including its last compressed block) matches the independent review.
    if stream.tell() != source['bytes'] or reader.strong.hexdigest() != source['sha256']:
        raise ValueError('Compressed XML differs from reviewed archive')
    n = sum(pages.namespace_rows.values())
    if (pages.namespace_rows != review['namespace_counts'] or n != review['total_pages'] or
            any(sum(bits.bit_count() for bits in bands.values()) != n for bands in (ids, revisions))):
        raise ValueError('XML page or current revision population differs from dated review')
    return dict(edition=review['edition'], status='source-mismatch' if bad_pages else 'checked',
                xml_sha256=source['sha256'], xml_sha1=reader.digest.hexdigest(), compressed_bytes=source['bytes'],
                pages=n, distinct_current_revisions=n, source_availability=pages.source_availability,
                matched_slot_sha1=pages.matched_main_text_sha1_rows, matched_revision_sha1=pages.matched_revision_sha1_rows,
                size_disagreements_with_both_hashes_matched=witnesses['matching_body_sha1'],
                hash_disagreements_matching_without_final_lf=witnesses['without_final_lf_sha1'],
                mismatched_pages=bad_pages, mismatched_fields=dict(fields), examples=examples)


def audit_selection(path, reviews):
    with ExitStack() as stack:
        archive = None if path.is_dir() else stack.enter_context(zipfile.ZipFile(path))
        names = Counter(archive.namelist()) if archive else None
        for row in reviews:
            edition = row['edition']
            try:
                if row['status'] != 'EXACT_DATED_SOURCE_JOIN_PASS' or row['xml_eof'] is not True:
                    raise ValueError('Not a complete original source review')
                name = f'data/inputs/dumps/{edition}/20261001/{edition}-20261001-pages-meta-current.xml.bz2'
                source, = [s for s in row['sources'] if s['path'] == name]
                if archive:
                    if names[name] != 1 or archive.getinfo(name).file_size != source['bytes']:
                        raise ValueError('Missing, ambiguous or wrong-sized selected XML member')
                    stream = archive.open(name)
                else:
                    member = path / name
                    if member.stat().st_size != source['bytes']:
                        raise ValueError('Wrong selected XML size')
                    stream = member.open('rb')
                with stream:
                    result = audit_member(stream, row, source)
            except (EOFError, OSError, ValueError, ET.ParseError, zipfile.BadZipFile) as err:
                result = dict(edition=edition,status='not-verified',error=str(err))
            yield result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inputs', type=Path, help='Original dated XML collection (ZIP or directory containing data/inputs/dumps)')
    args = parser.parse_args()
    review = json.loads(REVIEW.read_bytes())
    if review['schema'] != 'wikidict.dated-empty-source-audit.v1':
        raise ValueError('Unknown dated review')
    statuses = Counter()
    for result in audit_selection(args.inputs, review['editions']):
        statuses[result['status']] += 1
        print(json.dumps(result,separators=(',',':')))
    return 0 if statuses and set(statuses) == {'checked'} else 2


if __name__ == '__main__':
    raise SystemExit(main())
