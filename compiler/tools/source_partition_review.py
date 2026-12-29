"""Shared ordinary Reader accounting for dated per-title language and definition evidence."""
import hashlib
import json
from pathlib import Path
from typing import NamedTuple


class Owner(NamedTuple):
    level: int
    section: str
    proof: object
    senses: int
    heading: str | None = None


class SourcePartitions:
    unique_matches = False

    def __init__(self, titles, code, proof_path, definition_problem, *, exhaustive=False):
        self.exhaustive = exhaustive
        self.titles = titles  # title -> (page, revision, {code: (level, section label, optional definition proof, sense count)})
        self.view_key = f'{code}_source_partition_rows'
        self.report_key = f'dated_{code}_source_partitions'
        self.category = f'dated-{code}-source-partition'
        self.proof_path = proof_path
        self.definition_problem = definition_problem
        self.expected = sum(len(owners) for _, _, owners in titles.values())
        self.definition_count = sum(o.senses for _, _, owners in titles.values() for o in owners.values())

    def observe(self, view, entry):
        if entry['kind'] != 'language' or entry.get('redirect') is not None or entry.get('alias') is not None:
            return
        title = entry['title']
        if title not in self.titles:
            return
        _, _, owners = self.titles[title]
        code = entry.get('language_code')
        headings = {(o.level, o.section) for o in owners.values()}
        sections = [s for s in entry.get('sections', []) if (s.get('level'), s.get('title')) in headings]
        if code not in owners:
            if not self.exhaustive and not sections and not any(
                    o.heading and o.heading == entry.get('language') for o in owners.values()):
                return  # A record whose unrelated section belongs to another language is legal.
            reason = 'unexpected-owner'
        else:
            owner = owners[code]
            own = [s for s in sections if (s['level'], s['title']) == (owner.level, owner.section)]
            if owner.heading and owner.heading != entry.get('language'):
                reason = 'different-heading'
            elif len(sections) != len(own):
                reason = 'foreign-section'
            elif len(own) != 1:
                reason = 'missing-section' if not own else 'duplicate-section'
            else:
                reason = self.definition_problem(entry, own[0], owner.proof) if owner.proof is not None else None
        # One export per search key per view. The summary is committed with
        # the existing page cursor; followed aliases never seed evidence.
        view.setdefault(self.view_key, {})[title] = [code, reason]

    def finish(self, views, issues):
        by_title = {}
        for view in views:
            for title, (code, reason) in view.get(self.view_key, {}).items():
                by_title.setdefault(title, {}).setdefault(code, []).append((view['language'], reason))
        matched = failures = matched_definitions = 0
        for title, (page, revision, owners) in self.titles.items():
            observed = by_title.get(title, {})
            conflict = self.unique_matches and any(code not in owners for code in observed)
            for code in dict.fromkeys((*owners, *observed)):
                rows = observed.get(code, [])
                if code not in owners:
                    reason = 'unexpected-owner'
                elif len(rows) != 1:
                    reason = 'missing-owner' if not rows else 'duplicate-owner'
                else:
                    reason = rows[0][1] or ('conflicting-owner' if conflict else None)
                if reason is None:
                    matched += 1
                    matched_definitions += owners[code].senses
                else:
                    failures += 1
                    issues.append(dict(kind='language', title=title, language_code=code, source_page=page,
                                       source_revision=revision, reason=reason, observed=len(rows),
                                       examples=[dict(heading=h, reason=r) for h, r in rows[:4]],
                                       categories=[self.category], nonwaivable=True))
        return dict(status='different' if failures else 'matched', expected=self.expected, matched=matched,
                    titles=len(self.titles), direct_definitions=dict(expected=self.definition_count, matched=matched_definitions))

    def incomplete(self):
        return dict(status='incomplete-scan', titles=len(self.titles), expected=self.expected)

BETAWI_PROOF = Path(__file__).with_name('testdata') / 'bew-language-banners/source-partitions.json'
BETAWI_HASH = 'a45510e6d246830e71815d418290a596c11e19384110989f1167b3c0f5a66969'


