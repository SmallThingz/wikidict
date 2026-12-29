#!/usr/bin/env python3
"""Capture bounded, immutable Wikibase entities and edition-default term results.

A dump date selects the consumer corpus; entity data is a current API observation.
Raw responses are retained verbatim. Verification and reuse never access the API.
"""
import argparse
from contextlib import contextmanager
import gzip
import stat
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import time
import urllib.error
import urllib.parse
import urllib.request

from prepare_magic_words import identity, language, namespace_input, timestamp

NAMES = ('wikibase-entities', 'wikibase-entity-terms')
PROFILES = dict(zip(NAMES, ('complete-entities-v1', 'resolved-default-terms-v1')))
REPOSITORY = 'https://www.wikidata.org'
ENDPOINT = REPOSITORY + '/w/api.php'
DIRECTORY = 'wikibase-entities'
MAX_ENTITIES = 32768
MAX_RESPONSE_BYTES = 32 * 1024 * 1024
MAX_ENTITY_BYTES = 4 * 1024 * 1024
MAX_TOTAL_RAW_BYTES = 512 * 1024 * 1024
MAX_OUTPUT_BYTES = 512 * 1024 * 1024
MAX_PROOF_BYTES = 32 * 1024 * 1024
MAX_SECONDS = 3600
BATCH_SIZE = 50
AGENT = 'Wikidict/1.0 (https://github.com/SmallThingz/wikidict)'
CLOSURE_PROPERTIES = ('P5920', 'P9295')
BASE_ARTIFACTS = frozenset(('wikibase-seeds.json', 'wikibase-dependencies.json',
    'wikibase-namespace-siteinfo.raw.json', 'wikibase-namespace-capture.complete.json',
    'wikibase-entities.tsv', 'wikibase-entity-terms.tsv'))
META_FIELDS = frozenset(('pageid', 'ns', 'title', 'lastrevid', 'modified', 'redirects'))
ENTITY_ID = re.compile(r'(?:[QPL][1-9][0-9]*|L[1-9][0-9]*-[FS][1-9][0-9]*)')
SITELINK_SEED_SCHEMA = 'wikidict-wikibase-sitelink-seeds-v1'
SITE_ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}')
SEED_LOOKUP_ARTIFACT = 'wikibase-seed-lookup.raw.json'


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


PRODUCER_SHA256 = digest(Path(__file__).read_bytes())
# Exact successful replay identities, never parsed entities or mutable manifests.
# Each reuse still reads and hashes every artifact before consulting this set.
_VALIDATED_REPLAY_KEYS = set()
_MAX_VALIDATED_REPLAY_KEYS = 32


def document(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2, allow_nan=False) + '\n').encode()


def compact(value):
    # Entity member order is retained; getLemmas traverses the lemma map.
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), allow_nan=False)


def parse_json(raw):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError('Duplicate JSON key: ' + key)
            result[key] = value
        return result
    def invalid(value):
        raise ValueError('Non-finite JSON number: ' + value)
    try:
        return json.loads(raw, object_pairs_hook=unique, parse_constant=invalid)
    except (UnicodeError, RecursionError, json.JSONDecodeError) as exc:
        raise ValueError('Invalid capture JSON') from exc


def regular_chunks(path, limit=MAX_RESPONSE_BYTES):
    path = Path(path)
    if path.is_symlink() or not path.is_file() or path.stat().st_size > limit:
        raise ValueError('Missing, unsafe or oversized capture artifact: ' + str(path))
    length = 0
    with path.open('rb') as stream:
        while chunk := stream.read(min(1024 * 1024, limit + 1 - length)):
            length += len(chunk)
            if length > limit:
                raise ValueError('Oversized capture artifact')
            yield chunk


def regular(path, limit=MAX_RESPONSE_BYTES):
    return b''.join(regular_chunks(path, limit))


def _artifact_stamp(value):
    if not stat.S_ISREG(value.st_mode):
        raise ValueError('Unsafe Wikibase capture artifact')
    return (value.st_dev,value.st_ino,value.st_size,value.st_mtime_ns,value.st_ctime_ns)


def _artifact_storage(path):
    sibling = path.with_name(path.name + '.gz')
    if os.path.lexists(sibling):
        if os.path.lexists(path):
            raise ValueError('Multiple Wikibase capture artifact providers: '+str(path))
        return sibling, True
    if path.name not in tuple(role + '.tsv' for role in NAMES):
        return path, False
    if path.is_symlink() or not path.is_file():
        raise ValueError('Missing or unsafe Wikibase capture artifact: '+str(path))
    with path.open('rb') as source:
        return path, source.read(2) == b'\x1f\x8b'


@contextmanager
def _artifact_stream(path):
    physical, compressed = _artifact_storage(path)
    if physical.is_symlink() or not physical.is_file():
        raise ValueError('Missing or unsafe Wikibase capture artifact: '+str(physical))
    before = _artifact_stamp(physical.lstat())
    with physical.open('rb') as held:
        if _artifact_stamp(os.fstat(held.fileno())) != before:
            raise ValueError('Wikibase capture artifact changed before opening')
        if compressed:
            with gzip.GzipFile(fileobj=held, mode='rb') as stream:
                yield stream
        else:
            yield held
        if (_artifact_stamp(os.fstat(held.fileno())) != before or
                _artifact_storage(path) != (physical, compressed) or
                _artifact_stamp(physical.lstat()) != before):
            raise ValueError('Wikibase capture artifact changed during replay')


