"""Compare simple source definitions to their compiled language and ordered definition blocks."""
import bz2
from bisect import bisect_left
from collections import Counter, defaultdict
import hashlib
from itertools import groupby
import json
from pathlib import Path
import re
import sqlite3
import unicodedata
import xml.etree.ElementTree as ET
from xml.parsers import expat

from download_wiktionaries import CompressedDigestReader
from edition_publication import REVIEWED_SOURCE_PAGE_COUNTS, language_headings, read_language_catalog, selected_page_ranges, validate_publication_inventory
from page_index_audit import mark_page_id
from raw_export_extents import EXPORT, canonical_slot_size, observe_current_revision, writer_newline

# This revision has nine literal empty span IDs immediately before third-level
# headings in both retained raw and expanded inputs (hu-klavulansav158). Do
# not interpret this adjacency as a general wikitext/template grammar.
HU_SECTION_TITLE = 'klavulánsav'
HU_SECTION_SOURCE = 'ea973f4c09b17622b52bdccd838a2c782f8a9fea9286b1d33b05766e717cc0bd'


CHR_BODY_IMAGE_WIKI = 'chrwiktionary'
CHR_BODY_IMAGE_DATE = '20261001'
CHR_BODY_IMAGE_XML_SHA1 = '10bf199f5a19af31bd1b980e9ab7b5db9e109631'
CHR_BODY_IMAGE_MEMBER = f'{CHR_BODY_IMAGE_WIKI}-{CHR_BODY_IMAGE_DATE}-pages-meta-current.xml.bz2'
CHR_BODY_IMAGE_ORACLE = Path(__file__).with_name('testdata') / 'chr-terminal-doc' / 'body-images.json'
CHR_BODY_IMAGE_ORACLE_SHA256 = '35939204175e183771a6bfbd6f5f07a0e428bc9feb502e75dfd1a563a12e8ea2'
BODY_IMAGE_COUNTS = ('sections', 'file_actions', 'images', 'matches')


def chr_body_image_member(manifest):
    """Enable only for the one original XML member, not for a rebuilt dump with the same date."""
    if (manifest.get('edition'), manifest.get('date')) != (CHR_BODY_IMAGE_WIKI, CHR_BODY_IMAGE_DATE):
        return False
    members = [row for row in manifest['build_inputs']['files'] if '-pages-meta-current' in row[2]
               and re.search(r'\.xml(?:-p[0-9]+p[0-9]+)?\.bz2$', row[2])]
    return members == [[CHR_BODY_IMAGE_WIKI, CHR_BODY_IMAGE_DATE, CHR_BODY_IMAGE_MEMBER, 366003, CHR_BODY_IMAGE_XML_SHA1]]


def load_chr_body_images(raw):
    if hashlib.sha256(raw).hexdigest() != CHR_BODY_IMAGE_ORACLE_SHA256:
        raise ValueError('Cherokee body image oracle differs from reviewed input')
    return {case['title']: case for case in json.loads(raw)['cases']}


def check_chr_body_image_source(case, page, revision, source):
    token = '[[File:' + case.get('raw_file', case['file']) + '|80px|right|frameless|{{PAGENAME}}]]'
    lines = source.splitlines()
    if ((page, revision) != (case['page'], case['revision']) or
            hashlib.sha256(source.encode()).hexdigest() != case['raw_sha256'] or lines.count(token) != 1):
        raise ValueError(f"Cherokee body image source differs at {case['title']!r}")
    # The single reviewed template language banner opens the level-1 root.
    # Only Comet's file operation belongs to that root, before level 2.
    heading = next((line for line in reversed(lines[:lines.index(token)]) if line.startswith('=')), None)
    if (not lines or lines[0] != '{{-mul-}}' or
            heading != (None if case['level'] == 1 else f"=={case['section']}==")):
        raise ValueError(f"Cherokee body image source section differs at {case['title']!r}")


def chr_body_image_counts(entry, case):
    """Native JSON body edges only; never walk a generic recursive object graph."""
    sections = [s for s in entry['sections'] if s.get('title') == case['section'] and
                type(s.get('level')) is int and s['level'] == case['level']]
    counts = dict.fromkeys(BODY_IMAGE_COUNTS, 0)
    counts['sections'] = len(sections)
    if len(sections) != 1:
        return counts

    def spans(runs):
        for span in runs:
            image = span.get('image')
            same_image = isinstance(image, dict) and image.get('file') == case['file']
            default_action = (span.get('kind') == 'link' and span.get('target') == 'File:' + case['file']
                              and span.get('target_fragment') is None)
            counts['file_actions'] += default_action
            counts['images'] += same_image
            counts['matches'] += bool(same_image and default_action and
                                      type(image.get('width_px')) is int and image['width_px'] == 80)

    def figure(value):
        if value and value.get('image_span'):
            spans([value['image_span']])

    def flow(parts):
        for part in parts:
            if part['kind'] == 'inline':
                spans(part.get('spans', []))
            elif part['kind'] == 'figure':
                figure(part.get('figure'))
            elif part['kind'] == 'scope':
                flow(part['scope']['parts'])

    def blocks(items):
        for block in items:
            if block['kind'] == 'container':
                blocks(block['container']['blocks'])
            elif block['kind'] == 'paragraph':
                spans(block.get('spans', []))
                figure(block.get('figure'))
                flow(block.get('flow') or ())

    blocks(sections[0]['blocks'])
    return counts


def section_destination_mask(sections, pairs):
    """Which literal IDs belong to their ordered headings in this one export?"""
    positions, owners = defaultdict(list), defaultdict(set)
    for i, section in enumerate(sections):
        if section.get('level') == 3:
            positions[section.get('title')].append(i)
        for field in ('anchor', 'anchor_fallback', 'heading_content_destination'):
            if value := section.get(field):
                owners[value].add(i)
    sequence = [positions[label] for _, label in pairs]
    if any(len(group) != 1 for group in sequence) or sequence != sorted(sequence):
        return 0
    return sum(1 << bit for bit, ((fragment, _), [i]) in enumerate(zip(pairs, sequence))
               if owners[fragment] == {i})


HEADING = re.compile(r'==\s*([^=\[\]{}<>|]+?)\s*==')
LINKED_HEADING = re.compile(r'==[ \t]*\[\[([^\[\]{}<>|#:_&=\'\n]+)\]\][ \t]*==')
STANDALONE_COMMENT = re.compile(r'^[ \t]*<!--([^<>\r\n]*)-->[ \t]*(?=\r?$)', re.MULTILINE)
LINK = re.compile(r'\[\[([^|:\[\]{}<>_&]+?)(?:\|([^|\[\]{}<>_&]+?))?\]\]')
PLAIN = re.compile(r"[^\[\]{}<>|&#=]+")
BARE_URL = re.compile(r'https?://[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+(?:/[A-Za-z0-9_./~-]*)?')
LABELED_URL = re.compile(r'\[(' + BARE_URL.pattern + r') ([^\[\]{}<>|&#=\n]+)\]')


def registry_link_trail(raw):
    """Read the same scalar, sequence and lookahead rules as the build-time tokenizer."""
    fields = {}
    for row in raw.decode('utf-8').split('\n'):
        if row.startswith('# link-trail-'):
            key, separator, value = row[len('# link-trail-'):].partition('\t')
            if not separator or key not in ('ranges', 'sequences', 'not-double') or key in fields:
                raise ValueError('Invalid link-trail declaration')
            fields[key] = value
    if not fields:
        return None

    def scalar(value):
        if not re.fullmatch('[0-9A-Fa-f]{1,6}', value):
            raise ValueError('Invalid link-trail scalar')
        code = int(value, 16)
        if code > 0x10ffff or 0xd800 <= code <= 0xdfff:
            raise ValueError('Invalid link-trail scalar')
        return chr(code)

    sequences = []
    if 'sequences' in fields:
        for seq in fields['sequences'].split(','):
            chars = ''.join(scalar(value) for value in seq.split('+'))
            if len(chars) < 2:
                raise ValueError('Invalid link-trail sequence')
            sequences.append(chars)
    alternatives = [re.escape(seq) for seq in sorted(sequences, key=len, reverse=True)]
    intervals = []
    previous = -1
    ranges = fields.get('ranges', '0061-007A')
    for field in ranges.split(',') if ranges else ():
        start, dash, stop = field.partition('-')
        first, last = ord(scalar(start)), ord(scalar(stop if dash else start))
        if not previous < first <= last or (first <= 0xdfff and last >= 0xd800):
            raise ValueError('Invalid or overlapping link-trail range')
        intervals.append(re.escape(chr(first)) + '-' + re.escape(chr(last)))
        previous = last
    if intervals:
        alternatives.append('[' + ''.join(intervals) + ']')
    if 'not-double' in fields:
        guarded = [scalar(value) for value in fields['not-double'].split(',')]
        if len(guarded) != len(set(guarded)):
            raise ValueError('Duplicate guarded link-trail scalar')
        for char in guarded:
            token = re.escape(char)
            alternatives.append(token + '(?!' + token + ')')
    return re.compile('(?:' + '|'.join(alternatives) + ')+') if alternatives else re.compile('(?!)')


def simple_line(source, title, trail_rule=None, *, case_sensitive_titles=False):
    """Return visible prose and the code-point range of each authored link."""
    if '://' in source:
        if '[' in source:
            link = LABELED_URL.search(source)
            if link is None:
                return None
            before, after = source[:link.start()], source[link.end():]
            label = link[2]
            if (not label.strip() or label.strip() != label or '://' in label or
                    any("''" in part or '://' in part or (part and not PLAIN.fullmatch(part))
                        for part in (before, after)) or "''" in label):
                return None
            return before + label + after, ((len(before), len(before) + len(label), link[1], 'external'),)
        # This observer recognizes a terminal bare URL after simple prose. A
        # scheme elsewhere may have different delimiters or a bracketed label.
        url = BARE_URL.search(source)
        if url is None or url.end() != len(source) or source.endswith('.'):
            return None
        prefix = source[:url.start()]
        if prefix and (prefix[-1] not in ' .\t' or not PLAIN.fullmatch(prefix)
                       or "''" in prefix or '://' in prefix):
            return None
        return source, ((url.start(), url.end(), url[0], 'external'),)
    if '[' not in source:
        if "''" in source or not PLAIN.fullmatch(source):
            return None
        if source in ('.', '...') or any(c.isalpha() for c in source):
            return source, ()
        return None
    parts, links = [], []
    end = offset = 0
    for match in LINK.finditer(source):
        literal = source[end:match.start()]
        if literal and ("''" in literal or not PLAIN.fullmatch(literal)):
            return None
        target, label = match[1], match[2] or match[1]
        if '#' in target:
            page, _, fragment = target.partition('#')
            if (match[2] is None or not page or not fragment or '#' in fragment or
                    page.strip() != page or fragment.strip() != fragment):
                return None
        same_title = (unicodedata.normalize('NFC', target) == unicodedata.normalize('NFC', title)
                      if case_sensitive_titles else target.casefold() == title.casefold())
        if (target.strip() != target or same_title or "''" in label
                or (trail_rule is None and match.end() < len(source) and source[match.end()].isalpha())):
            # A self-link may lose its action. Link trails depend on the edition.
            return None
        parts.extend((literal, label))
        offset += len(literal)
        end = match.end()
        label_end = offset + len(label)
        trail = trail_rule.match(source, end) if trail_rule is not None else None
        if trail:
            if not PLAIN.fullmatch(trail[0]) or "''" in trail[0]:
                return None
            parts.append(trail[0])
            end = trail.end()
            links.append((offset, label_end + len(trail[0]), target, label_end))
            offset = label_end + len(trail[0])
        else:
            links.append((offset, label_end, target))
            offset = label_end
    tail = source[end:]
    if tail and ("''" in tail or not PLAIN.fullmatch(tail)):
        return None
    parts.append(tail)
    text = ''.join(parts)
    return (text, tuple(links)) if links or any(c.isalpha() for c in text) else None


