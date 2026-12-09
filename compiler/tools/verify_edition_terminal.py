#!/usr/bin/env python3
"""Render a source-selected entry from a compiled edition in a disposable terminal."""

import argparse
import csv
import fcntl
import gzip
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import shutil
import stat
import tempfile
import time
from contextlib import ExitStack, closing
from dataclasses import dataclass
from typing import BinaryIO

from edition_publication import (language_headings, read_language_catalog, validate_publication_inventory, read_namespace_dispositions, require_completed_page_members,
                                 verify_source_inventory, verify_whole_page_coverage)
from verify_reader_ux import CheckFailure, DOWN, ENTER, ReaderPty, normalized, require


class NativeCellReaderPty(ReaderPty):
    projection_name = 'libvterm'

    def snapshot(self, label):
        super().snapshot(label)
        snapshot = self.snapshots[-1]
        path = self.output / Path(snapshot['file']).with_suffix('.cells.json.gz')
        grid = dict(projection=self.projection_name, columns=self.width, rows=self.rows, cells=self.screen.cell_rows())
        payload = json.dumps(grid, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
        path.write_bytes(gzip.compress(payload, compresslevel=1, mtime=0))
        snapshot['cells_file'] = path.name


def screen_projection(name):
    if name == 'kitty':
        import terminal_kitty
        return terminal_kitty, NativeCellReaderPty
    if name == 'libvterm':
        import terminal_libvterm
        return terminal_libvterm, NativeCellReaderPty
    import pyte
    return pyte, ReaderPty


@dataclass
class VerifiedSeed:
    identity: tuple
    digest: str
    snapshot: BinaryIO | None
    source: BinaryIO  # Keep the original inode allocated until the group ends.

    def close(self):
        if self.snapshot is not None:
            self.snapshot.close()
        self.source.close()


def clone_file(source, destination):
    try:
        fcntl.ioctl(destination.fileno(), fcntl.FICLONE, source.fileno())
    except OSError:
        return False
    return True


class PublicationSeeds:
    """Private authenticated reflinks for consecutive cases selecting one manifest."""

    def __init__(self):
        self.members = {}
        self.root = None

    def close(self):
        for member in self.members.values():
            member.close()
        self.members.clear()

    def check_sources(self):
        for path, member in self.members.items():
            require(path.resolve() == path and binary_identity(path.lstat()) == member.identity,
                    f'Publication member changed while staging: {path}')

    def copy(self, original, target, expected):
        with original.open('rb') as source, target.open('w+b') as out:
            identity = binary_identity(os.fstat(source.fileno()))
            require(original.resolve() == original and binary_identity(original.lstat()) == identity,
                    f'Publication member changed before staging: {original}')
            seed = self.members.get(original)
            if seed and (seed.snapshot is None or seed.identity != identity or seed.digest != expected['sha256']):
                self.members.pop(original).close()
                seed = None
            if not clone_file(seed.snapshot if seed else source, out):
                if seed:
                    return False
                # A cross-volume first copy can still seed later cases on the report volume.
                shutil.copyfileobj(source, out, length=1024 * 1024)
                out.seek(0)
            require(os.fstat(out.fileno()).st_size == expected['size'], f'Publication member differs: {original}')
            if not seed:
                require(hashlib.file_digest(out, 'sha256').hexdigest() == expected['sha256'],
                        f'Publication member differs: {original}')
                # The Reader can write its own copy. Keep an anonymous private
                # clone of the authenticated bytes, without copying payload blocks.
                if len(self.members) < 32:
                    with ExitStack() as handles:
                        try:
                            snapshot = handles.enter_context(tempfile.TemporaryFile(dir=target.parent))
                            if clone_file(out, snapshot):
                                pinned = handles.enter_context(os.fdopen(os.dup(source.fileno()), 'rb'))
                                self.members[original] = VerifiedSeed(identity, expected['sha256'], snapshot, pinned)
                                handles.pop_all()
                        except OSError:
                            # The current copy is already authenticated. A later
                            # case can use its ordinary hash if seed storage is full.
                            pass
            require(binary_identity(os.fstat(source.fileno())) == identity == binary_identity(original.lstat()),
                    f'Publication member changed during staging: {original}')
            return True


def verify_diagnostic(original, expected, seeds):
    # The terminal opens dictionary blobs and catalog metadata. Keep the large
    # producer diagnostic in its publication while checking every manifest byte.
    with original.open('rb') as stream:
        state = os.fstat(stream.fileno())
        identity = binary_identity(state)
        require(binary_identity(original.lstat()) == identity and state.st_size == expected['size'],
                f'Publication member differs: {original}')
        cached = seeds.members.get(original) if seeds is not None else None
        if cached is None or cached.identity != identity or cached.digest != expected['sha256']:
            require(hashlib.file_digest(stream, 'sha256').hexdigest() == expected['sha256'],
                    f'Publication member differs: {original}')
            if cached is not None:
                seeds.members.pop(original).close()
            cached = None
        require(binary_identity(os.fstat(stream.fileno())) == identity == binary_identity(original.lstat()),
                f'Publication member changed during verification: {original}')
        if seeds is not None and cached is None and len(seeds.members) < 32:
            try:
                pinned = os.fdopen(os.dup(stream.fileno()), 'rb')
            except OSError:
                return  # The next case can hash the source again.
            seeds.members[original] = VerifiedSeed(identity, expected['sha256'], None, pinned)


def copy_publication(source, destination, expected_digest=None, *, expected_status='built', seeds=None, reader_stage=False,
                     source_inventory_sha256=None):
    require('.incomplete' not in os.listdir(source), 'Unfinished publication')
    manifest_path = source / 'complete.json'
    manifest_stat = manifest_path.lstat()
    require(stat.S_ISREG(manifest_stat.st_mode), 'Expected regular publication file: complete.json')
    manifest_identity = binary_identity(manifest_stat)
    raw = manifest_path.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    require(expected_digest is None or digest == expected_digest, 'Selected edition manifest has changed')
    manifest = json.loads(raw)
    require(expected_status in ('built', 'empty') and manifest['status'] == expected_status,
            f'Expected dictionary manifest status {expected_status!r}')
    members = manifest['publication_files']
    require(isinstance(members, dict) and all(isinstance(value, dict) for value in members.values()),
            'Expected size and digest for every publication member')
    def check_inventory():
        try:
            validate_publication_inventory(source, manifest, require_count=source_inventory_sha256 is not None)
        except (OSError, ValueError) as error:
            raise CheckFailure(str(error)) from error

    check_inventory()
    if reader_stage or source_inventory_sha256 is not None:
        try:
            review = verify_source_inventory(manifest, source_inventory_sha256, root=source) if source_inventory_sha256 is not None else None
            verify_whole_page_coverage(source, manifest)
            totals, report = read_namespace_dispositions(source, manifest, verify_execution_review=True, source_review=review)
            if report is not None:
                require_completed_page_members(totals, members, report['namespaces'])
        except (OSError, ValueError) as error:
            raise CheckFailure(str(error)) from error
    if seeds is not None and seeds.root != source:
        seeds.close()
        seeds.root = source
    diagnostic = manifest.get('fallback_report') if reader_stage else None
    if diagnostic not in ('fallback-pages.jsonl', 'fallback-pages.jsonl.gz'):
        diagnostic = None
    copy_members(source, destination, members, seeds=seeds, diagnostic=diagnostic)
    if seeds is not None:
        seeds.check_sources()
    require(manifest_path.read_bytes() == raw and binary_identity(manifest_path.lstat()) == manifest_identity,
            'Selected edition manifest has changed')
    require('.incomplete' not in os.listdir(source), 'Unfinished publication')
    check_inventory()
    (destination / 'complete.json').write_bytes(raw)
    return digest


def copy_members(source, destination, members, *, seeds=None, diagnostic=None):
    require('languages.tsv' in members, 'Missing language catalog')
    destination.mkdir(mode=0o700)
    copied = {}
    for name, expected in members.items():
        rel = Path(name)
        require(not rel.is_absolute() and rel.parts and '..' not in rel.parts and
                rel.parts[0] not in ('.dict-cache', '.dict-media', '.dict-state', 'complete.json'),
                f'Invalid publication member {name!r}')
        original = source / rel
        require(original.resolve() == original and original.is_file(), f'Invalid file {name!r}')
        if name == diagnostic:
            verify_diagnostic(original, expected, seeds)
            continue
        target = destination / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        # Hashing small members is cheaper than retaining their file handles.
        if seeds is not None and expected['size'] >= 1024 * 1024 and seeds.copy(original, target, expected):
            continue
        shutil.copyfile(original, target)
        with target.open('rb') as f:
            size = os.fstat(f.fileno()).st_size
            digest = hashlib.file_digest(f, 'sha256').hexdigest()
        if expected is not None:
            require(size == expected['size'] and digest == expected['sha256'], f'Publication member differs: {name}')
        else:
            copied[name] = dict(size=size, sha256=digest)
    return copied


def copy_indexed_page(case, destination):
    """Open one ordinary indexed Writer result in an isolated writable Reader directory."""
    source = case / 'data'
    receipt = case / 'ordinary-output-result.json'
    coverage = source / 'page-coverage.json'
    for path in (receipt, coverage):
        require(path.resolve(strict=True) == path and path.is_file(), f'Invalid indexed page input: {path}')
    raw = receipt.read_bytes()
    coverage_raw = coverage.read_bytes()
    page, seen = json.loads(raw), json.loads(coverage_raw)
    require(page.get('schema') == 'wikidict.ordinary-indexed-output.v1' and page.get('name') == case.name and
            page.get('complete') is True and page.get('error_name') is None and
            isinstance(page.get('index_row_sha256'), str) and re.fullmatch('[0-9a-f]{64}', page['index_row_sha256']),
            'Expected a completed ordinary indexed page')
    for key, field in (('ordinal', 'start_page'), ('index_byte_offset', 'index_byte_offset')):
        require(type(page.get(key)) is int and page[key] >= 0 and type(seen.get(field)) is int and
                seen[field] == page[key], 'Page coverage differs from the indexed selection')
    require(all(type(seen.get(key)) is int and seen[key] == 1 for key in ('version', 'requested_limit', 'pages_seen')),
            'Expected coverage for exactly one page')
    # The ordinary Writer emits raw blobs. Leave caches, settings, media downloads
    # and build diagnostics in place. Report exactly which Reader inputs we used.
    def snapshot():
        paths = [source / 'languages.tsv', *sorted(source.glob('*.wikblb')), *sorted((source / 'languages').glob('*.wikblb'))]
        return {str(p.relative_to(source)): binary_identity(p.lstat()) for p in paths}
    before = snapshot()
    require(len(before) > 1, 'Indexed page has no Reader blobs')
    members = copy_members(source, destination, dict.fromkeys(before))
    require(snapshot() == before and receipt.read_bytes() == raw and coverage.read_bytes() == coverage_raw,
            'Indexed page changed while staging')
    return dict(ordinal=page['ordinal'], index_byte_offset=page['index_byte_offset'], index_row_sha256=page['index_row_sha256'],
                receipt_sha256=hashlib.sha256(raw).hexdigest(), coverage_sha256=hashlib.sha256(coverage_raw).hexdigest(),
                reader_files=members)


def reading_pane_start(width):
    # State.split in tui.zig returns the one-based divider column.
    return min(36, width // 3) if width >= 80 else 0


def reading_text(reader):
    start = reading_pane_start(reader.width)
    if not start:
        lines = reader.screen.display[6:-2]
    elif hasattr(reader.screen, 'cell_rows'):
        lines = (''.join(cell['text'] for cell in row) for row in reading_cell_rows(reader))
    else:
        buffer = reader.screen.buffer
        lines = (''.join(buffer[y][x].data for x in range(start, reader.width))
                 for y in range(6, reader.rows - 2))
    return normalized(' '.join(' '.join(lines).split()))


def reading_body(reader, heading):
    text = reading_text(reader)
    if text == heading:
        return ''
    # The title scrolls with the entry. After paging, even the first visible line can be definition text.
    return text.removeprefix(heading + ' ')


def visible_body_witness(source):
    # Match terminalText in renderer/src/frontend/output.zig. Escape before folding
    # whitespace so a source line separator still requires its visible spelling.
    controls = r'[\x00-\x08\x0b-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u206f]'
    rendered = re.sub(controls, lambda m: rf'\u{{{ord(m[0]):x}}}', source)
    return normalized(' '.join(rendered.split()))


def check_compact_reading_margins(reader):
    # Both projections represent the second cell of a wide character as ''.
    # Only an actual space is a free cell, including at the right pane edge.
    screen = reader.screen
    grid = screen.cell_rows() if hasattr(screen, 'cell_rows') else None
    for row in range(6, reader.rows - 2):
        for column in (0, 1, reader.width - 2, reader.width - 1):
            text = grid[row][column]['text'] if grid is not None else screen.buffer[row][column].data
            require(text == ' ', f'Reading text spills into margin at row {row + 1}, column {column + 1}')


def wrapped_table_cell_contains(rows, left, right, wanted):
    """Match adjacent lines inside one bordered column when the next word had to wrap."""
    previous = ''
    spare = 0
    for row in rows:
        cells = row[left + 1:right]
        if len(cells) < 3 or cells[0]['text'] != ' ' or cells[-1]['text'] != ' ':
            previous = ''
            continue
        content = cells[1:-1]
        line = normalized(' '.join(''.join(c['text'] for c in content).split()))
        if not line:
            previous = ''
            continue
        # The one-cell padding is outside the available text width. A new
        # indented line, or a word that fit on the previous row, is no wrap proof.
        word = itertools.takewhile(lambda c: not c['text'].isspace(), content)
        word_width = sum(c.get('width', 1) for c in word)
        if previous and word_width and 1 + word_width > spare:
            previous += ' ' + line
            if wanted in previous:
                return True
        else:
            previous = line
        spare = sum(1 for _ in itertools.takewhile(lambda c: c['text'] == ' ', reversed(content)))
    return False


def table_group_matches(lines, edges, expected):
    row_number = 0
    remaining = list(expected[0])
    spare = [None] * len(remaining)
    for line in lines:
        if row_number == len(expected):
            return False
        visible = False
        for column, (left, right) in enumerate(itertools.pairwise(edges)):
            cells = line[left + 1:right]
            if len(cells) < 3 or cells[0]['text'] != ' ' or cells[-1]['text'] != ' ':
                return False
            content = cells[1:-1]
            fragment = normalized(''.join(cell['text'] for cell in content).strip(' '))
            rest = remaining[column]
            if not fragment:
                if rest:
                    return False
                continue
            visible = True
            occupied = [i for i, cell in enumerate(content) if cell['text'].strip(' ')]
            first, last = occupied[0], occupied[-1]
            if spare[column] is not None:
                # Independent rows in one column must not be mistaken for a wrap.
                # Count both alignment margins in the previous line's spare width.
                if rest.startswith(' '):
                    word = itertools.takewhile(lambda cell: cell['text'] != ' ', content[first:])
                    required = 1 + sum(cell.get('width', 1) for cell in word)
                else:
                    required = content[first].get('width', 1)
                if required <= spare[column]:
                    return False
                rest = rest.removeprefix(' ')
            if not rest.startswith(fragment):
                return False
            remaining[column] = rest[len(fragment):]
            spare[column] = len(content) - (last - first + content[last].get('width', 1))
        if not visible:
            return False
        if not any(remaining):
            row_number += 1
            if row_number < len(expected):
                remaining = list(expected[row_number])
                spare = [None] * len(remaining)
    return row_number == len(expected)


def reading_cell_rows(reader):
    start = reading_pane_start(reader.width)
    return [row[start:] for row in reader.screen.cell_rows()[6:-2]]


def table_edges(row):
    return tuple(i for i, cell in enumerate(row) if cell['text'] == '│')


def visible_table_groups(reader, columns):
    rows = reading_cell_rows(reader)
    borders = [table_edges(row) for row in rows]
    for _, indices in itertools.groupby(range(len(rows)), key=lambda i: borders[i][:1] + borders[i][-1:]):
        group = list(indices)
        first, stop = group[0], group[-1] + 1
        edges = borders[first]
        # A spanning cell changes the interior borders without ending the table.
        if len(edges) == columns + 1 and all(borders[i] == edges for i in group):
            yield edges, rows[first:stop], first, stop


def confirm_table_boundaries(reader):
    table = getattr(reader, 'expected_table', None)
    if not table:
        return
    before = reading_cell_rows(reader)
    edges, _, first, stop = next(group for group in visible_table_groups(reader, len(table[0]))
                                 if table_group_matches(group[1], group[0], table))
    for clipped, direction, undo in ((first == 0, b'\x1b[A', DOWN), (stop == len(before), DOWN, b'\x1b[A')):
        if not clipped:
            continue
        reader.action(direction, reader.entry_focused, 'exposed the adjacent line outside the table')
        after = reading_cell_rows(reader)
        if direction == DOWN:
            shifted, adjacent = before[1:] == after[:-1], after[-1]
        else:
            shifted, adjacent = before[:-1] == after[1:], after[0]
        outer = table_edges(adjacent)
        reader.snapshot('table-boundary')
        require(before != after and shifted, 'Could not observe the table boundary beyond this viewport')
        require(len(outer) < 2 or (outer[0], outer[-1]) != (edges[0], edges[-1]),
                'Additional table row outside the expected grid')
        reader.action(undo, reader.entry_focused, 'returned to the complete table')
        require(reading_cell_rows(reader) == before, 'Table viewport was not restored')


def source_witness_visible(reader, wanted, heading):
    table = getattr(reader, 'expected_table', None)
    if table:
        return any(table_group_matches(lines, edges, table)
                   for edges, lines, _, _ in visible_table_groups(reader, len(table[0])))
    if wanted in reading_body(reader, heading):
        return True
    if not hasattr(reader.screen, 'cell_rows'):
        return False

    # Prose can wrap beside a floated table. Compare consecutive lines in the
    # same physical column without interleaving cells from the table or sidebar.
    start = reading_pane_start(reader.width)
    rows = reader.screen.cell_rows()[6:-2]

    # A full line may split a word (including an unspaced CJK sentence).
    # Use cell coordinates: a wide glyph can leave one unused column.
    # The native Reader reserves two cells at the right of its reading pane.
    left, right = start + 2, reader.width - 2
    fragments = []
    previous_end = 0
    for row in rows:
        content = row[left:right]
        text = normalized(' '.join(''.join(cell['text'] for cell in content).split()))
        if not text or text == heading or '│' in text:
            previous_end = 0
            fragments.append(' ')
            continue
        if previous_end + content[0].get('width', 1) <= right or not content[0]['text'].strip():
            fragments.append(' ')
        fragments.append(text)
        previous_end = max((left + i + cell.get('width', 1) for i, cell in enumerate(content)
                            if cell['text'].strip()), default=0)
    if wanted in ''.join(fragments):
        return True

    def table_edges(row):
        return tuple(i for i in range(start, len(row)) if row[i]['text'] == '│')

    for edges, lines in itertools.groupby(rows, key=table_edges):
        if len(edges) < 2:
            continue
        lines = list(lines)
        prose = [''.join(cell['text'] for cell in row[start:edges[0]]) for row in lines]
        text = normalized(' '.join(' '.join(prose).split()))
        if text != heading and wanted in text.removeprefix(heading + ' '):
            return True
        if any(wrapped_table_cell_contains(lines, left_edge, right_edge, wanted)
               for left_edge, right_edge in itertools.pairwise(edges)):
            return True
    return False


def reveal_witness(reader, wanted, heading):
    body = reading_body(reader, heading)
    if source_witness_visible(reader, wanted, heading):
        return
    if '[+]' in body or '[+ notes]' in body:
        frame = reader.send('d')
        reader.wait(reader.entry_focused, 'expanded entry details', after=frame)
    if source_witness_visible(reader, wanted, heading):
        return
    table = getattr(reader, 'expected_table', None)
    if table:
        # Identical repeated table rows can scroll without changing any visible
        # glyph. Travel towards the known Home frame, where the entry title is visible.
        reader.action(b'\x1b[H', reader.entry_focused, 'Home identifies the start of the entry')
        home = reader.text()
        if not source_witness_visible(reader, wanted, heading):
            reader.action(b'\x1b[F', reader.entry_focused, 'End begins the reverse table scan')
            while reader.text() != home and not source_witness_visible(reader, wanted, heading):
                at_grid = any(visible_table_groups(reader, len(table[0])))
                reader.action(b'\x1b[A' if at_grid else b'\x1b[5~', reader.entry_focused, 'scanned towards the table heading')
        require(source_witness_visible(reader, wanted, heading), 'Expected table missing from the rendered entry')
        return
    # Translations often follow large inflection tables. Try the final viewport
    # first, then page through the complete entry within the Reader's deadline.
    reader.action(b'\x1b[F', reader.entry_focused, 'End opens the final entry viewport')
    if source_witness_visible(reader, wanted, heading):
        return
    # A final table row can span more than one screen in the narrow layout.
    reader.action(b'\x1b[5~', reader.entry_focused, 'checked the viewport before the end')
    if source_witness_visible(reader, wanted, heading):
        return
    reader.action(b'\x1b[H', reader.entry_focused, 'Home begins the full entry scan')
    while not source_witness_visible(reader, wanted, heading):
        previous = reader.text()
        frame = reader.send(b'\x1b[6~')
        reader.wait(reader.entry_focused, 'paged through entry', after=frame)
        if reader.text() == previous:
            break
    require(source_witness_visible(reader, wanted, heading), f'Source witness missing from body at {reader.width} columns')


def exercise(reader, heading_label, entry, witness, redirect_target, findings):
    reader.action(b'\x15wikidict-no-match-5400b4b7', lambda: reader.query() == 'wikidict-no-match-5400b4b7'
                  and reader.page_is('search', count=0)
                  and not reader.screen.display[2].lstrip().startswith('Searching...'), 'empty search')
    message_count = reader.text().count('No matching words.')
    if message_count != 1:
        findings.append(f'Expected one empty-search message, found {message_count}')
    total = reader.header()[1]
    expected_count = f'{total} {"word" if total == 1 else "words"}'
    label = reader.screen.display[1].split('/')[1].strip()
    if label != expected_count:
        findings.append(f'Expected word count label {expected_count!r}, found {label!r}')
    reader.snapshot('empty')
    reader.action(b'\x15' + entry.encode(), lambda: reader.query() == normalized(entry) and
                  reader.page_is('search') and reader.header()[3] > 0, 'recovered search')
    reader.action(DOWN, lambda: reader.screen.cursor.hidden, 'selected first exact prefix match')
    heading = normalized(' '.join(f'{redirect_target or entry} / {heading_label}'.split()))
    reader.action(ENTER, lambda: reader.entry_focused() and
                  (reading_text(reader) + ' ').startswith(heading + ' '), 'opened requested entry')
    wanted = visible_body_witness(witness)
    reveal_witness(reader, wanted, heading)
    confirm_table_boundaries(reader)
    reader.snapshot('entry-wide')
    frame = reader.resize(45, 24)
    reader.wait(reader.entry_focused, 'entry resized to 45 columns', after=frame)
    # Reflow preserves the current scroll offset. Start the narrow review at
    # the title when the definition is outside the resized viewport.
    if not source_witness_visible(reader, wanted, heading):
        reader.action(b'\x1b[H', lambda: reader.entry_focused() and
                      (reading_text(reader) + ' ').startswith(heading + ' '), 'Home returns to the entry title')
    reveal_witness(reader, wanted, heading)
    confirm_table_boundaries(reader)
    reader.snapshot('entry-narrow')
    try:
        check_compact_reading_margins(reader)
    except CheckFailure as exc:
        findings.append(str(exc))
    reader.action(b'\x1b', lambda: reader.page_is('search') and not reader.entry_focused(), 'back to results')
    reader.finish(b'\x03')


def binary_identity(stat):
    return stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns


def library_selection_keys(display, headings, target):
    index = headings.index(target)
    if len(display) < 12 or 'Home/End' not in display[-2]:
        return DOWN * index + ENTER

    # Read the actual page size from the first rendered catalog page. Older
    # or truncated layouts can still use the two advertised endpoints.
    visible = [normalized(line.strip()) for line in display[5:-4] if line.strip()]
    page = len(visible) if 'PgUp/' in display[-2] and visible == [normalized(h) for h in headings[:len(visible)]] else 0

    def route(distance, anchor, page_key, arrow):
        pages, singles = divmod(distance, page) if page > 1 else (0, distance)
        return pages + singles + 1, anchor + page_key * pages + arrow * singles

    forward = route(index, b'\x1b[H', b'\x1b[6~', DOWN)
    backward = route(len(headings) - 1 - index, b'\x1b[F', b'\x1b[5~', b'\x1b[A')
    return min(forward, backward, key=lambda path: path[0])[1] + ENTER


def choose_startup_language(reader, root, language):
    try:
        headings = language_headings(read_language_catalog(root / 'languages.tsv'))
    except ValueError as error:
        raise CheckFailure(str(error)) from error
    require(language in headings, 'Selected language is missing from the catalog')

    def library_visible():
        return reader.screen.display[1].strip() == 'Library' and 'Installed dictionaries' in reader.text()

    def selected(heading):
        label = normalized(reader.screen.display[0][12:].rstrip())
        return reader.page_is('search') and label == normalized(heading + ' / language')

    initial = 'English' if 'English' in headings else headings[0] if len(headings) == 1 else None
    if initial is not None:
        reader.wait(lambda: selected(initial), 'opened default collection')
        if initial == language:
            return
        reader.action(b'\tL', library_visible, 'opened installed language chooser')
    else:
        reader.wait(library_visible, 'offered installed languages at startup')
    reader.snapshot('language-chooser')
    keys = library_selection_keys(reader.screen.display, headings, language)
    reader.action(keys, lambda: selected(language), 'opened chosen language')


def run_case(binary, stamp, binary_digest, source, language, entry, witness, expected_digest, parent, engine, kind, implicit=False,
             indexed_page=False, redirect_target=None, seeds=None, compress_transcript=False, expected_table=None,
             source_inventory_sha256=None):
    out = Path(tempfile.mkdtemp(prefix='edition-pty-', dir=parent))
    findings = []
    result = dict(edition_root=str(source), language=language, kind=kind, entry=entry, witness=witness,
                  passed=False, screens=[], screen_projection=engine, binary_sha256=binary_digest, implicit_language=implicit)
    try:
        if redirect_target is not None:
            result['redirect_target'] = redirect_target
        if expected_table is not None:
            result['expected_table'] = expected_table
        projection, reader_type = screen_projection(engine)
        with tempfile.TemporaryDirectory(dir=out) as temp:
            root = Path(temp) / 'dictionary'
            if indexed_page:
                result['indexed_page'] = copy_indexed_page(source, root)
            else:
                result['complete_sha256'] = copy_publication(source, root, expected_digest, seeds=seeds, reader_stage=True,
                                                            source_inventory_sha256=source_inventory_sha256)
                if source_inventory_sha256 is not None:
                    result['source_inventory_sha256'] = source_inventory_sha256
            require(binary_identity(binary.stat()) == stamp, 'Reader executable changed before launch')
            started = time.monotonic()
            reader = reader_type(binary, root, 90, 30, out / 'screens', 45, started + 45,
                                 projection, language=None if implicit else language, kind=kind)
            reader.projection_name = engine
            reader.compress_transcript = compress_transcript
            reader.expected_table = expected_table
            try:
                # A cold compressed edition may still be indexing after the ordinary key-response deadline.
                try:
                    if implicit:
                        choose_startup_language(reader, root, language)
                    else:
                        reader.wait(lambda: reader.frames and reader.page_is('search'), 'opened edition')
                finally:
                    result['opening_wait_seconds'] = time.monotonic() - started
                reader.timeout = 5
                exercise(reader, language or kind, entry, witness, redirect_target, findings)
            except Exception:
                try:
                    reader.snapshot('failure-before-close')
                except Exception as exc:
                    result['failure_snapshot_error'] = str(exc)
                raise
            finally:
                try:
                    reader.close()
                    result.update(checks=reader.checks, screens=reader.snapshots)
                    if compress_transcript:
                        result['transcript'] = 'screens/terminal.ansi.gz'
                finally:
                    if engine in ('kitty', 'libvterm'):
                        reader.screen.close()
        require(binary_identity(binary.stat()) == stamp, 'Reader executable changed during review')
    except Exception as exc:
        findings.append(str(exc))
    result['passed'] = not findings
    if findings:
        result['errors'] = findings
        result['error'] = '\n'.join(findings)
    path = out / 'result.json'
    path.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    print(path, flush=True)
    return path, result['passed']


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, required=True)
    selection = parser.add_mutually_exclusive_group(required=True)
    selection.add_argument('--root', type=Path)
    selection.add_argument('--indexed-page', type=Path, help='Test one ordinary Writer case directory containing ordinary-output-result.json and data/.')
    selection.add_argument('--cases', type=Path, help='TSV of source-selected entries for serial review')
    parser.add_argument('--source-inventory-sha256', help='For --root, verify the source file inventory against its discovery digest')
    parser.add_argument('--kind', choices=('language', 'supplemental'), help='Record collection (default: language)')
    parser.add_argument('--language', help='Exact compiled language heading')
    parser.add_argument('--entry', help='Exact title in the selected collection')
    parser.add_argument('--redirect-target', help='Expected title after opening the selected redirect')
    parser.add_argument('--witness', help='Visible text expected from the original entry body')
    parser.add_argument('--table-tsv', type=Path, help='Require the entire original bordered table containing the witness at both widths')
    parser.add_argument('--implicit-language', action='store_true', help='Launch without a language override and use the keyboard chooser when needed')
    parser.add_argument('--report', type=Path, required=True, help='Parent directory for captured terminal screens')
    parser.add_argument('--compress-transcript', action='store_true', help='Store the complete raw terminal byte stream as terminal.ansi.gz')
    parser.add_argument('--screen-projection', choices=('pyte', 'libvterm', 'kitty'), default='pyte',
                        help='Screen cell engine (libvterm and kitty require their respective native libraries)')
    args = parser.parse_args(argv)
    if args.source_inventory_sha256 is not None and not args.root:
        parser.error('--source-inventory-sha256 requires --root; batch selections use the source_inventory_sha256 column')
    expected_table = None
    if args.table_tsv:
        if args.cases or args.screen_projection == 'pyte':
            parser.error('--table-tsv requires a single entry and a native screen projection')
        with args.table_tsv.open(encoding='utf-8', newline='') as data:
            expected_table = [[normalized(cell.strip(' ')) for cell in row] for row in csv.reader(data, delimiter='\t')]
        if (not expected_table or len(expected_table[0]) < 2 or
                any(len(row) != len(expected_table[0]) or not any(row) for row in expected_table)):
            parser.error('Expected a rectangular table of at least two columns with nonempty rows')
        if not args.witness or not any(normalized(args.witness.strip(' ')) in row for row in expected_table):
            parser.error('--witness must be a complete cell of the expected table')
    if args.cases:
        if any((args.kind, args.language, args.entry, args.witness, args.redirect_target)):
            parser.error('--cases supplies the language, entry and witness for each row')
        with args.cases.open(encoding='utf-8', newline='') as data:
            rows = csv.DictReader(data, delimiter='\t', restval='')
            columns = ('output_directory', 'owner_heading', 'exact_title', 'visible_definition_witness', 'selected_complete_sha256')
            if not set(columns).issubset(rows.fieldnames or []):
                parser.error('TSV requires columns ' + ', '.join(columns))
            cases = [(row['output_directory'], row['owner_heading'] or None, row['exact_title'],
                      row['visible_definition_witness'], row['selected_complete_sha256'], row.get('kind') or 'language',
                      row.get('redirect_target') or None, row.get('source_inventory_sha256'))
                     for row in rows]
    else:
        cases = [(str(args.indexed_page or args.root), args.language, args.entry, args.witness, None, args.kind or 'language',
                  args.redirect_target, args.source_inventory_sha256)]
    parent = args.report.resolve()
    if not cases:
        parser.error('No entries selected')
    for root, language, entry, witness, digest, kind, redirect_target, source_pin in cases:
        if source_pin is not None and not re.fullmatch('[0-9a-f]{64}', source_pin):
            parser.error('Expected the SHA-256 discovery digest of the selected edition source inventory')
        if not all(s and s.strip() for s in (root, entry, witness)):
            parser.error('Each entry needs a dictionary directory, title and witness')
        if redirect_target is not None and not redirect_target.strip():
            parser.error('A redirect needs its exact destination title')
        if kind not in ('language', 'supplemental'):
            parser.error(f'Unsupported collection: {kind!r}')
        if kind == 'language' and not (language and language.strip()):
            parser.error('A language entry requires its exact owner heading')
        if kind == 'supplemental' and language is not None:
            parser.error('Leave the owner heading empty for a supplemental entry')
        if args.implicit_language and kind != 'language':
            parser.error('--implicit-language exercises language collections only')
        if args.cases and (not digest or len(digest) != 64 or any(c not in '0123456789abcdef' for c in digest)):
            parser.error('Each TSV row needs the SHA-256 digest of the selected complete.json')
        source = Path(root).resolve()
        require(parent != source and source not in parent.parents, 'Reports must be outside the publication')
    parent.mkdir(parents=True, exist_ok=True)
    binary = args.binary.resolve(strict=True)
    with binary.open('rb') as f:
        stamp = binary_identity(os.fstat(f.fileno()))
        binary_digest = hashlib.file_digest(f, 'sha256').hexdigest()
        require(binary_identity(os.fstat(f.fileno())) == stamp, 'Reader executable changed during hashing')
    if args.cases:
        parent = Path(tempfile.mkdtemp(prefix='edition-batch-', dir=parent))
    failures = 0
    for _, selections in itertools.groupby(cases, key=lambda case: (case[0], case[4])):
        group = list(selections)
        with closing(PublicationSeeds()) as retained:
            seeds = retained if len(group) > 1 and hasattr(fcntl, 'FICLONE') else None
            for root, language, entry, witness, digest, kind, redirect_target, source_pin in group:
                path, passed = run_case(binary, stamp, binary_digest, Path(root).resolve(), language, entry, witness,
                                        digest, parent, args.screen_projection, kind, args.implicit_language,
                                        indexed_page=args.indexed_page is not None, redirect_target=redirect_target, seeds=seeds,
                                        compress_transcript=args.compress_transcript, expected_table=expected_table,
                                        source_inventory_sha256=source_pin)
                if args.cases:
                    with (parent / 'results.jsonl').open('a', encoding='utf-8') as ledger:
                        ledger.write(json.dumps(dict(root=root, language=language, kind=kind, entry=entry, passed=passed, report=str(path)),
                                                ensure_ascii=False) + '\n')
                failures += not passed
    return int(failures != 0)


if __name__ == '__main__':
    raise SystemExit(main())
