"""Dated Inuktitut translation actions and source-qualified literal row text."""
import hashlib
import json
import re
from pathlib import Path

from source_partition_review import IU_PROOF, Owner, SourcePartitions, flat_source_runs


PROOF = IU_PROOF.with_name('translation-tables.json')
HASH = '8d2e2ee1cdb145ac35f3b072fabc185264689f5a007ba20d35efb1feb83149a0'


def cell_matches(cell, expected):
    if cell['header'] or (cell['rowspan'], cell['colspan']) != (1, 1) or cell.get('nested_table') is not None:
        return False
    blocks = cell.get('blocks')
    if blocks is None:
        lines = [[]]
        for span in cell['spans']:
            if span['kind'] == 'line_break' and not span.get('target') and not span.get('trail'):
                lines.append([])
            else:
                lines[-1].append(span)
        if lines and not lines[-1]:
            lines.pop()
    else:
        if cell['spans'] or any(b['kind'] != 'list_item' or b.get('list_path') != '*' or b['depth'] != 1
                                or b.get('flow') is not None or b.get('figure') is not None for b in blocks):
            return False
        lines = [b['spans'] for b in blocks]
    if len(lines) != len(expected):
        return False
    for line, (wanted_actions, runs) in zip(lines, expected):
        actions = []
        body_start = None
        previous_self = False
        for i, s in enumerate(line):
            if (s['kind'] not in ('text', 'link', 'external_link') or s.get('target_fragment') is not None or
                    s.get('trail') or s.get('font_scale') == 0 or any(s.get(k) is not None for k in (
                        'ruby', 'image', 'inputbox_create', 'audio_control', 'inline_action_group', 'inline_box_group',
                        'inline_padding_group', 'clipped_absolute'))):
                return False
            classes = (s.get('classes') or '').split()
            is_self = 'mw-selflink' in classes or 'selflink' in classes
            if is_self:
                if (s['kind'] != 'text' or s.get('target') or not s.get('bold') or
                        not ('mw-selflink' in classes and 'selflink' in classes)):
                    return False
                if previous_self:
                    actions[-1] = ('self', actions[-1][1] + s['text'], '')
                else:
                    actions.append(('self', s['text'], ''))
            elif s['kind'] != 'text':
                actions.append((s['kind'], s['text'], s['target']))
            elif s.get('target'):
                return False
            if len(actions) == 1 and (is_self or s['kind'] != 'text'):
                body_start = i + 1
            previous_self = is_self
        if actions != wanted_actions:
            return False
        # The first token is the language label, clickable or not. Qualified rows
        # preserve all body text after that label but ignore preceding list decoration.
        if runs is not None:
            actual = flat_source_runs(line[body_start:])
            if actual is None:
                return False
            actual[0] = actual[0].rstrip(' \t')  # Ignore line-end padding, not link or style ranges.
            if actual != runs:
                return False
    return True


def section_content(blocks):
    for b in blocks:
        if b['kind'] == 'container':
            yield from section_content(b['container']['blocks'])
        else:
            yield b


def check(entry, section, expected):
    # A preceding orthography table and the NavFrame's own ellipsis are not witnesses.
    (marker, marker_runs), columns = expected
    blocks = section['blocks']
    if marker != 'section':
        kind, path = ('definition', '#') if marker == '#' else ('indent', ':')
        markers = [i for i, b in enumerate(blocks) if b['kind'] == kind and
                   b.get('list_path') == path and b['depth'] == 1 and flat_source_runs(b['spans']) == marker_runs]
        if len(markers) != 1:
            return 'different-translation-marker'
        blocks = blocks[markers[0]+1:]
    table = None
    for block in section_content(blocks):
        if marker == 'section' and (block['kind'] == 'definition' or
                (block['kind'] == 'indent' and re.match(r'\s*\[[0-9]+\]', ''.join(s['text'] for s in block['spans'])))):
            return 'different-translation-marker'
        if block['kind'] == 'table':
            if table is not None:
                return 'duplicate-translation-table'
            table = block['table']
    if table is None:
        return 'missing-translation-table'
    rows = table['rows']
    if (len(rows) != 1 or len(rows[0]['cells']) != len(columns) or
            not all(cell_matches(c, col) for c, col in zip(rows[0]['cells'], columns))):
        return 'different-translation-rows'
    return None


def load(publication, census):
    if ((publication.get('edition'), publication.get('date')) != ('iuwiktionary', '20261001') or not census or
            (census.get('size'), census.get('sha1')) != (242457, 'e40726ef1c83694113cc86e49e37dac356dc64de')):
        return None
    raw = PROOF.read_bytes()
    if hashlib.sha256(raw).hexdigest() != HASH:
        raise ValueError('Changed Inuktitut translation table proof')
    doc = json.loads(raw)

    def row(code, terms, runs=None):
        label, *edit = doc['providers'][code]
        actions = [('link', label, label), *(('external_link', 'here', url) for url in edit),
                   *(('link', term, term) for term in terms)]
        return actions, runs

    rows = [row(*value) for value in doc['rows']]

    def on_page(i, title):
        actions, runs = rows[i]
        if any(kind == 'link' and target == title for kind, _, target in actions):
            return [('self', label, '') if kind == 'link' and target == title else (kind, label, target)
                    for kind, label, target in actions], runs
        return rows[i]

    titles = {}
    for page, rev, title, marker, cols in doc['tables']:
        if (marker != ['section', None] and marker[0] not in ('#', ':[1]')) or title in titles or len(cols) not in (1, 2):
            raise ValueError('Invalid dated Inuktitut translation table')
        columns = [[on_page(i, title) for i in col] for col in cols]
        titles[title] = (page, rev, {'iu': Owner(2, doc['section'], (marker, columns), 0)})
    review = SourcePartitions(titles, 'iu_translation', PROOF, check)
    review.report_key = 'dated_iu_translation_tables'
    review.category = 'dated-iu-translation-table'
    review.additional_inputs = (Path(__file__),)
    return review
