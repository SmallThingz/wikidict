"""Validate the dictionary member names in a finished edition."""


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
    return blobs