class _ReplayArtifacts:
    """Authenticate every artifact; retain identities, not the full byte inventory.

    Raw/proof JSON still undergoes the unchanged complete semantic replay.
    A later materialization rechecks its exact digest, including changes after
    the initial inventory pass. Nothing survives this validation call.
    """
    def __init__(self, root, artifacts):
        self.root = root
        self.artifacts = dict(artifacts)
        self.packed = {}
        for name, expected in self.artifacts.items():
            if not isinstance(name, str) or Path(name).name != name or not name.startswith('wikibase-'):
                raise ValueError('Unsafe entity artifact name')
            hasher = hashlib.sha256()
            path = root / name
            physical, compressed = _artifact_storage(path)
            stamp = _artifact_stamp(physical.lstat()) if compressed else None
            total = 0
            for chunk in (self.chunks(name) if compressed else regular_chunks(path, self.limit(name))):
                total += len(chunk)
                hasher.update(chunk)
            if compressed:
                self.packed[name] = (physical, stamp, total)
            if not isinstance(expected, str) or hasher.hexdigest() != expected:
                raise ValueError('Changed entity capture artifact: ' + name)

    @staticmethod
    def limit(name):
        return (MAX_OUTPUT_BYTES if name.endswith('.tsv') else
                MAX_PROOF_BYTES if name in BASE_ARTIFACTS or name == SEED_LOOKUP_ARTIFACT else MAX_RESPONSE_BYTES)

    def chunks(self, name):
        total = 0
        limit = self.limit(name)
        with _artifact_stream(self.root / name) as stream:
            while block := stream.read(min(1024 * 1024, limit - total + 1)):
                total += len(block)
                if total > limit:
                    raise ValueError('Oversized Wikibase capture artifact: '+name)
                yield block

    def storage(self):
        result = {}
        for name, (physical, stamp, logical_size) in self.packed.items():
            if _artifact_storage(self.root/name) != (physical, True) or _artifact_stamp(physical.lstat()) != stamp:
                raise ValueError('Packed Wikibase artifact changed after replay')
            with physical.open('rb') as held:
                sha = hashlib.file_digest(held, 'sha256').hexdigest()
                if _artifact_stamp(os.fstat(held.fileno())) != stamp:
                    raise ValueError('Packed Wikibase artifact changed during hashing')
            if _artifact_stamp(physical.lstat()) != stamp:
                raise ValueError('Packed Wikibase artifact changed after hashing')
            result[name] = {'name':physical.name, 'size':stamp[2], 'sha256':sha,
                            'logical_size':logical_size, 'logical_sha256':self.artifacts[name]}
        return result

    def __iter__(self):
        return iter(self.artifacts)

    def __getitem__(self, name):
        expected = self.artifacts[name]  # Unknown names must fail before any I/O.
        raw = (b''.join(self.chunks(name)) if name in self.packed else
               regular(self.root / name, self.limit(name)))
        if digest(raw) != expected:
            raise ValueError('Changed entity capture artifact: ' + name)
        return raw

    def projection(self, name, rows):
        expected = self.artifacts[name]
        with _artifact_stream(self.root / name) as stream:
            result = projection_identity(stream, rows)
        if result[0] != expected:
            raise ValueError('Changed entity capture artifact: ' + name)
        return result


def valid_id(value):
    if not isinstance(value, str) or not ENTITY_ID.fullmatch(value):
        raise ValueError('Invalid Wikibase entity ID')
    return value


def sitelink_seed_ids(proof):
    requests = proof.get('requests')
    fields = {'schema', 'wiki', 'date', 'reason', 'requests'}
    if (set(proof) - {'source_lookup'} != fields
            or not isinstance(requests, list) or not 0 < len(requests) <= MAX_ENTITIES):
        raise ValueError('Invalid sitelink seed inventory')
    if 'source_lookup' in proof:
        source = proof['source_lookup']
        if (not isinstance(source, dict) or set(source) != {'sha256', 'bytes', 'query'}
                or not isinstance(source['sha256'], str) or not re.fullmatch('[0-9a-f]{64}', source['sha256'])
                or type(source['bytes']) is not int or not 0 < source['bytes'] <= MAX_PROOF_BYTES
                or not isinstance(source['query'], str) or not source['query']):
            raise ValueError('Invalid sitelink seed lookup provenance')
    previous = None
    ids = []
    for row in requests:
        if not isinstance(row, dict) or set(row) != {'entity_id', 'site'}:
            raise ValueError('Invalid sitelink seed request')
        entity, site = row['entity_id'], row['site']
        if (not isinstance(entity, str) or len(entity) > 64 or not ENTITY_ID.fullmatch(entity)
                or not isinstance(site, str) or not SITE_ID.fullmatch(site)):
            raise ValueError('Invalid sitelink seed entity or site')
        pair = entity, site
        if previous is not None and pair <= previous:
            raise ValueError('Typed sitelink seed requests must be unique and sorted')
        if previous is None or entity != previous[0]:
            ids.append(entity)
        previous = pair
    # Fetch each complete entity once without a site filter. The original
    # pairs stay in the hashed seed artifact, never in fabricated result rows.
    return ids


def seed_ids(proof, wiki, date):
    if not isinstance(proof, dict):
        raise ValueError('Invalid entity seed proof')
    if proof.get('schema') == 'wikidict-arabic-wikibase-direct-seed-audit-v1':
        source = proof.get('dump', {})
        if source.get('wiki') != wiki or source.get('date') != date or proof.get('dump_sha1_verified') is not True:
            raise ValueError('Seed proof differs from pinned dump identity')
        rows = proof.get('all_namespace_proofs')
        if not isinstance(rows, list):
            raise ValueError('Missing literal source proofs')
        selected = [row for row in rows if isinstance(row, dict) and row.get('namespace_id') == 0]
        for row in selected:
            if (not re.fullmatch(r'[0-9a-f]{64}', row.get('source_sha256', ''))
                    or not row.get('page_id') or not row.get('revision_id')
                    or row.get('entity_id') != row.get('argument')
                    or row['entity_id'] not in row.get('invocation', '')):
                raise ValueError('Incomplete literal source proof')
        ids = sorted({valid_id(row.get('entity_id')) for row in selected})
        if (proof.get('mainspace_entity_ids') != ids or proof.get('mainspace_entity_count') != len(ids)
                or proof.get('mainspace_invocation_count') != len(selected)):
            raise ValueError('Entity seed inventory differs from literal proofs')
    elif proof.get('schema') in ('wikidict-wikibase-seeds-v1', SITELINK_SEED_SCHEMA):
        if proof.get('wiki') != wiki or proof.get('date') != date or not isinstance(proof.get('reason'), str) or not proof['reason'].strip():
            raise ValueError('Explicit seed identity or reason missing')
        if proof['schema'] == SITELINK_SEED_SCHEMA:
            ids = sitelink_seed_ids(proof)
        else:
            ids = proof.get('ids')
            if not isinstance(ids, list) or ids != sorted(set(valid_id(value) for value in ids)):
                raise ValueError('Seed IDs must be unique and sorted')
    else:
        raise ValueError('Unknown entity seed proof schema')
    if not ids or len(ids) > MAX_ENTITIES:
        raise ValueError('Entity seed count exceeds bound')
    return ids


