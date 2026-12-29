"""Offline capture for the Writer's separate normal missing-Figure GET book."""
import argparse
from pathlib import Path
import re

import prepare_figure_page_observations as primary

ROLE = 'figure-missing-page-observations'
SNAPSHOT = ROLE + '.json'
DEFAULTS = ROLE + '.figure-siteinfo.raw.json'
NAMESPACE = ROLE + '.namespace-registry.tsv'
MANIFEST = ROLE + '.manifest.json'
COMPLETE = ROLE + '.complete.json'
SCHEMA = 'wikidict.figure-missing-page-observation-capture.v1'


def validate_page(page, wiki, defaults):
    # Source, DOM, file absence, and CSS correspondence must still be proved by
    # Book.initNormalMissing against the live Writer's selected Figure tuple.
    if (set(page) != {'namespace_id', 'page_id', 'revision_id', 'title', 'raw_sha256',
                     'normal_missing_expanded', 'text_class_scope', 'outer_context',
                     'page_styles', 'occurrences', 'figure_style_operations'} or
            any(type(page[k]) is not int or page[k] <= 0 for k in ('page_id', 'revision_id')) or
            type(page['namespace_id']) is not int or not page['title'] or
            not re.fullmatch('[a-f0-9]{64}', page['raw_sha256']) or page['text_class_scope'] is not True):
        raise ValueError('Invalid normal missing page')
    source = page['normal_missing_expanded'].encode()
    if not 0 < len(source) <= primary.MAX_RESPONSE or b'\0' in source or not page['occurrences']:
        raise ValueError('Missing expanded source or occurrences')
    previous = 0
    for item, operation in zip(page['occurrences'], page['figure_style_operations'], strict=True):
        start, end = item['start'], item['end']
        if (set(item) != {'start', 'end', 'canonical_file', 'missing_content'} or
                item['missing_content'] is not True or not item['canonical_file'] or
                type(start) is not int or type(end) is not int or not previous <= start < end <= len(source) or
                not source[start:end].startswith(b'[[') or not source[start:end].endswith(b']]') or
                primary.encoded(operation) != primary.encoded(dict(start=start, end=end, media_kind='missing'))):
            raise ValueError('Invalid normal missing operation')
        previous = end
    outer = page['outer_context']
    if (set(outer) != {'response', 'receipt', 'profile', 'selected_body'} or
            outer['profile'] != 'mediawiki-vector-2022-1.48.0-wmf.6' or outer['selected_body'] != 'full_get_root'):
        raise ValueError('Invalid normal missing page root')
    receipt = primary.decode(outer['receipt'])
    if set(receipt) != {'core', 'sources'} or receipt['core'] is not None:
        raise ValueError('Invalid oldid receipt')
    row, = receipt['sources']
    body = outer['response'].encode()
    primary.descriptor(body, row)
    origin = wiki.removesuffix('wiktionary').replace('_', '-') + '.wiktionary.org'
    url = f"https://{origin}/w/index.php?oldid={page['revision_id']}"
    if (not 0 < len(body) <= primary.MAX_RESPONSE or row['url'] != url or row['final_url'] != url or
            row['status'] != 200 or not row['source_path'] or
            row['headers']['content-type'].split(';')[0].strip() != 'text/html'):
        raise ValueError('Wrong oldid transport identity')
    primary.validate_observed_missing_style_set(
        dict(profile=outer['profile'], defaults=defaults.decode(), served_set=page['page_styles']), defaults, wiki)


def capture(files):
    try:
        doc = primary.decode(files[SNAPSHOT])
        site = primary.decode(files[DEFAULTS])
        wiki, date = doc['wiki'], doc['date']
        if (set(doc) != {'schema', 'wiki', 'date', 'namespace_sha256', 'defaults_sha256', 'pages'} or
                doc['schema'] != 'wikidict.figure-page-observations.v8' or
                not re.fullmatch('[a-z0-9_]+wiktionary', wiki) or not re.fullmatch('[0-9]{8}', date) or
                doc['namespace_sha256'] != primary.digest(files[NAMESPACE]) or
                doc['defaults_sha256'] != primary.digest(files[DEFAULTS]) or
                (site['wiki'], site['date'], site['namespace_registry_sha256']) != (wiki, date, doc['namespace_sha256']) or
                not 0 < len(doc['pages']) <= 256):
            raise ValueError('Invalid normal missing observation identity')
        header = f"# wikidict-namespace-registry-v1\n# wiki\t{wiki}\n# dump-date\t{date}\n# content-language\t{site['content_language']}\n"
        if not files[NAMESPACE].startswith(header.encode()):
            raise ValueError('Normal missing observation namespace mismatch')
        ids, titles = set(), set()
        for page in doc['pages']:
            validate_page(page, wiki, files[DEFAULTS])
            key = page['namespace_id'], page['title']
            if page['page_id'] in ids or key in titles:
                raise ValueError('Duplicate normal missing page')
            ids.add(page['page_id'])
            titles.add(key)
    except (TypeError, KeyError, AttributeError) as exc:
        raise ValueError('Malformed normal missing observation book') from exc
    return dict(schema=SCHEMA, wiki=wiki, date=date, namespace_registry_sha256=doc['namespace_sha256'],
                output_sha256=primary.digest(files[SNAPSHOT]), generator_sha256=primary.digest(Path(__file__).read_bytes()),
                validator_sha256=primary.producer()['generator_sha256'],
                artifacts={name: dict(bytes=len(raw), sha256=primary.digest(raw)) for name, raw in files.items()})


def read_files(snapshot, namespace, defaults):
    return {SNAPSHOT: primary.regular(snapshot, primary.MAX_INPUT),
            NAMESPACE: primary.regular(namespace, primary.MAX_RESPONSE),
            DEFAULTS: primary.regular(defaults, primary.MAX_RESPONSE)}


def validated_capture(path, edition=None, date=None):
    path = Path(path)
    root = path.parent
    if path.name != SNAPSHOT or root.is_symlink():
        raise ValueError('Invalid normal missing capture path')
    files = read_files(path, root / NAMESPACE, root / DEFAULTS)
    record = capture(files)
    manifest = primary.regular(root / MANIFEST, primary.MAX_MANIFEST)
    complete = primary.regular(root / COMPLETE, primary.MAX_MANIFEST)
    if ((edition is not None and record['wiki'] != edition) or (date is not None and record['date'] != date) or
            manifest != primary.encoded(record) or
            complete != primary.encoded(dict(schema=SCHEMA, manifest_sha256=primary.digest(manifest)))):
        raise ValueError('Normal missing capture identity mismatch')
    return record, {name: primary.digest(raw) for name, raw in {**files, MANIFEST: manifest, COMPLETE: complete}.items()}


def pack(snapshot, namespace, defaults, output):
    files = read_files(snapshot, namespace, defaults)
    manifest = primary.encoded(capture(files))
    output = Path(output)
    output.mkdir(parents=True, exist_ok=False)
    for name, raw in files.items():
        (output / name).write_bytes(raw)
    (output / MANIFEST).write_bytes(manifest)
    (output / COMPLETE).write_bytes(primary.encoded(dict(schema=SCHEMA, manifest_sha256=primary.digest(manifest))))
    return validated_capture(output / SNAPSHOT)[0]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('snapshot', 'namespace', 'defaults', 'output'):
        parser.add_argument('--' + key, type=Path, required=True)
    print(pack(**vars(parser.parse_args()))['output_sha256'])
