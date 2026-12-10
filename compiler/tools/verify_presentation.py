#!/usr/bin/env python3
"""Flag supported decoded CLI views for manual review; never semantic acceptance.

This is an opt-in per-title diagnostic, not a production completion gate. Its
command/view counts expose scan cost. Raw DAL1 alias presentation is not exposed
by the CLI; aliases are covered only through its selected, one-hop export view.

--discard-new-indexes is for an exclusively owned private disposable stage, never
a shared publication or warm-cache benchmark. It preserves pre-existing caches
and incomplete audits, and retires only this run's indexes after a durable full
report. Resume retains the empty cache directory identities and checkpoint.
"""
import argparse
import gzip
import hashlib
import io
import json
import math
import re
import os
import select
import shutil
import stat
import struct
import sqlite3
import sys
import tempfile
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from pathlib import Path
import edition_publication
import manx_source_partitions
import ik_source_partitions
import iu_translation_tables
import source_partition_review
import missing_snapshot
from missing_snapshot import script_error_span
import page_index_audit
import reviewed_nonlexical as nonlexical
from audit_checkpoint import AuditCheckpoint, CheckpointRows, file_binding

try:
    from compression import zstd
except ImportError:
    zstd = None

MARKUP = re.compile(r'\[\[|\]\]|\{\{|\}\}|</?[A-Za-z][^>]*>|\{\||\|}')
# Decoded spans do not preserve reliable nowiki/source provenance. Intentional
# literal spellings need source-backed disposition, including code=true spans.
# A switch name needs a word character other than its underscore delimiters.
BEHAVIOR_SWITCH = re.compile(r'(?<!_)_{2,}[^\W_]\w*__')
# Expansion inserts these diagnostics inline, even inside a word. Only the
# older generic spelling check assumes a word boundary.
ERROR_PROSE = re.compile(r'Lua error in |(?:Expression|Time) error: [A-Z][A-Za-z0-9_]*|'
                        r'(?i:\b(?:Lua|Script|Parser|Scribunto)\s+error\b)')
UNAVAILABLE_TEMPLATE = re.compile(r'\[(?:missing template\]|unavailable template:)', re.IGNORECASE)
RENDER_DIAGNOSTIC = re.compile(r'\[(?:malformed (?:template|link|table)|missing parameter|render (?:nesting limit|output truncated))\]')
FEATURE_KINDS = ('thesaurus', 'citations', 'reconstruction', 'rhymes',
                 'sign-gloss', 'supplemental')
SUPPORTED_KINDS = ('language', *FEATURE_KINDS)


class ScanError(ValueError):
    pass


def diagnostic_categories(text):
    found = []
    if ('[' in text or ']' in text or '{' in text or '}' in text or '<' in text) and MARKUP.search(text):
        found.append('source-markup')
    if '__' in text and BEHAVIOR_SWITCH.search(text):
        found.append('behavior-switch')
    if 'error' in text.lower() and ERROR_PROSE.search(text):
        found.append('error-prose')
    if '[' in text:
        if UNAVAILABLE_TEMPLATE.search(text):
            found.append('unavailable-template')
        if RENDER_DIAGNOSTIC.search(text):
            found.append('render-diagnostic')
    return found


# A localized missing-module message can have no recognizable English prose.
# This is evidence from the decoded span, not proof of the source of the error.
_SCRIPT_ERROR = object()


def inline_text_parts(spans, path, start=0):
    """Yield inline text, a semantic error marker, or a separate Ruby context."""
    for index, span in enumerate(spans, start):
        text = span['text']
        trail = span.get('trail', '')
        if script_error_span(span):
            yield _SCRIPT_ERROR
        if span['kind'] == 'line_break':
            yield '\n' + text + trail + '\n'
            continue
        yield text
        if isinstance(span.get('ruby'), dict):
            yield f'{path}[{index}].ruby', span['ruby']
        for key in ('inline_action_group', 'inline_padding_group', 'inline_box_group'):
            group = span.get(key)
            if not isinstance(group, dict):
                continue
            group_path = f'{path}[{index}].{key}'
            children = group['spans']
            cursor = 0
            for overlay_index, overlay in enumerate(group.get('overlays', [])):
                content = overlay.get('content')
                if content is None:
                    continue
                boundary = content['before_child']
                require(natural(boundary) and cursor <= boundary <= len(children),
                        f'invalid overlay child position in {group_path}')
                yield from inline_text_parts(children[cursor:boundary], group_path + '.spans', cursor)
                yield from inline_text_parts(content['spans'], f'{group_path}.overlays[{overlay_index}].content.spans')
                cursor = boundary
            tail = children[cursor:] if cursor else children
            yield from inline_text_parts(tail, group_path + '.spans', cursor)
        yield trail


def decoded_text_fields(value, path='entry'):
    """Yield (Reader path, authored text, contains a semantic error span)."""
    if isinstance(value, dict):
        for key, child in value.items():
            if key in ('text', 'caption', 'title', 'trail') and isinstance(child, str):
                yield path + '.' + key, child, key == 'text' and script_error_span(value)
            elif child and isinstance(child, (dict, list)):
                yield from decoded_text_fields(child, path + '.' + key)
    elif isinstance(value, list):
        if value and all(isinstance(span, dict) and 'text' in span and 'kind' in span for span in value):
            # Annotations and fallbacks are read separately from neighboring prose.
            parts = []
            saw_ruby = marked = False
            for part in inline_text_parts(value, path):
                if part is _SCRIPT_ERROR:
                    marked = True
                elif isinstance(part, str):
                    parts.append(part)
                else:
                    if marked or any(parts):
                        yield path, ''.join(parts), marked
                    parts.clear()
                    marked = False
                    ruby_path, ruby = part
                    yield from decoded_text_fields(ruby, ruby_path)
                    saw_ruby = True
            if marked or not saw_ruby or any(parts):
                yield path, ''.join(parts), marked
            return
        for index, child in enumerate(value):
            if child and isinstance(child, (dict, list)):
                yield from decoded_text_fields(child, f'{path}[{index}]')


def text_fields(value, path='entry'):
    for field, text, _ in decoded_text_fields(value, path):
        yield field, text


def destination_fields(action, path, internal_kind, external_kind):
    if not isinstance(action, dict) or action.get('kind') not in (internal_kind, external_kind):
        return
    if isinstance(action.get('target'), str):
        yield 'target', path + '.target', action['target']
    if action['kind'] == internal_kind and isinstance(action.get('target_fragment'), str):
        yield 'target', path + '.target_fragment', action['target_fragment']


def image_map_fields(action, path):
    yield from destination_fields(action, path, 'internal', 'external')
    if isinstance(action, dict) and action.get('kind') in ('internal', 'external') and isinstance(action.get('label'), str):
        yield 'image_map_label', path + '.label', action['label']


def citation_labels(entry):
    # Global note number selects the body. The bracketed label instead uses
    # the group's own counter, which can restart at one in the same article.
    labels = {}
    for note in entry.get('references') or ():
        if note.get('kind') not in (None, 'note'):
            continue  # Unnumbered visible fragments are not link destinations.
        key = '#reference-' + str(note.get('number'))
        group = note.get('group') or ''
        labels[key] = None if key in labels else '[' + (group + ' ' if group else '') + str(note.get('group_number')) + ']'
    return labels


def attribute_fields(value, path='entry', *, note_labels=None):
    """Walk decoded annotations and link destinations independently of visible prose."""
    if isinstance(value, dict):
        if 'kind' in value and 'text' in value:
            if (missing := missing_snapshot.marked_request(value)) is not None:
                yield 'missing_snapshot', path + '.text', missing
            if isinstance(value.get('explanation'), str) and value['explanation']:
                yield 'explanation', path + '.explanation', value['explanation']
            clipped = value.get('clipped_absolute')
            if isinstance(clipped, dict):
                # The native Reader omits these children from paint but exposes
                # their text and actions to accessibility. Keep the runs separate.
                for child_path, text, marked in decoded_text_fields(clipped['children'], path + '.clipped_absolute.children'):
                    yield 'clipped_script_error' if marked else 'clipped_text', child_path, text
            # Match the native Reader's effectiveAdvisory. An explicit empty
            # image title suppresses advice inherited from the surrounding span.
            image = value.get('image')
            if isinstance(image, dict) and isinstance(image.get('alt'), str):
                yield 'image_alt', path + '.image.alt', image['alt']
            poster = image.get('static_poster') if isinstance(image, dict) else None
            if isinstance(poster, dict) and isinstance(poster.get('label'), str):
                yield 'static_poster_label', path + '.image.static_poster.label', poster['label']
            if isinstance(image, dict) and image.get('tooltip') is not None:
                tooltip, origin = image['tooltip'], '.image.tooltip'
            else:
                tooltip, origin = value.get('tooltip'), '.tooltip'
            if isinstance(tooltip, str) and tooltip:
                yield 'tooltip', path + origin, tooltip
            image_map = image.get('map') if isinstance(image, dict) else None
            if isinstance(image_map, dict):
                map_path = path + '.image.map'
                for i, region in enumerate(image_map.get('regions', [])):
                    yield from image_map_fields(region.get('action'), f'{map_path}.regions[{i}].action')
                yield from image_map_fields(image_map.get('default_action'), map_path + '.default_action')
        if (note_labels is not None and value.get('role') == 'reference' and value.get('kind') == 'link'
                and value.get('superscript') is True and isinstance(value.get('text'), str)
                and re.fullmatch(r'\[(?:[\s\S]* )?[1-9][0-9]*\]', value['text'])):
            target = value.get('target')
            if value.get('target_fragment') is not None:
                fragment = value['target_fragment']
                target = '#' + fragment if target == '' and isinstance(fragment, str) else None
            if (isinstance(target, str) and re.fullmatch(r'#reference-[1-9][0-9]*', target)
                    and note_labels.get(target) != value['text']):
                yield 'citation_mismatch', path, target
        if value.get('kind') in ('link', 'external_link'):
            yield from destination_fields(value, path, 'link', 'external_link')
        for key, child in value.items():
            if child and isinstance(child, (dict, list)):
                yield from attribute_fields(child, path + '.' + key, note_labels=note_labels)
    elif isinstance(value, list):
        for index, child in enumerate(value):
            if child and isinstance(child, (dict, list)):
                yield from attribute_fields(child, f'{path}[{index}]', note_labels=note_labels)


def annotation_fields(value, path='entry'):
    return ((p, text) for field, p, text in attribute_fields(value, path) if field in ('explanation', 'tooltip'))


def unresolved_action_target(target):
    # Inspect semantic destinations once; never percent-decode or scan title/redirect metadata.
    return '{{' in target or '}}' in target


def action_fields(value, path='entry'):
    return ((p, target) for field, p, target in attribute_fields(value, path) if field == 'target')


def require(condition, message):
    if not condition:
        raise ScanError(message)


def natural(value):
    return type(value) is int and value >= 0


def present(root, stem):
    return any((root / (stem + suffix)).is_file() for suffix in ('', '.xz'))


def require_reader_member_paths(files):
    # Store.pathAlloc selects fixed collection names or a hash of a language heading.
    fixed = {kind + '.wikblb' for kind in (*FEATURE_KINDS, 'aliases')}
    for path in files:
        logical = path.removesuffix('.xz')
        if logical.endswith('.wikblb'):
            require(logical in fixed or re.fullmatch(r'languages/[0-9a-f]{64}\.wikblb', logical),
                    'Reader cannot select published dictionary: ' + path)


def source_lookup_key(kind, full_title):
    # alias_codec.validate41-45: only these five source namespaces drop the
    # first (possibly localized) namespace prefix. Main/supplemental retain it.
    require(isinstance(full_title, str) and full_title, 'invalid alias source title')
    if kind not in ('language', 'supplemental'):
        prefix, separator, key = full_title.partition(':')
        require(prefix and separator and key, 'feature alias source lacks namespace')
        return key
    return full_title


def coverage_rows(root, *, collect_reviewed=None):
    path = root / 'namespace-coverage.json'
    if not path.exists():
        require(not os.path.lexists(root / nonlexical.NAME), 'Reviewed publication requires namespace coverage')
        return None
    coverage = json.loads(path.read_text())
    require(coverage.get('version') in (1, 2) and isinstance(coverage.get('namespaces'), list),
            'invalid namespace coverage')
    nonlexical.check_publication(root, coverage=coverage, collect_rows=collect_reviewed)
    rows, ids = coverage['namespaces'], set()
    has_alias_counts = any('alias_pages' in row for row in rows)
    for row in rows:
        require(natural(row['id']) and row['id'] not in ids and
                all(natural(row.get(field)) for field in ('expanded_pages', 'fallback_pages')),
                'invalid namespace alias accounting')
        if has_alias_counts:
            require(natural(row.get('alias_pages')), 'invalid namespace alias accounting')
            require(row['alias_pages'] <= row['expanded_pages'] + row['fallback_pages'],
                    'namespace aliases exceed completed pages')
        ids.add(row['id'])
    return rows


def scan_coverage(root):
    reviewed = []
    rows = coverage_rows(root, collect_reviewed=reviewed)
    return rows, reviewed


def language_catalog(query, page_size):
    if page_size is None:
        return query('languages')
    rows = []
    total = None
    while total is None or len(rows) < total:
        offset = len(rows)
        page = query('languages', '--catalog-page-size', str(page_size), '--offset', str(offset))
        require(page.get('schema') == 'dict.languages.page.v1' and
                natural(page.get('offset')) and page['offset'] == offset and
                natural(page.get('total_headings')), 'invalid catalog page metadata')
        if total is None:
            total = page['total_headings']
        require(total == page['total_headings'], 'catalog size changed during scan')
        batch = page.get('accounting')
        require(isinstance(batch, list) and len(batch) == min(page_size, total - offset),
                'incomplete catalog page')
        for row in batch:
            require(isinstance(row, dict) and isinstance(row.get('heading'), str) and row['heading'] and
                    natural(row.get('records')) and isinstance(row.get('code'), str), 'invalid catalog row')
            code = row['code']
            classification = 'translingual' if code == 'mul' else 'language' if code else 'unverified'
            require(row.get('classification') == classification, 'invalid catalog row classification')
            require(not rows or rows[-1]['heading'] < row['heading'], 'catalog headings out of order')
            rows.append(row)
    return dict(languages=[row['heading'] for row in rows], accounting=rows)


def alias_count_mismatches(rows, views):
    expected = {}
    for row in rows:
        kind = row['kind']
        expected[kind] = expected.get(kind, 0) + row['alias_pages']
    mismatches = []
    seen = set()
    for view in views:
        kind = view['kind'].replace('-', '_')
        seen.add(kind)
        count = expected.get(kind, 0)
        observed = view.get('alias_matches', 0)
        if count != observed:
            mismatches.append(dict(kind=kind, language=view['language'], expected=count, observed=observed))
    for kind, count in expected.items():
        if count and kind not in seen:
            mismatches.append(dict(kind=kind, language=None, expected=count, observed=None))
    return mismatches


def redirect_edge_frame(edge, kind, title):
    source, target, fragment = edge['source_title'], edge.get('target_title'), edge.get('fragment')
    require(isinstance(target, str) and target and isinstance(fragment, str) and
            all('\0' not in field for field in (source, target, fragment)) and
            len(fragment.encode()) <= 255 and type(edge.get('followed')) is bool,
            'invalid redirect metadata')
    if edge['followed']:
        # Feature records store the local key. Alias pages, main records and
        # supplemental records retain the full title, including any prefix.
        expected = target if kind in ('alias', 'language', 'supplemental') else target.partition(':')[2]
        require(title == expected, 'followed redirect displayed a different target')
    else:
        require(kind == 'alias' and title == source, 'unfollowed redirect displayed a different source')
    # DAL1 forbids NUL in every field. The selected language can change
    # whether this edge is followed, but cannot change its stored destination.
    return '\0'.join((source, target, fragment)).encode()