def flat_source_runs(spans, *, link_parts=False, literal_grid=False):
    text, links, styles = '', [], []
    for span in spans:
        kind = span['kind']
        if literal_grid:
            if kind == 'line_break' and span['text'] == '\n':
                kind = 'text'
            elif '\n' in span['text']:
                return None
            if ((kind == 'text' and span.get('target')) or (kind == 'link' and span.get('language')) or
                    span.get('audio_control') or span.get('inline_style')):
                return None
        if (kind not in ('text', 'link') or any(span.get(field) for field in (
                'image', 'ruby', 'inline_action_group', 'inline_box_group', 'inline_padding_group',
                'clipped_absolute', 'trail')) or (not link_parts and span.get('target_fragment') is not None) or span.get('font_scale') == 0):
            return None
        start = len(text)
        text += span['text']
        end = len(text)
        if span['kind'] == 'link':
            target = span['target']
            if link_parts:
                fragment = span.get('target_fragment')
                if fragment is None:
                    target, sep, value = target.partition('#')
                    fragment = value if sep else None
                links.append([start, end, target, fragment])
            else:
                links.append([start, end, target])
        if start != end and (span.get('bold') or span.get('italic')):
            style = ('bold-italic' if span.get('italic') else 'bold') if span.get('bold') else 'italic'
            if styles and styles[-1][1:] == [start, style]:
                styles[-1][1] = end
            else:
                styles.append([start, end, style])
    if literal_grid:
        styles = [[a, b, 'bold' in style, 'italic' in style] for a, b, style in styles]
    return [text, links, styles]


def literal_table_problem(entry, owner, proof):
    caption, digest, expand, collapse = proof
    seen = 0
    inside = False
    for section in entry['sections']:
        if section is owner:
            inside = True
        elif inside and section['level'] <= owner['level']:
            break
        if not inside:
            continue
        for block in section['blocks']:
            table = block.get('table')
            if block['kind'] != 'table' or not table or ''.join(s['text'] for s in table['caption']) != caption:
                continue
            seen += 1
            policy = table.get('caption_disclosure') or {}
            if (type(policy.get('initially_collapsed')) is not bool or
                    (policy.get('expand_label'), policy.get('collapse_label')) != (expand, collapse)):
                return 'different-table-disclosure'
            rows = []
            for row in table['rows']:
                cells = []
                for cell in row['cells']:
                    if cell.get('nested_table') or cell.get('blocks'):
                        return 'different-table-grid'
                    cells.append([cell['header'], cell['colspan'], cell['rowspan'],
                                  flat_source_runs(cell['spans'], literal_grid=True)])
                rows.append(cells)
            grid = [flat_source_runs(table['caption'], literal_grid=True), policy['initially_collapsed'], rows]
            data = json.dumps(grid, ensure_ascii=False, separators=(',', ':')).encode()
            if hashlib.sha256(data).hexdigest() != digest:
                return 'different-table-grid'
    return None if seen == 1 else 'missing-table' if not seen else 'duplicate-table'


BETAWI_TABLES = BETAWI_PROOF.with_name('literal-tables.json')


def load_betawi_tables(publication, census):
    if (publication.get('edition'), publication.get('date')) != ('bewwiktionary', '20261001') or not census:
        return None
    if (census.get('size'), census.get('sha1')) != (985638, '620644544efed6404de42ceae1b9ddec594edc99'):
        return None
    raw = BETAWI_TABLES.read_bytes()
    if hashlib.sha256(raw).hexdigest() != '825bc0924e89cf7fde37bf4cb141527e62ecd14e68a137e72b084d1de5a5795e':
        raise ValueError('Changed Betawi literal table proof')
    doc = json.loads(raw)
    titles = {}
    for row in doc['tables']:
        proof = (row['caption'], row['grid_sha256'], doc['expand_label'], doc['collapse_label'])
        titles[row['title']] = (row['page'], row['revision'], {row['code']: Owner(2, row['section'], proof, 0)})
    review = SourcePartitions(titles, 'bew_tables', BETAWI_TABLES, literal_table_problem)
    review.report_key = 'dated_bew_literal_tables'
    review.category = 'dated-bew-literal-table'
    return review