def edge_padding(spans, *, leading):
    # Source lines discard unmarked whitespace around the body. Whitespace in
    # an explicit link label or emphasis run still belongs to its authored range.
    padding = 0
    for span in spans if leading else reversed(spans):
        if span.get('kind', 'text') != 'text' or span.get('bold') or span.get('italic'):
            break
        text = span['text'] + span.get('trail', '')
        body = text.lstrip() if leading else text.rstrip()
        padding += len(text) - len(body)
        if body:
            break
    return padding


def compiled_line(spans):
    parts, links = [], []
    offset = 0
    for span in spans:
        if span['kind'] not in ('text', 'link', 'external_link') or any(span.get(key) is not None for key in (
                'inline_action_group', 'inline_padding_group', 'inline_box_group', 'clipped_absolute', 'ruby', 'image')):
            return None
        text = span['text'] + span.get('trail', '')
        # A literal match against source prose is not a visible definition
        # when some of that text was compiled at zero size, in any font basis.
        if text and span.get('font_scale') == 0:
            return None
        if span['kind'] == 'link':
            if span.get('trail'):
                return None
            target = span['target']
            fragment = span.get('target_fragment')
            if fragment is not None:
                # Older Reader exports store the same destination as page#section.
                if not isinstance(fragment, str) or '#' in target:
                    return None
                target += '#' + fragment
            links.append((offset, offset + len(text), target))
        elif span['kind'] == 'external_link':
            target = span.get('target') or ''
            if (span.get('trail') or not text or not BARE_URL.fullmatch(target) or
                    ('://' in text and text != target)):
                return None
            links.append((offset, offset + len(text), target, 'external'))
        parts.append(text)
        offset += len(text)
    text = ''.join(parts)
    leading = edge_padding(spans, leading=True)
    end = len(text) - edge_padding(spans, leading=False)
    return text[leading:end], tuple((start - leading, stop - leading, *action) for start, stop, *action in links)


def source_line(source, title, trail_rule=None, *, case_sensitive_titles=False):
    plain = simple_line(source, title, trail_rule, case_sensitive_titles=case_sensitive_titles)
    if plain is not None:
        return (*plain, None)
    # Paired markers can establish exact style ranges without expanding a page.
    parts = re.split(r"('{2,})", source)
    if (len(parts) == 9 and parts[1] == parts[7] and parts[3] == parts[5]
            and {parts[1], parts[3]} == {"''", "'''"}):
        before, left, middle, right, after = parts[::2]
        text = ''.join(parts[::2])
        if not all(piece.strip() for piece in (left, middle, right)) or not PLAIN.fullmatch(text) or '://' in text:
            return None
        start = len(before)
        inner = start + len(left)
        end = inner + len(middle)
        outer_style = 'italic' if parts[1] == "''" else 'bold'
        return text, (), ((start, inner, outer_style), (inner, end, 'bold-italic'),
                          (end, end + len(right), outer_style))
    if len(parts) < 5 or len(parts) % 4 != 1:
        return None
    boundaries = []
    styles = []
    offset = len(parts[0])
    for index in range(1, len(parts), 4):
        opening, marked, closing, after = parts[index:index + 4]
        style = {"''": 'italic', "'''": 'bold', "'''''": 'bold-italic'}.get(opening)
        if opening != closing or style is None or not marked.strip():
            return None
        boundaries.extend((offset, offset + len(marked)))
        styles.append(style)
        offset += len(marked) + len(after)
    unmarked = ''.join(parts[::2])
    if LABELED_URL.search(unmarked):
        return None  # Emphasis offsets require mapping through the bracketed URL and its label.
    plain = simple_line(unmarked, title, trail_rule, case_sensitive_titles=case_sensitive_titles)
    if plain is None:
        return None
    for action in plain[1]:
        if len(action) == 4 and action[3] == 'external':
            if any(action[0] < at < action[1] for at in boundaries):
                return None  # Emphasis split the URL token in the original source.
    links = iter(LINK.finditer(unmarked))
    link = next(links, None)
    removed = trail_end = 0
    display = []
    for at in boundaries:
        while link is not None and link.end() <= at:
            removed += len(link[0]) - len(link[2] or link[1])
            trail = trail_rule.match(unmarked, link.end()) if trail_rule is not None else None
            trail_end = trail.end() if trail else link.end()
            link = next(links, None)
        if at < trail_end or (link is not None and link.start() < at):
            return None  # A boundary inside link markup or its trail changes tokenization.
        display.append(at - removed)
    runs = tuple(zip(display[::2], display[1::2], styles, strict=True))
    return (*plain, runs[0] if len(runs) == 1 else runs)


def compiled_emphasis(spans):
    """Measure visible runs, merging adjacent spans that carry the same style."""
    text = ''.join(span['text'] for span in spans)
    first = edge_padding(spans, leading=True)
    last = len(text) - edge_padding(spans, leading=False)
    offset = 0
    runs = []
    for span in spans:
        if span.get('trail'):
            return None
        start = max(offset, first)
        offset += len(span['text'])
        end = min(offset, last)
        if start >= end or not (span.get('bold') or span.get('italic')):
            continue
        if span.get('bold') and span.get('italic'):
            style = 'bold-italic'
        else:
            style = 'bold' if span.get('bold') else 'italic'
        if runs and runs[-1][1:] == (start - first, style):
            runs[-1] = (runs[-1][0], end - first, style)
        else:
            runs.append((start - first, end - first, style))
    if not runs:
        return None
    if any(a[1] == b[0] for a, b in zip(runs, runs[1:])):
        # The supported nested source shape has real prose on both sides of
        # the inner run. A truncated or unrelated style transition cannot pass.
        if not (len(runs) == 3 and runs[0][1] == runs[1][0] and runs[1][1] == runs[2][0]
                and runs[0][2] == runs[2][2] != 'bold-italic' and runs[1][2] == 'bold-italic'):
            return None
    return runs[0] if len(runs) == 1 else tuple(runs)


def source_actions_match(expected, actual):
    """Permit a span break only at the source-proved boundary between label and trail."""
    pos = 0
    for action in expected:
        if pos == len(actual):
            return False
        if len(action) == 4 and isinstance(action[3], int):
            start, end, target, split = action
            if actual[pos] == (start, split, target):
                pos += 1
                if pos == len(actual):
                    return False
                start = split
            action = (start, end, target)
        if actual[pos] != action:
            return False
        pos += 1
    return pos == len(actual)


# Reviewed Clowan:=code=, -noun-, pn and headword markers in this exact
# pages-meta-current member. These calls are not a cross-wiki grammar.
MANX_NOUN_MEMBER = 'gvwiktionary-20261001-pages-meta-current.xml.bz2'
MANX_NOUN_XML_SHA1 = 'f624470195b8747f3bd499deed8eb619bafc277c'
_MANX_NOUN_START = re.compile(
    r"\{\{=(be|br|ca|cy|de|en|eo|es|eu|ga|gd|gl|it|ku|kw|pl|pt|sv|ta|tr|vi|zza)=\}\}\n"
    r"\{\{-noun-\}\}\n\{\{pn\}\}(?: \{\{(?:m|f|fir|n)\}\})?"
    r"(?: \(\{\{p\}\}: '''\[\[[^\[\]{}<>|#\n]+\]\]'''\))?\n")

# German genitives in this same member may give a literal form, a linked
# form, or two alternatives joined by an italic "ny".
_FORM_TEXT = r"[^\[\]{}<>|:#'\n]+"
_FORM = "'''" + rf"(?:\[\[{_FORM_TEXT}\]\]|{_FORM_TEXT})" + "'''"
_CHOICES = rf"{_FORM}(?: ''ny'' {_FORM})?"
_MANX_GERMAN_NOUN_START = re.compile(
    r"\{\{=(de)=\}\}\n\{\{-noun-\}\}\n\{\{pn\}\} \{\{(?:m|f|fir|n)\}\} "
    rf"\(''gienneydagh'': {_CHOICES}, \{{\{{p\}}\}}: {_CHOICES}\)\n")


def _head_digest(text, links, emphasis):
    styles = ([emphasis] if emphasis and isinstance(emphasis[0], int) else emphasis) or []
    return hashlib.sha256(json.dumps([text,links,styles],ensure_ascii=False,separators=(',',':')).encode()).hexdigest()


def manx_noun_senses(source, title, trail_rule, case_sensitive_titles):
    """Recognize a whole, single-owner noun; don't guess across an unknown line."""
    heading = _MANX_NOUN_START.match(source) or _MANX_GERMAN_NOUN_START.match(source)
    if not heading:
        return None
    # Only expand the five verified zero-argument labels and the title on
    # this pinned production. Everything else stays literal source markup.
    line = heading[0].split('\n')[2]
    for name,label in (('m','fir.'),('f','bwo.'),('fir','fir.'),('n','n'),('p','ylrey')):
        line = line.replace('{{' + name + '}}', "''" + label + "''")
    if not PLAIN.fullmatch(title) or "''" in title:
        return None
    line = line.replace('{{pn}}', "'''" + title + "'''")
    head = source_line(line, title, trail_rule, case_sensitive_titles=case_sensitive_titles)
    if not head:
        return None
    senses = []
    marker = source[:source.index('\n')]
    for number, line in enumerate(source[heading.end():].rstrip('\n').split('\n'), 4):
        if not line.startswith('# ') or '__' in line:
            return None
        witness = source_line(line[2:].strip(), title, trail_rule, case_sensitive_titles=case_sensitive_titles)
        if witness is None:
            return None
        senses.append((marker, number, '#', *witness))
    return heading[1], senses, _head_digest(*head)