def check_source_redirect(entry, redirect, target, origin, reused):
    # The compiler validates the SQL DB key but routes to the literal XML title;
    # a fragment is a separate field. Never compare a second alias's outgoing
    # edge with the first hop. Reused exports carry identity, not a full body.
    title = redirect['source_title']
    require(redirect['target_title'] == target,
            f'Reader redirect destination differs from {origin}: {title!r}')
    if not redirect['followed'] and reused is None:
        body = entry.get('alias')
        require(isinstance(body, dict) and body.get('xml_target') == target,
                f'Exported alias XML target differs from selected source ({origin}): {title!r}')


class SourceRedirects:
    """Source-selectable alias identities; no language-view duplication or record bodies."""
    def __init__(self, registry, destinations=None):
        self.destinations = destinations
        self.routes = registry.routes
        self.targets = {}

    def observe(self, namespace, source, target, fragment, target_namespace=None):
        require(namespace in self.routes, 'Unregistered source redirect namespace')
        kind = self.routes[namespace][1]
        if kind is None:
            return  # A compile-only namespace has no Reader view.
        title = source.decode()
        key = kind, source_lookup_key(kind, title)
        require(key not in self.targets, f'Ambiguous source redirect selection: {title!r}')
        if self.destinations is not None and target_namespace is not None:
            self.destinations.mention(target, target_namespace, False)
        self.targets[key] = title, target, fragment.decode(), namespace, target_namespace

    def check(self, kind, title, entry, redirect, reused):
        expected = self.targets.get((kind.replace('-', '_'), title))
        if redirect is None:
            require(expected is None, f'Source redirect exported as an ordinary record: {title!r}')
            return
        require(expected is not None and expected[0] == redirect.get('source_title'),
                f'Reader alias absent from selected redirect SQL/index: {title!r}')
        source, raw_target, fragment, namespace, target_namespace = expected
        target = raw_target.decode()
        check_source_redirect(entry, redirect, target, 'selected redirect SQL/index', reused)
        require(redirect.get('fragment') == fragment, f'Reader redirect fragment differs from selected SQL: {source!r}')
        if not redirect['followed'] and reused is None:
            require(entry['alias'].get('fragment') == fragment and entry['alias'].get('target_title') == target,
                    f'Exported alias body differs from selected redirect SQL: {source!r}')
        if self.destinations is not None:
            role = self.destinations.reader_kind(raw_target, self.routes) if target_namespace is not None else None
            if redirect['followed']:
                require(role is not None and entry['kind'] in (role, 'alias'),
                        f'Reader followed a target outside its source route: {source!r}')
            # The CLI describes the selected redirect but doesn't expose all
            # DAL1 fields. Web independently measures those from the raw record.
            key = source_lookup_key(role, target) if role else ''
            return '\0'.join((source, str(namespace), target, str(target_namespace) if target_namespace is not None else '-',
                              role or '', key)).encode()


def extend_section_destinations(previous, entry):
    # Only explicit section destinations. A shared omission in the compiled
    # data is not detected here; source/DOM checks have a separate contract.
    rows = []
    sections = entry.get('sections', [])
    require(isinstance(sections, list), 'invalid section list')
    for ordinal, section in enumerate(sections):
        require(isinstance(section, dict), 'invalid section')
        ids = [section.get(field, '') for field in ('anchor', 'anchor_fallback', 'heading_content_destination')]
        require(all(isinstance(x, str) for x in ids), 'invalid section destination')
        if any(ids):
            require(isinstance(section.get('title'), str), 'invalid section destination title')
            rows.append([ordinal, section['title'], *ids])
    if not rows:
        return previous
    literal = json.dumps([entry['title'], rows], ensure_ascii=False, separators=(',', ':'))
    return hashlib.sha256(previous + literal.encode()).digest()


def span_fields(s):
    return [s['kind'], s.get('text', ''), s.get('trail', ''), s.get('target', ''), s.get('target_fragment')]


def run_fields(block):
    return [span_fields(s) for s in block.get('spans', [])]


def extend_frame(previous, frame):
    digest = hashlib.sha256(previous)
    digest.update(json.dumps(frame, ensure_ascii=False, separators=(',', ':')).encode())
    return digest.digest()


def extend_direct_tables(previous, languages, captions, entry):
    """Hash section-root table grids without materializing a second grid.
    Each compact JSON array is self-delimiting. Row/cell order is significant.
    """
    count = language_count = caption_count = 0
    def frame(digest, row):
        digest.update(json.dumps(row, ensure_ascii=False, separators=(',', ':')).encode())

    # Sparse companion to the unchanged grid. A run index includes untagged
    # spans and ruby descendants, so equal spellings cannot exchange tags.
    def runs(spans):
        # A ruby carrier commonly has *empty* text and target. Bind its actual
        # base, associated readings, fallback and links in this very cell.
        nonlocal run_ordinal, language_hash, language_count
        result = []
        for span in spans:
            if span.get('language') and span['kind'] in ('link', 'external_link'):
                if language_hash is None:
                    language_hash = hashlib.sha256(languages)
                    frame(language_hash, [entry['title'], sec, pos])
                frame(language_hash, [run_ordinal, span['language']])
                language_count += 1
            run_ordinal += 1
            fields = span_fields(span)
            ruby = span.get('ruby')
            if ruby is not None:
                fields.append([[runs(seg['gap_before']),
                    [[runs(b['gap_before']), runs(b['spans'])] for b in seg['bases']],
                    [[a['base_start'], a['base_count'], a['level'], a['explicit_fallback'],
                      runs(a['gap_before']), runs(a['spans']), runs(a['fallback_before']),
                      runs(a['fallback_after'])] for a in seg['annotations']]] for seg in ruby['segments']])
            result.append(fields)
        return result

    for sec, section in enumerate(entry.get('sections', [])):
        for pos, block in enumerate(section.get('blocks', [])):
            table = block.get('table')
            if block.get('kind') != 'table' or table is None:
                continue
            policy = table.get('caption_disclosure')
            if policy is not None:
                # Sparse companion: preserve the original table-grid digest for older consumers.
                require(isinstance(policy, dict) and type(policy.get('initially_collapsed')) is bool and all(
                    isinstance(policy.get(key), str) and policy[key] for key in ('expand_label', 'collapse_label')),
                    'Invalid direct table caption disclosure')
                captions = extend_frame(captions, [entry['title'], sec, pos, policy['initially_collapsed'],
                                                    policy['expand_label'], policy['collapse_label']])
                caption_count += 1
            digest = hashlib.sha256(previous)
            run_ordinal, language_hash = 0, None
            frame(digest, ['table', entry['title'], sec, section['title'], pos, len(table['rows']),
                   runs(table.get('caption', []))])
            for row in table['rows']:
                frame(digest, ['row', len(row['cells'])])
                for cell in row['cells']:
                    children = cell.get('blocks') or []
                    frame(digest, ['cell', cell['header'], cell['colspan'], cell['rowspan'], runs(cell.get('spans', [])), len(children)])
                    for child in children:
                        frame(digest, ['block', child['kind'], runs(child.get('spans', []))])
            if language_hash is not None:
                languages = language_hash.digest()
            previous = digest.digest()
            count += 1
    return previous, count, languages, language_count, captions, caption_count


def sense_block(section, root, path):
    blocks = section['blocks']
    require(natural(root) and root < len(blocks), 'invalid organized sense block index')
    block = blocks[root]
    for child in path:
        box = (block.get('description_body') or {}).get('box')
        if box is None:
            box = block.get('container')
        children = box['blocks'] if box is not None else []
        require(natural(child) and child < len(children), 'invalid organized sense block path')
        block = children[child]
    return [root, path, block['kind'], block.get('list_path', ''), block.get('number', ''), run_fields(block)]


def extend_sense_owners(previous, entry):
    """Bind each compiled sense and the examples, quotations and notes it owns.
    One frame at a time; no layout inference, alias copies or edition-sized list.
    """
    count = 0
    sections = entry.get('sections', [])
    for lexeme_no, lexeme in enumerate((entry.get('organization') or {}).get('lexemes', [])):
        sec = lexeme['section']
        require(natural(sec) and sec < len(sections), 'invalid organized sense section')
        section = sections[sec]
        for sense_no, sense in enumerate(lexeme['definitions']):
            form = sense.get('form')
            previous = extend_frame(previous, ['sense', entry['title'], lexeme_no, sec, section['title'],
                lexeme['language'], lexeme['kind'], lexeme.get('etymology'), sense_no, sense.get('parent'),
                [form[k] for k in ('relation', 'target', 'language')] if form is not None else None,
                sense_block(section, sense['block'], sense.get('block_path', []))])
            count += 1
            for role, path_key in (('examples', 'example_paths'), ('quotations', 'quotation_paths'), ('notes', 'note_paths')):
                roots, paths = sense[role], sense.get(path_key, [])
                require(not paths or len(paths) == len(roots), 'invalid organized sense attachment paths')
                for i, root in enumerate(roots):
                    previous = extend_frame(previous, [role, sense_block(section, root, paths[i] if paths else [])])
    return previous, count


def extend_direct_blocks(definitions, destinations, entry):
    """Hash ordinary section-root blocks, never a followed redirect's copy.
    The definition chain predates body IDs. Keep its framing unchanged.
    """
    ndefs = nids = 0
    for ordinal, section in enumerate(entry.get('sections', [])):
        for index, block in enumerate(section.get('blocks', [])):
            kind = block.get('kind')
            if kind != 'definition' and not (kind == 'paragraph' and block.get('anchor')):
                continue
            owner = [entry['title'], ordinal, section.get('title', '')]
            body = [block.get('list_path', ''), block.get('number', ''), run_fields(block)]
            if kind == 'definition':
                definitions = extend_frame(definitions, owner + body)
                ndefs += 1
            if block.get('anchor'):
                destinations = extend_frame(destinations, owner + [index, kind, block['anchor']] + body)
                nids += 1
    return definitions, ndefs, destinations, nids


def view_fingerprint(views, *fields, count_field=None):
    # NUL-terminated UTF-8 kind and heading, then an optional big-endian u64
    # count and fixed 32-byte digests. Zero selections still name the view.
    digest = hashlib.sha256()
    for view in sorted(views, key=lambda v: (v['kind'].replace('-', '_'), v['language'] or '')):
        digest.update(view['kind'].replace('-', '_').encode() + b'\0' + (view['language'] or '').encode() + b'\0')
        if count_field is not None:
            digest.update(view.get(count_field, 0).to_bytes(8, 'big'))
        for field in fields:
            digest.update(bytes.fromhex(view[field]))
    return digest.hexdigest()


def emitted_views(root, catalog, query, rows):
    """Native catalog accounting owns language names; fixed filenames own kinds."""
    headings, accounting = catalog['languages'], catalog['accounting']
    require(isinstance(headings, list) and all(isinstance(x, str) and x for x in headings),
            'invalid language catalog')
    require(len(set(headings)) == len(headings), 'duplicate language owner')
    require(isinstance(accounting, list), 'missing language accounting')
    owners = {}
    for row in accounting:
        heading, records = row['heading'], row['records']
        require(heading not in owners and isinstance(heading, str) and natural(records),
                'duplicate or invalid language accounting')
        if 'code' in row or catalog.get('schema') == 'dict.languages.v1':
            code = row.get('code')
            require(isinstance(code, str), 'invalid catalog language code')
            classification = 'translingual' if code == 'mul' else 'language' if code else 'unverified'
            require(row.get('classification', classification) == classification, 'invalid language classification')
        owners[heading] = row
    require(set(owners) == set(headings), 'catalog/accounting owner mismatch')
    names = {hashlib.sha256(x.encode()).hexdigest() + '.wikblb' for x in headings}
    language_dir = root / 'languages'
    if language_dir.exists():
        actual = {x.name.removesuffix('.xz') for x in language_dir.iterdir()
                  if x.name.endswith(('.wikblb', '.wikblb.xz'))}
        require(actual == names, 'language payload inventory/catalog mismatch')
    else:
        require(not headings, 'language payload directory missing')
    views = [dict(kind='language', language=x, minimum_records=owners[x]['records'], neutral=False,
                  **({'code': owners[x]['code']} if 'code' in owners[x] else {})) for x in headings]
    source_counts = {}
    for row in rows or []:
        kind = row['kind']
        source_counts[kind] = source_counts.get(kind, 0) + row['expanded_pages'] + row['fallback_pages']
    for kind in FEATURE_KINDS:
        exists = present(root, kind + '.wikblb')
        expected = source_counts.get(kind.replace('-', '_'), 0)
        require(exists or not expected, 'namespace coverage selects missing fixed-kind payload: ' + kind)
        if exists:
            view = dict(kind=kind, language=None, minimum_records=0, neutral=False)
            if rows is not None:
                # The fixed store merges definitions and same-kind redirect keys.
                view['expected_source_keys'] = expected
            views.append(view)
    if not headings and present(root, 'aliases.wikblb'):
        # The neutral store is valid only for main-namespace aliases. Feature
        # alias-only stores have their own emitted empty fixed-kind blob.
        main = [row for row in rows or [] if row['kind'] == 'language']
        if rows is None or any('alias_pages' not in row and row['expanded_pages'] + row['fallback_pages'] for row in main):
            # Older reports have no alias subset. A successful neutral selection
            # identifies the main aliases. Preserve errors from that selection.
            stats = query('stats', '--kind', 'language', '--language', 'neutral-alias-view')
            count = stats.get('record_count')
            require(stats.get('operation') == 'stats' and stats.get('kind') == 'language' and
                    stats.get('language') is None and natural(count) and count > 0 and
                    stats.get('total_matches') == count,
                    'invalid neutral alias stats')
            main_aliases = count
        else:
            main_aliases = sum(row.get('alias_pages', 0) for row in main)
        if main_aliases:
            views.insert(0, dict(kind='language', language=None,
                                 minimum_records=main_aliases, neutral=True))
    return views


ZA_INTERLANGUAGE_PROOF = Path(__file__).with_name('testdata') / 'za-prefix-owner/interlanguage-body-actions.json'
ZA_INTERLANGUAGE_SHA256 = '770fcd3a20cfee146e4021de271a6f5e2930f0044295f067bdcfada0ba5b6e31'


def dated_interlanguage_body_actions(publication):
    if (publication.get('edition'), publication.get('date')) != ('zawiktionary', '20261001'):
        return None
    census = edition_publication.reviewed_xml_member(publication)
    if census is None:
        return None
    raw = ZA_INTERLANGUAGE_PROOF.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == ZA_INTERLANGUAGE_SHA256, 'Changed interlanguage body action proof')
    proof = json.loads(raw)
    require((proof['edition'], proof['date']) == (publication['edition'], publication['date']),
            'Interlanguage body action proof selection differs')
    return proof if (proof['xml_size'], proof['xml_sha1']) == (census['size'], census['sha1']) else None


