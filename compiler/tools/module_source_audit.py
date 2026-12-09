"""Join a producer module manifest to the indexed inputs without loading or executing Lua."""
import hashlib
import json
import os
import re

from audit_checkpoint import file_binding
from raw_export_extents import decode_extent, observe_current_revision, read_extent_chunks


def read_module_inventory(path):
    """Keep page identities and available producer byte proofs for the index join."""
    digest = hashlib.sha256()
    pending, titles, revisions = {}, set(), {}
    with path.open('rb') as manifest:
        for line_number, line in enumerate(manifest, 1):
            digest.update(line)
            record = json.loads(line)
            if not isinstance(record, dict):
                raise ValueError(f'Invalid module manifest row {line_number}')
            page, revision, title = (record.get(k) for k in ('page_id','revision_id','title'))
            if (type(page) is not int or not 0 <= page < 1 << 64 or
                    type(revision) is not int or not 0 <= revision < 1 << 64 or
                    not isinstance(title, str) or not title or record.get('model') != 'Scribunto' or
                    record.get('path') != f'modules/{page}.lua' or page in pending):
                raise ValueError(f'Invalid or duplicate module identity in manifest row {line_number}')
            # The native module map cannot route two IDs to one name. Check
            # literal collisions even without the edition's namespace/case
            # registry; normalized alias collisions still belong to that map.
            if title in titles:
                raise ValueError(f'Duplicate module title at page ID {page}: {title!r}')
            titles.add(title)
            if revision:
                observe_current_revision(revisions, revision, source='module')
            proof = None
            if 'bytes' in record or 'sha256' in record:
                size, checksum = record.get('bytes'), record.get('sha256')
                if (type(size) is not int or not 0 <= size < 1 << 64 or
                        not isinstance(checksum, str) or not re.fullmatch('[0-9a-f]{64}', checksum)):
                    raise ValueError(f'Invalid module source proof in manifest row {line_number}')
                proof = (size, bytes.fromhex(checksum))
            pending[page] = (revision, title, proof)
    return pending, digest.hexdigest()


def verify_module_files(root, inventory):
    """Verify the named Lua sources, not the machine code in an existing expander."""
    if inventory is None:
        raise ValueError('Module file verification requires its producer manifest')
    bindings, total = {}, 0
    for page, (_, _, proof) in inventory.items():
        path = root / 'modules' / f'{page}.lua'
        if proof is None:
            raise ValueError(f'Missing module source digest at page ID {page}')
        size, digest = proof
        try:
            binding = file_binding(path)
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK), 'rb') as stream:
                info = os.fstat(stream.fileno())
                if [info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns] != binding[-1]:
                    raise ValueError(f'Module source changed before inspection at page ID {page}')
                if info.st_size != size or hashlib.file_digest(stream, 'sha256').digest() != digest:
                    raise ValueError(f'Module file differs from its manifest at page ID {page}')
        except (OSError, ValueError) as error:
            raise ValueError(f'Cannot verify module source at {path}: {error}') from error
        bindings[path] = binding
        total += size
    require_module_files_unchanged(bindings)
    return bindings, dict(source_files_checked=len(bindings), source_bytes_checked=total)


def require_module_files_unchanged(bindings):
    for path, before in bindings.items():
        try:
            if file_binding(path) == before:
                continue
        except (OSError, ValueError):
            pass
        raise ValueError(f'Selected module source changed during verification: {path}')


class ModuleRedirects:
    """Join the compiler's M records to literal redirect edges in namespace 828."""
    def __init__(self, path, binding):
        self.path, self.binding = path, binding
        self.pending = {}
        self.max_line = 0

    def add(self, title, target):
        # The page index forbids tabs and line breaks in these fields.
        # The extractor's sidecar escapes literal backslashes; the index does not.
        source = title.replace(b'\\', b'\\\\')
        target = target.replace(b'\\', b'\\\\')
        if source in self.pending:
            raise ValueError(f'Ambiguous module redirect in page index: {title!r}')
        self.pending[source] = target
        self.max_line = max(self.max_line, 4 + len(source) + len(target))  # M, two tabs, LF

    def finish(self):
        count = len(self.pending)
        if self.binding is None:
            if count:
                raise ValueError('Missing module redirects selected by page index')
            return dict(matched_rows=0, sha256=None)
        checksum = hashlib.sha256()
        with os.fdopen(os.open(self.path, os.O_RDONLY | os.O_NONBLOCK), 'rb') as stream:
            info = os.fstat(stream.fileno())
            if [info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns] != self.binding[-1]:
                raise ValueError('Selected module redirects changed before comparison')
            for _ in range(count):
                line = stream.readline(self.max_line + 1)
                fields = line.removesuffix(b'\n').split(b'\t')
                if (len(line) > self.max_line or len(fields) != 3 or fields[0] != b'M' or
                        self.pending.pop(fields[1], None) != fields[2]):
                    raise ValueError('Selected module redirect differs from page index')
                checksum.update(line)
            if stream.read(1):
                raise ValueError('Unexpected extra module redirect')
        return dict(matched_rows=count, sha256=checksum.hexdigest())


def match_indexed_module(pending, page_id, revision, title):
    item = pending.pop(page_id, None)
    if item is None or (revision, title) != item[:2]:
        raise ValueError(f'Module manifest does not match indexed page {page_id}, revision {revision}: {title!r}')
    return item[2]


def verify_module_extent(stream, page_id, offset, length, decode, proof):
    """Hash the indexed module in place after one XML decode, not its markup or executable."""
    expected_size, checksum = proof
    if expected_size > length or (not decode and expected_size != length):
        raise ValueError(f'Module source size differs at page ID {page_id}')
    if stream is None:
        return  # Stream-relative coordinates are not offsets in the compressed file.
    size = 0
    digest = hashlib.sha256()

    def consume(data):
        nonlocal size
        size += len(data)
        if size > expected_size:
            raise ValueError(f'Module source exceeds manifest size at page ID {page_id}')
        digest.update(data)

    stream.seek(offset)
    label = f'module source at page ID {page_id}'
    if decode:
        decode_extent(stream, length, consume, label)
    else:
        for data in read_extent_chunks(stream, length, label):
            if b'&' in data:
                raise ValueError(f'Indexed decode flag disagrees with {label}')
            consume(data)
    if size != expected_size or digest.digest() != checksum:
        raise ValueError(f'Module source differs from producer manifest at page ID {page_id}')