def definitions(text, title, headings, trail_rule=None, *, case_sensitive_titles=False):
    # Only inspect unambiguous source. Templates and protected or table text can
    # emit headings or consume later lines. Never assign those lines a language.
    if '#' not in text:
        return
    if '<!--' in text:
        # A complete, standalone editor comment contributes no visible content.
        # Leave its newline in place so witnesses retain the original line number.
        def remove_editor_comment(match):
            if len(match[0].splitlines()) != 1 or any(
                    marker in match[1] for marker in ('--', '{{', '}}', '[[', ']]', '{|', '|}', '__')):
                return match[0]
            return ''
        text = STANDALONE_COMMENT.sub(remove_editor_comment, text)
    if any(marker in text for marker in ('{{', '}}', '<', '>', '{|')):
        return
    # Only LF starts another wikitext line. A Unicode separator inside a
    # title or paragraph must not manufacture a heading or numbered sense.
    lines = text.split('\n')
    if '__' in text and any('__' in line and not re.fullmatch(r'#[ \t]*_+[ \t]*', line) for line in lines):
        return
    owner = None
    for number, line in enumerate(lines, 1):
        if line.startswith('==') and not line.startswith('==='):
            source_heading = line.rstrip()
            heading = HEADING.fullmatch(source_heading) or LINKED_HEADING.fullmatch(source_heading)
            owner = heading[1] if heading and heading[1] in headings else None
        if not owner or not line.startswith('#'):
            continue
        body = line.lstrip('#')
        if body.startswith((':', '*', ';')):
            continue
        list_path = line[:len(line) - len(body)]
        witness = source_line(body.strip(), title, trail_rule, case_sensitive_titles=case_sensitive_titles)
        if witness is not None:
            yield owner, number, list_path, *witness


def localized_language_codes(raw):
    """Use unambiguous MediaWiki names, registered capitals and explicitly trusted headings."""
    lines = raw.decode('utf-8').split('\n')
    if not lines or lines[0] != '# wikidict-language-registry-v2' or '# mediawiki' not in lines:
        raise ValueError('Expected a v2 language registry with MediaWiki names')
    # Each spelling needs only its sole owner, or None once two codes claim it.
    claims = {}
    candidates = {}
    local_headings = defaultdict(set)
    local_aliases = defaultdict(set)
    reviewed_aliases = []
    mediawiki = False
    for line in lines[1:]:
        fields = line.split('\t')
        if line in ('# mediawiki', '# iso-639-3'):
            mediawiki = line == '# mediawiki'
        elif fields[0] == '# reviewed-alias' and len(fields) == 5:
            reviewed_aliases.append((fields[2], fields[1]))
        elif fields[0] == '# local-heading' and len(fields) == 3:
            local_headings[fields[2]].add(fields[1])
        elif fields[0] == '# local-alias' and len(fields) == 3:
            local_aliases[fields[2]].add(fields[1])
        elif len(fields) >= 2 and not line.startswith('#'):
            code = fields[0]
            for name in fields:
                if claims.setdefault(name, code) != code:
                    claims[name] = None
            if mediawiki:
                name = fields[1]
                candidates[name] = (fields[0], name)
                initial = name[:1].upper()
                capitalized = initial + name[1:]
                if len(initial) == 1 and capitalized != name and capitalized in fields[2:]:
                    candidates[capitalized] = (fields[0], name)
    for spelling, owners in local_headings.items():
        # The native registry promotes an existing exact name. A local heading
        # cannot introduce a spelling or resolve conflicting owners.
        owner = claims.get(spelling)
        if (owner is not None and spelling != owner and owners == {owner}
                and local_aliases[spelling].issubset(owners)):
            candidates[spelling] = (owner, spelling)
    for spelling, code in reviewed_aliases:
        if claims.get(spelling) != code:
            claims[spelling] = None
    return {spelling: code for spelling, (code, primary) in candidates.items()
            if spelling and claims[spelling] == claims[primary] == code}


class _ReviewedExclusions:
    """Compare only the published exclusions with main revision text in the selected dumps."""
    def __init__(self, rows):
        self.by_id = {str(row['page_id']): row for row in rows}
        self.by_title = {row['title']: row for row in rows}
        self.seen = set()

    def observe(self, page, fields, namespace, stored_text):
        identifier = fields['id'].text if 'id' in fields else None
        title = fields['title'].text if 'title' in fields else None
        by_id = self.by_id.get(identifier)
        by_title = self.by_title.get(title)
        if by_id is None and by_title is None:
            return
        if namespace != '0' or by_id is None or by_id is not by_title:
            raise ValueError(f'Reviewed exclusion identity differs in selected XML: {identifier}:{title!r}')
        if identifier in self.seen:
            raise ValueError(f'Duplicate reviewed exclusion in selected XML: {identifier}:{title!r}')
        revisions = page.findall('{*}revision')
        if (len(revisions) != 1 or len(page.findall('{*}id')) != 1 or len(page.findall('{*}title')) != 1
                or len(page.findall('{*}ns')) != 1 or len(revisions[0].findall('{*}id')) != 1
                or revisions[0].findtext('{*}id') != str(by_id['revision_id'])):
            raise ValueError(f'Reviewed exclusion revision or identity differs in selected XML: {title!r}')
        if stored_text is None:
            raise ValueError(f'Reviewed exclusion lacks unambiguous main revision text: {title!r}')
        decoded = (stored_text.text or '').encode('utf-8')
        if hashlib.sha256(decoded).hexdigest() != by_id['decoded_source_sha256']:
            raise ValueError(f'Reviewed exclusion source digest differs in selected XML: {title!r}')
        self.seen.add(identifier)

    def finish(self):
        if len(self.seen) != len(self.by_id):
            missing = next(row for key, row in self.by_id.items() if key not in self.seen)
            raise ValueError(f'Reviewed exclusion absent from selected XML: {missing["page_id"]}:{missing["title"]!r}')


def source_page_events(stream, text_slices=None):
    """Build the source tree in one pass, preserving the Writer's main-slot bytes.
    Ordinary XML metadata keeps XML newline normalization. Only complete
    0.11 direct revision text uses the raw spelling of literal CR and CRLF.
    """
    parser = expat.ParserCreate(namespace_separator='}')
    tree = ET.TreeBuilder()
    stack, events = [], []
    prefix = '{' + EXPORT + '}'
    slot = [prefix + name for name in ('mediawiki','page','revision','text')]
    complete = False

    def qname(name):
        return '{' + name if '}' in name else name

    def main_data(chars):
        if chars == '\n':
            chars = writer_newline(parser, chunk, parser.CurrentByteIndex - feed_start)
        tree.data(chars)

    # When requested, capture only direct text events from the current parser
    # feed. GetInputContext handles a reference or UTF-8 sequence split across
    # feeds; positions refer to original bytes, not decoded character offsets.
    first_byte, escaped = None, False

    def capture_data(chars):
        nonlocal first_byte, escaped
        at = parser.CurrentByteIndex
        if first_byte is None:
            first_byte = at
        if not escaped:
            pos = at - feed_start
            escaped = (chunk[pos] if pos >= 0 else parser.GetInputContext()[0]) == 38
        main_data(chars)

    def refuse_markup(*_):
        raise ValueError('Unexpected markup in raw XML main text')

    def start(name, attrs):
        nonlocal complete, first_byte, escaped
        tag = qname(name)
        stack.append(tag)
        element = tree.start(tag, {qname(k): v for k,v in attrs.items()} if attrs else attrs)
        if len(stack) == 1:
            complete = tag == slot[0] and attrs.get('version') == '0.11'
        if len(stack) <= 2:
            events.append(('start',element))
        if complete and stack == slot:
            first_byte, escaped = None, False
            parser.CharacterDataHandler = main_data if text_slices is None else capture_data
            parser.CommentHandler = parser.ProcessingInstructionHandler = parser.StartCdataSectionHandler = refuse_markup
        elif complete and len(stack) == 5 and stack[:4] == slot:
            raise ValueError('Unexpected nested element in raw XML main text')

    def end(name):
        if complete and stack == slot:
            parser.CharacterDataHandler = tree.data
            parser.CommentHandler = parser.ProcessingInstructionHandler = parser.StartCdataSectionHandler = None
        tag = stack.pop()
        element = tree.end(tag)
        if text_slices is not None and complete and tag == slot[-1] and stack == slot[:-1]:
            text_slices[element] = (first_byte or 0, parser.CurrentByteIndex-first_byte if first_byte is not None else 0, escaped)
        if len(stack) <= 1 or tag.rpartition('}')[2] == 'page':
            events.append(('end',element))

    def refuse_dtd(*_):
        raise ValueError('Unexpected DTD in dictionary source XML')

    parser.StartElementHandler, parser.EndElementHandler = start, end
    parser.StartDoctypeDeclHandler = refuse_dtd
    parser.CharacterDataHandler = tree.data
    feed_start = 0
    try:
        while chunk := stream.read(65536):
            parser.Parse(chunk, False)
            yield from events
            events.clear()
            feed_start += len(chunk)
        parser.Parse(b'', True)
        tree.close()
        yield from events
    except expat.ExpatError as exc:
        raise ET.ParseError(str(exc)) from exc
    finally:
        # Drop callbacks that close over the parser even on an early rejection.
        parser.StartElementHandler = parser.EndElementHandler = parser.CharacterDataHandler = None


def _xml_id(text):
    digits = text.lstrip('0') if text and text.isascii() and text.isdecimal() else ''
    n = int(digits) if 0 < len(digits) <= 20 else 0
    return n if n < 1 << 64 else 0


def _export_revision_id(rev, id_tag, page_id, required):
    ids = rev.findall('{*}id') if rev is not None else ()
    if not ids and not required:
        return None  # Older partial XML can lack a revision identity.
    if len(ids) == 1 and ids[0].tag == id_tag and not len(ids[0]):
        n = _xml_id((ids[0].text or '').strip(' \t\r\n'))
        if n:
            return n
    raise ValueError(f'Missing, invalid or ambiguous XML revision ID for page {page_id}')


def _revision_contributor(rev, prefix, page_id):
    # REVISIONUSER takes the direct username (even when empty), else IP.
    # Never log either spelling, and do not accept a same-name foreign field.
    def child(node, local):
        items = node.findall('{*}' + local)
        if not items:
            return None
        if len(items) != 1 or items[0].tag != prefix + local:
            raise ValueError(f'Ambiguous XML revision contributor at page ID {page_id}')
        return items[0]

    actor = child(rev, 'contributor')
    if actor is None:
        return b''
    name, ip = child(actor, 'username'), child(actor, 'ip')
    for field in (name, ip):
        if field is not None and (len(field) or ('deleted' in actor.attrib and field.text)):
            raise ValueError(f'Invalid XML revision contributor at page ID {page_id}')
    field = name if name is not None else ip
    return (field.text or '').encode() if field is not None else b''


def xml_site_child(owner, name):
    matches = [el for el in owner if el.tag.rpartition('}')[2] == name]
    if len(matches) != 1 or matches[0].tag != '{'+EXPORT+'}'+name:
        raise ValueError('Missing or ambiguous XML siteinfo ' + name)
    return matches[0]


def xml_namespace_rows(site):
    for row in xml_site_child(site, 'namespaces'):
        key = row.get('key', '')
        if (row.tag != '{'+EXPORT+'}namespace' or len(row)
                or not re.fullmatch(r'0|-?[1-9][0-9]{0,9}', key)):
            raise ValueError('Invalid XML namespace declaration')
        yield int(key), row.text or '', row.get('case')


