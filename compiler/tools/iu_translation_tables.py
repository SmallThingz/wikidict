"""Dated Inuktitut translation row actions, not an oracle for prose or rendering."""
import hashlib
import json
from pathlib import Path

from source_partition_review import IU_PROOF, Owner, SourcePartitions, flat_source_runs


PROOF = IU_PROOF.with_name('translation-tables.json')
HASH = '39cd6a57ff4f53b124f7a60204a4e431ba25c0547a3ebf575a62a420f6f3e444'


def cell_actions(cell):
    if cell['header'] or (cell['rowspan'], cell['colspan']) != (1, 1) or cell.get('nested_table') is not None:
        return None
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
            return None
        lines = [b['spans'] for b in blocks]
    rows = []
    for line in lines:
        actions = []
        for s in line:
            if (s['kind'] not in ('text', 'link', 'external_link') or s.get('target_fragment') is not None or
                    s.get('trail') or s.get('font_scale') == 0 or any(s.get(k) is not None for k in (
                        'ruby', 'image', 'inputbox_create', 'audio_control', 'inline_action_group', 'inline_box_group',
                        'inline_padding_group', 'clipped_absolute'))):
                return None
            if s['kind'] != 'text':
                actions.append((s['kind'], s['text'], s['target']))
            elif s.get('target'):
                return None
        rows.append(actions)
    return rows


def tables_in(blocks):
    for b in blocks:
        if b['kind'] == 'table':
            yield b['table']
        elif b['kind'] == 'container':
            yield from tables_in(b['container']['blocks'])


def check(entry, section, expected):
    # A preceding orthography table and the NavFrame's own ellipsis are not witnesses.
    markers = [i for i, b in enumerate(section['blocks']) if b['kind'] == 'indent' and
               b.get('list_path') == ':' and b['depth'] == 1 and flat_source_runs(b['spans']) == ['[1] ...', [], []]]
    if len(markers) != 1:
        return 'different-translation-marker'
    tables = iter(tables_in(section['blocks'][markers[0]+1:]))
    table = next(tables, None)
    if table is None:
        return 'missing-translation-table'
    if next(tables, None) is not None:
        return 'duplicate-translation-table'
    rows = table['rows']
    if len(rows) != 1 or [cell_actions(c) for c in rows[0]['cells']] != expected:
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

    def actions(code, *terms):
        label, *edit = doc['providers'][code]
        return [('link', label, label), *(('external_link', 'here', url) for url in edit),
                *(('link', term, term) for term in terms)]

    titles = {title: (page, rev, {'iu': Owner(2, doc['section'], [[actions(*row) for row in col] for col in cols], 0)})
              for page, rev, title, cols in doc['tables']}
    review = SourcePartitions(titles, 'iu_translation', PROOF, check)
    review.report_key = 'dated_iu_translation_tables'
    review.category = 'dated-iu-translation-table'
    review.additional_inputs = (Path(__file__),)
    return review
