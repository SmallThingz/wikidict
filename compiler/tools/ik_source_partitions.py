"""Dated Inupiaq source partitions for the ordinary native Reader export audit."""
import hashlib
import json
from pathlib import Path

from source_partition_review import SourcePartitions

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


class Review(SourcePartitions):
    def __init__(self, doc):
        providers = doc['providers']
        titles = {title: (page, revision, {code: (providers[code], digest) for code, digest in owners})
                  for page, revision, title, *owners in doc['pages']}
        super().__init__(titles, 'ik', PROOF, lambda entry, owner, digest:
                         None if gloss_digest(owner) == digest else 'different-definitions')
