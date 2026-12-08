#!/usr/bin/env python3
"""Differentially check a raw XML corpus against the live MediaWiki Action API.

No edits are made to the wiki. Exact dump source/title/revision are submitted.
Live template/module revisions are NOT pinned by expandtemplates.revid: differing
outputs with dependency drift remain unresolved, never automatically excused.
Reports/cache are persistent evidence; .tmp is used only by offline tests.
"""
import argparse
import collections
import datetime as dt
import difflib
import hashlib
import io
import json
import os
from pathlib import Path
import random
import re
import selectors
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from email.utils import parsedate_to_datetime
from html.parser import HTMLParser
from xml.parsers import expat

from page_index_audit import mark_page_id, page_fields
from raw_export_extents import EXPORT, ExtentOwners, export_extents

DEFAULT_TITLES = ['cat', 'water', 'run', 'école', 'كتاب', '日本', '兇', 'აღმოაჩენს']
# name, source, independent of live templates/modules, intentional error
PROBES = [
    ('arithmetic', '{{#expr:(2+3)*4}}|{{#expr:2^3^2}}|{{#expr:-2^2}}', True, False),
    ('numeric-comparison', '{{#ifeq:01|1|equal|different}}|{{#ifeq:  x |x|equal|different}}', True, False),
    ('if-empty-zero', '{{#if:0|yes|no}}|{{#if: |yes|no}}', True, False),
    ('switch-fallthrough', '{{#switch:b|a|b|c=hit|#default=miss}}|{{#switch:z|a=A|#default=Z}}', True, False),
    ('parameter-default', '{{{missing|fallback}}}|{{{missing|{{#expr:6*7}}}}}', True, False),
    ('comments-nowiki', 'a<!--hidden {{#expr:1+1}}--><nowiki>{{#expr:2+2}}</nowiki>b', True, False),
    ('include-tags', 'a<noinclude>N</noinclude><includeonly>I</includeonly><onlyinclude>O</onlyinclude>z', True, False),
    ('unicode-case', '{{uc:Straße}}|{{lc:İSTANBUL}}|{{ucfirst:école}}', True, False),
    ('url-anchor', '{{urlencode:a b/é|WIKI}}|{{anchorencode:a b#c}}', True, False),
    ('page-context', '{{PAGENAME}}|{{FULLPAGENAME}}|{{NAMESPACE}}|{{REVISIONID}}', True, False),
    ('fixed-date', '{{#time:Y-m-d|2000-02-29}}|{{#time:l|2000-01-01}}', True, False),
    ('nested-functions', '{{#if:{{#expr:2>1}}|{{uc:yes}}|no}}', True, False),
    ('tag-nowiki', '{{#tag:nowiki|{{#expr:1+1}}}}', True, False),
    ('entity-literals', '&amp; &lt; &#123; &nbsp; [[cat|a &amp; b]]', True, False),
    ('table-boundaries', "before\n{| class=\"wikitable\"\n! A !! B\n|-\n| {{#expr:1+1}} || x\n|}\nafter", True, False),
    ('references', 'one<ref name="probe">reference</ref>two<ref name="probe"/><references/>', True, False),
    ('division-error', '{{#expr:1/0}}', True, True),
    ('missing-template', '{{DictCorpusVerifier nonexistent 9f17c83e}}', False, False),
    ('existence', '{{#ifexist:cat|yes|no}}|{{#ifexist:DictCorpusVerifier nonexistent 9f17c83e|yes|no}}', False, False),
    ('english-headword', '{{en-noun}}', False, False),
    ('language-link', '{{l|en|cat}}|{{m|fr|chat}}', False, False),
    ('pronunciation', '{{IPA|en|/kæt/}}', False, False),
]