def dated_direct_titles(census):
    # These are literal titles, not a language guess based on the edition or a
    # requirement that the source language declaration render as an H2.
    spec = (census or {}).get('required_direct_titles')
    if spec is None:
        return None
    raw = (Path(__file__).with_name('testdata') / spec['file']).read_bytes()
    require(hashlib.sha256(raw).hexdigest() == spec['sha256'], 'Changed dated direct-title roster')
    titles = raw.decode().removesuffix('\n').split('\n')
    require(len(titles) == spec['count'] and titles == sorted(set(titles)) and all(titles),
            'Invalid dated direct-title roster')
    return spec['code'], {title: i for i, title in enumerate(titles)}


def interlanguage_body_action_leaks(entry, proof):
    def walk(value, path):
        if isinstance(value, dict):
            kind, target = value.get('kind'), value.get('target')
            if (kind in ('link', 'external_link') and isinstance(target, str) and
                    isinstance(value.get('text'), str) and any(dest[kind] == target for dest in proof['actions'])):
                yield path + '.target', target
            for key, child in value.items():
                yield from walk(child, path + '.' + key)
        elif isinstance(value, list):
            for i, child in enumerate(value):
                yield from walk(child, f'{path}[{i}]')

    for i, section in enumerate(entry.get('sections', [])):
        yield from walk(section['blocks'], f'entry.sections[{i}].blocks')