def validate_seed_source(proof, complete, wiki, date, *, lookup_raw=None):
    ids = seed_ids(proof, wiki, date)
    if 'source_lookup' in proof or lookup_raw is not None:
        if proof['schema'] != SITELINK_SEED_SCHEMA or 'source_lookup' not in proof:
            raise ValueError('Unexpected native lookup evidence for this seed type')
        if lookup_raw is None:
            raise ValueError('Lookup-derived seed requires its original native lookup bytes')
        source = proof['source_lookup']
        if len(lookup_raw) != source['bytes']:
            raise ValueError('Native lookup byte count differs from seed provenance')
        derived = _sitelink_seed_from_lookup_bytes(lookup_raw, source['sha256'], wiki, date)
        if derived['source_lookup'] != source or derived['requests'] != proof['requests']:
            raise ValueError('Sitelink seed pairs or provenance differ from native lookup evidence')
    if proof.get('schema') == 'wikidict-arabic-wikibase-direct-seed-audit-v1':
        fields = ('wiki', 'date', 'name', 'url', 'size', 'sha1')
        source = complete.get('source_xml')
        if not isinstance(source, dict) or any(source.get(key) != proof['dump'].get(key) for key in fields):
            raise ValueError('Literal seed source differs from namespace capture dump')
    return ids


def sitelink_seed_from_lookup(path, expected_sha256, wiki, date):
    """Bind requests from an existing exact native lookup; do not read the API."""
    return _sitelink_seed_from_lookup_bytes(regular(path, MAX_PROOF_BYTES), expected_sha256, wiki, date)


def _sitelink_seed_from_lookup_bytes(raw, expected_sha256, wiki, date):
    from build_disk_limits import PRESENTATION_KINDS
    from missing_snapshot import marked_requests

    identity(wiki, date)
    if not isinstance(expected_sha256, str) or not re.fullmatch('[0-9a-f]{64}', expected_sha256):
        raise ValueError('Expected native lookup SHA-256')
    if digest(raw) != expected_sha256:
        raise ValueError('Native lookup SHA-256 differs from selected evidence')
    report = parse_json(raw)
    if not isinstance(report, dict):
        raise ValueError('Expected one exact native lookup result')
    query, entries = report.get('query'), report.get('entries')
    if (report.get('schema') != 'dict.results.v1' or report.get('operation') != 'lookup'
            or report.get('match_mode') != 'exact-utf8' or not isinstance(query, str) or not query
            or type(report.get('record_count')) is not int or report['record_count'] < 1
            or type(report.get('offset')) is not int or report['offset'] != 0
            or type(report.get('total_matches')) is not int or report['total_matches'] != 1
            or report.get('has_more') is not False or report.get('matches') != []
            or any(report.get(key) is not None for key in ('audit_reference', 'audit_reused'))
            or not isinstance(entries, list) or len(entries) != 1 or not isinstance(entries[0], dict)):
        raise ValueError('Expected one exact native lookup result')
    entry = entries[0]
    if (entry.get('title') != query or entry.get('kind') != report.get('kind')
            or entry.get('kind') not in PRESENTATION_KINDS
            or entry.get('language') != report.get('language')
            or any(entry.get(key) is not None for key in ('alias', 'redirect'))):
        raise ValueError('Native lookup entry differs from direct selection')
    pairs = {(key['entity'], key['site']) for key in marked_requests(entry) if key['operation'] == 'sitelink'}
    if not pairs:
        raise ValueError('Native lookup has no marked sitelink requests')
    proof = dict(schema=SITELINK_SEED_SCHEMA, wiki=wiki, date=date,
                 reason='Native lookup sitelink diagnostics; target wiki/date select capture, not historical data',
                 source_lookup=dict(sha256=expected_sha256, bytes=len(raw), query=query),
                 requests=[dict(entity_id=entity, site=site) for entity, site in sorted(pairs)])
    seed_ids(proof, wiki, date)
    return proof


def query_url(ids, mode, content_language):
    if not ids or len(ids) > BATCH_SIZE or len(set(ids)) != len(ids):
        raise ValueError('Invalid entity request batch')
    for entity_id in ids:
        valid_id(entity_id)
    params = dict(action='wbgetentities', format='json', formatversion='2',
                  ids='|'.join(ids), redirects='yes', maxlag='5')
    if mode == 'full':
        params['props'] = 'info|sitelinks|aliases|labels|descriptions|claims|datatype'
    elif mode == 'terms':
        params.update(props='info|labels|descriptions', languages=language(content_language), languagefallback='1')
    else:
        raise ValueError('Unknown entity request mode')
    return ENDPOINT + '?' + urllib.parse.urlencode(params)


def map_field(entity, key):
    value = entity.get(key, {})
    if value == []:
        return {}
    if not isinstance(value, dict):
        raise ValueError('Invalid entity map: ' + key)
    return value


