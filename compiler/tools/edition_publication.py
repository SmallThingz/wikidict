"""Validate the dictionary member names in a finished edition."""
import hashlib
import os
import stat


def _empty_directory_entries(directory):
    names = os.listdir(directory)
    for name in names:
        if name.endswith(('.wikblb', '.wikblb.xz')):
            raise ValueError(f'Empty publication contains a dictionary member: {directory / name}')
    return names


def _check_empty_catalog(root, files):
    names = _empty_directory_entries(root)
    if 'languages' in names:
        directory = root / 'languages'
        if not stat.S_ISDIR(directory.lstat().st_mode):
            raise ValueError(f'Invalid language directory: {directory}')
        _empty_directory_entries(directory)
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
    for name in files:
        if not isinstance(name, str) or '\x00' in name or any(part in ('', '.', '..') for part in name.split('/')):
            raise ValueError(f'Invalid publication member path: {name!r}')
        if name.endswith('.wikblb.xz'):
            alternate = name[:-3]
        elif name.endswith('.wikblb'):
            alternate = name + '.xz'
        else:
            continue
        blobs += 1
        if alternate in files:
            raise ValueError(f'Publication declares both dictionary representations: {name} and {alternate}')
        # Native lookup tries the raw name first. Check directory entries so
        # even a dangling alternate cannot be mistaken for a clean publication.
        try:
            (root / alternate).lstat()
        except FileNotFoundError:
            continue
        raise ValueError(f'Unlisted dictionary representation: {alternate}')
    if require_count or 'blobs' in manifest:
        if (type(manifest.get('blobs')) is not int or manifest['blobs'] != blobs
                or manifest.get('status') != ('built' if blobs else 'empty')):
            raise ValueError('Publication blob count differs')
    if not blobs and manifest.get('status') == 'empty':
        _check_empty_catalog(root, files)
    return blobs