def scan(root, query, export_page=None, *, observe_record=None, inspect_layout=None, audit_references=False, row_factory=list,
         catalog_page_size=None, audit_alias_references=False, checkpoint=None, checkpoint_guard=None, browse_page=None,
         source_namespace_rows=None, source_redirect_rows=None, source_availability=None, reviewed_records=None, sole_owners=None, validated_coverage=None, main_sources=None, main_fragments=None, xml_redirect_target=None, publication=False, source_redirects=None, reviewed_main_redirects=None, interlanguage_proof=None, direct_title_proof=None, partition_review=None, partition_reviews=()):
    if partition_review is not None:
        partition_reviews = (partition_review, *partition_reviews)
    require(root.is_dir(), 'root does not exist')
    result = dict(records=0, issues=row_factory(), annotations=row_factory(), views=[], search_matches=0,
                  duplicate_destinations=0, alias_views=0, commands=0, image_alternatives=0,
                  diagnostic_only=True, semantic_acceptance=False, scan_complete=False,
                  scope=dict(record_kinds=list(SUPPORTED_KINDS),
                             inventory='native language accounting and emitted fixed-kind files',
                             aliases='selected CLI export view, including one-hop follows; not raw DAL1 coverage',
                             direct_language_redirects='Per named language, incoming redirects whose selected export actually follows to an ordinary language record. Not unresolved redirects, alias-to-alias hops or feature destinations.',
                             section_destinations='Ordered explicit section IDs (primary, fallback, heading content) at ordinary keys; not block/inline IDs or proof against source markup.',
                             direct_tables='Section-root tables at ordinary record keys: owner, caption runs, ordered rows/cells, header and spans, direct runs and immediate child block kinds/runs including associated ruby bases/readings. Separate caption_disclosures count and digest bind initial state and expand/collapse labels to the owning grid. Separate link_languages count and digest bind explicit link language tags to runs within those grids. Not nested tables, style or source/DOM agreement.',
                             sense_owners='Ordinary records only: compiled sense locations, form, parent, and ordered example/quotation/note paths and direct run fields; not rich layout or independent source agreement.',
                             direct_body_destinations='Literal IDs, locations and direct run fields of addressed definition/paragraph blocks at ordinary section roots. Not nested IDs, source agreement or navigation.',
                             direct_definition_runs='Ordinary direct section definitions: section owner, list path/number and ordered run kind, text, trail, target and explicit fragment. Not nested content, style or a source comparison.',
                             protected_literal_provenance=False,
                             empty_language_records='Distinct language records with no decoded body, organization, display title, references or media. One example per view.',
                             annotations='decoded plain attribute text; separate literal evidence, never markup execution or lexical body',
                             behavior_aliases='literal double-underscore word pattern; not an exhaustive registry'),
                  status_meaning='failed: review candidates; passed: no candidates in supported views; error: incomplete scan')

    def ask(*parts):
        result['commands'] += 1
        value = query(*parts)
        require(isinstance(value, dict), 'non-object CLI response')
        return value

    interlanguage_cases = {(case['title'], case['code']): (str(i), case)
                           for i, case in enumerate(interlanguage_proof['cases'])} if interlanguage_proof is not None else {}
    if interlanguage_proof is not None:
        require(len(interlanguage_cases) == len(interlanguage_proof['cases']), 'Duplicate interlanguage body action proof')
    destinations = {} if checkpoint is None else checkpoint.mapping('destinations')
    destination_references = {} if checkpoint is None else checkpoint.mapping('references')
    rows, reviewed = scan_coverage(root) if validated_coverage is None else validated_coverage
    excluded_titles = {row['title'] for row in reviewed}
    if source_namespace_rows is not None:
        require(rows is not None, 'Missing declared namespace coverage')
        edition_publication.verify_namespace_input_rows(rows, source_namespace_rows, 'selected XML dumps',
                                                       redirect_rows=source_redirect_rows, availability=source_availability)
    cursor = [0, 0, None, None]
    views = None if checkpoint is None else checkpoint.get('inventory')
    new_inventory = views is None
    if new_inventory:
        views = list(emitted_views(root, language_catalog(ask, catalog_page_size), ask, rows))
    if publication:
        # Check the named file's ordinary count, not search hits contributed
        # by the shared alias store. Recheck restored inventories as well.
        for view in views:
            if view['kind'] == 'language' and view['language'] is not None:
                require(view['minimum_records'] > 0, 'empty publication heading: ' + view['language'])
                if view.get('code') == '':  # legacy inventories may not report a code
                    require(view['language'] == 'Unclassified', 'unverified publication heading: ' + view['language'])
    if checkpoint is not None:
        if new_inventory:
            checkpoint_guard()
            checkpoint.put('inventory', views)
            checkpoint.put('counts', {'commands': result['commands']})
            checkpoint.db.commit()
        else:
            result.update(checkpoint.get('counts'))
            result['views'] = checkpoint.view_summaries()
            cursor = checkpoint.get('cursor', cursor)
    main_rows = [row for row in rows or [] if row['kind'] == 'language']
    count_source_keys = any('alias_pages' not in row for row in main_rows)
    # Titles are already unique inside each view. Only a legacy multi-owner
    # publication needs an additional set spanning views and committed pages.
    shared_keys = None
    if count_source_keys and sum(view['kind'] == 'language' for view in views) > 1:
        shared_keys = {} if checkpoint is None else checkpoint.mapping('main_source_keys')
    # Main aliases occur in every heading. Bind their source XML exactly
    # once; the existing per-view edge/key checks cover differing overlays.
    first_language = next((i for i,v in enumerate(views) if v['kind'] == 'language'), None)
    xml_view = first_language if xml_redirect_target else None
    for index, view in enumerate(views):
        if index < cursor[0]:
            continue
        if index < len(result['views']):
            summary = result['views'][index]
            ordinary_keys = bytes.fromhex(summary['ordinary_keys_sha256'])
            redirect_keys = bytes.fromhex(summary['redirect_keys_sha256'])
            redirect_edges = bytes.fromhex(summary['redirect_edges_sha256'])
            language_follows = bytes.fromhex(summary['language_follows_sha256'])
            follow_count = summary['direct_language_follows']
            section_destinations = bytes.fromhex(summary['section_destinations_sha256'])
            definition_runs = bytes.fromhex(summary['definition_runs_sha256'])
            sense_owners = bytes.fromhex(summary['sense_owners_sha256'])
            sense_count = summary['owned_senses']
            tables, table_count = bytes.fromhex(summary['tables_sha256']), summary['direct_table_count']
            table_languages = bytes.fromhex(summary['table_link_languages_sha256'])
            language_count = summary['tagged_table_links']
            captions = bytes.fromhex(summary['table_captions_sha256'])
            caption_count = summary['table_caption_controls']
            definition_count = summary['direct_definitions']
            body_ids = bytes.fromhex(summary['body_destinations_sha256'])
            body_count = summary['direct_body_ids']
        else:
            summary = dict(view, matches=0, unique_records=0, duplicate_destinations=0, empty_language_records=0)
            result['views'].append(summary)
            ordinary_keys = redirect_keys = redirect_edges = section_destinations = definition_runs = bytes(32)
            language_follows, follow_count = bytes(32), 0
            tables, table_count = bytes(32), 0
            table_languages, language_count = bytes(32), 0
            captions, caption_count = bytes(32), 0
            sense_owners, sense_count = bytes(32), 0
            definition_count = 0
            body_ids, body_count = bytes(32), 0
        if source_redirects is not None and source_redirects.destinations is not None:
            namespace_routes = bytes.fromhex(summary.get('source_namespace_routes_sha256', '00'*32))
        if index == xml_view:
            xml_chain = bytes.fromhex(summary.get('xml_main_targets_sha256', '00'*32))
        # Args requires a nonempty language; this reserved selector is only a
        # neutral-store transport argument, never an inferred record owner.
        language_arg = 'neutral-alias-view' if view['neutral'] else view['language']
        selection = ['--kind', view['kind']]
        if language_arg is not None:
            selection += ['--language', language_arg]
        offset, expected_total, previous = cursor[1:] if index == cursor[0] else (0, None, None)
        expected_records = reviewed_records.get(view['language']) if reviewed_records and view['kind'] == 'language' else None
        excluded_keys = excluded_titles if view['kind'] == 'language' else None
        while True:
            if checkpoint is not None:
                checkpoint_guard()
            if browse_page is None:
                page = ask('search', *selection, '--case-sensitive', '--limit', '1000',
                           '--offset', str(offset), '--', '')
            else:
                result['commands'] += 1
                page = browse_page(selection, offset)
            require(isinstance(page, dict) and page.get('schema') == 'dict.results.v1' and
                    page.get('operation') == 'search' and page.get('query') == '' and
                    page.get('match_mode') == 'exact-utf8-prefix', 'search response/query mismatch')
            require(page.get('kind') == view['kind'].replace('-', '_') and
                    page.get('language') == view['language'], 'search selection owner mismatch')
            total = page['total_matches']
            require(natural(total) and natural(page.get('record_count')) and page['record_count'] == total and
                    natural(page.get('offset')) and page['offset'] == offset and type(page.get('has_more')) is bool,
                    'invalid search pagination metadata')
            if expected_total is None:
                expected_total = total
                require(total >= view['minimum_records'], 'view lost catalog records')
            require(total == expected_total, 'search total changed during scan')
            matches = page['matches']
            require(isinstance(matches, list) and len(matches) <= 1000 and offset + len(matches) <= total,
                    'invalid search page')
            require(page['has_more'] == (offset + len(matches) < total), 'inconsistent has_more')
            require(matches or not page['has_more'], 'nonprogressing search page')
            page_exports = iter(export_page(selection, matches)) if export_page is not None else None
            for match in matches:
                title = match['title']
                require(isinstance(title, str) and title and (previous is None or title > previous),
                        'duplicate or nonprogressing owner/title')
                if excluded_keys and title in excluded_keys:
                    raise ScanError(f'Reviewed exclusion is a main search source: {title!r}')
                previous = title
                if shared_keys is not None and view['kind'] == 'language':
                    shared_keys[title] = 1
                summary['matches'] += 1
                result['search_matches'] += 1
                if inspect_layout is not None:
                    export_start = time.monotonic_ns()
                if page_exports is None:
                    exported = ask('export', *selection, '--case-sensitive', '--', title)
                else:
                    result['commands'] += 1  # Same logical export count; transport is reported separately.
                    exported = next(page_exports, None)
                    require(isinstance(exported, dict), 'incomplete batch export')
                if inspect_layout is not None:
                    summary['qt_audit_export_ns'] = summary.get('qt_audit_export_ns', 0) + time.monotonic_ns() - export_start
                require(exported.get('schema') == 'dict.results.v1' and exported.get('operation') == 'lookup' and
                        exported.get('query') == title and exported.get('match_mode') == 'exact-utf8',
                        'export response/query mismatch')
                require(exported.get('kind') == view['kind'].replace('-', '_') and
                        exported.get('language') == view['language'], 'export selection owner mismatch')
                # Following or reusing a destination still matches one source
                # key; record_count belongs to the original selected view.
                require(natural(exported.get('total_matches')) and exported['total_matches'] == 1 and
                        natural(exported.get('record_count')) and exported['record_count'] == expected_total and
                        natural(exported.get('offset')) and exported['offset'] == 0 and
                        exported.get('has_more') is False and exported.get('matches') == [],
                        'invalid export count metadata')
                entries = exported['entries']
                reference, reused = exported.get('audit_reference'), exported.get('audit_reused')
                require(audit_references or reference is reused is None, 'unexpected audit reference')
                require(isinstance(entries, list) and len(entries) == (0 if reused is not None else 1),
                        'missing or ambiguous export')
                entry = reused if reused is not None else entries[0]
                actual_kind, owner, actual_title = entry['kind'], entry.get('language'), entry['title']
                require(actual_kind in (*[x.replace('-', '_') for x in SUPPORTED_KINDS], 'alias') and
                        (owner is None or isinstance(owner, str)) and isinstance(actual_title, str) and actual_title,
                        'invalid exported record identity')
                if actual_kind == 'language':
                    require(owner is not None and owner == view['language'] and view['kind'] == 'language',
                            'exported language owner mismatch')
                    if 'code' in view and reused is None:
                        require(entry.get('language_code') == view['code'],
                                f"Exported language code differs from catalog: {owner!r}, {actual_title!r}")
                redirect = entry.get('redirect')
                if source_redirects is not None:
                    route = source_redirects.check(view['kind'], title, entry, redirect, reused)
                    if route is not None:
                        namespace_routes = hashlib.sha256(namespace_routes + route).digest()
                if reviewed_main_redirects is not None and view['kind'] == 'language':
                    # An edition can intentionally omit a source page. Check
                    # what the Reader emitted; do not infer missing selections.
                    xml_edge = reviewed_main_redirects.get(title)
                    require((xml_edge is not None) == (redirect is not None),
                            f'Reader main redirect role differs from reviewed XML: {title!r}')
                if main_sources is not None and view['kind'] == 'language':
                    target = main_sources.get(title)
                    if target is None:
                        raise ScanError(f'Reviewed main source absent from dated page index: {title!r}')
                    if bool(target) != (redirect is not None):
                        raise ScanError(f'Reviewed main source role differs from dated page index: {title!r}')
                if redirect is not None:
                    require(isinstance(redirect, dict) and
                            source_lookup_key(view['kind'], redirect.get('source_title')) == title,
                            'alias source/query mismatch')
                    if reviewed_main_redirects is not None and view['kind'] == 'language':
                        check_source_redirect(entry, redirect, xml_edge, 'reviewed XML', reused)
                    frame = redirect_edge_frame(redirect, actual_kind, actual_title)
                    redirect_edges = hashlib.sha256(redirect_edges + frame).digest()
                    if actual_kind == 'language' and redirect['followed']:
                        # The returned language owner was checked against this view above.
                        language_follows = hashlib.sha256(language_follows + frame).digest()
                        follow_count += 1
                    if main_sources is not None and view['kind'] == 'language':
                        check_source_redirect(entry, redirect, target, 'dated page index', reused)
                        if main_fragments is not None and title in main_fragments:
                            source_id, fragment = main_fragments[title]
                            require(redirect['fragment'] == fragment,
                                    f'Reader redirect fragment differs from dated SQL: {title!r}')
                            if not redirect['followed'] and reused is None:
                                require(entry['alias'].get('fragment') == fragment,
                                        f'Exported alias fragment differs from dated SQL: {title!r}')
                            if index == first_language:
                                summary.setdefault('sql_fragment_ids', []).append(source_id)
                    if index == xml_view:
                        raw_target = xml_redirect_target(title)
                        if raw_target is None:
                            summary['ambiguous_xml_targets'] = summary.get('ambiguous_xml_targets', 0) + 1
                        else:
                            check_source_redirect(entry, redirect, raw_target, 'selected XML', reused)
                            if not redirect['followed'] and reused is None:
                                summary['unfollowed_xml_targets'] = summary.get('unfollowed_xml_targets', 0) + 1
                            xml_chain = hashlib.sha256(xml_chain + title.encode() + b'\0' + raw_target.encode()).digest()
                    result['alias_views'] += 1
                    # Each source kind has its own alias directory. Every
                    # language heading sees the same main-namespace aliases.
                    summary['alias_matches'] = summary.get('alias_matches', 0) + 1
                    redirect_keys = hashlib.sha256(redirect_keys + title.encode()).digest()
                else:
                    require(actual_title == title and actual_kind == view['kind'].replace('-', '_'),
                            'unjoined export destination')
                    ordinary_keys = hashlib.sha256(ordinary_keys + title.encode()).digest()
                    if (direct_title_proof and actual_kind == 'language' and entry.get('alias') is None
                            and entry.get('language_code') == direct_title_proof[0]
                            and (ordinal := direct_title_proof[1].get(title)) is not None):
                        summary.setdefault('dated_title_ordinals', []).append(ordinal)
                    section_destinations = extend_section_destinations(section_destinations, entry)
                    definition_runs, ndefs, body_ids, nids = extend_direct_blocks(definition_runs, body_ids, entry)
                    definition_count += ndefs
                    body_count += nids
                    sense_owners, added = extend_sense_owners(sense_owners, entry)
                    sense_count += added
                    tables, added, table_languages, tagged, captions, controls = extend_direct_tables(
                        tables, table_languages, captions, entry)
                    caption_count += controls
                    language_count += tagged
                    table_count += added
                    if (expected_records and title in expected_records or
                            sole_owners and actual_kind == 'language' and title in sole_owners):
                        summary.setdefault('reviewed_record_codes', {})[title] = entry.get('language_code')
                identity = (actual_kind, owner, actual_title)
                if reference is not None:
                    require(isinstance(reference, str) and re.fullmatch('[0-9a-f]{64}', reference) is not None and
                            view['kind'] == 'language' and owner is None and redirect is not None,
                            'invalid destination audit reference')
                    if actual_kind == 'alias':
                        require(audit_alias_references and redirect.get('followed') is False and
                                redirect['source_title'] == actual_title == title, 'invalid alias audit reference')
                    else:
                        require(actual_kind != 'language' and redirect.get('followed') is True,
                                'invalid cross-feature audit reference')
                if reused is not None:
                    require(destination_references.get(reference) == identity and
                            identity in destinations, 'unknown or conflicting destination reference')
                    summary['duplicate_destinations'] += 1
                    result['duplicate_destinations'] += 1
                    exported = entries = entry = redirect = None
                    continue
                # A followed alias changes routing metadata, not destination
                # content. Scan that content once while retaining query joins
                # on its first issue occurrence and explicit duplicate counts.
                content = {key: value for key, value in entry.items() if key != 'redirect'}
                digest = hashlib.sha256(json.dumps(content, ensure_ascii=False, sort_keys=True).encode()).digest()
                if reference is not None:
                    require(destination_references.setdefault(reference, identity) == identity,
                            'conflicting destination reference')
                prior_digest = destinations.get(identity)
                require(prior_digest is None or prior_digest == digest, 'conflicting duplicate destination')
                # A redirect can sort before its target. Only a direct lookup
                # witnesses the source definition at its own language headword.
                if observe_record is not None:
                    is_witness = redirect is None if actual_kind == 'language' else prior_digest is None
                    if is_witness:
                        observe_record(entry)
                for partition_review in partition_reviews:
                    partition_review.observe(summary, entry)
                # A redirect may already have populated destinations. Check
                # this obligation only on the direct source key, before dedup.
                if (interlanguage_cases and redirect is None and actual_kind == 'language' and not entry.get('alias')
                        and (obligation := interlanguage_cases.get((actual_title, entry.get('language_code')))) is not None):
                    case_id, case = obligation
                    # Each search key is unique within the view. The proof and
                    # per-view witness IDs are bound to the same checkpoint.
                    witnesses = summary.setdefault('interlanguage_body_action_leaks', {})
                    witnesses[case_id] = 0
                    for path, target in interlanguage_body_action_leaks(entry, case):
                        witnesses[case_id] += 1
                        result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            language_code=case['code'], view_kind=view['kind'], view_language=view['language'],
                            query_title=title, source_title=title, redirect=None, path=path, text=target,
                            source_page=case['page'], source_revision=case['revision'],
                            categories=['source-interlanguage-body-action'], nonwaivable=True))
                if prior_digest is not None:
                    summary['duplicate_destinations'] += 1
                    result['duplicate_destinations'] += 1
                    exported = entries = entry = content = redirect = None
                    continue
                destinations[identity] = digest
                result['records'] += 1
                summary['unique_records'] += 1
                if actual_kind == 'language':
                    summary['distinct_language_destinations'] = summary.get('distinct_language_destinations', 0) + 1
                if (actual_kind == 'language' and entry.get('sections') == [] and entry.get('alias') is None
                        and entry.get('organization') == {'lexemes': [], 'other_sections': []}
                        and all(entry.get(key) == [] for key in ('display_title', 'preamble_spans', 'references', 'media'))):
                    # One example per view keeps a dictionary with many empty entries cheap to report.
                    if summary['empty_language_records'] == 0:
                        result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            view_kind=view['kind'], view_language=view['language'], query_title=title,
                            source_title=redirect['source_title'] if redirect else title, redirect=redirect,
                            path='entry', text='', categories=['empty-language-body']))
                    summary['empty_language_records'] += 1
                if inspect_layout is not None:
                    layout_start = time.monotonic_ns()
                    layout = inspect_layout(entry)
                    elapsed = time.monotonic_ns() - layout_start
                    counts = summary.setdefault('qt_layout', dict(records=0, failures=0, links=0, tables=0,
                        tallest_table_rows=0, reader_round_trip_ns=0, slowest_ns=0, reasons={}))
                    counts['reader_round_trip_ns'] += elapsed
                    if elapsed > counts['slowest_ns']:
                        counts.update(slowest_ns=elapsed, slowest_title=actual_title)
                    counts['records'] += 1
                    counts['links'] += layout['links']
                    counts['tables'] += layout['tables']
                    counts['tallest_table_rows'] = max(counts['tallest_table_rows'], layout['tallest_table_rows'])
                    if layout['error']:
                        counts['failures'] += 1
                        reason = re.sub(r' \d+$', '', layout['error'])
                        if reason not in ('composition refused', 'invalid native layout', 'invalid native table geometry',
                                'missing native reader text interface', 'invalid accessible child', 'invalid exposed link'):
                            reason = 'renderer exception'
                        counts['reasons'][reason] = counts['reasons'].get(reason, 0) + 1
                        member = ('languages/' + hashlib.sha256(owner.encode()).hexdigest()
                                  if actual_kind == 'language' else
                                  'aliases' if actual_kind == 'alias' else actual_kind.replace('_', '-')) + '.wikblb'
                        if (root / (member + '.xz')).is_file():
                            member += '.xz'
                        result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            view_kind=view['kind'], view_language=view['language'], query_title=title,
                            member=member, reader_reference=reference, redirect=redirect,
                            path='entry', categories=['qt-reader-layout'],
                            layout=layout, decoded_content_sha256=digest.hex()))
                for path, text, marked in decoded_text_fields(content):
                    categories = diagnostic_categories(text)
                    if marked:
                        categories.append('scribunto-error')
                    if categories:
                        result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            view_kind=view['kind'], view_language=view['language'], query_title=title,
                            source_title=redirect['source_title'] if redirect else title,
                            redirect=redirect, path=path, text=text[:500], categories=categories))
                for field, path, text in attribute_fields(content, note_labels=citation_labels(content)):
                    if field in ('image_alt', 'clipped_text', 'clipped_script_error', 'image_map_label', 'static_poster_label'):
                        if field == 'image_alt':
                            result['image_alternatives'] += 1
                        categories = diagnostic_categories(text)
                        if field == 'clipped_script_error':
                            categories.append('scribunto-error')
                        if categories:
                            result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                                view_kind=view['kind'], view_language=view['language'], query_title=title,
                                source_title=redirect['source_title'] if redirect else title,
                                redirect=redirect, path=path, text=text[:500], categories=categories,
                                interpretation={'image_alt': 'image-alternative', 'clipped_text': 'clipped-semantic-text',
                                                'clipped_script_error': 'clipped-semantic-text',
                                                'image_map_label': 'image-map-label',
                                                'static_poster_label': 'static-poster-label'}[field]))
                    elif field in ('explanation', 'tooltip'):
                        result['annotations'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            view_kind=view['kind'], view_language=view['language'], query_title=title,
                            source_title=redirect['source_title'] if redirect else title,
                            redirect=redirect, path=path, text=text[:500], text_length=len(text),
                            text_truncated=len(text) > 500, spelling_matches=diagnostic_categories(text),
                            interpretation='decoded-plain-attribute', lexical_body=False,
                            runtime_markup=False, review_issue=False))
                    elif field == 'missing_snapshot':
                        result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            view_kind=view['kind'], view_language=view['language'], query_title=title,
                            source_title=redirect['source_title'] if redirect else title,
                            redirect=redirect, path=path, missing_input=text,
                            categories=['missing-build-input'], nonwaivable=True))
                    elif field == 'citation_mismatch':
                        result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            view_kind=view['kind'], view_language=view['language'], query_title=title,
                            source_title=redirect['source_title'] if redirect else title, redirect=redirect,
                            path=path, text=text[:500], categories=['citation-marker-destination']))
                    elif unresolved_action_target(text):
                        result['issues'].append(dict(kind=actual_kind, language=owner, title=actual_title,
                            view_kind=view['kind'], view_language=view['language'], query_title=title,
                            source_title=redirect['source_title'] if redirect else title,
                            redirect=redirect, path=path, text=text[:500],
                            categories=['unresolved-action-target'], nonwaivable=True))
                # Release the decoded response before requesting the next line.
                # Audit summaries retain only their existing hashes/snippets.
                exported = entries = entry = content = redirect = text = None
            if page_exports is not None:
                require(next(page_exports, None) is None, 'unexpected extra batch export')
            offset += len(matches)
            if checkpoint is not None or not page['has_more']:
                # The chain state resumes at any page boundary without replaying
                # titles or retaining them. Each step hashes prior || UTF-8 key.
                summary['ordinary_keys_sha256'] = ordinary_keys.hex()
                summary['redirect_keys_sha256'] = redirect_keys.hex()
                summary['redirect_edges_sha256'] = redirect_edges.hex()
                summary['language_follows_sha256'] = language_follows.hex()
                summary['direct_language_follows'] = follow_count
                if source_redirects is not None and source_redirects.destinations is not None:
                    summary['source_namespace_routes_sha256'] = namespace_routes.hex()
                summary['section_destinations_sha256'] = section_destinations.hex()
                summary['definition_runs_sha256'] = definition_runs.hex()
                summary['direct_definitions'] = definition_count
                summary['body_destinations_sha256'] = body_ids.hex()
                summary['direct_body_ids'] = body_count
                summary['sense_owners_sha256'] = sense_owners.hex()
                summary['owned_senses'] = sense_count
                summary['tables_sha256'] = tables.hex()
                summary['direct_table_count'] = table_count
                summary['table_link_languages_sha256'] = table_languages.hex()
                summary['tagged_table_links'] = language_count
                summary['table_captions_sha256'] = captions.hex()
                summary['table_caption_controls'] = caption_count
                if index == xml_view:
                    summary['xml_main_targets_sha256'] = xml_chain.hex()
            if checkpoint is not None:
                checkpoint_guard()
                next_cursor = [index, offset, expected_total, previous] if page['has_more'] else [index + 1, 0, None, None]
                checkpoint.save_page(result, index, summary, next_cursor)
            if not page['has_more']:
                break
        require(offset == expected_total, 'incomplete view')
    result['empty_language_records'] = sum(view['empty_language_records'] for view in result['views'])
    if main_fragments:
        # A missing source alias is not a fragment match. Record only emitted
        # IDs, once across language overlays, rather than crediting every ID.
        selected = result['views'][first_language] if first_language is not None else {}
        result['source_sql_main_redirect_ids'] = sorted(selected.get('sql_fragment_ids', []))
    if xml_redirect_target is not None:
        selected = result['views'][xml_view] if xml_view is not None else {}
        ambiguous = selected.get('ambiguous_xml_targets', 0)
        proof = dict(selected=selected.get('alias_matches', 0), ambiguous=ambiguous,
                     unfollowed_checked=selected.get('unfollowed_xml_targets', 0))
        if not ambiguous:
            proof['sha256'] = selected.get('xml_main_targets_sha256', '00'*32)
        result['source_xml_main_redirect_targets'] = proof
    result['view_count'] = len(result['views'])
    # The language header owns the literal code (including an empty code)
    # and its ordinary records. Shared redirects are not catalog members.
    named = [v for v in views if v['kind'] == 'language' and not v['neutral']]
    if all('code' in v for v in named):
        catalog_rows = sorted([v['language'], v['code'], v['minimum_records']] for v in named)
        result['language_catalog_sha256'] = hashlib.sha256(
            json.dumps(catalog_rows, ensure_ascii=False, separators=(',', ':')).encode()).hexdigest()
    result['search_keys_sha256'] = view_fingerprint(result['views'], 'ordinary_keys_sha256', 'redirect_keys_sha256')
    if source_redirects is not None and source_redirects.destinations is not None:
        result['source_namespace_routes_sha256'] = view_fingerprint(result['views'], 'source_namespace_routes_sha256')
    language_views = [v for v in result['views'] if v['kind'] == 'language' and not v['neutral']]
    result['direct_language_redirects'] = dict(count=sum(v['direct_language_follows'] for v in language_views),
                                               sha256=view_fingerprint(language_views, 'language_follows_sha256'))
    result['alias_view_counts_sha256'] = view_fingerprint(result['views'], count_field='alias_matches')
    result['redirect_edges_sha256'] = view_fingerprint(result['views'], 'redirect_edges_sha256')
    result['section_destinations_sha256'] = view_fingerprint(result['views'], 'section_destinations_sha256')
    result['direct_tables'] = dict(count=sum(v['direct_table_count'] for v in result['views']),
                                   sha256=view_fingerprint(result['views'], 'tables_sha256'),
                                   caption_disclosures=dict(count=sum(v['table_caption_controls'] for v in result['views']),
                                       sha256=view_fingerprint(result['views'], 'table_captions_sha256')),
                                   link_languages=dict(count=sum(v['tagged_table_links'] for v in result['views']),
                                       sha256=view_fingerprint(result['views'], 'table_link_languages_sha256')))
    result['sense_owners'] = dict(count=sum(v['owned_senses'] for v in result['views']),
                                  sha256=view_fingerprint(result['views'], 'sense_owners_sha256'))
    result['direct_body_destinations'] = dict(count=sum(v['direct_body_ids'] for v in result['views']),
                                              sha256=view_fingerprint(result['views'], 'body_destinations_sha256'))
    result['direct_definition_runs'] = dict(count=sum(v['direct_definitions'] for v in result['views']),
                                            sha256=view_fingerprint(result['views'], 'definition_runs_sha256'))
    result['scan_complete'] = True
    for partition_review in partition_reviews:
        result[partition_review.report_key] = partition_review.finish(result['views'], result['issues'])
    if direct_title_proof:
        code, ordinals = direct_title_proof
        counts = [0] * len(ordinals)
        for view in result['views']:
            for ordinal in view.pop('dated_title_ordinals', []):
                counts[ordinal] += 1
        for title, ordinal in ordinals.items():
            if counts[ordinal] != 1:
                result['issues'].append(dict(kind='language', title=title, language_code=code,
                    observed=counts[ordinal], categories=['dated-direct-title-count'], nonwaivable=True))
        result['dated_direct_titles'] = dict(code=code, expected=len(counts), matched=counts.count(1))
    if interlanguage_cases:
        checked = failures = 0
        for case_id, case in interlanguage_cases.values():
            observations = [hits for view in result['views']
                            if (hits := view.get('interlanguage_body_action_leaks', {}).get(case_id)) is not None]
            if observations:
                checked += 1
                failures += bool(any(observations) or len(observations) > 1)
                if len(observations) == 1:
                    continue
                category = 'duplicate-source-interlanguage-record'
            else:
                category = 'missing-source-interlanguage-record'
            result['issues'].append(dict(kind='language', title=case['title'], language_code=case['code'],
                source_page=case['page'], source_revision=case['revision'],
                categories=[category], nonwaivable=True))
        result['dated_interlanguage_body_actions'] = dict(
            checked=checked, status='missing' if checked < len(interlanguage_cases) else 'different' if failures else 'matched')
    # The catalog counts physical language records. Search additionally exposes
    # the shared main redirects in each heading, including unresolved redirects.
    mismatches = []
    unreachable = []
    for view in result['views']:
        if view['kind'] == 'language' and not view['neutral']:
            observed = view['matches'] - view.get('alias_matches', 0)
            # Each directly exported language key is unique and resolves to
            # itself in this heading. Any surplus destination was reachable
            # only by following an alias, even if the catalog counts agree.
            resolved = view.get('distinct_language_destinations', 0)
            if resolved != observed:
                unreachable.append(dict(language=view['language'], ordinary_keys=observed, distinct_destinations=resolved))
            if observed != view['minimum_records']:
                mismatches.append(dict(language=view['language'], expected=view['minimum_records'], observed=observed))
    result['language_record_count_mismatches'] = mismatches
    result['language_destination_mismatches'] = unreachable
    # All language views consult the same main-namespace alias directory.
    # Resolution is local to each heading; the incoming edges must agree.
    variants = {}
    for view in result['views']:
        if view['kind'] == 'language' and not view['neutral']:
            key = view['redirect_edges_sha256']
            if key not in variants:
                variants[key] = dict(sha256=key, example_heading=view['language'], headings=0,
                                     redirects=view.get('alias_matches', 0))
            variants[key]['headings'] += 1
    divergent = len(variants) > 1
    if divergent:
        result['shared_redirect_edge_variants'] = list(variants.values())
    result['status'] = 'failed' if result['issues'] or mismatches or unreachable or divergent else 'passed'
    if reviewed_records is not None:
        observations = {view['language']:view.pop('reviewed_record_codes', {}) for view in result['views']
                        if view['kind'] == 'language' and not view['neutral']}
        missing = []
        for heading, titles in reviewed_records.items():
            observed = observations.get(heading)
            for title, (code, page, revision) in titles.items():
                record = dict(heading=heading, title=title, code=code, page_id=page, revision_id=revision)
                if observed is None:
                    missing.append(dict(record, reason='missing-heading'))
                elif title not in observed:
                    missing.append(dict(record, reason='missing-title'))
                elif observed[title] != code:
                    missing.append(dict(record, reason='language-code', observed_code=observed[title]))
        expected = sum(map(len, reviewed_records.values()))
        result['reviewed_language_records'] = dict(expected=expected, matched=expected-len(missing), missing=missing)
        unexpected_count = 0
        if sole_owners:
            sample = []
            for heading, titles in observations.items():
                for title, observed_code in titles.items():
                    owner = sole_owners.get(title)
                    if owner is None or heading == owner:
                        continue
                    unexpected_count += 1
                    if len(sample) < 16:
                        sample.append(dict(title=title, expected_heading=owner, observed_heading=heading, observed_code=observed_code))
            result['reviewed_language_records'].update(unexpected_owner_count=unexpected_count, unexpected_owner_examples=sample)
        if missing or unexpected_count:
            result['status'] = 'failed'
    if rows is not None:
        expected = sum(row['expanded_pages'] + row['fallback_pages'] for row in main_rows)
        if count_source_keys:
            if shared_keys is None:
                distinct = sum(view['matches'] for view in result['views'] if view['kind'] == 'language')
            elif checkpoint is None:
                distinct = len(shared_keys)
            else:
                distinct, = checkpoint.db.execute("SELECT count(*) FROM maps WHERE kind='main_source_keys'").fetchone()
        elif checkpoint is None:
            distinct = len({title for kind, owner, title in destinations if kind == 'language'})
        else:
            distinct, = checkpoint.db.execute(
                "SELECT count(DISTINCT json_extract(key,'$[2]') COLLATE BINARY) FROM maps "
                "WHERE kind='destinations' AND json_extract(key,'$[0]')='language'"
            ).fetchone()
        if not count_source_keys:
            expected -= sum(row['alias_pages'] for row in main_rows)
        result['main_title_counts'] = dict(expected_distinct=expected, observed_distinct=distinct)
        if count_source_keys:
            result['main_title_counts']['basis'] = 'source_keys_including_aliases'
        result['main_title_count_mismatch'] = distinct != expected
        if result['main_title_count_mismatch']:
            result['status'] = 'failed'
        result['fixed_source_count_mismatches'] = [
            dict(kind=view['kind'], expected=view['expected_source_keys'], observed=view['matches'])
            for view in result['views']
            if 'expected_source_keys' in view and view['matches'] != view['expected_source_keys']
        ]
        if result['fixed_source_count_mismatches']:
            result['status'] = 'failed'
        if rows and 'alias_pages' in rows[0]:
            result['alias_count_mismatches'] = alias_count_mismatches(rows, result['views'])
            if result['alias_count_mismatches']:
                result['status'] = 'failed'
    # A checkpoint records hash fields at every page boundary; an optional
    # field (e.g. the first alias on page two) may be inserted after them.
    # Keep identical evidence byte-identical regardless of interruptions.
    for i, view in enumerate(result['views']):
        result['views'][i] = dict(sorted(view.items()))
    return result


