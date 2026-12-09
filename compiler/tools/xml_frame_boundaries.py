"""Root tags the Writer uses to select the revision-size schema across members."""
import re

_OPENING = b'<mediawiki'
_CLOSING = b'</mediawiki>'
# The dump exporter does not support a DTD.
_REGIONS = {b'<!--': b'-->', b'<?': b'?>', b'<![CDATA[': b']]>'}
_ROOTS = re.escape(_OPENING) + rb'(?=[>/\x09-\x0d ])|' + re.escape(_CLOSING)
_ROOT_PREFIX_INPUTS = (_OPENING + b'>', _CLOSING)


def _prefixes(*tokens):
    return sorted({token[:n] for token in tokens for n in range(1, len(token))},
                  key=len, reverse=True)


class RootTagBoundary:
    # Same name and next-byte test as wikimedia_dump.findOpen. Keep the
    # complete XML tag together even when an attribute contains a quoted >.
    starts = re.compile(b'|'.join((_ROOTS, *map(re.escape, _REGIONS))))
    region_starts = {end: re.compile(_ROOTS + b'|' + re.escape(end)) for end in _REGIONS.values()}
    region_ends = {end: re.compile(re.escape(end) + b'|>') for end in _REGIONS.values()}
    start_prefixes = _prefixes(*_ROOT_PREFIX_INPUTS, *_REGIONS)
    region_prefixes = {end: _prefixes(end) for end in _REGIONS.values()}
    region_start_prefixes = {end: _prefixes(*_ROOT_PREFIX_INPUTS, end) for end in _REGIONS.values()}
    punctuation = re.compile(rb"""[>'"]""")

    def __init__(self):
        self.at = 0
        self.tail = b''
        self.open_at = None
        self.quote = None
        self.region_end = None

    @property
    def pending(self):
        return self.open_at is not None or bool(
            self.tail and (_OPENING.startswith(self.tail) or _CLOSING.startswith(self.tail)))

    def feed(self, chunk, frame_start=0):
        """Return false when a Writer-visible root token crosses a frame boundary.

        A short possible prefix such as '<m' is not enough: the next frame
        may start with 'etadata>'. Keep at most eleven prefix bytes between
        chunks, and only scalar state for an arbitrarily long opening tag.
        """
        if not chunk:
            return True
        base = self.at - len(self.tail)
        self.at += len(chunk)
        data = self.tail + chunk if self.tail else chunk
        self.tail = b''
        pos = 0
        while pos < len(data):
            if self.open_at is None:
                match = self.region_starts.get(self.region_end, self.starts).search(data, pos)
                if match is None:
                    prefixes = self.region_start_prefixes.get(self.region_end, self.start_prefixes)
                    self.tail = self._suffix(data, pos, prefixes)
                    break
                start = base + match.start()
                pos = match.end()
                token = match.group()
                if token == self.region_end:
                    self.region_end = None
                    continue
                if self.region_end is None and token in _REGIONS:
                    self.region_end = _REGIONS[token]
                    continue
                if token == _CLOSING:
                    if start < frame_start:
                        return False
                    continue
                self.open_at = start
            if self.region_end is not None:
                # In delimited regions the Writer still sees literal root
                # matches, but quotes cannot extend one past the first '>'.
                mark = self.region_ends[self.region_end].search(data, pos)
                if mark is None:
                    self.tail = self._suffix(data, pos, self.region_prefixes[self.region_end])
                    break
                if self.open_at < frame_start:
                    return False
                self.open_at = None
                pos = mark.end()
                if mark.group() == self.region_end:
                    self.region_end = None
            elif self.quote is not None:
                end = data.find(self.quote, pos)
                if end < 0:
                    break
                self.quote = None
                pos = end+1
            else:
                mark = self.punctuation.search(data, pos)
                if mark is None:
                    break
                pos = mark.end()
                char = mark.group()
                if char == b'>':
                    if self.open_at < frame_start:
                        return False
                    self.open_at = None
                else:
                    self.quote = char
        return True

    @staticmethod
    def _suffix(data, pos, prefixes):
        return next((prefix for prefix in prefixes if data.endswith(prefix, pos)), b'')
