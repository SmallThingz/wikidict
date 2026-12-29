"""Capture exact #language pairs without claiming complete CLDR or Lua coverage."""
from pathlib import Path
import re
import time
from urllib.parse import urlencode

import prepare_file_metadata as e
from prepare_language_names import namespace_identity

SCHEMA = 'wikidict.language-names-parser-capture.v1'
MANIFEST = 'language-names.manifest.json'
SNAPSHOT = 'language-names.tsv'
NS = 'language-names.namespace-registry.tsv'
RAW = 'language-names.parser-{:03}.json'


def request(wiki, display, codes):
    suffix = '' if display is None else '|' + display
    text = '\n'.join('{{#language:' + code + suffix + '}}' for code in codes)
    return e.wiktionary_api(wiki) + '?' + urlencode(dict(
        action='expandtemplates', format='json', formatversion=2, prop='wikitext', text=text, maxlag=5))


def projection(root, wiki, date, codes, fetch=False, *, autonyms=False):
    ns = e.small(root / NS)
    display = namespace_identity(ns, wiki, date)
    profile = '-' if autonyms else display
    pattern = r'(?:[^\W_]|[+.,… -]){1,32}' if autonyms else r'(?:[a-z0-9.,…-]{1,32}|\{[a-z]{2,3})'
    if (not isinstance(codes, list) or not 1 <= len(codes) <= 2048 or
            any(not isinstance(c, str) or c != c.strip() or not re.fullmatch(pattern, c) for c in codes)
            or codes != sorted(set(codes))):
        raise ValueError('Invalid language parser inventory')
    rows = ['# wikidict-language-names-v1', '# wiki\t' + wiki, '# dump-date\t' + date,
            '# content-language\t' + display, f'C\t{profile}\tparser\t{len(codes)}']
    artifacts = {NS: e.digest(ns)}
    requests = []
    for start in range(0, len(codes), 60):
        batch = codes[start:start + 60]
        name = RAW.format(start // 60)
        url = request(wiki, None if autonyms else display, batch)
        if fetch:
            if start:
                time.sleep(1)
            status, headers, raw = e.get_response(url, 30)
            if status != 200 or not any(k.lower() == 'content-type' and v.startswith('application/json')
                                        for k, v in headers.items()):
                raise ValueError('Failed parser observation')
            e.put(root / name, raw)
        raw = e.small(root / name, 1024 * 1024)
        data = e.decode(raw)
        if set(data) != {'expandtemplates'} or not isinstance(data['expandtemplates'].get('wikitext'), str):
            raise ValueError('Unexpected parser response')
        values = data['expandtemplates']['wikitext'].split('\n')
        for code, value in zip(batch, values, strict=True):
            # A single stray opening brace before a short code cannot
            # introduce a nested call. Accept only exact literal echoes.
            if code.startswith('{') and code == value:
                rows.append(f'N\t{profile}\tparser\t{code}\t{value}')
                continue
            if " " in code and value != code:
                raise ValueError("Expected a literal parser echo")
            if not value or len(value.encode()) > 4096 or any(c in value for c in '\r\t\x00{}<>[]\\'):
                raise ValueError('Unresolved or unsafe parser value')
            rows.append(f'N\t{profile}\tparser\t{code}\t{value}')
        requests.append(url)
        artifacts[name] = e.digest(raw)
    tsv = ('\n'.join(rows) + '\n').encode()
    artifacts[SNAPSHOT] = e.digest(tsv)
    record = dict(schema=SCHEMA, wiki=wiki, date=date, content_language=display,
                  codes=codes, requests=requests, scope='current-at-retrieval', artifacts=artifacts,
                  namespace_registry_sha256=artifacts[NS], output_sha256=artifacts[SNAPSHOT],
                  producer_sha256=e.digest(Path(__file__).read_bytes()))
    if autonyms:
        record['autonyms'] = True
    return record, tsv


def capture(root, namespace, wiki, date, codes, *, autonyms=False):
    root.mkdir(parents=True, exist_ok=False)
    e.put(root / NS, e.small(namespace))
    record, tsv = projection(root, wiki, date, sorted(set(codes)), True, autonyms=autonyms)
    record['retrieved_utc'] = e.utc()
    e.put(root / SNAPSHOT, tsv)
    e.put(root / MANIFEST, e.encoded(record))
    return validate_snapshot(root / SNAPSHOT, wiki, date)


def validate_snapshot(path, wiki=None, date=None):
    path = Path(path)
    raw = e.small(path.parent / MANIFEST, 1024 * 1024)
    saved = e.decode(raw)
    record, tsv = projection(path.parent, wiki or saved['wiki'], date or saved['date'], saved['codes'],
                             autonyms=saved.get('autonyms') is True)
    # Replay existing explicit-display snapshots with their original producer.
    previous = 'd2a3834638763e8c3eb45027ba7c160b229070a3605afd19a6ca8cd00dd0448b'
    if 'autonyms' not in saved and saved.get('producer_sha256') == previous:
        record['producer_sha256'] = previous
    # Older captures never admitted spaces in the argument.
    prior = '6b6e4e8f21b6ef5a08a1c8615790f8d2136604bcb4bdd436900cddf37919025f'
    if saved.get('producer_sha256') == prior and all(' ' not in code for code in saved['codes']):
        record['producer_sha256'] = prior
    record['retrieved_utc'] = saved['retrieved_utc']
    if (path.name != SNAPSHOT or e.small(path) != tsv or e.encoded(record) != raw
            or not re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?\+00:00', record['retrieved_utc'])):
        raise ValueError('Language parser capture replay failed')
    return record


def capture_artifacts(path, manifest=None):
    record = validate_snapshot(path)
    if manifest is not None and manifest != record:
        raise ValueError('Language parser evidence changed during replay')
    return {**record['artifacts'], MANIFEST: e.digest(e.encoded(record))}