def cli_query(binary, root, *parts):
    argv = [str(binary.resolve()), parts[0], '--root', str(root),
            '--format', 'json', *parts[1:]]
    try:
        payload = subprocess.check_output(argv, timeout=60)
    except subprocess.CalledProcessError as error:
        # main.zig225 returns 1 for a genuine empty search. No other command or
        # nonempty/error response is accepted; scan still checks owner/offset.
        if error.returncode != 1 or parts[0] != 'search':
            raise
        value = json.loads(error.output)
        require(isinstance(value, dict) and value.get('operation') == 'search' and
                value.get('query') == '' and value.get('total_matches') == 0 and
                value.get('record_count') == 0 and value.get('offset') == 0 and
                value.get('matches') == [] and value.get('has_more') is False,
                'nonempty or malformed rc1 search response')
        return value
    return json.loads(payload)


def prepare_index_directories(root):
    # Ordinary Store writes indexes only beneath these two existing source
    # directories. Create their empty cache directories before binding source
    # directory timestamps; this does not read or warm any dictionary index.
    for parent in (Path(root), Path(root) / 'languages'):
        if not parent.is_dir():
            continue
        cache = parent / '.dict-cache'
        try:
            cache.mkdir()
        except FileExistsError:
            require(cache.is_dir() and not cache.is_symlink(), 'invalid derived index directory')
        except PermissionError:
            # Ordinary read-only Store also continues without saving a cache.
            # A later permission/member change is still caught by the snapshot.
            pass


class DisposableIndexes:
    """Own only cache directories created for this explicitly disposable audit."""

    @staticmethod
    def identity(value):
        return (value.st_dev, value.st_ino, value.st_mode, value.st_nlink,
                value.st_uid, value.st_gid, value.st_size,
                value.st_mtime_ns, value.st_ctime_ns)

    def __init__(self, root, resources):
        root = Path(root).absolute()
        state = root.lstat()
        require(root.resolve(strict=True) == root and stat.S_ISDIR(state.st_mode)
                and state.st_uid == os.geteuid() and not state.st_mode & 0o077,
                'disposable audit requires an owned private real stage directory')
        self.caches = []
        for parent in (root, root / 'languages'):
            try:
                state = parent.lstat()
            except FileNotFoundError:
                continue
            require(stat.S_ISDIR(state.st_mode) and state.st_uid == os.geteuid(),
                    'disposable audit has a foreign or redirected source directory')
            path = parent / '.dict-cache'
            try:
                path.mkdir(mode=0o700)
            except FileExistsError:
                # Existing directories, including indexes generated by a prior
                # interrupted audit, never enter this run's retirement set.
                require(path.is_dir() and not path.is_symlink(), 'invalid derived index directory')
                continue
            fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            resources.callback(os.close, fd)
            state = os.fstat(fd)
            require(self.identity(path.lstat()) == self.identity(state)
                    and state.st_uid == os.geteuid() and not state.st_mode & 0o077,
                    'new derived cache directory changed')
            self.caches.append((path, fd, self.identity(state)[:6]))

    def discard(self, snapshot):
        expected = {str(path.parent): set() for path, _, _ in self.caches}
        for path, resolved, lexical, _target, *rest in snapshot[0]:
            source = Path(path)
            if (str(source.parent) in expected and path == resolved and stat.S_ISREG(lexical[2])
                    and source.name.endswith(('.wikblb', '.wikblb.xz'))):
                expected[str(source.parent)].add(source.name + '.idx')

        def directory_unchanged(path, fd, identity):
            require(self.identity(path.lstat())[:6] == identity
                    and self.identity(os.fstat(fd))[:6] == identity,
                    'owned derived cache directory replaced')

        def open_index(fd, name):
            child = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
            try:
                value = os.fstat(child)
                require(stat.S_ISREG(value.st_mode) and value.st_uid == os.geteuid()
                        and value.st_nlink == 1 and value.st_size >= 96
                        and os.read(child, 8) == b'DIXIDX04', 'unexpected derived index file')
                require(self.identity(value) == self.identity(os.fstat(child))
                        == self.identity(os.stat(name, dir_fd=fd, follow_symlinks=False)),
                        'derived index changed during cleanup')
                return value
            finally:
                os.close(child)

        # Validate the complete owned set before unlinking anything. Unknown
        # entries and partially written indexes remain available for diagnosis.
        selected = []
        for path, fd, identity in self.caches:
            directory_unchanged(path, fd, identity)
            names = sorted(os.listdir(fd))
            require(set(names) <= expected[str(path.parent)], 'unexpected derived cache member')
            for name in names:
                selected.append((path, fd, identity, name, open_index(fd, name)))
        removed = dict(files=0, bytes=0, allocated_bytes=0)
        for path, fd, identity, name, before in selected:
            directory_unchanged(path, fd, identity)
            require(self.identity(open_index(fd, name)) == self.identity(before),
                    'derived index replaced before cleanup')
            os.unlink(name, dir_fd=fd)
            removed['files'] += 1
            removed['bytes'] += before.st_size
            removed['allocated_bytes'] += before.st_blocks * 512
        for path, fd, identity in self.caches:
            directory_unchanged(path, fd, identity)
            os.fsync(fd)
        # Keep the empty directories: their identities are part of the source
        # snapshot and of a completed checkpoint's resume binding.
        return removed


def dictionary_snapshot(root, *, publication=False):
    root = str(Path(root).absolute())
    rows, seen = [], set()
    ancestor_identities = {}

    def state(path, follow):
        value = os.stat(path) if follow else os.lstat(path)
        return (value.st_dev, value.st_ino, value.st_mode, value.st_uid,
                value.st_gid, value.st_nlink, value.st_size,
                value.st_mtime_ns, value.st_ctime_ns)

    def remember_ancestors(parent):
        # Fresh identities are still bound once per snapshot. Strings avoid
        # reconstructing/hashing the same Path parents for every source member.
        while parent not in ancestor_identities:
            ancestor_identities[parent] = state(parent, False)[:5]
            parent = os.path.dirname(parent)

    def visit(path, depth, resolved_parent=None, lexical_parent=None):
        require(depth <= 16, 'dictionary directory depth exceeded')
        lexical = state(path, False)
        is_link = stat.S_ISLNK(lexical[2])
        if publication and depth:
            require(not is_link, 'Linked publication path: ' + path)
        target = state(path, True) if is_link else lexical
        if resolved_parent is None or is_link:
            resolved = str(Path(path).resolve(strict=True))
        elif resolved_parent == lexical_parent:
            resolved = path
        else:
            resolved = os.path.join(resolved_parent, os.path.basename(path))
        remember_ancestors(lexical_parent if lexical_parent is not None else os.path.dirname(path))
        if resolved != path:
            remember_ancestors(os.path.dirname(resolved))
        row = (path, resolved, lexical, target)
        if stat.S_ISDIR(target[2]):
            identity = target[:2]
            require(identity not in seen, 'dictionary directory alias or cycle')
            seen.add(identity)
            names = sorted(name for name in os.listdir(path) if name != '.dict-cache')
            prefix = path if path.endswith(os.sep) else path + os.sep
            cache = prefix + '.dict-cache'
            try:
                cache_state = state(cache, False)
            except FileNotFoundError:
                cache_identity = None
            else:
                require(stat.S_ISDIR(cache_state[2]), 'derived cache directory changed type')
                cache_identity = cache_state[:5]
            rows.append((*row, names, cache_identity))
            for name in names:
                visit(prefix + name, depth + 1, resolved, path)
        else:
            require(stat.S_ISREG(target[2]), 'nonregular dictionary member')
            rows.append(row)
        if is_link:
            require(target == state(path, True), 'dictionary link target changed during snapshot')
        require(lexical == state(path, False), 'dictionary member changed during snapshot')
    visit(root, 0)
    for parent, identity in ancestor_identities.items():
        require(identity == state(parent, False)[:5], 'dictionary ancestor changed during snapshot')
    return rows, {Path(parent): identity for parent, identity in ancestor_identities.items()}


def process_birth(pid):
    # Popen owns exactly this child. A timeout may signal only that PID with
    # this still-current kernel birth, never a group or a reused PID.
    return int(Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[19])


def export_spool(storage, mode):
    if zstd is not None:
        return zstd.ZstdFile(storage, mode, level=1 if mode == 'wb' else None)
    return gzip.GzipFile(fileobj=storage, mode=mode, compresslevel=1, mtime=0)


def compress_exports(stream, storage):
    with stream, export_spool(storage, 'wb') as compressed:
        # An empty successful child must still produce a readable empty frame.
        compressed.write(b'')
        shutil.copyfileobj(stream, compressed, length=128 * 1024)


