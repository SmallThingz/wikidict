"""Join the Writer's optional DTMPSR01 template sources to the selected page index."""
import hashlib
import os
import struct
from contextlib import ExitStack, contextmanager

from audit_checkpoint import file_binding
from page_index_audit import check_indexed_payload

NAMES = ('template-source.idx', 'template-source.bin')
HEADER = struct.Struct('<8sIIQ32sQQ32s32s24s')
RECORD = struct.Struct('<QQQQQ')


def optional_binding(path):
    try:
        path.lstat()
    except FileNotFoundError:
        return None
    return file_binding(path)


class TemplateInputs:
    """Remember absence too: the Writer chooses these files when it opens its provider."""
    def __init__(self, root):
        self.paths = tuple(root / name for name in NAMES)
        self.bindings = tuple(optional_binding(path) for path in self.paths)
        if (self.bindings[0] is None) != (self.bindings[1] is None):
            raise ValueError('Incomplete selected template source pair')

    def changed(self):
        try:
            return any(optional_binding(p) != b for p, b in zip(self.paths, self.bindings))
        except (OSError, ValueError):
            return True

    @contextmanager
    def open(self):
        if self.bindings[0] is None:
            yield None
            return
        with ExitStack() as stack:
            streams = []
            for path, binding in zip(self.paths, self.bindings):
                stream = stack.enter_context(os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK), 'rb'))
                info = os.fstat(stream.fileno())
                if [info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns] != binding[-1]:
                    raise ValueError('Selected template source changed before inspection')
                streams.append(stream)
            yield TemplateRows(*streams)


class TemplateRows:
    def __init__(self, index, data):
        self.index, self.data = index, data
        header = index.read(HEADER.size)
        if len(header) != HEADER.size:
            raise ValueError('Truncated template source header')
        magic, version, width, self.pages_size, self.pages_sha, self.size, self.count, self.data_sha, self.rows_sha, pad = HEADER.unpack(header)
        if (magic != b'DTMPSR01' or version != 1 or width != RECORD.size or any(pad)
                or self.count > 1_000_000 or self.size > 512 * 1024**2 or self.size != os.fstat(data.fileno()).st_size
                or os.fstat(index.fileno()).st_size != HEADER.size + self.count * RECORD.size):
            raise ValueError('Invalid template source index')
        self.data_hash, self.rows_hash = hashlib.sha256(), hashlib.sha256()
        self.end = self.checked = self.compared = 0
        self.row = self.next_record()
        self.raw = None

    def next_record(self):
        record = self.index.read(RECORD.size)
        if not record:
            return None
        if len(record) != RECORD.size:
            raise ValueError('Truncated template source record')
        self.rows_hash.update(record)
        return RECORD.unpack(record)

    def read(self, n):
        data = self.data.read(n)
        if self.raw is not None and self.raw.read(len(data)) != data:
            raise ValueError(f'Template source bytes differ from selected dump at ordinal {self.row[0]}')
        self.data_hash.update(data)
        return data

    def check(self, ordinal, fields, page_id, revision, ns, offset, length, raw):
        if self.row is None or self.row[0] > ordinal:
            return False  # lookup falls back to the dump for an absent ordinal
        if (self.row != (ordinal, page_id, revision, self.end, length) or ns != 10 or fields[10] != b'1'
                or length > self.size - self.end):
            raise ValueError(f'Template source record differs from selected page at ordinal {ordinal}')
        self.raw = raw
        if raw is not None:
            raw.seek(offset)
            self.compared += 1
        check_indexed_payload(self, length, fields, f'template source at ordinal {ordinal}', full_read=True)
        self.end += length
        self.checked += 1
        self.row = self.next_record()
        return True

    def finish(self, page_size, page_digest):
        if (self.row is not None or self.end != self.size or self.checked != self.count
                or self.pages_size != page_size or self.pages_sha != page_digest or
                self.data_hash.digest() != self.data_sha or self.rows_hash.digest() != self.rows_sha):
            raise ValueError('Template source checksum, coverage or page index mismatch')
        return dict(rows=self.checked, bytes=self.end, raw_dump_rows_compared=self.compared,
                    data_sha256=self.data_sha.hex(), record_sha256=self.rows_sha.hex())
