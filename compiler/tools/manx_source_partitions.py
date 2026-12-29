"""Manx lexical obligations derived from the primary XML, not its accompanying SQL."""
import hashlib
import json
from pathlib import Path

from edition_publication import REVIEWED_SOURCE_PAGE_COUNTS, read_reviewed_input
from source_definition_audit import owned_manx_noun
from source_partition_review import Owner, SourcePartitions, flat_source_runs

PART_NAMES = {'Noun': 'Ennymockle', 'Verb': 'Breear', 'Proper noun': 'Ennym Cair', 'Adjective': 'Marennym'}
LANGUAGES = {'cy': 'Welsh', 'vi': 'Vietnamese'}


def noun_problem(entry, section, proof):
    page, revision, count, digest, head_digest = proof
    senses = []
    for s in entry['sections']:
        for block in s['blocks']:
            if block['kind'] == 'definition':
                runs = flat_source_runs(block['spans'])
                if runs is None or len(senses) == count:
                    return 'different-definitions'
                senses.append([block.get('list_path'), *runs])
    raw = json.dumps([page, revision, entry['title'], entry['language_code'], senses],
                     ensure_ascii=False, separators=(',', ':')).encode()
    if len(senses) != count or hashlib.sha256(raw).hexdigest() != digest:
        return 'different-definitions'
    if not owned_manx_noun(entry, count, head_digest, section['title']):
        return 'different-lexical-owner'


def part_problem(entry, root, proof):
    kind, expected = proof
    org = entry.get('organization') or {}
    lexemes = org.get('lexemes', [])
    if len(lexemes) != 1:
        return 'different-lexical-owner'
    lex = lexemes[0]
    si = lex['section']
    if (lex['language'] != entry['language'] or lex['kind'] != kind or type(si) is not int or not 0 <= si < len(entry['sections'])
            or si in org['other_sections']):
        return 'different-lexical-owner'
    section = entry['sections'][si]
    if section['level'] != 3 or section['title'] != PART_NAMES[kind]:
        return 'different-pos-section'
    parent = next((s for s in reversed(entry['sections'][:si]) if s['level'] <= 2), None)
    if parent is not root:
        return 'different-language-section'
    positions = [i for i,b in enumerate(section['blocks']) if b['kind'] == 'definition']
    refs = lex['definitions']
    if len(refs) != len(expected) or len(refs) != len(positions):
        return 'different-definitions'
    for i, ref, runs in zip(positions, refs, expected):
        if (type(ref['block']) is not int or ref['block'] != i or ref.get('parent') is not None or i in lex['introduction'] or i in lex['other_blocks']
                or any(ref.get(k) for k in ('block_path', 'examples', 'quotations', 'notes'))):
            return 'different-sense-owner'
        block = section['blocks'][i]
        if block.get('list_path') != '#' or flat_source_runs(block['spans']) != runs:
            return 'different-definitions'


class LexicalReview(SourcePartitions):
    # A second implicated owner prevents credit for the source title, even when one copy is intact.
    unique_matches = True

    def __init__(self, titles, name, root, receipt, spec, problem, exhaustive):
        super().__init__(titles, name, root/spec['table'], problem, exhaustive=exhaustive)
        self.report_key = 'dated_' + name
        self.additional_inputs = (root/receipt['page_index'],)
        self.binding = dict(xml_sha1=spec['xml_sha1'], table_sha256=spec['table_sha256'])

    def finish(self, views, issues):
        return dict(super().finish(views, issues), **self.binding)


def load(publication, census):
    if (publication.get('edition'), publication.get('date')) != ('gvwiktionary', '20261001') or not census:
        return ()
    inventory = census.get('lexical_review_inventory')
    if not inventory:
        return ()
    receipts = json.loads(REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())
    xml = receipts['single_xml_members']['gvwiktionary-20261001-pages-meta-current.xml.bz2']
    if (census['size'], census['sha1'], inventory) != (xml['size'], xml['sha1'], xml['lexical_review_inventory']):
        return ()
    receipt = receipts[inventory]
    headings = xml['direct_noun_headings']
    pages = {}
    for line in read_reviewed_input(receipt, 'page_index').decode().splitlines():
        row = line.split('\t')
        if row[9:11] == ['0', '1'] and not row[3]:
            pages[int(row[4])] = (row[2], int(row[5]))
    root = Path(__file__).with_name('testdata')
    plans = []
    for key, name, problem in [('direct_noun_lists','gv_direct_nouns',noun_problem),
                               ('word_class_senses','gv_word_parts',part_problem)]:
        spec = receipt[key]
        if spec['xml_sha1'] != xml['sha1']:
            raise ValueError('Manx source review uses a different XML')
        titles = {}
        for line in read_reviewed_input(spec, 'table').decode().splitlines():
            if key == 'direct_noun_lists':
                page, code, count, digest, head_digest = line.split('\t')
                page, count = int(page), int(count)
                title, revision = pages[page]
                proof = (page, revision, count, digest, head_digest)
                heading = None
            else:
                page, revision, title, code, kind, senses = json.loads(line)
                if pages[page] != (title, revision) or kind not in PART_NAMES:
                    raise ValueError('Manx word class disagrees with reviewed source')
                count, proof, heading = len(senses), (kind, senses), LANGUAGES[code]
            if title in titles or count < 1:
                raise ValueError('Ambiguous Manx source review')
            titles[title] = (page, revision, {code: Owner(2, headings[code], proof, count, heading)})
        plan = LexicalReview(titles, name, root, receipt, spec, problem, exhaustive=key=='direct_noun_lists')
        if (plan.expected, plan.definition_count) != (spec['pages'], spec['definitions']):
            raise ValueError('Incomplete Manx source review')
        plans.append(plan)
    return tuple(plans)