def check_site_namespaces(site, registry):
    """Compare only declarations owned by the dated XML, never API aliases or roles."""
    database = xml_site_child(site, 'dbname')
    if len(database) or database.text != registry.wiki:
        raise ValueError('XML site database differs from selected edition')
    seen = set()
    for ns, name, case in xml_namespace_rows(site):
        if (ns in seen or ns not in registry.routes or registry.routes[ns][0] != name
                or case != registry.case_by_id[ns]):
            raise ValueError(f'XML namespace {ns} differs from selected registry or is repeated')
        seen.add(ns)
    if seen != registry.routes.keys():
        raise ValueError('XML namespace declarations omit selected registry IDs')


def matches_export_sha1(declared, observed):
    return bool(declared and re.fullmatch('[0-9a-z]{1,31}', declared) and int(declared, 36) == observed)


class RevisionMetadataMismatch(ValueError):
    """A decoded current revision disagrees with a size or digest in its own export."""
    issue = None
    member = None


class RevisionDifferences:
    """Bounded examples; count an affected revision once even when several fields disagree."""
    def __init__(self):
        self.fields, self.witnesses = Counter(), Counter()
        self.examples = []
        self.last_page = None
        self.pages = 0

    def record(self, issue):
        page, field = issue['page_id'], issue['field']
        self.fields[field] += 1
        if page != self.last_page:
            self.last_page = page
            self.pages += 1
            if self.pages <= 20:
                self.examples.append(dict(page_id=page, revision_id=issue['revision_id'],
                                          namespace=issue['namespace'], differences={}))
        row = self.examples[-1] if self.pages <= 20 else None
        if row is not None:
            row['differences'][field] = dict(declared=issue['declared'], observed=issue['observed'])
        for key in ('matching_body_sha1', 'without_final_lf_sha1'):
            if key in issue:
                self.witnesses[key] += 1
                if row is not None:
                    row[key] = issue[key]

    def summary(self):
        return dict(mismatched_pages=self.pages, mismatched_fields=dict(self.fields), examples=self.examples,
                    size_disagreements_with_both_hashes_matched=self.witnesses['matching_body_sha1'],
                    hash_disagreements_matching_without_final_lf=self.witnesses['without_final_lf_sha1'])


class SourcePageAudit:
    """Consume source page identities in place, independent of a Reader or sense database."""
    def __init__(self, producer_page_ids=None):
        self._producer_page_ids = producer_page_ids
        self.namespace_authority = producer_page_ids.registry if producer_page_ids is not None else None
        self.namespace_rows = {}
        self.redirect_rows = {}
        self.source_availability = {}
        self.main_text_rows = {}
        self.matched_main_text_size_rows = self.matched_main_text_bytes = self.stored_main_text_bytes = 0
        self.matched_main_text_sha1_rows = 0
        self.matched_revision_sha1_rows = self.matched_non_wikitext_revision_sha1_rows = 0
        self.xml_other_model_source_rows = 0 if producer_page_ids is not None else None

    def read_member(self, xml, edition, bounds=None, id_masks=None, revision_bands=None, *, visit=None, original_slices=None, review_sums=None,
                    indexed_page=None, on_revision_mismatch=None, collect_sql_rows=None, measure_original=False, redirect_graph=None):
        # A diagnostic census may finish reading an original input, but it
        # still fails at EOF. Never feed questionable rows to a producer join,
        # a publication source witness, or a Reader checkpoint.
        if on_revision_mismatch is not None and any(x is not None for x in
                (self._producer_page_ids, visit, original_slices, indexed_page, collect_sql_rows)):
            raise ValueError('Revision diagnostics require a standalone source census')
        mismatches = 0

        def mismatch(field, expected, observed, label, **evidence):
            nonlocal mismatches
            issue = dict(page_id=page_id, revision_id=revision_id, namespace=int(ns), field=field,
                         declared=expected, observed=observed)
            issue.update((key, value) for key, value in evidence.items() if value is not None)
            if on_revision_mismatch is None:
                error = RevisionMetadataMismatch(f'Stored {label} differs in selected XML: {title!r} '
                    f'({edition} page {page_id}, revision {revision_id}; declared {expected}, observed {observed})')
                error.issue = issue
                raise error
            mismatches += 1
            on_revision_mismatch(issue)

        slices = {} if original_slices is not None or review_sums is not None else None
        events = source_page_events(xml, slices)
        _, root = next(events)
        if root.tag.rpartition('}')[2] != 'mediawiki':
            raise ValueError('Expected a MediaWiki export root')
        namespace = root.tag.rpartition('}')[0]
        prefix = namespace + '}' if namespace else ''
        rev_tag, model_tag, format_tag, text_tag = (prefix + name for name in ('revision', 'model', 'format', 'text'))
        complete_export = (root.tag == '{http://www.mediawiki.org/xml/export-0.11/}mediawiki'
                           and root.get('version') == '0.11')
        if self.namespace_authority is not None and not complete_export:
            raise ValueError('Namespace declaration comparison requires a complete 0.11 export')
        measure_original = measure_original or collect_sql_rows is not None
        if measure_original and (self._producer_page_ids is not None or not complete_export):
            raise ValueError('Original source comparison requires the complete 0.11 export')
        if redirect_graph is not None and (not complete_export or id_masks is None):
            raise ValueError('Redirect graph requires a complete export with distinct XML page IDs')
        timestamp_tag = prefix + 'timestamp'
        content_tag, page_tag, id_tag = (prefix + name for name in ('content','page','id'))
        # A complete 0.11 export gives these identity fields a specific owner.
        # Never let the first local-name match decide a title, namespace or edge.
        check_owners = complete_export or self._producer_page_ids is not None
        identity_tags = {name:prefix + name for name in ('title','ns','id','redirect')} if check_owners else {}
        case_sensitive_titles = None
        site_tag, db_tag = prefix + 'siteinfo', prefix + 'dbname'
        # The 0.11 export declares its own database in the first direct
        # siteinfo. Require it even if this part has zero pages. Older partial
        # snapshots without that declaration can still supply scoped evidence.
        if complete_export:
            event, first = next(events)
            if event != 'start' or first.tag != site_tag:
                raise ValueError(f'Missing XML site database before pages for {edition!r}')
        saw_siteinfo = False
        for event, page in events:
            if event == 'end' and page.tag == site_tag and page in root:
                # The selected filename and hash identify a member, not the
                # database its bytes describe. Check each part, even if empty.
                names = page.findall(db_tag)
                if saw_siteinfo or ((complete_export or names) and
                        (len(names) != 1 or len(names[0]) or names[0].text != edition)):
                    raise ValueError(f'XML site database differs from selected edition {edition!r}')
                if self.namespace_authority is not None:
                    check_site_namespaces(page, self.namespace_authority)
                    case_sensitive_titles = self.namespace_authority.case_by_id[0] == 'case-sensitive'
                if redirect_graph is not None:
                    redirect_graph.declarations(xml_namespace_rows(page))
                saw_siteinfo = True
                continue
            if event != 'end' or page.tag.rsplit('}', 1)[-1] != 'page':
                continue
            if bounds and page.tag != page_tag:
                raise ValueError(f'XML page ID has no export page owner in selected range {bounds}')
            if check_owners and page.tag != page_tag:
                raise ValueError('XML page does not belong to the declared export namespace')
            if case_sensitive_titles is None:
                # Look up the main namespace once per authenticated dump member.
                main = root.findall("{*}siteinfo/{*}namespaces/{*}namespace[@key='0']")
                case_sensitive_titles = len(main) == 1 and main[0].get('case') == 'case-sensitive'
            # Legacy partial captures lack the full export declaration. Preserve
            # their previous first-field handling (and the existing shard ID guard).
            fields = {}
            for child in page:
                key = child.tag.rpartition('}')[2]
                if bounds and key == 'id' and (child.tag != id_tag or key in fields or len(child)):
                    raise ValueError(f'Ambiguous XML page ID in selected range {bounds}')
                if key in identity_tags and (child.tag != identity_tags[key] or key in fields or len(child)):
                    raise ValueError(f'Ambiguous or misowned XML page {key}')
                if key == 'revision' and check_owners and (child.tag != rev_tag or key in fields):
                    raise ValueError('Ambiguous or misowned XML revision ID owner')
                fields.setdefault(key, child)
            if check_owners or bounds:
                identity = fields.get('id')
                value = identity.text if identity is not None else None
                page_id = _xml_id(value)
                if not page_id or (bounds and not bounds[0] <= page_id <= bounds[1]):
                    raise ValueError('Missing, invalid or out-of-range XML page ID' + (f' (selected range {bounds})' if bounds else ''))
                if id_masks is not None:
                    mark_page_id(id_masks, page_id >> 10, page_id, 'XML')
            ns = fields['ns'].text if 'ns' in fields else None
            # Each page contributes once, even if none of its definitions is
            # eligible. Namespace spelling is shared by many pages.
            if ns not in self.namespace_rows:
                if ns is None or not re.fullmatch(r'0|[1-9][0-9]{0,9}', ns) or int(ns) >= 2**32:
                    raise ValueError('Invalid source page namespace')
                self.namespace_rows[ns] = 0
            self.namespace_rows[ns] += 1
            if 'redirect' in fields:
                if not fields['redirect'].get('title') or len(page.findall('{*}redirect')) != 1:
                    raise ValueError('Invalid XML page redirect')
                self.redirect_rows[ns] = self.redirect_rows.get(ns, 0) + 1
            if redirect_graph is not None:
                title = fields.get('title')
                redirect_graph.page(page_id, int(ns), title.text if title is not None else None,
                                    fields['redirect'].get('title') if 'redirect' in fields else None)
            measured_size = slot = None
            other_slot = False
            # Never infer main source availability from a secondary slot.
            # Only standard wikitext can carry the decoded-size proof.
            rev = fields.get('revision')
            # pages-meta-current supplies one revision, not a history. Require
            # its own identity even for suppressed/non-main rows without an index.
            if check_owners:
                revision_id = _export_revision_id(rev, id_tag, page_id, complete_export)
                if revision_bands is not None and revision_id is not None:
                    observe_current_revision(revision_bands, revision_id, source='XML')
            texts = rev.findall(text_tag) if rev is not None and rev.tag == rev_tag and (check_owners or len(page.findall(rev_tag)) == 1) else ()
            if measure_original and len(texts) > 1:
                raise ValueError(f'Ambiguous original main text at page ID {page_id}')
            text = texts[0] if len(texts) == 1 and len(texts[0]) == 0 else None
            # The Writer routes by the decoded model of the direct main slot.
            # Secondary content, a contributor field, or a matching namespace
            # histogram must never stand in for that page's own model.
            content_model = timestamp = contributor = None
            if complete_export and (self._producer_page_ids is not None or measure_original):
                models = rev.findall('{*}model')
                if len(models) != 1 or models[0].tag != model_tag or len(models[0]) or not models[0].text:
                    raise ValueError(f'Missing or ambiguous XML content model at page ID {page_id}')
                content_model = models[0].text.encode('utf-8')
                if self._producer_page_ids is not None:
                    times = rev.findall('{*}timestamp')
                    if len(times) != 1 or times[0].tag != timestamp_tag or len(times[0]) or not times[0].text:
                        raise ValueError(f'Missing or ambiguous XML revision timestamp at page ID {page_id}')
                    timestamp = times[0].text.encode('utf-8')
                    contributor = _revision_contributor(rev, prefix, page_id)
            else:
                models = rev.findall(model_tag) if text is not None else ()
            stored = False
            if text is not None:
                size = text.get('bytes')
                withheld = 'deleted' in text.attrib or 'location' in text.attrib
                # Legacy <text/> is a present empty source. An empty tag
                # claiming external bytes cannot witness a fallback or DAL1.
                stored = not withheld and (bool(text.text) or size in (None, '0'))
                formats = rev.findall(format_tag)
                standard = (len(models) == len(formats) == 1 and models[0].text == 'wikitext'
                            and formats[0].text == 'text/x-wiki')
                single_stored_slot = complete_export and stored and rev.find(content_tag) is None
                preserve = text.get('{http://www.w3.org/XML/1998/namespace}space') == 'preserve'
                revision_proof = single_stored_slot and standard and size is not None and preserve
                # In the standalone source comparison, a single CSS, Scribunto,
                # JSON, etc. slot is also the whole revision (RevisionSlots::computeSha1).
                # This does not extend the Writer's wikitext size proof or count an
                # auxiliary-slot aggregate as a hash of the delivered main body.
                source_revision = (measure_original and single_stored_slot and (preserve or (text.text is None and size == '0'))
                                   and len(formats) == 1 and not len(formats[0]) and bool(formats[0].text))
                # The direct text attribute describes only the main slot, including
                # empty stored text and non-wikitext. A revision with auxiliary slots
                # may have an aggregate digest that does not describe any one slot.
                slot_hash = text.get('sha1') if complete_export and stored else None
                slot_size = canonical_slot_size(size) if complete_export and (stored or measure_original) else None
                if measure_original and size is not None and slot_size is None:
                    raise ValueError(f'Invalid original main text byte declaration at page ID {page_id}')
                if not stored:
                    slot_size = None  # A stub's number describes bytes not present here.
                if revision_proof or slot_hash or slot_size is not None or (measure_original and stored):
                    revision_hash = None
                    if revision_proof or source_revision:
                        hashes = rev.findall(prefix + 'sha1')
                        if len(hashes) > 1 or (hashes and len(hashes[0])):
                            raise ValueError('Invalid stored revision SHA-1 element')
                        if hashes and 'deleted' not in hashes[0].attrib:
                            revision_hash = hashes[0].text
                    value = text.text or ''
                    payload = value.encode('utf-8') if slot_hash or revision_hash or not value.isascii() else None
                    title = fields['title'].text if 'title' in fields else None
                    length = len(value) if payload is None else len(payload)
                    # Authenticate the two independent declarations against the
                    # same delivered bytes even when the size check fails first.
                    digest = int.from_bytes(hashlib.sha1(payload).digest(), 'big') if slot_hash or revision_hash else None
                    if (revision_proof or slot_size is not None) and slot_size != length:
                        witness = None
                        if revision_proof and slot_size is not None and all(
                                matches_export_sha1(h, digest) for h in (slot_hash, revision_hash)):
                            witness = dict(slot=slot_hash, revision=revision_hash, observed=f'{digest:040x}')
                        mismatch('bytes', size, length, 'revision size', matching_body_sha1=witness)
                    if measure_original and stored:
                        self.stored_main_text_bytes += length
                    if measure_original and slot_size == length:
                        self.matched_main_text_size_rows += 1
                        self.matched_main_text_bytes += length
                    if revision_proof:
                        measured_size = length
                    if slot_hash or revision_hash:
                        for checksum, field, label in ((slot_hash, 'slot_sha1', 'main text'), (revision_hash, 'revision_sha1', 'revision')):
                            if not checksum:
                                continue
                            if not matches_export_sha1(checksum, digest):
                                without_lf = None
                                if (field == 'slot_sha1' and revision_proof and revision_hash and
                                        slot_size == length and payload.endswith(b'\n')):
                                    # Some original redirects count their final LF but both
                                    # digests omit it. Explain the rejection, never use the
                                    # shorter body. Hash a view, only on a contradictory row.
                                    shortened = hashlib.sha1(memoryview(payload)[:-1]).digest()
                                    alternate = int.from_bytes(shortened, 'big')
                                    if matches_export_sha1(slot_hash, alternate) and matches_export_sha1(revision_hash, alternate):
                                        without_lf = dict(slot=slot_hash, revision=revision_hash, observed=shortened.hex(),
                                                          declared_bytes=size, delivered_bytes=length)
                                mismatch(field, checksum, f'{digest:040x}', label+' SHA-1', without_final_lf_sha1=without_lf)
                            elif field == 'slot_sha1':
                                self.matched_main_text_sha1_rows += 1
                            else:
                                self.matched_revision_sha1_rows += 1
                                if source_revision and content_model != b'wikitext':
                                    self.matched_non_wikitext_revision_sha1_rows += 1
                    del payload
                # For a paired current export the Writer's has_source bit is
                # model-independent, including CSS, JS and Scribunto inputs.
                # Do not extend wikitext size/checksum or lexical evidence.
                if withheld or text.text or size == '0':
                    if standard:
                        slot = 1 if withheld else 0
                    elif content_model is not None and content_model != b'wikitext':
                        other_slot = True
            if slices is not None:
                if len(texts) > 1:
                    raise ValueError(f'Ambiguous original main text at page ID {page_id}')
                start, length, decode = slices.pop(text) if text is not None else (0, 0, False)
                if length and not stored:
                    raise ValueError(f'Unavailable original main text carries bytes at page ID {page_id}')
                if original_slices is not None:
                    original_slices.observe(page_id, revision_id, start, length, decode)
                if review_sums is not None:
                    shape, absolute = review_sums
                    shape.observe(page_id, revision_id, 0, length, stored, decode)
                    absolute.observe(page_id, revision_id, start, length, stored, decode)
            if measure_original:
                disposition = ('missing' if text is None else 'suppressed' if 'deleted' in text.attrib else
                               'external' if 'location' in text.attrib else 'stored' if stored else 'stub')
                self.main_text_rows[disposition] = self.main_text_rows.get(disposition, 0) + 1
                title = fields.get('title')
                if title is None or not title.text:
                    raise ValueError('XML page lacks a source title')
            if collect_sql_rows is not None:
                collect_sql_rows.add(page_id, int(ns), title.text.encode(),
                                     fields['redirect'].get('title').encode() if 'redirect' in fields else None, revision=revision_id,
                                     content_model=content_model, timestamp=timestamp, has_source=stored, revision_size=measured_size)
            if self._producer_page_ids is not None:
                title = fields.get('title')
                if title is None or not title.text:
                    raise ValueError('XML page lacks a source title for producer comparison')
                target = fields['redirect'].get('title').encode('utf-8') if 'redirect' in fields else None
                title_bytes = title.text.encode('utf-8')
                indexed_source = self._producer_page_ids.take(page_id, int(ns), title_bytes, target, revision=revision_id,
                                                             content_model=content_model, timestamp=timestamp, contributor=contributor, verify_size=complete_export, revision_size=measured_size)
                if (slot is not None or other_slot) and indexed_source != stored:
                    raise ValueError(f'XML source availability differs from producer index at page ID {page_id} in namespace {ns}')
                if indexed_page is not None:
                    indexed_page(title_bytes, int(ns), indexed_source)
                if other_slot:
                    self.xml_other_model_source_rows += 1
            if slot is not None:
                pair = self.source_availability.get(ns)
                if pair is None:
                    pair = self.source_availability[ns] = [0, 0]
                pair[slot] += 1
            if visit is not None:
                eligible = (stored and (not models or (len(models) == 1 and models[0].text == 'wikitext'))
                            and (not formats or (len(formats) == 1 and formats[0].text == 'text/x-wiki')))
                visit(page, fields, ns, text, stored, eligible, case_sensitive_titles,
                      page_id if complete_export else None, revision_id if complete_export else None)
            root.remove(page)
        if mismatches:
            raise RevisionMetadataMismatch(f'{edition}: {mismatches} revision metadata fields disagree with the selected XML')