def betawi_definition_problem(entry, owner, proof):
    target, part = proof
    location = None
    # The headword template may start a child section. Do not borrow a
    # definition from a preceding section or a later language banner.
    inside = False
    for si, section in enumerate(entry['sections']):
        if section is owner:
            inside = True
        elif inside and section['level'] <= owner['level']:
            break
        if not inside:
            continue
        for bi, block in enumerate(section['blocks']):
            if block['kind'] != 'definition':
                continue
            if location is not None or block['depth'] != 1 or block.get('list_path') != '#':
                return 'different-definitions'
            spans = block['spans']
            if isinstance(target, dict):
                if flat_source_runs(spans, link_parts=True) != target['runs']:
                    return 'different-definitions'
            else:
                if len(spans) != 1:
                    return 'different-definitions'
                span = spans[0]
                if not (span['kind'] == 'link' and span['text'] == span['target'] == target and not span.get('trail')
                        and span.get('target_fragment') is None and span.get('font_scale') != 0 and not any(
                            span.get(k) is not None for k in ('image', 'ruby', 'inline_action_group', 'inline_box_group',
                                                              'inline_padding_group', 'clipped_absolute'))):
                    return 'different-definitions'
            location = (si, bi)
    if location is None:
        return 'different-definitions'

    # The dated pages contain a single headword and numbered definition.
    # A visible, clickable sense in an unowned block is not a lexical sense.
    si, bi = location
    org = entry['organization']
    if len(org['lexemes']) == 1 and si not in org['other_sections']:
        lex = org['lexemes'][0]
        if (lex['kind'] == part and lex['language'] == entry['language'] and lex['section'] == si
                and bi not in lex['introduction'] and bi not in lex['other_blocks'] and len(lex['definitions']) == 1):
            ref = lex['definitions'][0]
            if (ref['block'] == bi and not ref.get('block_path') and ref.get('parent') is None
                    and (isinstance(target, dict) or ref.get('form') is None) and not any(ref[k] for k in ('examples', 'quotations', 'notes'))):
                return None
    return 'different-lexical-owner'


def load_betawi(publication, census):
    if (publication.get('edition'), publication.get('date')) != ('bewwiktionary', '20261001') or not census:
        return None
    if (census.get('size'), census.get('sha1')) != (985638, '620644544efed6404de42ceae1b9ddec594edc99'):
        return None
    raw = BETAWI_PROOF.read_bytes()
    if hashlib.sha256(raw).hexdigest() != BETAWI_HASH:
        raise ValueError('Changed Betawi source partition proof')
    doc = json.loads(raw)
    if (doc['edition'], doc['date'], doc['xml_size'], doc['xml_sha1']) != (
            publication['edition'], publication['date'], census['size'], census['sha1']):
        raise ValueError('Betawi source selection differs')
    titles = {}
    for page, revision, title, code, *link in doc['pages']:
        provider = doc['providers'][code]
        if (len(link) not in (0, 2) or provider['level'] != 2 or provider['code'] != code or title in titles):
            raise ValueError('Invalid Betawi source partition')
        sense = (link[0], doc['pos_markers'][link[1]]['kind']) if link else None
        titles[title] = (page, revision, {code: Owner(2, provider['section'], sense, int(sense is not None))})
    return SourcePartitions(titles, 'bew', BETAWI_PROOF, betawi_definition_problem)


ZHUANG_PROOF = Path(__file__).with_name('testdata') / 'za-prefix-owner/source-partitions.json'
ZHUANG_HASH = '57e54088353c841f42e4361feb75f77368b9c538a753a5c74c3a462660e8bea0'


def zhuang_definition_problem(entry, section, expected):
    # Source numbered lists sit directly under the reviewed language banner.
    # Definitions in sibling/child sections are not its authored list.
    return source_list_problem(section, '#', expected)