def wait_export_child(process, timeout):
    """Wait for the owned child without timed waitpid sleep polling when possible."""
    pidfd_open = getattr(os, 'pidfd_open', None)
    if pidfd_open is None or not hasattr(select, 'poll'):
        return process.wait(timeout=timeout)
    try:
        fd = pidfd_open(process.pid)
    except OSError:
        return process.wait(timeout=timeout)
    try:
        poller = select.poll()
        poller.register(fd, select.POLLIN)
        events = poller.poll(math.ceil(timeout * 1000))
        if not events:
            code = process.poll()
            if code is None:
                raise subprocess.TimeoutExpired(process.args, timeout)
            return code
        if not events[0][1] & (select.POLLIN | select.POLLHUP):
            raise OSError('Export child pidfd did not report exit')
        return process.wait()
    finally:
        os.close(fd)


def stop_export_child(process, birth):
    try:
        if process.poll() is None and birth is not None:
            require(process_birth(process.pid) == birth, 'export child identity changed')
            process.kill()
    finally:
        process.wait()


@contextmanager
def checked_export_stream(argv):
    # The CLI can emit megabytes of repeated JSON per title. Retain the whole
    # batch until the child succeeds, spilling only compressed bytes to disk.
    with tempfile.SpooledTemporaryFile(max_size=2 * 1024 * 1024) as storage:
        read_fd, write_fd = os.pipe()
        with os.fdopen(read_fd, 'rb') as stream, os.fdopen(write_fd, 'wb', buffering=0) as writer:
            with ThreadPoolExecutor(max_workers=1) as pool:
                copied = pool.submit(compress_exports, stream, storage)
                try:
                    process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=writer)
                finally:
                    writer.close()
                birth = None
                try:
                    birth = process_birth(process.pid)
                    code = wait_export_child(process, 60)
                except BaseException:
                    stop_export_child(process, birth)
                    raise
                copied.result()
                require(code == 0, f'export batch failed with status {code}')
        storage.seek(0)
        with export_spool(storage, 'rb') as decoded:
            yield decoded


def exchange_export_batch(process, titles, hints, storage, alias_references=False, browse_offset=None):
    if browse_offset is not None:
        process.stdin.write(struct.pack('<BQ', 0, browse_offset))
    else:
        mode = 0 if hints is None else 2 if alias_references else 1
        process.stdin.write(bytes((len(titles), mode)))
        if hints is not None:
            process.stdin.write(''.join(hints).encode('ascii'))
        for title in titles:
            encoded = title.encode('utf-8')
            process.stdin.write(struct.pack('<I', len(encoded)))
            process.stdin.write(encoded)
    process.stdin.flush()
    at_line_start = True
    # Most small views fit in memory. Keep the original bytes until the frame
    # grows large enough to justify a compression round trip.
    prefix = io.BytesIO()
    compressed = None
    with ExitStack() as resources:
        while part := process.stdout.readline(128 * 1024):
            if at_line_start and part == b'\n':
                break
            at_line_start = part.endswith(b'\n')
            if compressed is None:
                if prefix.tell() + len(part) <= 256 * 1024:
                    prefix.write(part)
                    continue
                compressed = resources.enter_context(export_spool(storage, 'wb'))
                compressed.write(prefix.getbuffer())
                prefix.close()
            compressed.write(part)
        else:
            return None  # EOF before the native end-of-batch marker.
    if compressed is None:
        prefix.seek(0)
        return prefix
    storage.seek(0)
    return export_spool(storage, 'rb')


@contextmanager
def checked_export_session(argv, *, alias_references=False):
    """One native Store for the current selection, one transaction per request."""
    with ThreadPoolExecutor(max_workers=1) as pool:
        process = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        with process.stdin, process.stdout:
            birth = None
            stopped = False

            @contextmanager
            def batch(titles, hints, *, browse_offset=None):
                nonlocal stopped
                with tempfile.SpooledTemporaryFile(max_size=2 * 1024 * 1024) as storage:
                    deadline = time.monotonic() + 60
                    try:
                        exchange = pool.submit(exchange_export_batch, process, titles, hints, storage, alias_references, browse_offset)
                        decoded = exchange.result(timeout=60)
                        if decoded is None:
                            code = wait_export_child(process, max(0, deadline - time.monotonic()))
                            require(code == 0, f'export batch failed with status {code}')
                            raise ScanError('export session ended without completing the batch')
                    except BaseException as error:
                        stopped = True
                        try:
                            stop_export_child(process, birth)
                        finally:
                            # Release storage only after the transfer has joined.
                            pool.shutdown(wait=True)
                        if isinstance(error, (TimeoutError, subprocess.TimeoutExpired)):
                            raise subprocess.TimeoutExpired(argv, 60) from error
                        raise
                    with decoded:
                        yield decoded

            try:
                birth = process_birth(process.pid)
                yield batch
                process.stdin.close()
                code = wait_export_child(process, 60)
                require(code == 0, f'export session failed with status {code}')
            except BaseException:
                if not stopped:
                    if birth is None:
                        # No request has been sent. EOF lets an unproved child
                        # terminate without a signal, even if birth lookup failed.
                        process.stdin.close()
                        process.stdout.close()
                    stop_export_child(process, birth)
                raise


def batch_exports(binary, root, selection, matches, batch_size, unchanged, reference_hints=None, session=None):
    require(1 <= batch_size <= 64, 'invalid export batch size')
    offset = 0
    while offset < len(matches):
        titles, total = [], 0
        for match in matches[offset:offset + batch_size]:
            title = match['title']
            require(isinstance(title, str) and title, 'invalid batch query title')
            size = len(title.encode('utf-8'))
            if size > 65536:
                break
            if total + size > 65536:
                break
            titles.append(title)
            total += size
        if not titles:
            # Preserve the ordinary CLI's argument domain beyond the bounded
            # batch interface; no title is skipped or truncated.
            title = matches[offset]['title']
            unchanged()
            value = cli_query(binary, root, 'export', *selection, '--case-sensitive', '--', title)
            unchanged()
            yield value
            value = None
            offset += 1
            continue
        unchanged()
        hints = [reference_hints.get(title, '0' * 64) for title in titles] if reference_hints is not None else None
        if session is None:
            argv = [str(binary.resolve()), 'export', '--root', str(root),
                    '--format', 'json', *selection, '--batch', '--case-sensitive']
            if hints is not None:
                argv.extend(['--audit-reference-hints', ''.join(hints)])
            stream = checked_export_stream([*argv, '--', *titles])
        else:
            stream = session(titles, hints)
        with stream as spool:
            unchanged()
            for index, title in enumerate(titles):
                line = spool.readline()
                require(bool(line) and line.endswith(b'\n'), 'incomplete export batch')
                value = json.loads(line)
                line = None
                reference = None
                if hints is not None:
                    require(isinstance(value, dict) and set(value) == {'response', 'reference', 'reused'},
                            'invalid audit reference envelope')
                    value, reference, reused = value['response'], value['reference'], value['reused']
                    require(isinstance(value, dict) and (reference is None or isinstance(reference, str) and
                            re.fullmatch('[0-9a-f]{64}', reference) is not None), 'invalid audit reference')
                    if reused is not None:
                        require(isinstance(reused, dict) and set(reused) == {'kind', 'title', 'redirect'} and
                                reference == hints[index] and reference == reference_hints.get(title),
                                'unsolicited audit reference')
                    value.update(audit_reference=reference, audit_reused=reused)
                require(isinstance(value, dict) and value.get('schema') == 'dict.results.v1' and
                        value.get('operation') == 'lookup' and value.get('query') == title and
                        value.get('match_mode') == 'exact-utf8', 'batch response/query mismatch')
                yield value
                if reference is not None:
                    reference_hints[title] = reference
                value = None
            require(spool.read(1) == b'', 'unexpected extra batch response')
        offset += len(titles)


def nested_json(value):
    return json.dumps(value, ensure_ascii=False, indent=2).replace('\n', '\n  ')


def row_body(rows):
    return nested_json(rows).removeprefix('[').removesuffix('\n  ]')


class ReportRows:
    """Keep small results in memory and spool large diagnostic arrays as formatted JSON."""

    def __init__(self, resources):
        self.resources = resources
        self.pending = []
        self.count = 0
        self.storage = None
        self.writer = None

    def __len__(self):
        return self.count

    def append(self, row):
        if len(self.pending) == 128:
            self.flush()
        self.pending.append(row)
        self.count += 1

    def flush(self):
        if self.writer is None:
            self.storage = self.resources.enter_context(tempfile.SpooledTemporaryFile(max_size=2 * 1024 * 1024))
            self.writer = self.resources.enter_context(export_spool(self.storage, 'wb'))
        else:
            self.writer.write(b',')
        self.writer.write(row_body(self.pending).encode('utf-8'))
        self.pending.clear()

    def chunks(self):
        if self.writer is None:
            yield nested_json(self.pending)
            return
        if self.pending:
            self.flush()
        self.writer.close()
        self.storage.seek(0)
        yield '['
        with io.TextIOWrapper(export_spool(self.storage, 'rb'), encoding='utf-8', newline='') as stream:
            while chunk := stream.read(128 * 1024):
                yield chunk
        yield '\n  ]'


def report_chunks(result):
    """Use the standard JSON encoder on bounded slices of the large top-level arrays."""

    if not result:
        yield '{}\n'
        return
    yield '{\n'
    for index, (key, value) in enumerate(result.items()):
        if index:
            yield ',\n'
        yield '  ' + json.dumps(key, ensure_ascii=False) + ': '
        if isinstance(value, ReportRows):
            yield from value.chunks()
        elif isinstance(value, CheckpointRows):
            yield from value.chunks(nested_json, row_body)
        elif isinstance(value, list) and len(value) > 128:
            yield '['
            for offset in range(0, len(value), 128):
                if offset:
                    yield ','
                yield row_body(value[offset:offset + 128])
            yield '\n  ]'
        else:
            yield nested_json(value)
    yield '\n}\n'


def _write_report_contents(path, result):
    with ExitStack() as resources:
        stream = resources.enter_context(path.open('wb'))
        if path.suffix == '.gz':
            stream = resources.enter_context(gzip.GzipFile(filename='', fileobj=stream, mode='wb',
                                                         compresslevel=1, mtime=0))
        for part in report_chunks(result):
            stream.write(part.encode('utf-8'))


