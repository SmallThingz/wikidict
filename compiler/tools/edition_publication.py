"""Validate the dictionary member names in a finished edition."""
import hashlib
import json
import os
import re
import stat


def verify_source_inventory(manifest, expected):
    inputs = manifest.get('build_inputs') if isinstance(manifest, dict) else None
    rows = inputs.get('files') if isinstance(inputs, dict) else None
    if not isinstance(rows, list) or not rows:
        raise ValueError('Publication has no source inventory')
    names = set()
    for row in rows:
        if (not isinstance(row, list) or len(row) != 5 or row[:2] != [manifest.get('edition'), manifest.get('date')]
                or not isinstance(row[2], str) or not re.fullmatch(r'[A-Za-z0-9_.-]+', row[2]) or row[2] in ('.', '..')
                or type(row[3]) is not int or row[3] <= 0 or not isinstance(row[4], str)
                or not re.fullmatch(r'[a-f0-9]{40}', row[4]) or row[2] in names):
            raise ValueError('Invalid publication source inventory row')
        names.add(row[2])
    encoded = json.dumps(sorted(rows), separators=(',', ':')).encode('ascii')
    if hashlib.sha256(encoded).hexdigest() != expected:
        raise ValueError('Publication source inventory differs from discovery')


def _alternate(name):
    if name.endswith('.wikblb.xz'):
        return name[:-3]
    if name.endswith('.wikblb'):
        return name + '.xz'
    return None


def language_headings(data):
    # blob_catalog.Iterator splits only at LF. CR, U+2028, BOM and spaces
    # inside a heading are part of the key that selects its hashed filename.
    header, *headings = data.removesuffix(b'\n').decode('utf-8').split('\n')
    if header != 'heading' or not all(headings) or len(set(headings)) != len(headings):
        raise ValueError('Invalid authenticated language inventory')
    return headings


def check_language_members(root, files):
    path = root / 'languages.tsv'
    limit = 16 * 1024 * 1024  # The native Reader's catalogue limit.
    expected = files[path.name]
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise ValueError('Invalid publication language catalog')
        data = stream.read(info.st_size + 1)
    if (not isinstance(expected, dict) or len(data) != info.st_size or expected.get('size') != len(data)
            or hashlib.sha256(data).hexdigest() != expected.get('sha256')):
        raise ValueError('Language inventory changed while reading')
    selected = {'languages/' + hashlib.sha256(heading.encode()).hexdigest() + '.wikblb'
                for heading in language_headings(data)}
    declared = {name.removesuffix('.xz') for name in files
                if name.startswith('languages/') and name.endswith(('.wikblb', '.wikblb.xz'))}
    if selected != declared:
        missing = selected - declared
        detail = 'missing ' + min(missing) if missing else 'unselected ' + min(declared - selected)
        raise ValueError('Language catalog and publication members differ: ' + detail)


def _check_reader_directory(directory, prefix, files, empty):
    names = set()
    with os.scandir(directory) as entries:
        for entry in entries:
            names.add(entry.name)
            member = prefix + entry.name
            if member in files or member == 'complete.json':
                if not entry.is_file(follow_symlinks=False):
                    raise ValueError(f'Expected regular publication file: {member}')
                continue
            alternate = _alternate(member)
            if alternate is None:
                continue
            if alternate in files:
                raise ValueError(f'Unlisted dictionary representation: {member}')
            if empty:
                raise ValueError(f'Empty publication contains a dictionary member: {directory / entry.name}')
            raise ValueError(f'Unlisted dictionary member: {member}')
    return names


def _check_empty_catalog(root, files, names):
    if 'languages.tsv' not in files:
        if 'languages.tsv' in names:
            raise ValueError('Empty publication has an unlisted language catalog')
        return
    path = root / 'languages.tsv'
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError(f'Invalid language catalog: {path}')
        # blob_catalog.Iterator accepts the final header with or without LF.
        header = stream.read(len(b'heading\n') + 1)
    if header not in (b'heading', b'heading\n'):
        raise ValueError('Empty publication requires a header-only language catalog')
    expected = files['languages.tsv']
    if (not isinstance(expected, dict) or expected.get('size') != len(header)
            or expected.get('sha256') != hashlib.sha256(header).hexdigest()):
        raise ValueError('Empty language catalog differs from selected inventory')


def validate_publication_inventory(root, manifest, *, require_count=True):
    files = manifest.get('publication_files')
    if not isinstance(files, dict) or '.incomplete' in files:
        raise ValueError('Invalid publication inventory')
    blobs = 0
    physical_root = root.resolve(strict=True)
    for name in files:
        if not isinstance(name, str) or '\x00' in name or any(part in ('', '.', '..') for part in name.split('/')):
            raise ValueError(f'Invalid publication member path: {name!r}')
        nested = name.rpartition('/')[0] not in ('', 'languages')
        if nested:
            path = physical_root / name
            if path.resolve() != path:
                raise ValueError(f'Linked publication path: {name}')
        alternate = _alternate(name)
        if alternate is None:
            continue
        blobs += 1
        if alternate in files:
            raise ValueError(f'Publication declares both dictionary representations: {name} and {alternate}')
        # The two Reader directories are checked together below. Older manifests
        # can also declare members in other directories.
        if not nested:
            continue
        try:
            (root / alternate).lstat()
        except FileNotFoundError:
            continue
        raise ValueError(f'Unlisted dictionary representation: {alternate}')
    if require_count or 'blobs' in manifest:
        if (type(manifest.get('blobs')) is not int or manifest['blobs'] != blobs
                or manifest.get('status') != ('built' if blobs else 'empty')):
            raise ValueError('Publication blob count differs')
    elif blobs and manifest.get('status') == 'empty':
        raise ValueError('Empty publication declares a dictionary member')
    empty = not blobs and manifest.get('status') == 'empty'
    names = _check_reader_directory(root, '', files, empty)
    if 'languages' in names:
        directory = root / 'languages'
        if not stat.S_ISDIR(directory.lstat().st_mode):
            raise ValueError(f'Invalid language directory: {directory}')
        _check_reader_directory(directory, 'languages/', files, empty)
    if empty:
        _check_empty_catalog(root, files, names)
    elif 'blobs' in manifest and 'languages.tsv' in files:
        check_language_members(root, files)
    return blobs