def source_list_problem(section, marker, expected, *, link_parts=False):
    if marker == '#':
        kind, path = 'definition', '#'
    elif marker == ':[1]':
        kind, path = 'indent', ':'
    elif marker == '*':
        # This source role is bullet-only; an intact link cannot excuse a fabricated sense.
        if any(b['kind'] == 'definition' or
               (b['kind'] == 'indent' and ''.join(s['text'] for s in b['spans']).lstrip().startswith('[1]'))
               for b in section['blocks']):
            return 'different-list-items'
        kind, path = 'list_item', '*'
    else:
        raise ValueError('Unknown source definition marker')
    actual = [b for b in section['blocks'] if b['kind'] == kind and (kind != 'indent' or
              ''.join(s['text'] for s in b['spans']).lstrip().startswith('[1]'))]
    if len(actual) != len(expected) or any(b.get('list_path') != path or b['depth'] != 1 or
            flat_source_runs(b['spans'], link_parts=link_parts) != runs for b, runs in zip(actual, expected)):
        return 'different-list-items' if marker == '*' else 'different-definitions'
    return None


IU_PROOF = Path(__file__).with_name('testdata') / 'iu-dated-owner/source-partitions.json'
IU_HASH = '3030686e4394eb6ad8339d417eac4061fe43d6a2897a4d8ea34fe41cef646f39'


def inuktitut_definition_problem(entry, section, sense):
    marker, runs, *child = sense
    if child:
        # A subheading in a sibling language record cannot supply this sense.
        found = None
        inside = False
        for current in entry['sections']:
            if current is section:
                inside = True
            elif inside:
                if current['level'] <= section['level']:
                    break
                if current['level'] == section['level'] + 1 and current['title'] == child[0]:
                    if found is not None:
                        return 'duplicate-subsection'
                    found = current
        if found is None:
            return 'missing-subsection'
        section = found
    return source_list_problem(section, marker, [runs], link_parts=any(len(a) == 4 for a in runs[1]))


def load_inuktitut(publication, census):
    # Standalone calls of the dated providers, not plain lookalike headings.
    if (publication.get('edition'), publication.get('date')) != ('iuwiktionary', '20261001') or not census:
        return None
    if (census.get('size'), census.get('sha1')) != (242457, 'e40726ef1c83694113cc86e49e37dac356dc64de'):
        return None
    raw = IU_PROOF.read_bytes()
    if hashlib.sha256(raw).hexdigest() != IU_HASH:
        raise ValueError('Changed Inuktitut source partition proof')
    doc = json.loads(raw)
    if (doc['edition'], doc['date'], doc['xml_size'], doc['xml_sha1']) != (
            publication['edition'], publication['date'], census['size'], census['sha1']):
        raise ValueError('Inuktitut source selection differs')
    titles = {}
    for page, revision, title, *roles in doc['pages']:
        owners = {}
        for code, *sense in roles:
            if (code in owners or (sense and (len(sense) not in (2, 3)
                    or sense[0] not in ('#', ':[1]', '*') or (len(sense) == 3 and (not sense[2] or sense[0] == '*'))))):
                raise ValueError('Invalid Inuktitut source partition')
            owners[code] = Owner(2, doc['providers'][code][2], sense or None, int(bool(sense) and sense[0] != '*'))
        if title in titles or not owners:
            raise ValueError('Invalid Inuktitut source page')
        titles[title] = (page, revision, owners)
    return SourcePartitions(titles, 'iu', IU_PROOF, inuktitut_definition_problem)


def load_zhuang(publication, census):
    if (publication.get('edition'), publication.get('date')) != ('zawiktionary', '20261001') or not census:
        return None
    if (census.get('size'), census.get('sha1')) != (124384, 'b6d3890d017732aa64121a18884e3abe6da0bf0c'):
        return None
    raw = ZHUANG_PROOF.read_bytes()
    if hashlib.sha256(raw).hexdigest() != ZHUANG_HASH:
        raise ValueError('Changed Zhuang source partition proof')
    doc = json.loads(raw)
    if (doc['edition'], doc['date']) != (publication['edition'], publication['date']):
        raise ValueError('Zhuang source selection differs')
    titles = {}
    for page, revision, title, *roles in doc['pages']:
        owners = {}
        for role in roles:
            provider = doc['providers'][role]
            runs = doc['direct_definitions'].get(str(page), {}).get(role)
            code = provider['code']
            if code in owners or title in titles:
                raise ValueError('Duplicate Zhuang source partition')
            owners[code] = Owner(provider['level'], provider['section'], runs, len(runs) if runs else 0)
        titles[title] = (page, revision, owners)
    return SourcePartitions(titles, 'za', ZHUANG_PROOF, zhuang_definition_problem)