def response_records(raw, ids, mode, *, retain=None):
    if len(raw) > MAX_RESPONSE_BYTES:
        raise ValueError('Oversized entity response')
    data = parse_json(raw)
    if (not isinstance(data, dict) or data.get('success') != 1
            or any(key in data for key in ('error', 'errors', 'warnings', 'continue'))
            or not isinstance(data.get('entities'), dict) or set(data['entities']) != set(ids)):
        raise ValueError('Incomplete or unsuccessful Wikibase response')
    records = {}
    for requested, entity in data['entities'].items():
        if not isinstance(entity, dict):
            raise ValueError('Invalid entity record')
        if 'missing' in entity:
            # A negative row may identify the requested page (e.g. pageid=-1,
            # ns, title). Never turn a revision or entity payload into an M row.
            if (entity.get('id') != requested or not (entity['missing'] is True or entity['missing'] == '')
                    or 'pageid' in entity and (type(entity['pageid']) is not int or entity['pageid'] > 0)
                    or any(key in entity for key in ('lastrevid', 'modified', 'redirects', 'claims', 'labels',
                        'descriptions', 'aliases', 'sitelinks', 'datatype', 'lemmas', 'forms', 'senses',
                        'lexicalCategory', 'language', 'representations', 'grammaticalFeatures', 'glosses'))):
                raise ValueError('Invalid explicit missing entity')
            records[requested] = None
            continue
        canonical = valid_id(entity.get('id'))
        redirect = entity.get('redirects')
        if canonical != requested:
            if redirect != {'from': requested, 'to': canonical}:
                raise ValueError('Entity redirect lacks exact source/target proof')
        elif redirect is not None:
            raise ValueError('Unexpected entity redirect annotation')
        if type(entity.get('lastrevid')) is not int or entity['lastrevid'] <= 0 or not isinstance(entity.get('modified'), str):
            raise ValueError('Missing entity revision provenance')
        try:
            dt.datetime.strptime(entity['modified'], '%Y-%m-%dT%H:%M:%SZ')
        except ValueError as exc:
            raise ValueError('Invalid entity revision time') from exc
        if mode == 'full':
            expected = ('form' if '-F' in canonical else 'sense' if '-S' in canonical else
                        {'Q': 'item', 'P': 'property', 'L': 'lexeme'}[canonical[0]])
            if entity.get('type') != expected:
                raise ValueError('Entity type does not match ID')
            # Native validateEntityPayload checks every retained property, not
            # just the seed properties traversed later for dependency closure.
            for prop, statements in map_field(entity, 'claims').items():
                if not isinstance(statements, list) or any(not isinstance(row, dict) for row in statements):
                    raise ValueError(f'Invalid claim statements for {canonical}: {prop}')
            for field in ('aliases', 'lemmas', 'representations', 'glosses'):
                map_field(entity, field)
            for field in ('forms', 'senses', 'grammaticalFeatures'):
                if field in entity and not isinstance(entity[field], list) and entity[field] != {}:
                    raise ValueError(f'Invalid entity list for {canonical}: {field}')
            # Both runtime getSitelink paths index by site and return the title.
            # Do not let a crossed record silently supply a different site's title.
            for site, link in map_field(entity, 'sitelinks').items():
                if (not site or not isinstance(link, dict) or link.get('site', site) != site
                        or not isinstance(link.get('title'), str) or not link['title']):
                    raise ValueError(f'Invalid entity sitelink for {canonical}: {site!r}')
            if expected == 'lexeme' and (not isinstance(entity.get('forms', []), list)
                                         or not isinstance(entity.get('senses', []), list)):
                raise ValueError('Invalid lexeme forms or senses')
        for field in ('labels', 'descriptions'):
            for key, term in map_field(entity, field).items():
                if (not isinstance(key, str) or not isinstance(term, dict)
                        or not isinstance(term.get('value'), str) or not isinstance(term.get('language'), str)
                        or not term['language']
                        or mode == 'full' and term['language'] != key
                        or 'source-language' in term and (not isinstance(term['source-language'], str) or not term['source-language'])):
                    raise ValueError('Invalid entity term')
        payload = compact(entity).encode()
        if len(payload) > MAX_ENTITY_BYTES:
            raise ValueError('Entity record exceeds size bound')
        records[requested] = entity if retain is None else retain(requested, entity, payload)
    return records


def verify_request(receipt, raw, ids, mode, content_language):
    url = query_url(ids, mode, content_language)
    if not isinstance(receipt, dict) or receipt.get('source_url') != url or receipt.get('response_url') != url:
        raise ValueError('Unexpected Wikibase request or response URL')
    if (receipt.get('status') != 200 or receipt.get('raw_sha256') != digest(raw)
            or receipt.get('raw_bytes') != len(raw)
            or timestamp(receipt.get('started_utc')) > timestamp(receipt.get('retrieved_utc'))):
        raise ValueError('Invalid entity request receipt')


def dependency_rows(records, seeds):
    rows = []
    for seed in seeds:
        entity = records.get(seed)
        if entity is None:
            continue
        claims = map_field(entity, 'claims')
        for prop in CLOSURE_PROPERTIES:
            statements = claims.get(prop, [])
            if not isinstance(statements, list):
                raise ValueError('Invalid source statement list')
            for index, statement in enumerate(statements):
                if not isinstance(statement, dict) or not isinstance(statement.get('mainsnak'), dict):
                    raise ValueError('Invalid source statement')
                snak = statement['mainsnak']
                if snak.get('snaktype') in ('novalue', 'somevalue'):
                    continue
                value = snak.get('datavalue', {})
                if snak.get('snaktype') != 'value' or not isinstance(value, dict):
                    raise ValueError('Invalid source snak')
                if value.get('type') != 'wikibase-entityid':
                    # The pinned module may format another datatype; it does not imply an ID.
                    continue
                target = value.get('value')
                if not isinstance(target, dict):
                    raise ValueError('Invalid entity-valued claim')
                entity_id = valid_id(target.get('id'))
                rows.append(dict(seed=seed, property=prop, statement=index,
                    pointer='/claims/' + prop + '/' + str(index) + '/mainsnak/datavalue/value/id',
                    target=entity_id, rank=statement.get('rank')))
    return rows


def derived_entity(entity):
    result = {key: value for key, value in entity.items()
              if key not in META_FIELDS and value != [] and value != {}}
    result['schemaVersion'] = 2
    return result


