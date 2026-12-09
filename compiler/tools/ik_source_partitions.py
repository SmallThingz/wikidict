"""Dated Inupiaq source partitions for the ordinary native Reader export audit."""
import hashlib
import json
from pathlib import Path

PROOF = Path(__file__).with_name('testdata') / 'ik-lexical-owners/source-partitions.json'
PROOF_SHA256 = '7aba2c1caf4c481af960fe0e4366c56635145dd7878b0c8d198d2d8bcf80eb6b'
EDITION = 'ikwiktionary'
DATE = '20261001'
XML_SIZE = 155688
XML_SHA1 = 'a65e804514b93b99207d8a7b170c16d53a6f5237'
VIEW_KEY = 'ik_source_partition_rows'


def load(publication, census):
    """The caller has already selected the publication's exact single XML member."""
    if (publication.get('edition'), publication.get('date')) != (EDITION, DATE) or not census:
        return None
    if (census.get('size'), census.get('sha1')) != (XML_SIZE, XML_SHA1):
        return None
    raw = PROOF.read_bytes()
    if hashlib.sha256(raw).hexdigest() != PROOF_SHA256:
        raise ValueError('Changed Inupiaq source partition proof')
    doc = json.loads(raw)
    if (doc['edition'], doc['date'], doc['xml_size'], doc['xml_sha1']) != (EDITION, DATE, XML_SIZE, XML_SHA1):
        raise ValueError('Inupiaq source partition selection differs')
    return Review(doc)


def gloss_digest(section):
    # Same ordered first-sense indent and flat runs as the Web source proof.
    blocks = [block for block in section['blocks'] if block['kind'] == 'indent' and
              ''.join(span['text'] for span in block['spans']).lstrip().startswith('[1]')]
    if len(blocks) != 1 or blocks[0].get('list_path') != ':' or blocks[0].get('depth') != 1:
        return None
    text, links, styles = '', [], []
    for span in blocks[0]['spans']:
        if (span['kind'] not in ('text', 'link') or any(span.get(field) for field in (
                'image', 'ruby', 'inline_action_group', 'inline_box_group', 'inline_padding_group',
                'clipped_absolute', 'trail')) or span.get('target_fragment') is not None or span.get('font_scale') == 0):
            return None
        start = len(text)
        text += span['text']
        end = len(text)
        if span['kind'] == 'link':
            links.append([start, end, span['target']])
        if start != end and (span.get('bold') or span.get('italic')):
            style = ('bold-italic' if span.get('italic') else 'bold') if span.get('bold') else 'italic'
            if styles and styles[-1][1:] == [start, style]:
                styles[-1][1] = end
            else:
                styles.append([start, end, style])
    raw = json.dumps([[text, links, styles]], ensure_ascii=False, separators=(',', ':')).encode()
    return hashlib.sha256(raw).hexdigest()


class Review:
    def __init__(self, doc):
        providers = doc['providers']
        self.titles = {title: (page, revision, {code: (providers[code], digest) for code, digest in owners})
                       for page, revision, title, *owners in doc['pages']}
        self.expected = sum(len(owners) for _, _, owners in self.titles.values())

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
                reason = None if gloss_digest(own[0]) == digest else 'different-definitions'
        # One export per search key per view. The summary is committed with
        # the existing page cursor; followed aliases never seed evidence.
        view.setdefault(VIEW_KEY, {})[title] = [code, reason]

    def finish(self, views, issues):
        by_title = {}
        for view in views:
            for title, (code, reason) in view.get(VIEW_KEY, {}).items():
                by_title.setdefault(title, {}).setdefault(code, []).append((view['language'], reason))
        matched = failures = 0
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
                else:
                    failures += 1
                    issues.append(dict(kind='language', title=title, language_code=code, source_page=page,
                                       source_revision=revision, reason=reason, observed=len(rows),
                                       examples=[dict(heading=h, reason=r) for h, r in rows[:4]],
                                       categories=['dated-ik-source-partition'], nonwaivable=True))
        return dict(status='different' if failures else 'matched', expected=self.expected, matched=matched,
                    titles=len(self.titles), direct_definitions=dict(expected=self.expected, matched=matched))

    def incomplete(self):
        return dict(status='incomplete-scan', titles=len(self.titles), expected=self.expected)