class SourceDefinitions(SourcePageAudit):
    def __init__(self, database, root, dumps, registry=None, checkpoint=None, *, fallback_titles=None, reviewed_exclusions=None, track_main_redirects=False,
                 producer_page_ids=None, manifest=None):
        super().__init__(producer_page_ids)
        self.owns_db = checkpoint is None
        self.db = sqlite3.connect(database) if self.owns_db else checkpoint.db
        self.heading_pairs = ()
        self.chr_body_images = {}
        self.chr_body_image_binding = None
        self.matched_example = None
        self.track_main_redirects = track_main_redirects
        # Most Reader titles can have no source witness (e.g. template-only
        # pages). A fixed occupancy table avoids SQLite calls for definite
        # misses. Collisions still go through the exact title/owner query.
        self._source_title_buckets = bytearray(65536)
        self.xml_page_ids_index_sha256 = None
        self.xml_redirect_edges = None
        self.xml_indexed_revision_rows = None
        self.xml_indexed_model_rows = None
        self.xml_indexed_timestamp_rows = self.xml_indexed_contributor_rows = None
        self.xml_indexed_size_rows = None
        self.xml_indexed_availability_rows = None
        expected_redirects = len(producer_page_ids.redirects) if producer_page_ids is not None else None
        try:
            if producer_page_ids is not None and producer_page_ids.index_sha256 is None:
                raise ValueError('Missing sealed producer index for XML page IDs')
            if manifest is None:
                manifest = json.loads((root / 'complete.json').read_bytes())
            # The intake has already parsed and authenticated these exact JSONL
            # rows. Consume the transient sets while indexing the selected XML;
            # do not create a full corpus title database just to prove membership.
            self.xml_fallback_pages = None
            self._pending_fallback = {}
            if fallback_titles is not None:
                count = sum(map(len, fallback_titles.values()))
                if count != manifest['fallback_pages']:
                    raise ValueError('XML fallback page inventory differs from publication')
                stored = manifest['publication_files'][manifest['fallback_report']]
                self.xml_fallback_pages = dict(pages=count, report_sha256=stored['sha256'], stored_main_source_pages=count)
                self._pending_fallback = {str(ns): titles for ns, titles in fallback_titles.items()}
                fallback_titles.clear()
            self._exclusions = None
            self.xml_reviewed_exclusions = None
            if reviewed_exclusions is not None:
                self._exclusions = _ReviewedExclusions(reviewed_exclusions)
                self.xml_reviewed_exclusions = dict(pages=len(reviewed_exclusions), stored_main_source_pages=len(reviewed_exclusions),
                    review_sha256=manifest['publication_files']['reviewed-nonlexical.json']['sha256'])
            if (manifest.get('status') == 'empty' and manifest.get('blobs') == 0 and
                    'languages.tsv' not in manifest.get('publication_files', {})):
                # A catalogless empty publication has no language headings.
                # Check the real inventory first; an unlisted catalog or blob
                # must not be interpreted as an empty selection.
                validate_publication_inventory(root, manifest)
                headings = set()
            else:
                headings = set(language_headings(read_language_catalog(root / 'languages.tsv')))
            self.codes = {}
            self.trail_rule = None
            self.registry_sha256 = None
            if registry is not None:
                raw = registry.read_bytes()
                self.registry_sha256 = hashlib.sha256(raw).hexdigest()
                if self.registry_sha256 != manifest['build_inputs'].get('auxiliary_snapshot_sha256', {}).get('language-registry'):
                    raise ValueError('Language registry differs from the selected build input')
                self.codes = localized_language_codes(raw)
                self.trail_rule = registry_link_trail(raw)
                headings.update(self.codes)
            members = {}
            for wiki, date, name, size, sha1 in manifest['build_inputs']['files']:
                if '-pages-meta-current' not in name or not re.search(r'\.xml(?:-p[0-9]+p[0-9]+)?\.bz2$', name):
                    continue
                if (wiki != manifest['edition'] or date != manifest['date']
                        or not name.startswith(f'{wiki}-{date}-pages-meta-current')):
                    raise ValueError('XML dump member belongs to a different edition or generation: ' + name)
                if name in members:
                    raise ValueError('Repeated selected XML dump member: ' + name)
                members[name] = (size, sha1)
            if not members or len(dumps) != len(members) or {path.name for path in dumps} != members.keys():
                raise ValueError('Expected every selected XML dump member exactly once')
            # Do not infer provider behavior from a date or template spelling.
            # Every compressed byte must still pass the existing digest check.
            self.manx_noun_source = (manifest['edition'] == 'gvwiktionary' and manifest['date'] == '20261001' and
                len(members) == 1 and members.get(MANX_NOUN_MEMBER, (0,None))[1] == MANX_NOUN_XML_SHA1)
            if self.manx_noun_source:
                reviewed = json.loads(REVIEWED_SOURCE_PAGE_COUNTS.read_bytes())
                self.noun_headings = reviewed['single_xml_members'][MANX_NOUN_MEMBER]['direct_noun_headings']
            if chr_body_image_member(manifest):
                raw = CHR_BODY_IMAGE_ORACLE.read_bytes()
                self.chr_body_images = load_chr_body_images(raw)
                self.chr_body_image_binding = CHR_BODY_IMAGE_ORACLE_SHA256
                self._pending_body_images = set(self.chr_body_images)
            empty_xml = manifest.get('status') == 'empty' and len(members) == 1
            self.single_empty_xml = None
            ranges = selected_page_ranges(members)
            self.namespace_headers = None
            if self.namespace_authority is not None:
                self.namespace_headers = dict(registry_sha256=self.namespace_authority.sha256,
                    namespaces_per_member=len(self.namespace_authority.routes), member_sha1={k:v[1] for k,v in members.items()})
            if checkpoint is not None and checkpoint.get('source_index'):
                if checkpoint.get('chr_body_image_binding') != self.chr_body_image_binding:
                    raise ValueError('Source checkpoint Cherokee body image oracle differs')
                if self.chr_body_images and {t for t, in self.db.execute('SELECT title FROM chr_body_image')} != self.chr_body_images.keys():
                    raise ValueError('Source checkpoint Cherokee body image cohort differs')
                if checkpoint.get('source_xml_namespace_headers') != self.namespace_headers:
                    raise ValueError('Source checkpoint XML namespace declarations differ')
                if manifest['edition'] == 'huwiktionary':
                    saved = self.db.execute('SELECT pairs FROM heading_case').fetchone()
                    self.heading_pairs = json.loads(saved[0]) if saved else ()
                self.xml_page_ids_index_sha256 = checkpoint.get('xml_page_ids_index_sha256')
                if self.xml_page_ids_index_sha256 != (producer_page_ids.index_sha256 if producer_page_ids is not None else None):
                    raise ValueError('Source checkpoint XML page ID comparison differs')
                if bool(checkpoint.get('track_main_redirects')) != track_main_redirects:
                    raise ValueError('Source checkpoint XML redirect target scope differs')
                receipt = checkpoint.get('single_empty_xml')
                if empty_xml:
                    name,(size,sha1) = next(iter(members.items()))
                    if (not isinstance(receipt, dict) or set(receipt) != {'name','bytes','sha1','sha256'} or
                            (receipt['name'],receipt['bytes'],receipt['sha1']) != (name,size,sha1) or
                            type(receipt['bytes']) is not int or not isinstance(receipt['sha256'], str) or
                            not re.fullmatch('[0-9a-f]{64}', receipt['sha256'])):
                        raise ValueError('Invalid source checkpoint empty XML archive')
                    self.single_empty_xml = receipt
                elif receipt is not None:
                    raise ValueError('Unexpected empty XML archive in source checkpoint')
                saved_exclusions = checkpoint.get('xml_reviewed_exclusions')
                if saved_exclusions != self.xml_reviewed_exclusions or (saved_exclusions is not None and
                        any(type(saved_exclusions[k]) is not int for k in ('pages','stored_main_source_pages'))):
                    raise ValueError('Source checkpoint XML exclusion evidence differs')
                self._exclusions = None
                saved = checkpoint.get('xml_fallback_pages')
                if saved != self.xml_fallback_pages or (saved is not None and
                        any(type(saved[k]) is not int for k in ('pages','stored_main_source_pages'))):
                    raise ValueError('Source checkpoint XML fallback evidence differs')
                self._pending_fallback.clear()
                self.inputs = {p.name: members[p.name][1] for p in dumps}
                self.matched_example = checkpoint.get('matched_example')
                self.namespace_rows = checkpoint.get('source_namespace_rows')
                self.redirect_rows = checkpoint.get('source_redirect_rows')
                if self.namespace_rows is None:
                    raise ValueError('Source checkpoint lacks XML namespace counts')
                if (not isinstance(self.redirect_rows, dict) or any(ns not in self.namespace_rows or
                        type(n) is not int or not 0 < n <= self.namespace_rows[ns] for ns, n in self.redirect_rows.items())):
                    raise ValueError('Invalid source checkpoint XML redirect counts')
                self.xml_distinct_page_id_rows = checkpoint.get('xml_distinct_page_id_rows')
                count = self.xml_distinct_page_id_rows
                total = sum(self.namespace_rows.values())
                if type(count) is not int or not 0 <= count <= total or (producer_page_ids is not None and count != total):
                    raise ValueError('Invalid source checkpoint XML distinct page ID count')
                self.xml_redirect_edges = checkpoint.get('xml_redirect_edges')
                if (type(self.xml_redirect_edges) is not type(expected_redirects)
                        or self.xml_redirect_edges != expected_redirects
                        or (expected_redirects is not None and expected_redirects != sum(self.redirect_rows.values()))):
                    raise ValueError('Source checkpoint XML redirect comparison differs')
                self.source_availability = checkpoint.get('source_availability')
                if not isinstance(self.source_availability, dict) or any(
                        ns not in self.namespace_rows or not isinstance(pair, list) or len(pair) != 2
                        or any(type(n) is not int or n < 0 for n in pair)
                        or not 0 < sum(pair) <= self.namespace_rows[ns] for ns, pair in self.source_availability.items()):
                    raise ValueError('Invalid source checkpoint XML availability counts')
                stored_rows = sum(pair[0] for pair in self.source_availability.values())
                self.matched_revision_sha1_rows = checkpoint.get('matched_revision_sha1_rows')
                if (type(self.matched_revision_sha1_rows) is not int or
                        not 0 <= self.matched_revision_sha1_rows <= stored_rows):
                    raise ValueError('Invalid source checkpoint XML revision checksum count')
                self.matched_main_text_sha1_rows = checkpoint.get('matched_main_text_sha1_rows')
                withheld_rows = sum(pair[1] for pair in self.source_availability.values())
                if (type(self.matched_main_text_sha1_rows) is not int or
                        not 0 <= self.matched_main_text_sha1_rows <= total - withheld_rows):
                    raise ValueError('Invalid source checkpoint XML main text checksum count')
                expected_rows = sum(map(sum, self.source_availability.values())) if producer_page_ids is not None else None
                self.xml_indexed_availability_rows = checkpoint.get('xml_indexed_availability_rows')
                if (type(self.xml_indexed_availability_rows) is not type(expected_rows)
                        or self.xml_indexed_availability_rows != expected_rows):
                    raise ValueError('Source checkpoint XML source availability comparison differs')
                self.xml_indexed_revision_rows = checkpoint.get('xml_indexed_revision_rows')
                n = self.xml_indexed_revision_rows
                if (producer_page_ids is None and n is not None or
                        producer_page_ids is not None and (type(n) is not int or not self.matched_revision_sha1_rows <= n <= sum(self.namespace_rows.values()))):
                    raise ValueError('Invalid source checkpoint XML revision identity count')
                self.xml_indexed_size_rows = checkpoint.get('xml_indexed_size_rows')
                sizes = self.xml_indexed_size_rows
                if (producer_page_ids is None and sizes is not None or producer_page_ids is not None and
                        (type(sizes) is not int or not 0 <= sizes <= min(n, producer_page_ids.size_proof_rows, stored_rows))):
                    raise ValueError('Invalid source checkpoint XML revision size comparison')
                self.xml_indexed_model_rows = checkpoint.get('xml_indexed_model_rows')
                models = self.xml_indexed_model_rows
                if (producer_page_ids is None and models is not None or producer_page_ids is not None and
                        (type(models) is not int or not max(sizes, self.matched_revision_sha1_rows, self.matched_main_text_sha1_rows) <= models <= n)):
                    raise ValueError('Invalid source checkpoint XML content model comparison')
                self.xml_indexed_contributor_rows = checkpoint.get('xml_indexed_contributor_rows')
                if type(self.xml_indexed_contributor_rows) is not type(models) or self.xml_indexed_contributor_rows != models:
                    raise ValueError('Invalid source checkpoint XML revision contributor comparison')
                self.xml_indexed_timestamp_rows = checkpoint.get('xml_indexed_timestamp_rows')
                # Both checks apply to the same full-format paired rows. Do
                # not synthesize timestamp evidence from an older model count.
                if type(self.xml_indexed_timestamp_rows) is not type(models) or self.xml_indexed_timestamp_rows != models:
                    raise ValueError('Invalid source checkpoint XML revision timestamp comparison')
                other = checkpoint.get('xml_other_model_source_rows')
                if (producer_page_ids is None and other is not None or producer_page_ids is not None and
                        (type(other) is not int or not 0 <= other <= min(models-max(sizes, self.matched_revision_sha1_rows),
                            sum(self.namespace_rows.values())-expected_rows))):
                    raise ValueError('Invalid source checkpoint non-wikitext availability comparison')
                self.xml_other_model_source_rows = other
                for title, in self.db.execute('SELECT DISTINCT title FROM sense'):
                    self._source_title_buckets[hash(title) % len(self._source_title_buckets)] = 1
                self._producer_page_ids = None
                self.has_definitions = self.db.execute('SELECT 1 FROM sense LIMIT 1').fetchone() is not None
                return
            if checkpoint is not None:
                self.db.execute('BEGIN IMMEDIATE')
            if track_main_redirects:
                # Only the main redirect subset needs exact target lookup. Reuse
                # the source-index transaction, without storing ordinary titles or XML.
                self.db.execute('CREATE TABLE xml_main_redirect(title TEXT PRIMARY KEY,target TEXT) WITHOUT ROWID')
            if manifest['edition'] == 'huwiktionary':
                self.db.execute('CREATE TABLE heading_case (id INTEGER PRIMARY KEY CHECK(id=1), pairs TEXT NOT NULL, '
                                'matched INTEGER NOT NULL DEFAULT 0, mask INTEGER NOT NULL DEFAULT 0, seen INTEGER NOT NULL DEFAULT 0)')
            if self.chr_body_images:
                self.db.execute('CREATE TABLE chr_body_image(title TEXT PRIMARY KEY, records INTEGER NOT NULL DEFAULT 0, '
                                'sections INTEGER NOT NULL DEFAULT 0, file_actions INTEGER NOT NULL DEFAULT 0, '
                                'images INTEGER NOT NULL DEFAULT 0, matches INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID')
            self.db.execute('CREATE TABLE sense (title, owner, code, line, list_path, text, links, emphasis, page, revision, noun_organized INTEGER, noun_head_sha TEXT, matched INTEGER DEFAULT 0)')
            self.inputs = {}
            # IDs belong to the wiki, not to a namespace or a dump member.
            # The paired path already consumes each ID exactly once.
            id_masks = {} if producer_page_ids is None else None
            revision_bands = {} if producer_page_ids is None else None
            for path in dumps:
                with path.open('rb') as raw:
                    size, expected = members[path.name]
                    if path.stat().st_size != size:
                        raise ValueError(f'Dump size differs: {path.name}')
                    reader = CompressedDigestReader(raw, sha256=empty_xml)
                    with bz2.BZ2File(reader) as xml:
                        try:
                            self._read_pages(xml, headings, manifest['edition'], ranges.get(path.name), id_masks, revision_bands)
                        except RevisionMetadataMismatch as error:
                            error.member = [manifest['edition'],manifest['date'],path.name,size,expected]
                            raise
                    if reader.digest.hexdigest() != expected:
                        raise ValueError(f'Dump SHA-1 differs: {path.name}')
                    if empty_xml:
                        self.single_empty_xml = dict(name=path.name, bytes=size, sha1=expected, sha256=reader.strong.hexdigest())
                    self.inputs[path.name] = expected
            if self.chr_body_images and self._pending_body_images:
                raise ValueError(f'Missing Cherokee body image sources: {sorted(self._pending_body_images)!r}')
            if id_masks is not None:
                self.xml_distinct_page_id_rows = sum(mask.bit_count() for mask in id_masks.values())
            del id_masks, revision_bands
            # Report a known missing title before the population-wide fingerprint.
            if self._exclusions is not None:
                self._exclusions.finish()
                self._exclusions = None
            if self._pending_fallback:
                ns, titles = next(iter(self._pending_fallback.items()))
                raise ValueError(f'Fallback page absent from selected XML dumps or lacks a stored main revision: {ns}:{min(titles)!r}')
            if producer_page_ids is not None:
                self.xml_page_ids_index_sha256 = producer_page_ids.finish()
                self.xml_distinct_page_id_rows = sum(self.namespace_rows.values())
                self.xml_redirect_edges = expected_redirects
                self.xml_indexed_revision_rows = producer_page_ids.matched_revisions
                self.xml_indexed_size_rows = producer_page_ids.matched_sizes
                self.xml_indexed_model_rows = producer_page_ids.matched_models
                self.xml_indexed_timestamp_rows = producer_page_ids.matched_timestamps
                self.xml_indexed_contributor_rows = producer_page_ids.matched_contributors
                self.xml_indexed_availability_rows = sum(map(sum, self.source_availability.values()))
                self._producer_page_ids = None
            self.db.execute('CREATE INDEX by_owner ON sense (title, owner, line)')
            if checkpoint is not None:
                checkpoint.guard()
                checkpoint.put('source_xml_namespace_headers', self.namespace_headers)
                checkpoint.put('source_namespace_rows', self.namespace_rows)
                checkpoint.put('source_redirect_rows', self.redirect_rows)
                checkpoint.put('track_main_redirects', track_main_redirects)
                checkpoint.put('source_availability', self.source_availability)
                checkpoint.put('matched_main_text_sha1_rows', self.matched_main_text_sha1_rows)
                checkpoint.put('matched_revision_sha1_rows', self.matched_revision_sha1_rows)
                checkpoint.put('xml_fallback_pages', self.xml_fallback_pages)
                checkpoint.put('xml_reviewed_exclusions', self.xml_reviewed_exclusions)
                checkpoint.put('single_empty_xml', self.single_empty_xml)
                checkpoint.put('xml_page_ids_index_sha256', self.xml_page_ids_index_sha256)
                checkpoint.put('xml_distinct_page_id_rows', self.xml_distinct_page_id_rows)
                checkpoint.put('xml_redirect_edges', self.xml_redirect_edges)
                checkpoint.put('xml_indexed_revision_rows', self.xml_indexed_revision_rows)
                checkpoint.put('xml_indexed_size_rows', self.xml_indexed_size_rows)
                checkpoint.put('xml_indexed_model_rows', self.xml_indexed_model_rows)
                checkpoint.put('xml_indexed_contributor_rows', self.xml_indexed_contributor_rows)
                checkpoint.put('xml_indexed_timestamp_rows', self.xml_indexed_timestamp_rows)
                checkpoint.put('xml_other_model_source_rows', self.xml_other_model_source_rows)
                checkpoint.put('xml_indexed_availability_rows', self.xml_indexed_availability_rows)
                if self.chr_body_image_binding is not None:
                    checkpoint.put('chr_body_image_binding', self.chr_body_image_binding)
                checkpoint.put('source_index', True)
            self.db.commit()
            self.has_definitions = self.db.execute('SELECT 1 FROM sense LIMIT 1').fetchone() is not None
        except (ET.ParseError, EOFError, sqlite3.Error) as error:
            self.close()
            raise ValueError(f'Could not index source definitions: {error}') from error
        except BaseException:
            self.close()
            raise

    def _read_pages(self, xml, headings, edition, bounds, id_masks, revision_bands):
        insert = 'INSERT INTO sense (title,owner,code,line,list_path,text,links,emphasis,page,revision,noun_organized,noun_head_sha) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)'
        rows = []
        characters = 0

        def visit(page, fields, ns, text, stored, eligible, case_sensitive_titles, page_id, revision_id):
            nonlocal characters
            if stored and self.track_main_redirects and ns == '0' and 'redirect' in fields:
                title = fields['title'].text if 'title' in fields else None
                if not title:
                    raise ValueError('Main XML redirect lacks a source title')
                # Conflicting duplicate inputs do not establish a single
                # edge. Never pick one by dump-part traversal order.
                self.db.execute('INSERT INTO xml_main_redirect VALUES (?,?) ON CONFLICT(title) '
                                'DO UPDATE SET target=NULL WHERE target IS NOT excluded.target',
                                (title, fields['redirect'].get('title')))
            if self._exclusions is not None:
                self._exclusions.observe(page, fields, ns, text if stored else None)
            if stored and self._pending_fallback and ns in self._pending_fallback:
                titles = self._pending_fallback[ns]
                if 'title' in fields:
                    titles.discard(fields['title'].text)
                if not titles:
                    del self._pending_fallback[ns]
            if ns == '0' and 'redirect' not in fields:
                title = fields['title'].text if 'title' in fields else None
                revision = fields.get('revision')
                if revision is None or not title:
                    raise ValueError('Main-namespace source page lacks a title or revision')
                # A second wildcard lookup could pick a foreign or duplicate
                # text. Use the same stored main revision as the page census.
                # Legacy snapshots may omit model/format; explicit metadata
                # must not identify another model or compete for ownership.
                source = (text.text or '') if eligible else ''
                if case := self.chr_body_images.get(title):
                    check_chr_body_image_source(case, page_id, revision_id, source)
                    self.db.execute('INSERT INTO chr_body_image(title) VALUES (?)', (title,))
                    self._pending_body_images.remove(title)
                if (edition == 'huwiktionary' and page_id == 83843 and revision_id == 3513767 and
                        title == HU_SECTION_TITLE and eligible):
                    if hashlib.sha256(source.encode()).hexdigest() != HU_SECTION_SOURCE:
                        raise ValueError('Hungarian reviewed section source differs at page 83843 revision 3513767')
                    self.heading_pairs = re.findall(r'^<span id="([^"]+)"></span>\n=== (.+) ===$', source, re.M)
                    self.db.execute('INSERT INTO heading_case(id,pairs) VALUES(1,?)', (json.dumps(self.heading_pairs),))
                origin = None
                noun = (manx_noun_senses(source, title, self.trail_rule, case_sensitive_titles)
                        if self.manx_noun_source else None)
                candidates = noun[1] if noun else definitions(source, title, headings, self.trail_rule,
                                                              case_sensitive_titles=case_sensitive_titles)
                for owner, n, list_path, text, links, emphasis in candidates:
                    if origin is None:
                        origin = page.findtext('{*}id'), revision.findtext('{*}id')
                        self._source_title_buckets[hash(title) % len(self._source_title_buckets)] = 1
                    actions = json.dumps(links, ensure_ascii=False)
                    rows.append((title, owner, noun[0] if noun else self.codes.get(owner), n, list_path, text, actions,
                                 json.dumps(emphasis) if emphasis else None, *origin, 0 if noun else None, noun[2] if noun and n == 4 else None))
                    characters += len(title) + len(owner) + len(list_path) + len(text) + len(actions)
                    if len(rows) == 256 or characters >= 128 * 1024:
                        self.db.executemany(insert, rows)
                        rows.clear()
                        characters = 0

        self.read_member(xml, edition, bounds, id_masks, revision_bands, visit=visit)
        if rows:
            self.db.executemany(insert, rows)

    def main_redirect_target(self, title):
        row = self.db.execute('SELECT target FROM xml_main_redirect WHERE title=?', (title,)).fetchone()
        if row is None:
            raise ValueError(f'Reader main redirect absent from selected XML or lacks a stored main revision: {title!r}')
        return row[0]  # None means the source itself provides competing targets.

    def _owned_noun(self, entry, count, head_sha):
        org = entry.get('organization') or {}
        lexemes = org.get('lexemes', [])
        if len(lexemes) != 1:
            return False
        noun = lexemes[0]
        i = noun.get('section')
        if (noun.get('kind') != 'Noun' or not entry.get('language') or noun.get('language') != entry['language']
                or type(i) is not int or not 0 <= i < len(entry['sections']) or i in org.get('other_sections', [])):
            return False
        section = entry['sections'][i]
        if section.get('level') != 3 or section.get('title') != 'Ennymockle':
            return False
        # The reviewed zero-argument language banner owns this noun. The
        # member label and the POS alone cannot prove which heading contains it.
        roots = [n for n,s in enumerate(entry['sections']) if s.get('level') == 2]
        if len(roots) != 1 or roots[0] >= i:
            return False
        root = roots[0]
        if (entry['sections'][root].get('title') != self.noun_headings[entry['language_code']] or
                any(s.get('level', 0) < 2 for s in entry['sections'][root+1:i])):
            return False
        blocks = [n for n,b in enumerate(section['blocks']) if b['kind'] == 'definition']
        intro = noun.get('introduction')
        if (not blocks or blocks[0] == 0 or not isinstance(intro, list) or len(intro) != 1
                or type(intro[0]) is not int or intro[0] != 0 or noun.get('introduction_paths', []) not in ([], [[]])
                or 0 in noun.get('other_blocks', []) or section['blocks'][0]['kind'] != 'paragraph'):
            return False
        spans = section['blocks'][0]['spans']
        head = compiled_line(spans)
        if (head is None or edge_padding(spans, leading=True) or edge_padding(spans, leading=False)
                or _head_digest(*head, compiled_emphasis(spans)) != head_sha):
            return False
        refs = noun.get('definitions', [])
        # The complete reviewed grammar has flat glosses, with no examples,
        # quotations or notes. A matching gloss cannot also serve a second role.
        return (len(blocks) == count == len(refs) and set(blocks).isdisjoint(noun.get('other_blocks', [])) and
                all(type(r.get('block')) is int and r['block'] == n and r.get('parent') is None and
                    not any(r.get(key) for key in ('block_path','examples','quotations','notes')) for r,n in zip(refs,blocks)))

    def observe(self, entry):
        if entry['kind'] != 'language':
            return
        if (self.chr_body_images and entry.get('redirect') is None and entry.get('alias') is None and
                (case := self.chr_body_images.get(entry['title']))):
            counts = chr_body_image_counts(entry, case)
            self.db.execute('UPDATE chr_body_image SET records=records+1, sections=sections+?, file_actions=file_actions+?, '
                            'images=images+?, matches=matches+? WHERE title=?',
                            (*counts.values(), entry['title']))
        if (self.heading_pairs and entry['title'] == HU_SECTION_TITLE and
                (entry.get('language_code') == 'hu' or (entry.get('language_code'), entry.get('language')) == ('', 'Unclassified'))):
            mask = section_destination_mask(entry['sections'], self.heading_pairs)
            # Never union different Reader records. Keep the strongest single
            # observation, transactionally with the containing scan batch.
            n = mask.bit_count()
            self.db.execute('UPDATE heading_case SET mask=?,matched=?,seen=1 WHERE seen=0 OR (matched,mask)<(?,?)',
                            (mask,n,n,mask))
        if not self._source_title_buckets[hash(entry['title']) % len(self._source_title_buckets)]:
            return
        expected = self.db.execute('SELECT rowid,list_path,text,links,emphasis,noun_organized IS NOT NULL,noun_head_sha FROM sense WHERE title=? AND '
                                   '(code=? OR (code IS NULL AND owner=?)) ORDER BY line',
                                   (entry['title'], entry.get('language_code'), entry['language'])).fetchall()
        if not expected:
            # This pinned source grammar declares exactly one language. Keep
            # conflicting direct records disqualifying in either scan order,
            # even if a separate member later supplies all the right senses.
            if self.manx_noun_source:
                self.db.execute('UPDATE sense SET noun_organized=-1 WHERE title=? AND noun_organized>=0 AND code IS NOT ?',
                                (entry['title'], entry.get('language_code')))
            return
        # Plain and directly linked senses must occupy a definition block in
        # order. A coincidental match in a translation or example cannot pass.
        positions = defaultdict(lambda: defaultdict(list))
        position = 0
        for section in entry['sections']:
            for block in section['blocks']:
                if block['kind'] == 'definition':
                    list_path = block.get('list_path')
                    witness = compiled_line(block['spans'])
                    if witness is not None:
                        text, actions = witness
                        if not any(span['text'] and (span.get('bold') or span.get('italic')) for span in block['spans']):
                            positions[(list_path, text, None)][actions].append(position)
                        elif (emphasis := compiled_emphasis(block['spans'])) is not None:
                            positions[(list_path, text, emphasis)][actions].append(position)
                    position += 1
        whole_list, head_sha = expected[0][-2:]
        if whole_list and position != len(expected):
            # This article has no other source sense. An invented duplicate
            # is a failure even when its first copy is a perfect match.
            return
        cursor = 0
        matches = []
        for rowid, list_path, text, links, emphasis, _, _ in expected:
            actions = tuple(tuple(action) for action in json.loads(links))
            style = json.loads(emphasis) if emphasis else None
            if style:
                style = tuple(map(tuple, style)) if isinstance(style[0], list) else tuple(style)
            layouts = positions.get((list_path, text, style), {})
            if any(len(action) == 4 and isinstance(action[3], int) for action in actions):
                choices = (places for actual, places in layouts.items() if source_actions_match(actions, actual))
            else:
                choices = (layouts.get(actions, ()),)
            next_position = None
            for places in choices:
                index = bisect_left(places, cursor)
                if index < len(places) and (next_position is None or places[index] < next_position):
                    next_position = places[index]
            if whole_list and next_position != cursor:
                return  # Separate partial observations cannot complete one intact list.
            if next_position is not None:
                matches.append((rowid,))
                cursor = next_position + 1
        if matches:
            organized = whole_list and self._owned_noun(entry, len(expected), head_sha)
            self.db.executemany('UPDATE sense SET matched=1,noun_organized=CASE WHEN noun_organized=-1 THEN -1 ELSE 1 END WHERE rowid=?' if organized else
                                'UPDATE sense SET matched=1 WHERE rowid=?', matches)
            if self.matched_example is None:
                page, revision, line, text = self.db.execute('SELECT page,revision,line,text FROM sense WHERE rowid=?', matches[0]).fetchone()
                self.matched_example = dict(exact_title=entry['title'], owner_heading=entry['language'],
                                            visible_definition_witness=text, page=page, revision=revision, line=line)

    def report(self):
        count, matched = self.db.execute('SELECT count(*),coalesce(sum(matched),0) FROM sense').fetchone()
        missing = self.db.execute('SELECT title,owner,line,list_path,text,links,emphasis,page,revision FROM sense WHERE matched=0 ORDER BY rowid LIMIT 32')
        examples = []
        for title, owner, line, list_path, text, links, emphasis, page, revision in missing:
            actions = json.loads(links)
            target = actions[0][2] if len(actions) == 1 and actions[0][:2] == [0, len(text)] else None
            # The report describes authored links. The permissible span split is
            # an internal comparison detail, not a fourth action type.
            public_actions = [action[:3] if isinstance(action[-1], int) else action for action in actions]
            examples.append(dict(title=title, owner=owner, line=line, list_path=list_path, text=text, links=public_actions, emphasis=json.loads(emphasis) if emphasis else None, target=target, page=page, revision=revision))
        report = dict(eligible=count, matched=matched, unmatched=count-matched, dump_sha1=self.inputs,
                    namespace_rows=self.namespace_rows,
                    language_registry_sha256=self.registry_sha256,
                    has_source_evidence=count > 0,
                    examples=examples, matched_example=self.matched_example,
                    scope='Compare simple numbered lines in a single stored main revision (wikitext where model/format is declared), under exact plain or unpiped linked language headings on template-free pages, ignoring standalone plain editor comments, to ordered definition blocks at their authored nesting depth. Compare the visible ranges of bold and italic text, including disjoint runs and plain text with one nested run. Require the registered code for a unique primary name or its explicitly listed initial-capital spelling. For the reviewed October 2026 Manx source, also compare complete directly authored noun lists of the recognized shape by declared code, including their exact definition count and the lexical owner, text, links and emphasis of the headword paragraph. Unmatched items need source review; numbered examples and related terms can be intentional.')

        if self.chr_body_images:
            cases = []
            for title, records, *counts in self.db.execute(
                    'SELECT title,records,sections,file_actions,images,matches FROM chr_body_image ORDER BY title'):
                case = self.chr_body_images[title]
                cases.append(dict(**{key: case[key] for key in ('title', 'page', 'revision', 'file', 'section', 'level')},
                                  records=records, **dict(zip(BODY_IMAGE_COUNTS, counts)),
                                  matched=records == 1 and all(n == 1 for n in counts)))
            matched = sum(case['matched'] for case in cases)
            report['reviewed_body_images'] = dict(xml_sha1=CHR_BODY_IMAGE_XML_SHA1, oracle_sha256=self.chr_body_image_binding,
                                                  width_px=80, eligible=len(cases),
                                                  matched=matched, unmatched=len(cases)-matched, cases=cases)
        if self.heading_pairs:
            matched, mask, seen = self.db.execute('SELECT matched,mask,seen FROM heading_case').fetchone()
            report['reviewed_section_destinations'] = dict(title=HU_SECTION_TITLE, page=83843, revision=3513767,
                source_sha256=HU_SECTION_SOURCE, eligible=len(self.heading_pairs), matched=matched, direct_record_seen=bool(seen),
                unmatched_ids=[fragment for i,(fragment,_) in enumerate(self.heading_pairs) if not mask & (1 << i)],
                scope='Literal section addresses in one direct Hungarian or Unclassified Reader record; not expansion, layout or activation evidence.')
        if self.manx_noun_source:
            report['direct_noun_lists'] = self._noun_lists_report()
        return report

    def _noun_lists_report(self):
        # Reproduce the independent Web source review, including title and
        # revision. Only the current page's glosses need to be materialized.
        rows = self.db.execute('SELECT CAST(page AS INTEGER),CAST(revision AS INTEGER),title,code,list_path,text,links,emphasis,'
                               'noun_organized,noun_head_sha FROM sense WHERE noun_organized IS NOT NULL ORDER BY CAST(page AS INTEGER),line')
        table = hashlib.sha256()
        pages = definitions = organized = other_language_pages = 0
        for (pid,rid,title,code), group in groupby(rows, lambda row: row[:4]):
            senses = []
            owned, foreign = True, False
            for *_, path,text,links,style,checked,head in group:
                if not senses:
                    head_sha = head
                emphasis = json.loads(style) if style else []
                if emphasis and not isinstance(emphasis[0],list):
                    emphasis = [emphasis]
                senses.append((path,text,json.loads(links),emphasis))
                owned = owned and checked == 1
                foreign = foreign or checked == -1
            raw = json.dumps([pid,rid,title,code,senses],ensure_ascii=False,separators=(',',':')).encode()
            table.update(f'{pid}\t{code}\t{len(senses)}\t{hashlib.sha256(raw).hexdigest()}\t{head_sha}\n'.encode())
            pages += 1
            definitions += len(senses)
            organized += owned
            other_language_pages += foreign
        return dict(xml_sha1=MANX_NOUN_XML_SHA1, table_sha256=table.hexdigest(), pages=pages, definitions=definitions,
                    organized_pages=organized, other_language_pages=other_language_pages, exclusive_sense_roles=True,
                    language_section_roots=True)

    def unmatched_locations(self, *, after_examples):
        rows = self.db.execute('SELECT title,owner,page,revision,line FROM sense WHERE matched=0 '
                               'ORDER BY rowid LIMIT -1 OFFSET ?', (after_examples,))
        for title, owner, page, revision, line in rows:
            yield dict(title=title, owner=owner, page=page, revision=revision, line=line)

    def close(self):
        if self.owns_db:
            self.db.close()