def _term_evidence(entity, plural, content_language):
    values = map_field(entity, plural)
    return bool(values), values[content_language]['value'] if content_language in values else None


def resolved_terms(full, response, content_language):
    result = {}
    for singular, plural in (('label', 'labels'), ('description', 'descriptions')):
        present, direct = (full.term_evidence[plural] if isinstance(full, _ReplayEntity)
                           else _term_evidence(full, plural, content_language))
        term = map_field(response, plural).get(content_language) if response is not None else None
        if response is None and present:
            raise ValueError('Missing default-term response for nonempty terms')
        # Revision equality alone cannot establish that a missing or direct
        # value agrees. Do not guess which fallback or conversion should win.
        if ((term is None and direct is not None) or (term is not None and not present)
                or (term is not None and direct is not None and term['language'] == content_language
                    and term.get('source-language', content_language) == content_language and term['value'] != direct)):
            raise ValueError('Resolved ' + singular + ' conflicts with full entity ' +
                             (full.canonical if isinstance(full, _ReplayEntity) else full['id']))
        if term is None:
            result[singular] = None
            continue
        if term.get('for-language', content_language) != content_language:
            raise ValueError('Resolved term targets the wrong content language')
        result[singular] = {key: term[key] for key in ('value', 'language', 'source-language') if key in term}
        # The native capturedTerm reader accepts ASCII alphanumerics and
        # hyphens only. Preserve valid case, variants, and the exact term text.
        for field in ('language', 'source-language'):
            if field == 'language' or field in term:
                code = term.get(field)
                if not isinstance(code, str) or not re.fullmatch(r'[A-Za-z0-9-]+', code):
                    raise ValueError('Invalid resolved term '+field)
    return result


def projection_rows(name, records, terms, wiki, date, content_language):
    yield ('# wikidict-' + name + '-v1\n# wiki=' + wiki + '\n# date=' + date
           + '\n# content-language=' + content_language + '\n# repository=' + REPOSITORY
           + '\n# profile=' + PROFILES[name] + '\n')
    for requested in sorted(records):
        entity = records[requested]
        if entity is None:
            yield requested + '\tM\t\t\n'
        else:
            value = (derived_entity(entity.materialize() if isinstance(entity, _ReplayEntity) else entity)
                     if name == NAMES[0] else terms[requested])
            canonical = entity.canonical if isinstance(entity, _ReplayEntity) else entity['id']
            yield requested + '\tE\t' + canonical + '\t' + compact(value) + '\n'


def projection_identity(stream, rows):
    hasher = hashlib.sha256()
    position = 0
    for row in rows:
        encoded = row.encode()
        end = position + len(encoded)
        if end > MAX_OUTPUT_BYTES:
            raise ValueError('Entity snapshot exceeds output bound')
        actual = stream.read(len(encoded))
        if actual != encoded:
            raise ValueError('Entity projection differs from exact offline replay')
        hasher.update(actual)
        position = end
    if stream.read(1):
        raise ValueError('Entity projection differs from exact offline replay')
    return hasher.hexdigest(), position


def render_outputs(records, terms, wiki, date, content_language):
    outputs = {}
    for name in NAMES:
        raw = ''.join(projection_rows(name, records, terms, wiki, date, content_language)).encode()
        if len(raw) > MAX_OUTPUT_BYTES:
            raise ValueError('Entity snapshot exceeds output bound')
        outputs[name + '.tsv'] = raw
    return outputs


class _ReplayEntity:
    """Validated replay data, not a parsed tree or an alternate JSON parser."""
    __slots__ = ('payload', 'canonical', 'revision', 'modified', 'term_evidence', 'dependencies')

    def __init__(self, requested, entity, payload, seeds, content_language):
        self.payload = payload  # Reuse response_records' exact size-checked UTF8.
        self.canonical = entity['id']
        self.revision = entity['lastrevid']
        self.modified = entity['modified']
        self.term_evidence = {name: _term_evidence(entity, name, content_language) for name in ('labels', 'descriptions')}
        self.dependencies = dependency_rows({requested: entity}, [requested]) if requested in seeds else []

    def materialize(self):
        return parse_json(self.payload)


