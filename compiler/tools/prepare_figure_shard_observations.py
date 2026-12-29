"""Bind independently replayed ordinary Figure books to verified Writer shards."""
from pathlib import Path
import hashlib

import prepare_figure_page_observations as primary
import page_index_audit as index_reader

ROLE = 'figure-shard-observations'
SNAPSHOT = ROLE + '.json'
NAMESPACE = ROLE + '.namespace-registry.tsv'
DEFAULTS = ROLE + '.figure-siteinfo.raw.json'
MANIFEST = ROLE + '.manifest.json'
COMPLETE = ROLE + '.complete.json'
SCHEMA = 'wikidict.figure-shard-observations.v1'


def part_name(start):
    return f'book-{start:08d}.json'


def describe(raw):
    return dict(bytes=len(raw), sha256=primary.digest(raw))


def replay(root, source, index=None):
    # Never import the entire set at once. Each piece is a normal complete
    # observation document subject to the existing parser and byte ceiling.
    namespace = primary.regular(root / NAMESPACE, primary.MAX_RESPONSE)
    defaults = primary.regular(root / DEFAULTS, primary.MAX_RESPONSE)
    if (not isinstance(source, dict) or set(source) - {'unobserved_shard_pages'} != {'schema', 'shard_pages', 'books'} or
            source['schema'] != SCHEMA or type(source['shard_pages']) is not int or
            source['shard_pages'] <= 0 or not isinstance(source['books'], list) or
            not 1 <= len(source['books']) <= 256):
        raise ValueError('Invalid Figure shard catalog')
    if 'unobserved_shard_pages' in source:
        size = source['unobserved_shard_pages']
        if type(size) is not int or not source['shard_pages'] < size <= 100000 or size % source['shard_pages']:
            raise ValueError('Invalid unobserved shard interval')
    artifacts = {NAMESPACE: describe(namespace), DEFAULTS: describe(defaults)}
    pages, titles = {}, set()
    previous = -1
    for row in source['books']:
        if (not isinstance(row, dict) or set(row) != {'start', 'file'} or
                type(row['start']) is not int or row['start'] <= previous or
                row['start'] % source['shard_pages'] or row['start'] > 2**64 - 1):
            raise ValueError('Misaligned or repeated Figure shard')
        previous = row['start']
        name = part_name(previous)
        raw = primary.regular(root / name, primary.MAX_INPUT)
        artifacts[name] = describe(raw)
        if primary.encoded(artifacts[name]) != primary.encoded(row['file']):
            raise ValueError('Changed Figure shard book')
        doc = primary.validate_document(raw, namespace, defaults)
        if set(doc) != {'schema', 'wiki', 'date', 'namespace_sha256', 'defaults_sha256', 'pages'} or not doc['pages']:
            raise ValueError('Figure shards require page-only observation books')
        for page in doc['pages']:
            title = page['namespace_id'], page['title']
            if page['page_id'] in pages or title in titles or len(pages) >= 512:
                raise ValueError('Duplicate or excessive Figure shard page selection')
            pages[page['page_id']] = previous, page['revision_id'], *title
            titles.add(title)
    if index is not None:
        check_index(index, source['shard_pages'], pages)
    return doc['wiki'], doc['date'], artifacts