def utc():
    return dt.datetime.now(dt.timezone.utc).isoformat()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def file_sha(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def _stamp(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def _changed_inputs(paths, before):
    changed = []
    for name, path in paths.items():
        try:
            if _stamp(path.stat()) == before[name]:
                continue
        except OSError:
            pass  # A missing or now-inaccessible input cannot attest this comparison.
        changed.append(name)
    return changed


def row(fields, ordinal, index_offset, title, offset, length, page_id, revision, namespace):
    page = dict(index_offset=index_offset, offset=offset, length=length, title=title,
                page_id=page_id, revision=revision, timestamp=fields[6].decode(),
                namespace=namespace, ordinal=ordinal, decode=fields[11] == b'1',
                has_source=fields[10] == b'1', content_model=fields[8].decode())
    if len(fields) == 14:
        page['revision_size'] = int(fields[13])
    return page


def read_module_inventory(path):
    """Keep page identities and available producer byte proofs for the index join."""
    digest = hashlib.sha256()
    pending = {}
    with path.open('rb') as manifest:
        for line_number, line in enumerate(manifest, 1):
            digest.update(line)
            record = json.loads(line)
            if not isinstance(record, dict):
                raise ValueError(f'Invalid module manifest row {line_number}')
            page, revision, title = (record.get(k) for k in ('page_id','revision_id','title'))
            if (type(page) is not int or not 0 <= page < 1 << 64 or
                    type(revision) is not int or not 0 <= revision < 1 << 64 or
                    not isinstance(title, str) or not title or record.get('model') != 'Scribunto' or
                    record.get('path') != f'modules/{page}.lua' or page in pending):
                raise ValueError(f'Invalid or duplicate module identity in manifest row {line_number}')
            proof = None
            if 'bytes' in record or 'sha256' in record:
                size, checksum = record.get('bytes'), record.get('sha256')
                if (type(size) is not int or not 0 <= size < 1 << 64 or
                        not isinstance(checksum, str) or not re.fullmatch('[0-9a-f]{64}', checksum)):
                    raise ValueError(f'Invalid module source proof in manifest row {line_number}')
                proof = (size, bytes.fromhex(checksum))
            pending[page] = (revision, title, proof)
    return pending, digest.hexdigest()


def match_indexed_module(pending, page_id, revision, title):
    item = pending.pop(page_id, None)
    if item is None or (revision, title) != item[:2]:
        raise ValueError(f'Module manifest does not match indexed page {page_id}, revision {revision}: {title!r}')
    return item[2]


def _read_extent_chunks(stream, length, label):
    while length:
        data = stream.read(min(length, 65536))
        if not data:
            raise ValueError(f'Truncated {label}')
        length -= len(data)
        yield data


def _decode_extent(stream, length, consume, label):
    # Like the index Writer, decode only the XML references and preserve
    # literal CR bytes. Never allow an XML subtree to discard a page suffix.
    parser = expat.ParserCreate('UTF-8')
    parser.Parse(b'<text>', False)
    def markup(*_):
        raise ValueError(f'Unexpected XML markup inside {label}')
    parser.StartElementHandler = parser.EndElementHandler = parser.CommentHandler = markup
    parser.ProcessingInstructionHandler = parser.StartCdataSectionHandler = markup
    parser.CharacterDataHandler = lambda text: consume(text.encode())
    escaped = False
    try:
        for data in _read_extent_chunks(stream, length, label):
            escaped = escaped or b'&' in data
            parser.Parse(data.replace(b'\r', b'&#13;'), False)
        parser.EndElementHandler = None
        parser.Parse(b'</text>', True)
    except expat.ExpatError as e:
        raise ValueError(f'Invalid XML in {label}') from e
    if not escaped:
        raise ValueError(f'Indexed decode flag disagrees with {label}')


def verify_module_extent(stream, page_id, offset, length, decode, proof):
    """Hash the indexed module in place after one XML decode, not its markup or executable."""
    expected_size, checksum = proof
    if expected_size > length or (not decode and expected_size != length):
        raise ValueError(f'Module source size differs at page ID {page_id}')
    size = 0
    digest = hashlib.sha256()

    def consume(data):
        nonlocal size
        size += len(data)
        if size > expected_size:
            raise ValueError(f'Module source exceeds manifest size at page ID {page_id}')
        digest.update(data)

    stream.seek(offset)
    label = f'module source at page ID {page_id}'
    if decode:
        _decode_extent(stream, length, consume, label)
    else:
        for data in _read_extent_chunks(stream, length, label):
            if b'&' in data:
                raise ValueError(f'Indexed decode flag disagrees with {label}')
            consume(data)
    if size != expected_size or digest.digest() != checksum:
        raise ValueError(f'Module source differs from producer manifest at page ID {page_id}')


def select_pages(index, count, seed, titles, *, digest=None, pending_modules=None, dump_size=None, module_stream=None, extent_owners=None):
    """Uniform reservoir over nonredirect main-namespace wikitext with source."""
    rng = random.Random(seed)
    selected, targets, revisions = [], {}, {}
    wanted = set(titles)
    seen_ids = {}  # sparse 1024-ID bands, released before comparison starts
    population = ordinal = 0
    with index.open('rb') as f:
        next_index_offset = 0
        for line in f:
            if digest is not None:
                digest.update(line)
            index_offset = next_index_offset
            next_index_offset += len(line)
            if line.startswith(b'#'):
                if line.rstrip(b'\r\n') in (b'# dict-page-index-v2\tmultistream-bz2',
                                              b'# dict-page-index-v3\tmultistream-zstd'):
                    raise ValueError('Compressed page index unsupported; use raw XML and its index')
                continue
            if not line.strip():
                continue
            fields = line.rstrip(b'\n').split(b'\t')
            offset, length, page_id, revision, namespace = page_fields(fields, ordinal, dump_size)
            mark_page_id(seen_ids, page_id >> 10, page_id)
            if extent_owners is not None:
                extent_owners.add(page_id, revision, offset, length, has_source=fields[10] == b'1')
                extent_owners.add_route(page_id, namespace, fields[2], fields[3])
                extent_owners.add_context(page_id, revision, fields[8], fields[6])
            decoded_title = fields[2].decode()  # page-index titles are literal UTF-8, not escaped TSV
            if pending_modules is not None and namespace == 828 and fields[8] == b'Scribunto' and fields[10] == b'1':
                proof = match_indexed_module(pending_modules, page_id, revision, decoded_title)
                if module_stream is not None and proof is not None:
                    verify_module_extent(module_stream, page_id, offset, length, fields[11] == b'1', proof)
            if namespace in (10, 828):
                revisions[decoded_title] = revision
            if decoded_title in wanted:
                targets[decoded_title] = row(fields, ordinal, index_offset, decoded_title, offset, length, page_id, revision, namespace)
            if namespace == 0 and fields[8] == b'wikitext' and not fields[3] and fields[10] == b'1':
                population += 1
                slot = population - 1 if population <= count else rng.randrange(population)
                if slot < count:
                    item = row(fields, ordinal, index_offset, decoded_title, offset, length, page_id, revision, namespace)
                    if slot == len(selected):
                        selected.append(item)
                    else:
                        selected[slot] = item
            ordinal += 1
    if pending_modules:
        raise ValueError(f'Module manifest has no stored Scribunto index row for page {next(iter(pending_modules))}')
    return selected, targets, revisions, population


def dump_identity(dump):
    """Read the first export siteinfo, not the pages or a filename-derived wiki."""
    with dump.open('rb') as f:
        events = ET.iterparse(f, events=('start', 'end'))
        _, root = next(events)
        ns, _, local = root.tag.rpartition('}')
        prefix = ns + '}' if ns else ''
        event, site = next(events)
        if local == 'mediawiki' and event == 'start' and site.tag == prefix + 'siteinfo':
            for event, node in events:
                if event == 'end' and node is site:
                    names = site.findall(prefix + 'dbname')
                    if len(names) == 1 and not len(names[0]):
                        value = names[0].text
                        if value and value == value.strip():
                            return value, ns == '{' + EXPORT and root.get('version') == '0.11'
                    break
    raise ValueError('Missing or ambiguous database in dump siteinfo')


def source_at(dump, page, *, expected_stamp=None):
    offset, length = page['offset'], page['length']
    with dump.open('rb') as f:
        info = os.fstat(f.fileno())
        if expected_stamp is not None and _stamp(info) != expected_stamp:
            raise ValueError('Input changed before comparison: dump')
        size = info.st_size
        if offset < 0 or offset > size or length < 0 or length > size - offset:
            raise ValueError('Selected source extent is outside the dump')
        f.seek(offset)
        if page['decode']:
            with io.BytesIO() as decoded:
                _decode_extent(f, length, decoded.write, 'selected raw XML source')
                raw = decoded.getvalue()
        else:
            raw = f.read(length)
            if len(raw) != length:
                raise ValueError('Truncated dump source')
            if b'&' in raw:
                raise ValueError('Indexed decode flag disagrees with selected raw XML source')
    expected = page.get('revision_size')
    if expected is not None and len(raw) != expected:
        raise ValueError(f"Selected source differs from proved revision size for {page['title']!r}")
    return raw.decode()


def request_payload(root, dump, now, page, source):
    """Version5 row identity is taken from the selected index row, never inferred."""
    parts = [str(root).encode(), str(dump).encode(), page['title'].encode(), source.encode()]
    if not all(0 < len(part) <= 4096 for part in parts[:3]) or len(parts[3]) > 16 * 1024 * 1024:
        raise ValueError('Request exceeds worker protocol field limits')
    values = [page['ordinal'], page['index_offset'], page['page_id'], page['revision']]
    if any(type(value) is not int or not 0 <= value < 2**64 for value in values):
        raise ValueError('Invalid selected page identity')
    namespace = page['namespace']
    if type(namespace) is not int or not 0 <= namespace < 2**32:
        raise ValueError('Invalid selected page namespace')
    payload = struct.pack('<BqQQQQIIIII', 5, now, *values, namespace, *map(len, parts)) + b''.join(parts)
    if len(payload) > 32 * 1024 * 1024:
        raise ValueError('Request exceeds worker frame limit')
    return payload


class NativeWorker:
    def __init__(self, executable, root, dump, now, timeout, log):
        self.executable, self.root, self.dump = executable, root, dump
        self.now, self.timeout, self.log, self.child = now, timeout, log, None
        self.ready_received = False
        self._child_cpu_ns = None
        self.last_reply_cpu_ns = None

    def close(self):
        self.ready_received = False
        self._child_cpu_ns = None
        if self.child is not None:
            self.child.kill()
            self.child.wait()
            self.child.stdin.close()
            self.child.stdout.close()
            self.child = None

    def transfer(self, pipe, value, writing, deadline):
        out, pos = bytearray(), 0
        size = len(value) if writing else value
        with selectors.DefaultSelector() as selector:
            selector.register(pipe, selectors.EVENT_WRITE if writing else selectors.EVENT_READ)
            while pos < size:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise TimeoutError('Native expansion deadline exceeded')
                try:
                    chunk = os.write(pipe.fileno(), value[pos:pos + 65536]) if writing else os.read(pipe.fileno(), min(size - pos, 65536))
                except BlockingIOError:
                    continue
                if not chunk:
                    raise RuntimeError('Native worker closed its protocol pipe')
                pos += chunk if writing else len(chunk)
                if not writing:
                    out.extend(chunk)
        return bytes(out)

    def expand(self, page, source):
        self.last_reply_cpu_ns = None
        payload = request_payload(self.root, self.dump, self.now, page, source)
        try:
            if self.child is None:
                self.child = subprocess.Popen([str(self.executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                              stderr=self.log, bufsize=0)
                os.set_blocking(self.child.stdin.fileno(), False)
                os.set_blocking(self.child.stdout.fileno(), False)
            deadline = time.monotonic() + self.timeout
            self.transfer(self.child.stdin, struct.pack('<I', len(payload)) + payload, True, deadline)
            return self.read_reply(deadline)
        except Exception:
            self.close()
            raise


    def read_reply(self, deadline):
        while True:
            size = struct.unpack('<I', self.transfer(self.child.stdout, 4, False, deadline))[0]
            if not 0 < size <= 32 * 1024 * 1024:
                raise ValueError('Invalid native reply length')
            payload = self.transfer(self.child.stdout, size, False, deadline)
            if len(payload) <= 9 or payload[0] != 0x85:
                raise ValueError('Invalid native CPU reply envelope')
            cpu_ns = struct.unpack_from('<Q', payload, len(payload) - 8)[0]
            payload = payload[1:-8]
            if self._child_cpu_ns is not None and cpu_ns < self._child_cpu_ns:
                raise ValueError('Native worker CPU stamp regressed')
            if payload == b'\x03':
                if self.ready_received:
                    raise ValueError('Duplicate native readiness')
                self.ready_received = True
                self._child_cpu_ns = cpu_ns
                continue
            if not self.ready_received and (not payload or payload[0] != 1):
                raise ValueError('Native output before readiness')
            try:
                result = decode_reply(payload)
            except RuntimeError:
                # A decoded failure is still a completed, CPU-stamped reply.
                self._child_cpu_ns = self.last_reply_cpu_ns = cpu_ns
                raise
            self._child_cpu_ns = self.last_reply_cpu_ns = cpu_ns
            return result


def decode_reply(payload):
    if payload == b'\x02':
        raise ValueError('Worker skipped noncanonical page; sample is not verified')
    if not payload or payload[0] not in (0, 1, 4, 5, 6):
        raise ValueError('Invalid native reply')
    error_reply = payload[0] == 1
    metadata_count = 2 if payload[0] == 6 else int(payload[0] in (4, 5))
    count = 3 if error_reply else 2
    header = 13 if error_reply else 10 + 4 * metadata_count
    if len(payload) < header:
        raise ValueError('Truncated native reply')
    diagnostic = 0 if error_reply else payload[9]
    if diagnostic not in (0, 1):
        raise ValueError('Invalid native expansion diagnostic')
    lengths = list(struct.unpack_from('<' + 'I' * count, payload, 1))
    if not error_reply:
        lengths.extend(struct.unpack_from('<' + 'I' * metadata_count, payload, 10))
        if lengths[0] > 16 * 1024 * 1024 or lengths[1] > 64 * 1024:
            raise ValueError('Invalid native output field limits')
        if any(not 0 < length <= 16 * 1024 * 1024 for length in lengths[2:]):
            raise ValueError('Invalid native metadata length')
    if header + sum(lengths) != len(payload):
        raise ValueError('Invalid native reply fields')
    fields, pos = [], header
    for length in lengths:
        fields.append(payload[pos:pos + length].decode())
        pos += length
    if error_reply:
        raise RuntimeError(': '.join(fields))
    if diagnostic:
        raise RuntimeError('Native expansion unverified: unsupported parser function')
    # Metadata is transport framing only here; this verifier compares expansion
    # text, never credits blob/Writer semantics from the metadata payload.
    return fields[0], fields[1]


class API:
    def __init__(self, endpoint, cache, interval, timeout, user_agent, language='en'):
        self.endpoint, self.cache = endpoint, cache
        self.interval, self.timeout, self.user_agent = interval, timeout, user_agent
        self.language = language
        self.last = 0.0
        self.retry_at = 0.0
        cache.mkdir(parents=True, exist_ok=True)

    def defer(self, headers, fallback):
        value = headers.get('Retry-After')
        if value is None:
            delay = fallback
        else:
            try:
                value = value.strip()
                if value.isascii() and value.isdecimal():
                    delay = float(value)
                else:
                    until = parsedate_to_datetime(value)
                    if until.tzinfo is None:
                        until = until.replace(tzinfo=dt.timezone.utc)
                    delay = max(0.0, until.timestamp() - time.time())
            except (ValueError, TypeError, OverflowError, OSError) as error:
                self.retry_at = None
                raise ValueError(f'Unrecognized Retry-After: {value!r}') from error
        self.retry_at = time.monotonic() + delay

    def call(self, **params):
        if params.get('action') in ('expandtemplates', 'parse') and self.language:
            params['uselang'] = self.language
        params.update(format='json', formatversion=2, maxlag=5)
        encoded = urllib.parse.urlencode(params).encode()
        key = sha(self.endpoint.encode() + b'\0' + encoded)
        path = self.cache / (key + '.json')
        if path.exists():
            record = json.loads(path.read_bytes())
            saved = record.get('params') if isinstance(record, dict) else None
            # Cache files can be copied or misfiled. Verify the envelope, including
            # scalar types (e.g. JSON true != integer revid 1), not key order.
            if (not isinstance(saved, dict) or record.get('endpoint') != self.endpoint
                    or saved.keys() != params.keys()
                    or any(type(saved[k]) is not type(v) or saved[k] != v for k, v in params.items())):
                raise ValueError(f'Cached API request identity differs: {path.name}')
            return record['response']
        for attempt in range(3):
            if self.retry_at is None:
                raise RuntimeError('Remote verification deferred after unrecognized Retry-After')
            now = time.monotonic()
            retry_wait = self.retry_at - now
            if retry_wait > 30:
                raise RuntimeError(f'Remote verification deferred by Retry-After ({retry_wait:.1f}s remaining)')
            wait = max(retry_wait, self.last + self.interval - now)
            if wait > 0:
                time.sleep(wait)
            self.last = time.monotonic()
            request = urllib.request.Request(self.endpoint, data=encoded, headers={'User-Agent': self.user_agent})
            try:
                with urllib.request.urlopen(request, timeout=self.timeout) as response:
                    body = response.read(32 * 1024 * 1024 + 1)
                    if len(body) > 32 * 1024 * 1024:
                        raise ValueError('API response exceeds limit')
                    data = json.loads(body)
                    server_date = response.headers.get('Date')
                if 'error' in data:
                    if data['error'].get('code') == 'maxlag':
                        self.defer(response.headers, 5 * (attempt + 1))
                        if attempt < 2:
                            continue
                    raise RuntimeError('MediaWiki API error: ' + json.dumps(data['error']))
                path.write_text(json.dumps(dict(endpoint=self.endpoint, params=params, retrieved_at=utc(),
                                               server_date=server_date, response=data), ensure_ascii=False, indent=2) + '\n')
                return data
            except urllib.error.HTTPError as error:
                try:
                    if error.code not in (429, 502, 503, 504):
                        raise
                    self.defer(error.headers, 5 * (attempt + 1))
                    if attempt == 2:
                        raise
                finally:
                    error.close()
        raise RuntimeError('API retries exhausted')

    def parse(self, title, source):
        return self.call(action='parse', title=title, text=source, contentmodel='wikitext',
                         prop='text|templates|categories|displaytitle', disablelimitreport=1,
                         disableeditsection=1)['parse']


class HTMLTokens(HTMLParser):
    """Keep structure/attributes/text; discard only nonrendered HTML comments.

    No whitespace, error text, links, classes, or generated IDs are discarded.
    This deliberately prefers false mismatches over masking a presentation bug.
    """
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.tokens = []

    def handle_starttag(self, tag, attrs):
        self.tokens.append(('start', tag, tuple(sorted(attrs))))

    def handle_startendtag(self, tag, attrs):
        self.tokens.append(('void', tag, tuple(sorted(attrs))))

    def handle_endtag(self, tag):
        self.tokens.append(('end', tag))

    def handle_data(self, data):
        if self.tokens and self.tokens[-1][0] == 'text':
            self.tokens[-1] = ('text', self.tokens[-1][1] + data)
        else:
            self.tokens.append(('text', data))


def render_signature(parsed):
    parser = HTMLTokens()
    parser.feed(parsed['text'])
    parser.close()
    categories = sorted(json.dumps(c, sort_keys=True, ensure_ascii=False) for c in parsed.get('categories', []))
    return parser.tokens, categories, parsed.get('displaytitle')


def unresolved_syntax(text):
    visible = re.sub(r'<nowiki\b[^>]*>.*?</nowiki\s*>|<!--.*?-->', '', text, flags=re.S | re.I)
    return '{{' in visible or '}}' in visible or '\x7fUNIQ' in visible


def has_error(text):
    return bool(re.search(r'Lua error|Expression error|class=[\'"][^\'"]*\b(?:error|scribunto-error)\b', text, re.I))


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + '\n')


def compare(case, worker, api, directory, render):
    page, source = case['page'], case['source']
    directory.mkdir(exist_ok=True)
    (directory / 'source.wiki').write_text(source)
    result = {k: v for k, v in case.items() if k != 'source'}
    result['source_sha256'] = sha(source.encode())
    result['stage'] = 'local'
    start = time.monotonic()
    try:
        local, display = worker.expand(page, source)
        result.update(local_seconds=time.monotonic() - start, local_display_title=display,
                      local_sha256=sha(local.encode()), local_error_markup=has_error(local))
        (directory / 'local.wiki').write_text(local)
        result['stage'] = 'oracle'
        response = api.call(action='expandtemplates', title=page['title'], revid=page['revision'], text=source,
                            prop='wikitext|properties|volatile')
        write_json(directory / 'oracle.json', response)
        expansion = response['expandtemplates']
        oracle = expansion['wikitext']
        oracle_title = expansion.get('properties', {}).get('displaytitle')
        (directory / 'oracle.wiki').write_text(oracle)
        same_body = local == oracle
        result.update(oracle_display_title=oracle_title, oracle_volatile=expansion.get('volatile', False),
                      oracle_sha256=result['local_sha256'] if same_body else sha(oracle.encode()),
                      oracle_error_markup=result['local_error_markup'] if same_body else has_error(oracle))
        if same_body and (display or None) == oracle_title:
            result['status'] = 'matching_error' if result['local_error_markup'] and not case['expected_error'] else 'exact_match'
            return result
        if not same_body:
            (directory / 'expansion.diff').write_text(''.join(difflib.unified_diff(
                oracle.splitlines(keepends=True), local.splitlines(keepends=True), fromfile='wikimedia', tofile='local')))
        result['status'] = 'expansion_mismatch'
        result['unresolved_syntax'] = unresolved_syntax(local)
        if render:
            result['stage'] = 'render'
            # Use the full page parser as the presentation oracle. Expanding a
            # fragment first loses parser context (e.g. language-header tracking)
            # and can introduce false category differences. Never grant equality
            # if the server could repair unresolved constructs in local output.
            remote_html = api.parse(page['title'], source)
            local_html = api.parse(page['title'], (('{{DISPLAYTITLE:' + display + '}}\n') if display else '') + local)
            write_json(directory / 'oracle-render.json', remote_html)
            write_json(directory / 'local-render.json', local_html)
            result['render_equal'] = render_signature(remote_html) == render_signature(local_html)
            result['local_render_error'] = has_error(local_html['text'])
            result['oracle_render_error'] = has_error(remote_html['text'])
            if result['render_equal'] and not result['unresolved_syntax']:
                result['status'] = ('matching_error' if result['local_render_error'] and not case['expected_error']
                                    else 'render_equivalent')
        if result['status'] == 'expansion_mismatch' and not case['independent']:
            result['stage'] = 'dependencies'
            dependency_parse = api.call(action='parse', title=page['title'], text=source, contentmodel='wikitext',
                                        prop='templates')['parse']
            write_json(directory / 'dependencies.json', dependency_parse)
            result['dependencies'] = [t['title'] for t in dependency_parse.get('templates', [])]
        result['stage'] = 'complete'
    except Exception as error:
        result.update(status='error', error=f'{type(error).__name__}: {error}')
    return result


def dependency_revisions(api, results, local_revisions):
    names = sorted({title for r in results for title in r.get('dependencies', [])})
    current = {}
    for start in range(0, len(names), 50):
        response = api.call(action='query', titles='|'.join(names[start:start + 50]), prop='revisions', rvprop='ids|timestamp', rvslots='main')
        pages = response['query']['pages']
        batch = {p['title']: (p.get('revisions') or [{}])[0].get('revid') for p in pages}
        for item in response['query'].get('normalized', []):
            batch[item['from']] = batch.get(item['to'])
        current.update(batch)
    for result in results:
        if result['status'] != 'expansion_mismatch':
            continue
        changed, unknown = [], []
        for title in result.get('dependencies', []):
            before, after = local_revisions.get(title), current.get(title)
            if before is None:
                unknown.append(title)
            elif before != after:
                changed.append(dict(title=title, snapshot_revision=before, live_revision=after))
        result['changed_dependencies'] = changed
        result['untracked_dependencies'] = unknown
        result['status'] = ('mismatch_with_dependency_drift' if changed else
                            'mismatch_unpinned_dependencies' if unknown else 'mismatch')
    return current


def run(args):
    if args.dump.suffix != '.xml':
        raise ValueError('Use the raw .xml dump matching this expander')
    args.report.mkdir(parents=True, exist_ok=False)
    titles = list(dict.fromkeys(args.title if args.corpus_only else DEFAULT_TITLES + args.title))
    print('Selecting reproducible corpus sample...', flush=True)
    paths = dict(index=args.root / 'page-index.tsv', dump=args.dump,
                 manifest=args.root / 'manifest.jsonl', executable=args.worker)
    before = {name: _stamp(path.stat()) for name, path in paths.items()}
    database, current_export = dump_identity(args.dump)
    extent_owners = ExtentOwners() if current_export else None
    digest = hashlib.sha256()
    modules, manifest_digest = read_module_inventory(paths['manifest'])
    module_count = len(modules)
    proved_modules = sum(proof is not None for _, _, proof in modules.values())
    with args.dump.open('rb') as module_stream:
        if _stamp(os.fstat(module_stream.fileno())) != before['dump']:
            raise ValueError('Input changed before module comparison: dump')
        random_pages, targets, revisions, population = select_pages(
            paths['index'], args.samples, args.seed, titles, digest=digest, pending_modules=modules,
            dump_size=before['dump'][2], module_stream=module_stream, extent_owners=extent_owners)
        if extent_owners is not None:
            module_stream.seek(0)
            export_extents(module_stream, expected_database=database, page_routes=True).match(extent_owners)
    ineligible = {}
    for title in titles:
        page = targets.get(title)
        if page is None:
            continue
        # Targeted checks may include redirects and other namespaces, but an
        # expandtemplates result only verifies stored wikitext, not any model.
        if not page['has_source'] or page['content_model'] != 'wikitext':
            reason = 'source_unavailable' if not page['has_source'] else 'not_wikitext'
            ineligible[title] = {**page, 'reason': reason}
    cases = []
    if not args.corpus_only:
        if 'cat' not in targets or 'cat' in ineligible:
            raise ValueError('The corpus must contain stored cat wikitext for contextual edge probes')
        for name, source, independent, expected_error in PROBES:
            cases.append(dict(name='probe-' + name, kind='edge-probe', page=targets['cat'], source=source,
                              independent=independent, expected_error=expected_error))
    for page in sorted(random_pages, key=lambda p: p['ordinal']):
        cases.append(dict(name=f"random-{page['ordinal']}", kind='random-page', page=page,
                          source=source_at(args.dump, page, expected_stamp=before['dump']), independent=False, expected_error=False))
    sampled_ordinals = {page['ordinal'] for page in random_pages} if args.corpus_only else set()
    for title in titles:
        if title in targets and title not in ineligible and targets[title]['ordinal'] not in sampled_ordinals:
            page = targets[title]
            cases.append(dict(name=f"target-{page['ordinal']}", kind='targeted-page', page=page,
                              source=source_at(args.dump, page, expected_stamp=before['dump']), independent=False, expected_error=False))
    language = args.uselang if args.corpus_only else args.uselang or 'en'
    now = int(time.time())
    provenance = dict(methodology_version=9,
                      **({'raw_xml_extent_owners':extent_owners.receipt()} if extent_owners is not None else {}), index_page_ids_checked="unique and nonzero across all namespaces",
                      index_extents_checked='all raw rows against dump size', dump_database=database, started_at=utc(), endpoint=args.endpoint, seed=args.seed, population=population,
                      corpus_only=args.corpus_only, requested_titles=titles, api_language=language,
                      sampling='uniform reservoir: main namespace, wikitext, nonredirect, has source',
                      samples_requested=args.samples, samples_selected=len(random_pages), cases=len(cases),
                      missing_targets=[t for t in titles if t not in targets], ineligible_targets=list(ineligible.values()),
                      pinned_local_time=now,
                      executable=str(args.worker), executable_sha256=file_sha(args.worker),
                      manifest_sha256=manifest_digest, matched_module_index_records=module_count,
                      matched_module_source_digests=proved_modules, dump=str(args.dump),
                      dump_size=before['dump'][2], index_sha256=digest.hexdigest(),
                      limits=['Sample evidence is not proof for the whole corpus.',
                              'Input file identity and metadata are checked locally; dump size is not a whole-dump digest.',
                              'Module source checks bind only proof-bearing manifest rows to the raw dump, not the contents of the executable.',
                              'Live templates, modules, site configuration, extension versions and external data are not pinned.',
                              'Rendered comparison uses Wikimedia, not the shipped blob reader.',
                              'Current dependency revisions are checked after expansion; edits during the run remain possible.'])
    changed = _changed_inputs(paths, before)
    if changed:
        raise ValueError('Inputs changed before comparison: ' + ', '.join(changed))
    api = API(args.endpoint, args.cache or args.report / 'api-cache', args.interval, args.api_timeout, args.user_agent, language)
    oracle_database = identity_error = None
    if cases:
        try:
            general = api.call(action='query', meta='siteinfo', siprop='general')['query']['general']
            value = general.get('wikiid')
            if not isinstance(value, str) or not value:
                raise ValueError('API siteinfo has no wikiid')
            oracle_database = value
            if oracle_database != database:
                raise ValueError(f'API database {oracle_database!r} differs from dump {database!r}')
        except Exception as error:
            identity_error = f'{type(error).__name__}: {error}'
    provenance.update(oracle_database=oracle_database, oracle_identity_error=identity_error)
    write_json(args.report / 'manifest.json', {**provenance, 'cases': [{k: v for k, v in c.items() if k != 'source'} for c in cases]})
    results = []
    if cases and identity_error is None:
        with (args.report / 'worker.log').open('wb') as log, (args.report / 'results.jsonl').open('w') as journal:
            worker = NativeWorker(args.worker, args.root, args.dump, now, args.local_timeout, log)
            try:
                for index, case in enumerate(cases):
                    result = compare(case, worker, api, args.report / case['name'], not args.no_render)
                    results.append(result)
                    journal.write(json.dumps(result, ensure_ascii=False) + '\n')
                    journal.flush()
                    print(f"[{index + 1}/{len(cases)}] {case['name']} {case['page']['title']}: {result['status']}", flush=True)
            finally:
                worker.close()
    dependency_error = None
    try:
        current = dependency_revisions(api, results, revisions)
        write_json(args.report / 'dependency-revisions.json', current)
    except Exception as error:
        dependency_error = f'{type(error).__name__}: {error}'
    counts = collections.Counter(r['status'] for r in results)
    passed = sum(counts[k] for k in ('exact_match', 'render_equivalent'))
    complete = cases and passed == len(cases) and not provenance['missing_targets'] and not ineligible and not dependency_error
    changed = _changed_inputs(paths, before)
    state = 'passed_sample' if complete and not changed else 'not_verified'
    summary = dict(**provenance, finished_at=utc(), state=state, counts=counts, changed_inputs=changed, dependency_error=dependency_error, results=results)
    write_json(args.report / 'report.json', summary)
    rows = ['# Wikimedia differential verification', '', f"Result: **{state}**. Seed: `{args.seed}`. Random sampling population: {population:,}.", '',
            f"Requested targets: {len(titles)}; absent: {len(provenance['missing_targets'])}; ineligible: {len(ineligible)}.", '']
    if identity_error:
        rows += ['No corpus text was submitted: ' + identity_error, '']
    if changed:
        rows += ['Local inputs changed or became unavailable: ' + ', '.join(changed) + '.', '']
    rows += ['| Classification | Cases |', '| --- | ---: |']
    rows.extend(f'| {name} | {count} |' for name, count in sorted(counts.items()))
    rows += ['', 'This checks native expansion, not whole-corpus or blob-reader correctness. Dependency drift is unresolved evidence, not a pass.', '',
             '| Case | Title | Result | Evidence |', '| --- | --- | --- | --- |']
    for r in results:
        title = r['page']['title'].replace('|', '&#124;').replace('\n', ' ')
        rows.append(f"| {r['name']} | {title} | {r['status']} | [source]({r['name']}/source.wiki), [local]({r['name']}/local.wiki), [oracle]({r['name']}/oracle.wiki) |")
        write_json(args.report / r['name'] / 'result.json', r)
    (args.report / 'report.md').write_text('\n'.join(rows) + '\n')
    print(json.dumps(dict(state=state, counts=counts, report=str(args.report / 'report.md')), ensure_ascii=False), flush=True)
    return 0 if state == 'passed_sample' else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('dump', 'root', 'worker', 'report'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--samples', type=int, default=32)
    parser.add_argument('--seed', type=int, default=20260922)
    parser.add_argument('--title', action='append', default=[])
    parser.add_argument('--corpus-only', action='store_true',
                        help='Compare sampled entries and requested titles without the English probe suite')
    parser.add_argument('--endpoint', default='https://en.wiktionary.org/w/api.php')
    parser.add_argument('--uselang', help='Interface language for MediaWiki expansion and parsing')
    parser.add_argument('--cache', type=Path)
    parser.add_argument('--interval', type=float, default=1.0)
    parser.add_argument('--api-timeout', type=float, default=45)
    parser.add_argument('--local-timeout', type=float, default=60)
    parser.add_argument('--no-render', action='store_true')
    parser.add_argument('--user-agent', default='DictCorpusVerifier/0.1 (local differential verification; low-rate requests)')
    args = parser.parse_args()
    if args.samples < 0 or args.interval < 0.5 or args.api_timeout <= 0 or args.local_timeout <= 0:
        parser.error('Samples must be nonnegative, interval >= 0.5, and timeouts positive')
    for name in ('dump', 'root', 'worker', 'report', 'cache'):
        if getattr(args, name) is not None:
            setattr(args, name, getattr(args, name).resolve())
    return run(args)


if __name__ == '__main__':
    sys.exit(main())