def replay(blobs, requests, seeds, content_language, *, lookup_bound=False):
    records, term_records = {}, {}
    total_raw = 0
    canonical_records = {}
    seed_set = set(seeds)
    expected_names = set(BASE_ARTIFACTS)
    if lookup_bound:
        expected_names.add(SEED_LOOKUP_ARTIFACT)
    for index, request in enumerate(requests, 1):
        prefix = 'wikibase-request-' + format(index, '06d')
        if (not isinstance(request, dict) or set(request) != {'mode', 'ids', 'request', 'response'}
                or request['request'] != prefix + '.request.json' or request['response'] != prefix + '.raw.json'):
            raise ValueError('Invalid entity request inventory')
        expected_names.update((request['request'], request['response']))
        raw = blobs[request['response']]
        total_raw += len(raw)
        if total_raw > MAX_TOTAL_RAW_BYTES:
            raise ValueError('Capture exceeds total response bound')
        verify_request(parse_json(blobs[request['request']]), raw, request['ids'], request['mode'], content_language)
        def retain(requested, entity, payload):
            if request['mode'] == 'full':
                return _ReplayEntity(requested, entity, payload, seed_set, content_language)
            # Only these actual term values participate in resolved_terms; the
            # complete response was still parsed and validated above.
            result = {key: entity[key] for key in ('id', 'lastrevid', 'modified')}
            for name in ('labels', 'descriptions'):
                values = map_field(entity, name)
                result[name] = ({content_language: {key: value for key, value in values[content_language].items()
                    if key in ('value', 'language', 'source-language', 'for-language')}}
                    if content_language in values else {})
            return result
        values = response_records(raw, request['ids'], request['mode'], retain=retain)
        target = records if request['mode'] == 'full' else term_records
        if set(target) & set(values):
            raise ValueError('Duplicate captured entity request')
        target.update(values)
        if len(records) > MAX_ENTITIES:
            raise ValueError('Entity count exceeds bound')
        if request['mode'] == 'full':
            for requested, entity in values.items():
                if entity is None:
                    continue
                prior = canonical_records.setdefault(entity.canonical, requested)
                if prior != requested:
                    # JSON byte/hash equality is not Python structural equality
                    # (member order and 1 == 1.0 must keep their old semantics).
                    before = {key: item for key, item in records[prior].materialize().items() if key != 'redirects'}
                    current = {key: item for key, item in entity.materialize().items() if key != 'redirects'}
                    if before != current:
                        raise ValueError('Conflicting revisions for one canonical entity')
                    del before, current
        del values, raw
    if set(blobs) != expected_names:
        raise ValueError('Incomplete or unexpected entity artifact inventory')
    if not set(seeds).issubset(records):
        raise ValueError('Seed entity request missing')
    dependencies = [row for seed in seeds if records[seed] is not None for row in records[seed].dependencies]
    closure = set(seeds) | {row['target'] for row in dependencies}
    if set(records) != closure:
        raise ValueError('Entity set differs from bounded seed/property closure')
    if parse_json(blobs['wikibase-dependencies.json']) != dependencies:
        raise ValueError('Dependency proof differs from captured claims')
    terms = {}
    expected_term_ids = set()
    for requested, entity in records.items():
        if entity is None:
            continue
        if requested != entity.canonical and entity.canonical in records:
            # Do not require a new request for a redirect destination. But if
            # observed directly, the final target cannot be absent or redirected.
            target = records[entity.canonical]
            if target is None or target.canonical != entity.canonical:
                raise ValueError(f'Conflicting direct observation for canonical target {entity.canonical}')
        needs_terms = any(present for present, _ in entity.term_evidence.values())
        response = term_records.get(requested)
        if needs_terms:
            expected_term_ids.add(requested)
            if (response is None or response.get('id') != entity.canonical
                    or response.get('lastrevid') != entity.revision
                    or response.get('modified') != entity.modified):
                raise ValueError('Resolved terms and full entity revision differ')
        projected = resolved_terms(entity, response, content_language)
        prior = canonical_records[entity.canonical]
        if prior != requested and terms[prior] != projected:
            raise ValueError(f'Conflicting resolved terms for canonical entity {entity.canonical}')
        terms[requested] = projected
    if set(term_records) != expected_term_ids:
        raise ValueError('Resolved-term request set differs from entity terms')
    return records, terms, dependencies


def manifest_common(record):
    return {key: value for key, value in record.items()
            if key not in ('name', 'profile', 'output_sha256', 'output_bytes')}


def validate_snapshot(path, wiki=None, date=None, *, _storage_out=None):
    path = Path(path)
    selected = path.stem if path.name in (name + '.tsv' for name in NAMES) else NAMES[0]
    root = path.parent if path.name.endswith('.tsv') else path
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Unsafe entity capture root')
    manifest_bytes = {name: regular(root / (name + '.manifest.json'), MAX_PROOF_BYTES) for name in NAMES}
    manifests = {name: parse_json(raw) for name, raw in manifest_bytes.items()}
    manifest = manifests[selected]
    if not isinstance(manifest, dict) or '_wikibase_storage' in manifest:
        raise ValueError('Invalid entity manifest')
    actual_wiki, actual_date = manifest.get('wiki'), manifest.get('date')
    identity(actual_wiki, actual_date)
    if (wiki is not None and actual_wiki != wiki or date is not None and actual_date != date):
        raise ValueError('Entity capture edition/date mismatch')
    if (type(manifest.get('version')) is not int or manifest.get('version') != 1 or manifest.get('schema') != 'wikidict-wikibase-capture-v1'
            or manifest.get('temporal_scope') != 'current-at-retrieval' or manifest.get('repository') != REPOSITORY):
        raise ValueError('Invalid entity capture version or scope')
    artifacts = manifest.get('artifacts')
    if not isinstance(artifacts, dict) or not BASE_ARTIFACTS.issubset(artifacts):
        raise ValueError('Missing entity capture artifacts')
    blobs = _ReplayArtifacts(root, artifacts)
    # The paired manifests bind all raw requests, responses, seed/dependency
    # proofs, namespace evidence and both TSVs. Every bound byte was just streamed
    # and SHA-256 checked above. An exact prior success can omit only the
    # deterministic JSON replay and projection; changed bytes must replay.
    replay_key = (PRODUCER_SHA256, tuple(digest(manifest_bytes[name]) for name in NAMES),
                  MAX_ENTITIES, MAX_RESPONSE_BYTES, MAX_TOTAL_RAW_BYTES,
                  MAX_OUTPUT_BYTES, MAX_PROOF_BYTES, MAX_ENTITY_BYTES)
    if replay_key in _VALIDATED_REPLAY_KEYS:
        if _storage_out is not None:
            _storage_out.update(blobs.storage())
        return manifest
    content_language = namespace_input(blobs['wikibase-namespace-siteinfo.raw.json'],
        blobs['wikibase-namespace-capture.complete.json'], actual_wiki, actual_date)
    if manifest.get('content_language') != content_language:
        raise ValueError('Entity capture content language differs')
    lookup_bound = SEED_LOOKUP_ARTIFACT in artifacts
    seeds = validate_seed_source(parse_json(blobs['wikibase-seeds.json']),
        parse_json(blobs['wikibase-namespace-capture.complete.json']), actual_wiki, actual_date,
        lookup_raw=blobs[SEED_LOOKUP_ARTIFACT] if lookup_bound else None)
    requests = manifest.get('requests')
    if not isinstance(requests, list) or not requests or len(requests) > 2 * MAX_ENTITIES:
        raise ValueError('Invalid entity request count')
    records, terms, dependencies = replay(blobs, requests, seeds, content_language, lookup_bound=lookup_bound)
    receipts = [parse_json(blobs[row['request']]) for row in requests]
    if (manifest.get('seed_count') != len(seeds) or manifest.get('entity_count') != len(records)
            or manifest.get('missing_count') != sum(value is None for value in records.values())
            or manifest.get('dependency_count') != len(dependencies)
            or manifest.get('started_utc') != min(row['started_utc'] for row in receipts)
            or manifest.get('retrieved_utc') != max(row['retrieved_utc'] for row in receipts)
            or not re.fullmatch(r'[0-9a-f]{64}', manifest.get('generator_sha256', ''))):
        raise ValueError('Entity manifest accounting differs from evidence')
    timestamp(manifest.get('created_utc'))
    for name, other in manifests.items():
        output_sha256, output_bytes = blobs.projection(name + '.tsv',
            projection_rows(name, records, terms, actual_wiki, actual_date, content_language))
        if (not isinstance(other, dict) or manifest_common(other) != manifest_common(manifest)
                or other.get('name') != name or other.get('profile') != PROFILES[name]
                or other.get('output_sha256') != output_sha256 or other.get('output_bytes') != output_bytes):
            raise ValueError('Entity projection differs from exact offline replay')
    if len(_VALIDATED_REPLAY_KEYS) >= _MAX_VALIDATED_REPLAY_KEYS:
        _VALIDATED_REPLAY_KEYS.clear()
    _VALIDATED_REPLAY_KEYS.add(replay_key)
    if _storage_out is not None:
        _storage_out.update(blobs.storage())
    return manifest