def check_index(index, interval, pages):
    path, expected = index
    streamed = False
    digest = hashlib.sha256()
    count = 0
    with path.open('rb') as stream:
        while raw := stream.readline(index_reader.MAX_LINE_BYTES + 1):
            if len(raw) > index_reader.MAX_LINE_BYTES:
                raise ValueError('Oversize Figure shard index row')
            digest.update(raw)
            row = raw.removesuffix(b'\n')
            if row.startswith(b'#'):
                if index_reader.stream_declaration(row, stream.tell() - len(raw)):
                    streamed = True
                continue
            if not row:
                continue
            fields = index_reader.split_index_row(row, count)
            if streamed:
                fields.pop(0)
            _, _, pid, revision, namespace = index_reader.page_fields(fields, count)
            if pid in pages:
                if pages.pop(pid) != (count // interval * interval, revision, namespace, fields[2].decode()):
                    raise ValueError('Figure book belongs to a different page or shard')
            count += 1
    if pages or count != expected['rows'] or digest.hexdigest() != expected['sha256']:
        raise ValueError('Figure shard selection does not match the complete index')


def manifest(root, raw, source, index=None):
    wiki, date, artifacts = replay(root, source, index)
    artifacts[SNAPSHOT] = describe(raw)
    return dict(schema=SCHEMA, wiki=wiki, date=date, namespace_registry_sha256=artifacts[NAMESPACE]['sha256'],
                output_sha256=artifacts[SNAPSHOT]['sha256'], artifacts=artifacts,
                generator_sha256=primary.digest(Path(__file__).read_bytes()),
                validator_sha256=primary.producer()['generator_sha256'])


def validated_capture(path, edition=None, date=None, *, index=None):
    path = Path(path)
    if path.name != SNAPSHOT or path.parent.is_symlink():
        raise ValueError('Invalid Figure shard catalog path')
    raw = primary.regular(path, primary.MAX_MANIFEST)
    record = manifest(path.parent, raw, primary.decode(raw), index)
    stored = primary.regular(path.with_name(MANIFEST), primary.MAX_MANIFEST)
    complete = primary.regular(path.with_name(COMPLETE), primary.MAX_MANIFEST)
    if (stored != primary.encoded(record) or
            complete != primary.encoded(dict(schema=SCHEMA, manifest_sha256=primary.digest(stored))) or
            (edition is not None and edition != record['wiki']) or (date is not None and date != record['date'])):
        raise ValueError('Invalid Figure shard capture')
    inventory = {name: row['sha256'] for name, row in record['artifacts'].items()}
    return record, {**inventory, MANIFEST: primary.digest(stored), COMPLETE: primary.digest(complete)}


def pack(books, interval, namespace, defaults, output, *, unobserved_shard_pages=None):
    root = Path(output)
    root.mkdir(parents=True, exist_ok=False)
    (root / NAMESPACE).write_bytes(primary.regular(namespace, primary.MAX_RESPONSE))
    (root / DEFAULTS).write_bytes(primary.regular(defaults, primary.MAX_RESPONSE))
    rows = []
    for start, path in sorted(books.items()):
        raw = primary.regular(path, primary.MAX_INPUT)
        (root / part_name(start)).write_bytes(raw)
        rows.append(dict(start=start, file=describe(raw)))
    source = dict(schema=SCHEMA, shard_pages=interval, books=rows)
    if unobserved_shard_pages is not None:
        source['unobserved_shard_pages'] = unobserved_shard_pages
    raw = primary.encoded(source)
    record = manifest(root, raw, source)
    (root / SNAPSHOT).write_bytes(raw)
    stored = primary.encoded(record)
    (root / MANIFEST).write_bytes(stored)
    (root / COMPLETE).write_bytes(primary.encoded(dict(schema=SCHEMA, manifest_sha256=primary.digest(stored))))
    return validated_capture(root / SNAPSHOT)[0]


def bind(path, digest, interval, index, wiki, date):
    return bind_plan(path, digest, interval, index, wiki, date)[0]


def bind_plan(path, digest, interval, index, wiki, date):
    path = Path(path)
    record, _ = validated_capture(path, wiki, date, index=index)
    raw = primary.regular(path, primary.MAX_MANIFEST)
    catalog = primary.decode(raw)
    if primary.digest(raw) != digest or record['output_sha256'] != digest or interval != catalog['shard_pages']:
        raise ValueError('Selected Figure shard catalog or interval changed')
    return {row['start']: (path.with_name(part_name(row['start'])), row['file']['sha256'])
            for row in catalog['books']}, catalog.get('unobserved_shard_pages', interval)


def shard_limits(start, end, interval, books, unobserved):
    # Keep the indexed offsets. Never cross an authenticated book boundary.
    limits = {}
    while start < end:
        stop = min(start + interval, end)
        if start not in books:
            ceiling = min(start + unobserved, end)
            while stop < ceiling and stop not in books:
                stop = min(stop + interval, ceiling)
        limits[start] = stop - start
        start = stop
    return limits


def check_coverage(books, start, coverage):
    observed = coverage.get('figure_page_observations_snapshot')
    selected = books.get(start)
    if selected is None:
        if observed is not None:
            raise ValueError('Unselected Figure shard book was used')
    elif (not isinstance(observed, dict) or observed.get('path') != str(selected[0]) or
          observed.get('sha256') != selected[1]):
        raise ValueError('Writer did not consume the selected Figure shard book')
    return coverage
