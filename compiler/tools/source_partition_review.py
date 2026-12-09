"""Shared ordinary Reader accounting for dated per-title language and definition evidence."""
import hashlib
import json
from pathlib import Path


class SourcePartitions:
    def __init__(self, titles, code, proof_path, matches_definition):
        self.titles = titles  # title -> (page, revision, {code: (section label, optional definition proof)})
        self.view_key = f'{code}_source_partition_rows'
        self.report_key = f'dated_{code}_source_partitions'
        self.category = f'dated-{code}-source-partition'
        self.proof_path = proof_path
        self.matches_definition = matches_definition
        self.expected = sum(len(owners) for _, _, owners in titles.values())
        self.definition_count = sum(proof is not None for _, _, owners in titles.values() for _, proof in owners.values())

    def observe(self, view, entry):
        if entry['kind'] != 'language' or entry.get('redirect') is not None or entry.get('alias') is not None:
            return
        title = entry['title']
        if title not in self.titles:
            return
        _, _, owners = self.titles[title]
        code = entry.get('language_code')
        names = {section for section, _ in owners.values()}
        sections = [section for section in entry['sections'] if section['level'] == 2 and section['title'] in names]
        if code not in owners:
            if not sections:
                return  # A record whose unrelated section belongs to another language is legal.
            reason = 'unexpected-owner'
        else:
            label, digest = owners[code]
            own = [section for section in sections if section['title'] == label]
            if len(sections) != len(own):
                reason = 'foreign-section'
            elif len(own) != 1:
                reason = 'missing-section' if not own else 'duplicate-section'
            else:
                reason = None if digest is None or self.matches_definition(entry, own[0], digest) else 'different-definitions'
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
            for code in dict.fromkeys((*owners, *observed)):
                rows = observed.get(code, [])
                if code not in owners:
                    reason = 'unexpected-owner'
                elif len(rows) != 1:
                    reason = 'missing-owner' if not rows else 'duplicate-owner'
                else:
                    reason = rows[0][1]
                if reason is None:
                    matched += 1
                    matched_definitions += owners[code][1] is not None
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
BETAWI_HASH = 'c1c76e0b8077a8dd04953e42c6a243c8e38d03c58578814e33bbe11eea049427'


def has_literal_sense(entry, owner, target):
    # The headword template may start a child section. Do not borrow a
    # definition from a preceding section or a later language banner.
    inside = False
    for section in entry['sections']:
        if section is owner:
            inside = True
        elif inside and section['level'] <= owner['level']:
            break
        if not inside:
            continue
        for block in section['blocks']:
            if (block['kind'] != 'definition' or block['depth'] != 1 or block.get('list_path') != '#'
                    or len(block['spans']) != 1):
                continue
            span = block['spans'][0]
            if (span['kind'] == 'link' and span['text'] == span['target'] == target and not span.get('trail')
                    and span.get('target_fragment') is None and span.get('font_scale') != 0 and not any(
                        span.get(k) is not None for k in ('image', 'ruby', 'inline_action_group', 'inline_box_group',
                                                          'inline_padding_group', 'clipped_absolute'))):
                return True
    return False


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
        if (len(link) > 1 or provider['level'] != 2 or provider['code'] != code or title in titles):
            raise ValueError('Invalid Betawi source partition')
        titles[title] = (page, revision, {code: (provider['section'], link[0] if link else None)})
    return SourcePartitions(titles, 'bew', BETAWI_PROOF, has_literal_sense)