def capture_artifacts(path, manifest=None, *, _storage_out=None):
    path = Path(path)
    root = path.parent if path.name.endswith('.tsv') else path
    storage = {}
    verified = validate_snapshot(path, **({'_storage_out':storage} if _storage_out is not None else {}))
    if manifest is not None and verified != manifest:
        raise ValueError('Entity capture changed during validation')
    result = dict(verified['artifacts'])
    for name in NAMES:
        filename = name + '.manifest.json'
        result[filename] = digest(regular(root / filename, MAX_PROOF_BYTES))
    if _storage_out is not None:
        _storage_out.update(storage)
    return result


def fetch_response(url):
    for attempt in range(4):
        started = dt.datetime.now(dt.timezone.utc).isoformat()
        try:
            req = urllib.request.Request(url, headers={'User-Agent': AGENT, 'Accept': 'application/json'})
            with urllib.request.urlopen(req, timeout=30) as response:
                raw = response.read(MAX_RESPONSE_BYTES + 1)
                if len(raw) > MAX_RESPONSE_BYTES:
                    raise ValueError('Entity response exceeds byte limit')
                receipt = dict(source_url=url, response_url=response.geturl(), status=response.status,
                    started_utc=started, retrieved_utc=dt.datetime.now(dt.timezone.utc).isoformat(),
                    raw_sha256=digest(raw), raw_bytes=len(raw))
            value = parse_json(raw)
            if isinstance(value, dict) and isinstance(value.get('error'), dict) and value['error'].get('code') == 'maxlag':
                raise TimeoutError('MediaWiki maxlag')
            return raw, receipt
        except (OSError, urllib.error.URLError) as error:
            if isinstance(error, urllib.error.HTTPError) and error.code not in (429, 500, 502, 503, 504):
                raise
            if attempt == 3:
                raise
            print(json.dumps(dict(phase='wikibase_retry', attempt=attempt + 1, error=str(error))), flush=True)
            time.sleep(min(2 ** (attempt + 1), 15))
    raise AssertionError('Unreachable request loop')