def write_report(path, result, *, require_regular=False):
    """Publish a complete report while keeping the last one readable on write failure."""
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        existing_mode = path.stat().st_mode
    except FileNotFoundError:
        existing_mode = None
    if existing_mode is not None and not stat.S_ISREG(existing_mode):
        # A caller can also stream a report to a pipe or device.
        require(not require_regular, 'checkpoint and index cleanup require a regular report file')
        _write_report_contents(path, result)
        return
    destination = path.resolve()
    with tempfile.TemporaryDirectory(prefix='.audit-report-', dir=destination.parent) as directory:
        # The requested name selects gzip even when it points to a differently named file.
        pending = Path(directory) / path.name
        _write_report_contents(pending, result)
        with pending.open('rb') as stream:
            if existing_mode is not None:
                os.fchmod(stream.fileno(), existing_mode & 0o777)
            os.fsync(stream.fileno())
        os.replace(pending, destination)
    fd = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def file_sha256(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def verify_publication_members(root, snapshot, members):
    require(isinstance(members, dict), 'Invalid publication inventory')
    expected_paths = set(members) | {'complete.json'}
    actual_paths = {Path(row[0]).relative_to(root.absolute()).as_posix()
                    for row in snapshot[0] if stat.S_ISREG(row[3][2])}
    require(actual_paths == expected_paths, 'publication membership differs')
    for name, expected in members.items():
        member = root / name
        require(not Path(name).is_absolute() and '..' not in Path(name).parts and member.is_file() and
                isinstance(expected, dict) and natural(expected.get('size')) and
                member.stat().st_size == expected['size'] and file_sha256(member) == expected.get('sha256'),
                'publication member differs: ' + name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    installed_reader = Path('zig-out/bin/wikidict')
    parser.add_argument('--binary', type=Path, default=installed_reader)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True, help='JSON report path. A .gz suffix writes gzip-compressed JSON.')
    parser.add_argument('--publication-sha256', help='Require this complete.json digest and verify all published members before scanning.')
    parser.add_argument('--producer-page-index', type=Path,
                        help='Read the existing page index in place and reconcile its sealed bytes, namespace counts and declared fallback page titles; with --definition-dump, match every page ID and namespace exactly (requires --publication-sha256).')
    parser.add_argument('--source-page-sql', type=Path,
                        help='Compare every dated page SQL row to the sealed producer index; requires --producer-page-index and --source-inventory-sha256.')
    parser.add_argument('--source-redirect-sql', type=Path,
                        help='Compare Reader alias origins, destinations and section fragments to the dated redirect SQL and producer index in every view.')
    parser.add_argument('--namespace-registry', type=Path,
                        help='Compare literal producer namespace prefixes against the registry pinned by namespace coverage; requires --source-page-sql.')
    parser.add_argument('--source-inventory-sha256', help='Match the discovery digest for this edition against the published build inputs.')
    parser.add_argument('--summary-json', action='store_true', help='Print counts and status as JSON after writing the full report.')
    parser.add_argument('--qt-layout-test', type=Path,
                        help='Send each distinct decoded destination to the opt-in MainWindow Qt Test layout probe')
    parser.add_argument('--definition-dump', type=Path, action='append',
                        help='Compare simple numbered definitions to the selected original XML. Supply every .xml.bz2 part.')
    parser.add_argument('--definition-registry', type=Path,
                        help='Match literal localized headings by code using the selected build’s language-registry.tsv.')
    parser.add_argument('--batch-size', type=int, choices=range(1, 65),
                        help='Exact exports per Reader process (default: 32 with the installed wikidict, 1 with another binary)')
    parser.add_argument('--audit-reference-hints', action='store_true',
                        help='Reuse confirmed fixed-feature redirect bodies with a compatible Reader')
    parser.add_argument('--audit-export-session', action='store_true',
                        help='Reuse the Store across batches on an unchanged view with a compatible Reader')
    parser.add_argument('--audit-browse-session', action='store_true',
                        help='Read empty-query search pages from the same native export session')
    parser.add_argument('--audit-alias-references', action='store_true',
                        help='Reuse validated redirect bodies when the target is absent in the selected language')
    parser.add_argument('--catalog-page-size', type=int, metavar='N',
                        help='Read N language indexes per native catalog request (1–1000)')
    parser.add_argument('--checkpoint', type=Path,
                        help='Resume or create an audit checkpoint for this exact publication and Reader')
    parser.add_argument('--discard-new-indexes', action='store_true',
                        help='Exclusively own a private disposable stage: discard only indexes in cache directories created by this run, after a complete durable report; preserve existing caches and interrupted audits')
    args = parser.parse_args()
    if args.audit_browse_session and not args.audit_export_session:
        parser.error('--audit-browse-session requires --audit-export-session')
    if args.audit_alias_references and not (args.audit_reference_hints and args.audit_export_session):
        parser.error('--audit-alias-references requires --audit-reference-hints and --audit-export-session')
    if args.catalog_page_size is not None and not 1 <= args.catalog_page_size <= 1000:
        parser.error('--catalog-page-size must be between 1 and 1000')
    if args.definition_registry and not args.definition_dump:
        parser.error('--definition-registry requires --definition-dump')
    if args.batch_size is None:
        args.batch_size = 32 if args.binary.resolve() == installed_reader.resolve() else 1
    if args.audit_reference_hints and args.batch_size == 1:
        parser.error('--audit-reference-hints requires batch export')
    if args.audit_export_session and args.batch_size == 1:
        parser.error('--audit-export-session requires batch export')
    if args.publication_sha256 is not None and not re.fullmatch('[0-9a-f]{64}', args.publication_sha256):
        parser.error('--publication-sha256 requires a lowercase SHA-256 digest')
    if args.source_inventory_sha256 is not None and not re.fullmatch('[0-9a-f]{64}', args.source_inventory_sha256):
        parser.error('--source-inventory-sha256 requires a lowercase SHA-256 digest')
    if args.source_redirect_sql and not args.namespace_registry:
        parser.error('--source-redirect-sql requires --namespace-registry and --source-page-sql')
    if args.namespace_registry and not args.source_page_sql:
        parser.error('--namespace-registry requires --source-page-sql')
    if args.source_page_sql and not (args.producer_page_index and args.source_inventory_sha256):
        parser.error('--source-page-sql requires --producer-page-index and --source-inventory-sha256')
    if args.producer_page_index and not args.publication_sha256:
        parser.error('--producer-page-index requires --publication-sha256')
    if args.checkpoint or args.discard_new_indexes or args.publication_sha256 or args.source_inventory_sha256:
        stage = args.root.resolve()
        checkpoint_path = args.checkpoint.resolve() if args.checkpoint else None
        report_path = args.report.resolve()
        inputs = [args.binary, *(args.definition_dump or []), *([args.definition_registry] if args.definition_registry else [])]
        if args.producer_page_index:
            inputs.append(args.producer_page_index)
        if args.source_page_sql:
            inputs.append(args.source_page_sql)
        if args.namespace_registry:
            inputs.append(args.namespace_registry)
        if args.source_redirect_sql:
            inputs.append(args.source_redirect_sql)
        reserved = ({checkpoint_path, *(Path(str(checkpoint_path) + suffix) for suffix in ('-journal', '-wal', '-shm'))}
                    if checkpoint_path is not None else set())
        if ((checkpoint_path is not None and checkpoint_path.is_relative_to(stage)) or report_path.is_relative_to(stage)
                or report_path in reserved or {path.resolve() for path in inputs} & (reserved | {report_path})):
            parser.error('checkpoint or report overlaps an audit input or each other')

    with ExitStack() as report_files:
        return run_audit(args, report_files)


def run_audit(args, report_files):
    def query(*parts):
        return cli_query(args.binary, args.root, *parts)

    partition_reviews = ()
    attempted_xml_revision = None
    bound_publication = bool(args.publication_sha256 or args.source_inventory_sha256)
    try:
        qt_test = getattr(args, 'qt_layout_test', None)
        browse_page = None
        exports = None
        checkpoint = None
        disposable = None
        dispositions = None
        fallback_titles = None
        source_review = None
        reviewed_xml = None
        interlanguage_proof = direct_title_proof = direct_title_spec = None
        producer_index = producer_ids = validated_coverage = None
        index_path = getattr(args, 'producer_page_index', None)
        sql_path = getattr(args, 'source_page_sql', None)
        registry_path = getattr(args, 'namespace_registry', None)
        redirect_path = getattr(args, 'source_redirect_sql', None)
        source_redirects = None
        verify_publication = bool(args.checkpoint or bound_publication)
        if verify_publication:
            require('.incomplete' not in os.listdir(args.root), 'Unfinished publication')
            require(not (args.root / 'languages').is_symlink(), 'Linked publication path: languages')
        if args.discard_new_indexes:
            disposable = DisposableIndexes(args.root, report_files)
        guarded = args.batch_size > 1 or args.definition_dump or verify_publication or qt_test or disposable is not None
        if guarded:
            prepare_index_directories(args.root)
            before = dictionary_snapshot(args.root, publication=verify_publication)
            if verify_publication:
                manifest_bytes = (args.root / 'complete.json').read_bytes()
                manifest_digest = hashlib.sha256(manifest_bytes).hexdigest()
                require(args.publication_sha256 is None or manifest_digest == args.publication_sha256,
                        'Selected publication manifest differs')
                publication = json.loads(manifest_bytes)
                del manifest_bytes
                if args.source_inventory_sha256:
                    source_review = edition_publication.verify_source_inventory(publication, args.source_inventory_sha256, root=args.root)
                    reviewed_xml = edition_publication.reviewed_xml_member(publication)
                edition_publication.validate_publication_inventory(
                    args.root, publication, require_count=bound_publication)
                interlanguage_proof = dated_interlanguage_body_actions(publication)
                census = reviewed_xml if reviewed_xml is not None else edition_publication.reviewed_xml_member(publication)
                partition_reviews = tuple(plan for load in (
                    ik_source_partitions.load, source_partition_review.load_inuktitut, source_partition_review.load_betawi, source_partition_review.load_zhuang,
                    source_partition_review.load_betawi_tables, iu_translation_tables.load) if (plan := load(publication, census)) is not None)
                partition_reviews += manx_source_partitions.load(publication, census)
                direct_title_spec = (census or {}).get('required_direct_titles')
                direct_title_proof = dated_direct_titles(census)
                coverage = edition_publication.verify_whole_page_coverage(args.root, publication)
                if (index_path is not None or args.definition_dump) and 'fallback_report' in publication:
                    fallback_titles = {}
                dispositions, namespace_report = edition_publication.read_namespace_dispositions(
                    args.root, publication, source_review=source_review, xml_titles=fallback_titles)
                if index_path is not None:
                    pending = fallback_titles
                    if args.definition_dump or sql_path:
                        registry = None
                        if registry_path is not None:
                            from build_wiktionaries import read_pinned_namespace_routes
                            require(namespace_report and namespace_report.get('registry_sha256'),
                                    'No selected namespace registry in publication coverage')
                            registry_before = file_binding(registry_path)
                            registry = read_pinned_namespace_routes(registry_path, namespace_report['registry_sha256'],
                                                                    publication['edition'], publication['date'])
                            for route in namespace_report['namespaces']:
                                require(registry.routes.get(route['id']) == (route['name'], route['kind']),
                                        f"Published namespace {route['id']} routing differs from selected registry")
                        producer_ids = page_index_audit.PageIdMembership(retain_xml=bool(args.definition_dump),
                            track_sql_titles=sql_path is not None, namespace_registry=registry, track_redirect_targets=redirect_path is not None,
                            track_route_pages=redirect_path is not None)
                        if pending and args.definition_dump:
                            # The XML must witness each title independently of the index.
                            pending = {ns: titles.copy() for ns, titles in pending.items()}
                    validated_coverage = scan_coverage(args.root)
                    exclusions = validated_coverage[1]
                    producer_index = page_index_audit.producer_census(
                        index_path, coverage, page_ids=producer_ids, fallback_titles=pending, reviewed_exclusions=exclusions,
                        reviewed_xml=reviewed_xml)
                    if sql_path is not None:
                        sql_before = file_binding(sql_path)
                        if redirect_path is not None:
                            from verify_source_index import RedirectDestinations, verify_source_redirect_sql
                            redirect_before = file_binding(redirect_path)
                            source_redirects = SourceRedirects(registry, RedirectDestinations())
                            producer_index['source_redirect_sql'] = verify_source_redirect_sql(
                                redirect_path, publication['edition'], publication['date'], publication['build_inputs']['files'],
                                producer_ids, observe_route=source_redirects.observe)
                        producer_index['source_page_sql'] = page_index_audit.verify_source_page_sql(
                            sql_path, publication['edition'], publication['date'], publication['build_inputs']['files'], producer_ids,
                            observe_page=source_redirects.destinations.page if source_redirects is not None else None)
                        if not args.definition_dump:
                            producer_ids = None
                    if exclusions:
                        producer_index['reviewed_exclusions'] = dict(pages=len(exclusions),
                            review_sha256=publication['publication_files'][nonlexical.NAME]['sha256'])
                    if namespace_report is not None:
                        edition_publication.verify_reviewed_namespaces(namespace_report, producer_index, 'sealed producer page index')
                    if source_review is not None:
                        for key in ('namespace_rows', 'redirect_rows', 'rows_without_source'):
                            require(key not in source_review or producer_index[key] == source_review[key],
                                    f'Producer {key} differs from reviewed source index')
                    if reviewed_xml is not None:
                        for key in ('namespace_rows', 'redirect_rows'):
                            require(producer_index[key] == reviewed_xml[key], f'Producer {key} differs from reviewed XML')
                        edition_publication.verify_main_source_availability(reviewed_xml, producer_index['rows_without_source'].get('0', 0))
                    if pending is not None:
                        producer_index['fallback_pages'] = dict(pages=publication['fallback_pages'],
                            report_sha256=publication['publication_files'][publication['fallback_report']]['sha256'])
                    del pending
                del namespace_report
                require_reader_member_paths(publication['publication_files'])
            binary_before = dictionary_snapshot(args.binary)
            def unchanged():
                require(dictionary_snapshot(args.root, publication=verify_publication) == before, 'dictionary source changed during audit')
                require(dictionary_snapshot(args.binary) == binary_before, 'CLI binary changed during audit')
                if sql_path is not None:
                    require(file_binding(sql_path) == sql_before, 'Page SQL changed during audit')
                if redirect_path is not None:
                    require(file_binding(redirect_path) == redirect_before, 'Redirect SQL changed during audit')
                if registry_path is not None:
                    require(file_binding(registry_path) == registry_before, 'Namespace registry changed during audit')
            if args.checkpoint:
                import audit_checkpoint
                import source_definition_audit
                import raw_export_extents
                tooling = [Path(__file__), Path(audit_checkpoint.__file__), Path(source_definition_audit.__file__),
                           Path(nonlexical.__file__), Path(edition_publication.__file__), Path(raw_export_extents.__file__),
                           Path(missing_snapshot.__file__)]
                if interlanguage_proof is not None:
                    tooling.append(ZA_INTERLANGUAGE_PROOF)
                if args.definition_dump and source_definition_audit.chr_body_image_member(publication):
                    tooling.append(source_definition_audit.CHR_BODY_IMAGE_ORACLE)
                if direct_title_spec:
                    tooling.append(Path(__file__).with_name('testdata') / direct_title_spec['file'])
                if args.source_inventory_sha256 or args.definition_dump or interlanguage_proof or direct_title_proof:
                    tooling.append(edition_publication.REVIEWED_SOURCE_PAGE_COUNTS)
                if partition_reviews:
                    tooling.extend([Path(source_partition_review.__file__), Path(ik_source_partitions.__file__), Path(manx_source_partitions.__file__)])
                    tooling.extend(plan.proof_path for plan in partition_reviews)
                    tooling.extend(sorted({path for plan in partition_reviews for path in getattr(plan, 'additional_inputs', ())}))
                    if edition_publication.REVIEWED_SOURCE_PAGE_COUNTS not in tooling:
                        tooling.append(edition_publication.REVIEWED_SOURCE_PAGE_COUNTS)
                if index_path is not None or args.definition_dump:
                    tooling.append(Path(page_index_audit.__file__))
                if sql_path is not None:
                    import category_tree_snapshot
                    tooling.append(Path(category_tree_snapshot.__file__))
                if registry_path is not None:
                    import build_wiktionaries
                    tooling.append(Path(build_wiktionaries.__file__))
                    if redirect_path is not None:
                        import prepare_page_redirects
                        tooling.append(Path(prepare_page_redirects.__file__))
                    if args.definition_dump or redirect_path is not None:
                        import verify_source_index
                        tooling.append(Path(verify_source_index.__file__))
                inputs = [*(args.definition_dump or []), *([args.definition_registry] if args.definition_registry else []), *tooling]
                if index_path is not None:
                    inputs.append(index_path)
                if sql_path is not None:
                    inputs.append(sql_path)
                if registry_path is not None:
                    inputs.append(registry_path)
                if redirect_path is not None:
                    inputs.append(redirect_path)
                file_inputs = [file_binding(path) for path in inputs]
                def checkpoint_guard():
                    unchanged()
                    require([file_binding(path) for path in inputs] == file_inputs, 'checkpoint input changed during audit')
                root = args.root.resolve(strict=True)
                path = args.checkpoint.absolute()
                require(not path.resolve().is_relative_to(root) and path.resolve() != args.report.resolve() and
                        all(str(path.resolve()) != row[1] for row in file_inputs) and path.resolve() != args.binary.resolve(),
                        'checkpoint overlaps an audit input or report')
                def serial_snapshot(value):
                    return [value[0], {str(key): stamp for key, stamp in value[1].items()}]
                binding = dict(version=1, dictionary=serial_snapshot(before), binary=serial_snapshot(binary_before),
                               inputs=file_inputs, manifest_sha256=manifest_digest, binary_sha256=file_sha256(args.binary),
                               tooling_sha256=[file_sha256(path) for path in tooling],
                               options=dict(batch_size=args.batch_size, reference_hints=args.audit_reference_hints,
                                            export_session=args.audit_export_session, alias_references=args.audit_alias_references,
                                            catalog_page_size=args.catalog_page_size))
                if args.source_inventory_sha256:
                    binding['options']['source_inventory_sha256'] = args.source_inventory_sha256
                if args.audit_browse_session:
                    binding['options']['browse_session'] = True
                if qt_test:
                    import qt_layout_audit
                    binding['options']['qt_layout'] = [str(qt_test.resolve()), file_sha256(qt_test),
                                                        file_sha256(qt_layout_audit.__file__)]
                checkpoint = AuditCheckpoint(report_files, path, json.loads(json.dumps(binding)))
                checkpoint.guard = checkpoint_guard
            if verify_publication and (checkpoint is None or not checkpoint.get('stage_verified')):
                verify_publication_members(args.root, before, publication['publication_files'])
                if checkpoint is None:
                    unchanged()
                else:
                    checkpoint_guard()
                    checkpoint.put('stage_verified', True)
                    checkpoint.db.commit()
            if args.batch_size > 1:
                hints = ({} if checkpoint is None else checkpoint.mapping('hints')) if args.audit_reference_hints else None
                selected, exchange = None, None
                def select_session(selection):
                    nonlocal selected, exchange
                    if selection != selected:
                        sessions.close()
                        unchanged()
                        argv = [str(args.binary.resolve()), 'export', '--root', str(args.root),
                                '--format', 'json', *selection, '--batch-session', '--case-sensitive']
                        exchange = sessions.enter_context(checked_export_session(argv, alias_references=args.audit_alias_references))
                        selected = selection
                    return exchange

                if args.audit_browse_session:
                    def browse_page(selection, offset):
                        unchanged()
                        with select_session(selection)([], None, browse_offset=offset) as body:
                            page = json.load(body)
                        unchanged()
                        return page

                def exports(selection, matches):
                    def send(titles, batch_hints):
                        return select_session(selection)(titles, batch_hints)
                    return batch_exports(args.binary, args.root, selection, matches, args.batch_size,
                                         unchanged, hints, send if args.audit_export_session else None)
        with ExitStack() as resources:
            sessions = resources.enter_context(ExitStack())
            inspect_layout = None
            if qt_test:
                from qt_layout_audit import layout_session
                inspect_layout, layout_profile = resources.enter_context(layout_session(qt_test))
                if checkpoint is not None:
                    previous = checkpoint.get('qt_runtime')
                    require(previous is None or previous == layout_profile, 'checkpoint Qt runtime changed')
                    checkpoint.put('qt_runtime', layout_profile)
            review = None
            xml_pages = None
            if validated_coverage is None:
                validated_coverage = scan_coverage(args.root)
            if args.definition_dump:
                from source_definition_audit import RevisionMetadataMismatch, SourceDefinitions
                exclusions = None
                if verify_publication and nonlexical.NAME in publication['publication_files']:
                    exclusions = validated_coverage[1]
                    require(exclusions, 'No authenticated namespace coverage for reviewed exclusions')
                track_main_redirects = bool(bound_publication and args.source_inventory_sha256 and 'input_pages' in publication)
                try:
                    review = SourceDefinitions('', args.root, args.definition_dump, args.definition_registry, checkpoint=checkpoint,
                                               fallback_titles=fallback_titles, reviewed_exclusions=exclusions, track_main_redirects=track_main_redirects,
                                               producer_page_ids=producer_ids, manifest=publication if verify_publication else None)
                except RevisionMetadataMismatch as error:
                    # The selected manifest and source inventory matched on
                    # entry. A failed XML read is NOT a completed native scan
                    # or authentication of the remaining compressed bytes.
                    if (args.source_inventory_sha256 and error.issue and
                            error.member in publication['build_inputs']['files']):
                        attempted_xml_revision = dict(selected_manifest_sha256=manifest_digest,
                            selected_inventory_sha256=args.source_inventory_sha256, member=error.member[2],
                            selected_member_sha1=error.member[4], **error.issue)
                    raise
                producer_ids = None  # A resumed XML audit no longer needs the membership bands.
                resources.callback(review.close)
                if verify_publication and 'input_pages' in publication:
                    xml_pages = sum(review.namespace_rows.values())
                    if producer_index is not None:
                        require(review.namespace_rows == producer_index['namespace_rows'],
                                'Producer namespace census differs from selected XML')
                        require(review.redirect_rows == producer_index['redirect_rows'],
                                'Producer redirect census differs from selected XML')
                        for ns,(stored,absent) in review.source_availability.items():
                            unavailable = producer_index['rows_without_source'].get(ns, 0)
                            require(absent <= unavailable <= review.namespace_rows[ns] - stored,
                                    f'Producer source availability differs from selected XML in namespace {ns}')
                    if source_review is not None and 'redirect_rows' in source_review:
                        require(review.redirect_rows == source_review['redirect_rows'], 'Selected XML redirect census differs from reviewed source index')
                    if reviewed_xml is not None:
                        require(review.namespace_rows == reviewed_xml['namespace_rows'] and review.redirect_rows == reviewed_xml['redirect_rows'],
                                'Selected XML namespace or redirect census differs from reviewed XML')
                        require(review.source_availability.get('0', (0,0))[0] >= reviewed_xml['verified_main_wikitext_pages'],
                                'Selected XML lost verified main wikitext bodies')
                    require(publication['input_pages'] == xml_pages,
                            f"Publication input pages differ from selected XML dumps: expected {xml_pages}, got {publication['input_pages']}")
                if checkpoint is not None:
                    checkpoint.review = review
            if checkpoint is None:
                row_factory = lambda: ReportRows(report_files)
            else:
                kinds = iter(('issues', 'annotations'))
                row_factory = lambda: checkpoint.rows(next(kinds), paged=True)
            sole_owners = {}
            main_sources = {} if source_review and 'language_cases' in source_review else None
            main_fragments = {}
            records = edition_publication.reviewed_language_records(source_review, sole_owners=sole_owners, main_fragments=main_fragments,
                                                                    main_sources=main_sources, include_source_cohort=True)
            result = scan(args.root, query, exports, observe_record=review.observe if review and (review.has_definitions or review.heading_pairs or review.chr_body_images) else None,
                          reviewed_records=records, sole_owners=sole_owners, validated_coverage=validated_coverage, main_sources=main_sources, main_fragments=main_fragments,
                          publication=verify_publication, source_redirects=source_redirects,
                          interlanguage_proof=interlanguage_proof, direct_title_proof=direct_title_proof,
                          partition_reviews=partition_reviews,
                          reviewed_main_redirects=reviewed_xml.get('main_redirect_targets') if reviewed_xml else None,
                          source_namespace_rows=review.namespace_rows if xml_pages is not None and dispositions is not None else None,
                          source_redirect_rows=review.redirect_rows if xml_pages is not None else None,
                          source_availability=review.source_availability if xml_pages is not None else None,
                          xml_redirect_target=review.main_redirect_target if review and review.track_main_redirects else None,
                          inspect_layout=inspect_layout,
                          audit_references=args.audit_reference_hints, row_factory=row_factory,
                          catalog_page_size=args.catalog_page_size, checkpoint=checkpoint, browse_page=browse_page,
                          checkpoint_guard=checkpoint.guard if checkpoint is not None else None,
                          audit_alias_references=args.audit_alias_references)
            if review is not None and review.xml_reviewed_exclusions is not None:
                result['source_xml_reviewed_exclusions'] = review.xml_reviewed_exclusions
            if review is not None and review.xml_fallback_pages is not None:
                result['source_xml_fallback_pages'] = review.xml_fallback_pages
            if xml_pages is not None:
                result['source_xml_page_coverage'] = dict(input_pages=xml_pages, namespaces_checked=dispositions is not None,
                                                         namespace_rows=review.namespace_rows, redirect_rows=review.redirect_rows,
                                                         distinct_page_id_rows=review.xml_distinct_page_id_rows,
                                                         source_availability=review.source_availability,
                                                         matched_main_text_sha1_rows=review.matched_main_text_sha1_rows,
                                                         matched_revision_sha1_rows=review.matched_revision_sha1_rows)
                if review.single_empty_xml is not None:
                    result['source_xml_page_coverage']['single_empty_xml'] = review.single_empty_xml
                if review.namespace_headers is not None:
                    result['source_xml_page_coverage']['namespace_headers'] = review.namespace_headers
                if review.xml_page_ids_index_sha256 is not None:
                    result['source_xml_page_coverage'].update(matched_page_ids_index_sha256=review.xml_page_ids_index_sha256,
                                                             matched_revision_id_rows=review.xml_indexed_revision_rows,
                                                             matched_revision_size_rows=review.xml_indexed_size_rows,
                                                             matched_revision_timestamp_rows=review.xml_indexed_timestamp_rows,
                                                             matched_revision_contributor_rows=review.xml_indexed_contributor_rows,
                                                             matched_content_model_rows=review.xml_indexed_model_rows,
                                                             matched_non_wikitext_availability_rows=review.xml_other_model_source_rows,
                                                             matched_redirect_edges=review.xml_redirect_edges,
                                                             ordinary_title_fingerprint_rows=xml_pages-review.xml_redirect_edges,
                                                             matched_source_availability_rows=review.xml_indexed_availability_rows)
            if qt_test:
                counts = [view['qt_layout'] for view in result['views'] if 'qt_layout' in view]
                result['qt_layout'] = dict(layout_profile, **{
                    key: sum(view[key] for view in counts) for key in ('records', 'failures', 'links', 'tables', 'reader_round_trip_ns')},
                    export_wait_ns=sum(view.get('qt_audit_export_ns', 0) for view in result['views']),
                    refusal_reasons={reason: sum(view['reasons'].get(reason, 0) for view in counts)
                                     for reason in sorted(set().union(*(view['reasons'] for view in counts)))},
                    tallest_table_rows=max((view['tallest_table_rows'] for view in counts), default=0))
                seal = args.root / 'complete.json'
                if seal.is_file():
                    with seal.open('rb') as stream:
                        result['qt_layout']['publication_manifest_sha256'] = hashlib.file_digest(stream, 'sha256').hexdigest()
                require(result['qt_layout']['records'] == result['records'], 'incomplete Qt layout coverage')
            if review is not None:
                definitions = review.report()
                result['source_definitions'] = definitions
                nouns = definitions.get('direct_noun_lists')
                if nouns is not None:
                    result['direct_noun_lists'] = nouns
                    if source_review and (authority := source_review.get('direct_noun_lists')):
                        require(all(nouns[k] == authority[k] for k in ('xml_sha1','table_sha256','pages','definitions')),
                                'Source noun list census differs from reviewed generation')
                fragments = definitions.get('reviewed_section_destinations')
                body_images = definitions.get('reviewed_body_images')
                if body_images is not None:
                    result['reviewed_body_images'] = body_images
                if (definitions['unmatched'] or (fragments and fragments['unmatched_ids']) or
                        (nouns and nouns['organized_pages'] != nouns['pages']) or (body_images and body_images['unmatched'])):
                    result['status'] = 'failed'
                examples = len(definitions['examples'])
                if definitions['unmatched'] > examples:
                    locations = ReportRows(report_files)
                    for location in review.unmatched_locations(after_examples=examples):
                        locations.append(location)
                    result['additional_unmatched_definitions'] = locations
        if guarded:
            unchanged()
        if checkpoint is not None:
            checkpoint.guard()
        if verify_publication:
            require('.incomplete' not in os.listdir(args.root), 'Unfinished publication')
        if dispositions is not None and result['scan_complete']:
            result['namespace_coverage_totals'] = dispositions
        if bound_publication and result['scan_complete']:
            result['publication_manifest_sha256'] = manifest_digest
            if producer_index is not None:
                if source_redirects is not None:
                    # Count selected exports, not distinct physical aliases: a
                    # main-namespace alias may be selectable in several views.
                    producer_index['source_redirect_sql'].update(checked_alias_views=result['alias_views'],
                        namespace_routes_sha256=result['source_namespace_routes_sha256'])
                result['producer_page_index'] = dict(producer_index, namespaces_checked=dispositions is not None)
            if args.source_inventory_sha256:
                result['source_inventory_sha256'] = args.source_inventory_sha256
            if 'reviewed_language_records' in result:
                result['reviewed_language_records'].update(cases_sha256=source_review['language_cases_sha256'],
                                                          page_index_sha256=source_review['page_index_sha256'])
                for scope in ('single_owner_cases','source_marker_cohort'):
                    if scope in source_review:
                        result['reviewed_language_records'][scope] = source_review[scope]
            if source_review is not None and 'input_pages' in publication:
                result['source_page_coverage'] = dict(page_index_sha256=source_review['page_index_sha256'],
                    input_pages=publication['input_pages'], namespaces_checked=dispositions is not None)
        if args.batch_size > 1:
            result['export_transport'] = dict(mode='guarded-native-json-lines', batch_size=args.batch_size,
                timeout_seconds=60, immutable_source_guard=True, logical_commands=result['commands'])
    except (OSError, subprocess.SubprocessError, sqlite3.Error, ValueError, KeyError, TypeError) as error:
        result = dict(status='error', scan_complete=False, diagnostic_only=True,
                      semantic_acceptance=False, error=f'{type(error).__name__}: {error}')
        for partition_review in partition_reviews:
            result[partition_review.report_key] = partition_review.incomplete()
        if attempted_xml_revision is not None:
            result['attempted_xml_revision'] = attempted_xml_revision
    write_report(args.report, result, require_regular=bool(args.checkpoint or args.discard_new_indexes or bound_publication))
    cleanup_failed = False
    if disposable is not None and result.get('scan_complete') and result['status'] != 'error':
        try:
            unchanged()
            removed = disposable.discard(before)
            unchanged()
            print('AUDIT_INDEX_CLEANUP ' + json.dumps(removed, sort_keys=True), file=sys.stderr)
        except (OSError, ValueError) as error:
            # The completed scan/report remains authoritative even if cache
            # ownership changed. Never turn cleanup refusal into a scan pass.
            print(f'AUDIT_INDEX_CLEANUP error {type(error).__name__}: {error}', file=sys.stderr)
            cleanup_failed = True
    if args.summary_json:
        summary = {k: result[k] for k in ('status', 'scan_complete', 'semantic_acceptance', 'dated_direct_titles', 'dated_interlanguage_body_actions', 'dated_ik_source_partitions', 'dated_iu_source_partitions', 'dated_iu_translation_tables', 'dated_bew_source_partitions', 'dated_bew_literal_tables', 'dated_za_source_partitions', 'dated_gv_direct_nouns', 'dated_gv_word_parts', 'error', 'attempted_xml_revision', 'records', 'empty_language_records',
                                          'search_keys_sha256', 'redirect_edges_sha256', 'alias_view_counts_sha256', 'direct_language_redirects',
                                          'section_destinations_sha256', 'direct_body_destinations', 'direct_definition_runs', 'direct_tables', 'sense_owners', 'direct_noun_lists', 'reviewed_body_images', 'language_catalog_sha256', 'shared_redirect_edge_variants',
                                          'main_title_counts', 'main_title_count_mismatch', 'alias_count_mismatches',
                                          'fixed_source_count_mismatches', 'language_record_count_mismatches', 'language_destination_mismatches',
                                          'publication_manifest_sha256',
                                          'source_inventory_sha256', 'producer_page_index', 'alias_views', 'source_page_coverage', 'source_xml_page_coverage', 'source_xml_main_redirect_targets', 'source_sql_main_redirect_ids', 'source_xml_fallback_pages', 'source_xml_reviewed_exclusions', 'namespace_coverage_totals') if k in result}
        if 'reviewed_language_records' in result:
            summary['reviewed_language_records'] = {k:v for k,v in result['reviewed_language_records'].items() if k not in ('missing', 'unexpected_owner_examples')}
        if 'issues' in result:
            summary['review_fields'] = len(result['issues'])
        if 'source_definitions' in result:
            if fragments := result['source_definitions'].get('reviewed_section_destinations'):
                summary['reviewed_section_destinations'] = fragments
            summary.update({k: result['source_definitions'][k] for k in ('eligible', 'matched', 'unmatched', 'matched_example')})
        print(json.dumps(summary, ensure_ascii=False))
    elif result['status'] == 'error':
        print(f"PRESENTATION_AUDIT error {result['error'][:500]}")
    else:
        print(f"PRESENTATION_AUDIT {result['status']} records={result['records']} "
              f"issues={len(result['issues'])} views={result['view_count']} commands={result['commands']}")
        if 'main_title_counts' in result:
            counts = result['main_title_counts']
            basis = ' basis=' + counts['basis'] if 'basis' in counts else ''
            print(f"MAIN_TITLE_COUNTS expected={counts['expected_distinct']} observed={counts['observed_distinct']} "
                  f"main_title_count_mismatch={str(result['main_title_count_mismatch']).lower()}{basis}")
        for mismatch in result.get('alias_count_mismatches', []):
            print('ALIAS_COUNT_MISMATCH ' + json.dumps(mismatch, ensure_ascii=False))
        for mismatch in result.get('fixed_source_count_mismatches', []):
            print('FIXED_SOURCE_COUNT_MISMATCH ' + json.dumps(mismatch, ensure_ascii=False))
        for mismatch in result.get('language_record_count_mismatches', []):
            print('LANGUAGE_RECORD_COUNT_MISMATCH ' + json.dumps(mismatch, ensure_ascii=False))
        for mismatch in result.get('language_destination_mismatches', []):
            print('LANGUAGE_DESTINATION_MISMATCH ' + json.dumps(mismatch, ensure_ascii=False))
        if 'source_definitions' in result:
            score = result['source_definitions']
            print(f"SOURCE_DEFINITIONS matched={score['matched']} eligible={score['eligible']} "
                  f"unmatched={score['unmatched']}")
            if fragments := score.get('reviewed_section_destinations'):
                print(f"SOURCE_SECTION_DESTINATIONS matched={fragments['matched']} expected={fragments['eligible']} "
                      f"title={fragments['title']!r}")
        if images := result.get('reviewed_body_images'):
            print(f"SOURCE_BODY_IMAGES matched={images['matched']} expected={images['eligible']} "
                  f"unmatched={images['unmatched']}")
        if nouns := result.get('direct_noun_lists'):
            print(f"DIRECT_NOUN_LISTS organized={nouns['organized_pages']} expected={nouns['pages']} "
                  f"definitions={nouns['definitions']}")
    return 2 if result['status'] == 'error' or cleanup_failed else int(result['status'] == 'failed')


if __name__ == '__main__':
    raise SystemExit(main())