def capture_snapshot(capture_root, wiki, date, seeds_path, output=None, fetcher=None, *, seed_lookup_path=None):
    identity(wiki, date)
    capture_root = Path(capture_root)
    output = Path(output) if output is not None else capture_root / DIRECTORY
    pinned_raw = regular(capture_root / 'namespace-siteinfo.raw.json')
    pinned_complete = regular(capture_root / 'capture.complete.json')
    content_language = namespace_input(pinned_raw, pinned_complete, wiki, date)
    seed_raw = regular(seeds_path, MAX_PROOF_BYTES)
    proof = parse_json(seed_raw)
    lookup_raw = regular(seed_lookup_path, MAX_PROOF_BYTES) if seed_lookup_path is not None else None
    inputs = {'wikibase-seeds.json': seed_raw, 'wikibase-namespace-siteinfo.raw.json': pinned_raw,
              'wikibase-namespace-capture.complete.json': pinned_complete}
    if lookup_raw is not None:
        inputs[SEED_LOOKUP_ARTIFACT] = lookup_raw
    if output.exists() or output.is_symlink():
        old = validate_snapshot(output, wiki, date)
        for name, raw in inputs.items():
            if old['artifacts'].get(name) != digest(raw):
                raise ValueError('Existing entity capture uses different source inputs')
        return old, False
    seeds = validate_seed_source(proof, parse_json(pinned_complete), wiki, date, lookup_raw=lookup_raw)
    if digest(Path(__file__).read_bytes()) != PRODUCER_SHA256:
        raise ValueError('Entity capture generator changed')
    blobs = inputs
    output.mkdir(parents=True, exist_ok=False)
    def persist(name, raw):
        path = output / name
        if path.exists():
            if regular(path, MAX_OUTPUT_BYTES) != raw:
                raise ValueError('Partial entity capture changed')
            return
        with path.open('xb') as stream:
            stream.write(raw)
            stream.flush()
            os.fsync(stream.fileno())
        path.chmod(0o444)
    for name, raw in blobs.items():
        persist(name, raw)
    requests, records, term_records = [], {}, {}
    start = time.monotonic()
    raw_bytes = 0
    def collect(ids, mode):
        nonlocal raw_bytes
        target = records if mode == 'full' else term_records
        for offset in range(0, len(ids), BATCH_SIZE):
            if time.monotonic() - start > MAX_SECONDS:
                raise ValueError('Entity capture time bound exceeded')
            batch = ids[offset:offset + BATCH_SIZE]
            raw, receipt = (fetcher or fetch_response)(query_url(batch, mode, content_language))
            prefix = 'wikibase-request-' + format(len(requests) + 1, '06d')
            request_name, response_name = prefix + '.request.json', prefix + '.raw.json'
            persist(request_name, document(receipt))
            persist(response_name, raw)
            if time.monotonic() - start > MAX_SECONDS:
                raise ValueError('Entity capture time bound exceeded')
            raw_bytes += len(raw)
            if raw_bytes > MAX_TOTAL_RAW_BYTES:
                raise ValueError('Entity capture total byte limit exceeded')
            verify_request(receipt, raw, batch, mode, content_language)
            values = response_records(raw, batch, mode)
            if set(target) & set(values):
                raise ValueError('Duplicate entity capture')
            target.update(values)
            blobs[request_name], blobs[response_name] = document(receipt), raw
            requests.append(dict(mode=mode, ids=batch, request=request_name, response=response_name))
            print(json.dumps(dict(phase='wikibase_capture', mode=mode, batch=len(requests),
                                  entities=len(records), terms=len(term_records), raw_bytes=raw_bytes)), flush=True)
    collect(seeds, 'full')
    dependencies = dependency_rows(records, seeds)
    closure = sorted({row['target'] for row in dependencies} - set(records))
    if len(records) + len(closure) > MAX_ENTITIES:
        raise ValueError('Entity property closure exceeds count limit')
    collect(closure, 'full')
    term_ids = sorted(key for key, entity in records.items()
                      if entity is not None and (map_field(entity, 'labels') or map_field(entity, 'descriptions')))
    collect(term_ids, 'terms')
    terms = {}
    for requested, entity in records.items():
        if entity is None:
            continue
        response = term_records.get(requested)
        if response is not None and (response['id'] != entity['id'] or response['lastrevid'] != entity['lastrevid']
                                     or response['modified'] != entity['modified']):
            raise ValueError('Entity changed while capturing resolved terms; retry a fresh generation')
        terms[requested] = resolved_terms(entity, response, content_language)
    blobs['wikibase-dependencies.json'] = document(dependencies)
    blobs.update(render_outputs(records, terms, wiki, date, content_language))
    replay(blobs, requests, seeds, content_language, lookup_bound=lookup_raw is not None)
    receipts = [parse_json(blobs[row['request']]) for row in requests]
    common = dict(version=1, schema='wikidict-wikibase-capture-v1', wiki=wiki, date=date,
        content_language=content_language, repository=REPOSITORY, temporal_scope='current-at-retrieval',
        created_utc=dt.datetime.now(dt.timezone.utc).isoformat(),
        started_utc=min(row['started_utc'] for row in receipts), retrieved_utc=max(row['retrieved_utc'] for row in receipts),
        seed_count=len(seeds), entity_count=len(records), missing_count=sum(value is None for value in records.values()),
        dependency_count=len(dependencies), generator_sha256=PRODUCER_SHA256, requests=requests,
        artifacts={name: digest(raw) for name, raw in blobs.items()})
    if (digest(Path(__file__).read_bytes()) != PRODUCER_SHA256
            or regular(capture_root / 'namespace-siteinfo.raw.json') != pinned_raw
            or regular(capture_root / 'capture.complete.json') != pinned_complete
            or regular(seeds_path, MAX_PROOF_BYTES) != seed_raw
            or (seed_lookup_path is not None and regular(seed_lookup_path, MAX_PROOF_BYTES) != lookup_raw)):
        raise ValueError('Capture producer or source input changed')
    manifests = {}
    for name in NAMES:
        raw = blobs[name + '.tsv']
        manifests[name + '.manifest.json'] = document(dict(common, name=name, profile=PROFILES[name],
                                                          output_sha256=digest(raw), output_bytes=len(raw)))
    # Only publish manifests after every payload byte is durable.
    for name, raw in [*blobs.items(), *manifests.items()]:
        persist(name, raw)
    return validate_snapshot(output, wiki, date), True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--capture-root', type=Path)
    parser.add_argument('--wiki')
    parser.add_argument('--date')
    parser.add_argument('--seeds', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--verify', action='store_true')
    modes.add_argument('--lookup-json', type=Path, help='Create an offline seed from a native exact lookup')
    parser.add_argument('--lookup-sha256', help='Expected SHA-256 of the owned lookup JSON')
    parser.add_argument('--seed-lookup-json', type=Path, help='Original lookup evidence for a fresh lookup-derived capture')
    args = parser.parse_args()
    if args.lookup_json is not None:
        if not all((args.lookup_sha256, args.wiki, args.date)) or args.capture_root or args.seeds or args.seed_lookup_json:
            parser.error('Offline seed creation requires --lookup-sha256, --wiki and --date, without capture options')
        proof = sitelink_seed_from_lookup(args.lookup_json, args.lookup_sha256, args.wiki, args.date)
        with args.output.open('xb') as stream:
            stream.write(document(proof))
        print(json.dumps(dict(phase='wikibase_seed', requests=len(proof['requests']),
                              source_sha256=args.lookup_sha256)), flush=True)
        return
    if args.lookup_sha256 is not None:
        parser.error('--lookup-sha256 requires --lookup-json')
    if args.verify:
        if args.seed_lookup_json is not None:
            parser.error('Verification reads sealed lookup evidence from the capture')
        manifest = validate_snapshot(args.output, args.wiki, args.date)
        created = False
    else:
        if not all((args.capture_root, args.wiki, args.date, args.seeds)):
            parser.error('Capture requires --capture-root, --wiki, --date and --seeds')
        manifest, created = capture_snapshot(args.capture_root, args.wiki, args.date, args.seeds, args.output,
                                             seed_lookup_path=args.seed_lookup_json)
    print(json.dumps(dict(phase='wikibase_complete', created=created, wiki=manifest['wiki'],
                         entity_count=manifest['entity_count'], seed_count=manifest['seed_count'],
                         missing_count=manifest['missing_count'], output_sha256=manifest['output_sha256'])), flush=True)


if __name__ == '__main__':
    main()
