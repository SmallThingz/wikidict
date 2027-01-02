"""Join the pair and section indexes into the single published catalog."""
from pathlib import Path
import sys
import zlib


def pack(source):
    pairs = (source / "dictionaries-v3.list").read_bytes().splitlines()
    updates = (source / "updates-v1.list").read_bytes().splitlines()
    if pairs.pop(0) != b"WikiDict/3" or updates.pop(0) != b"WikiDictUpdates/1":
        raise ValueError("Unexpected source format")
    index = dict(row.split(b"\t", 1) for row in updates)
    if len(index) != len(updates) or not pairs:
        raise ValueError("Duplicate updates or empty catalog")
    rows = bytearray()
    seen = set()
    for row in pairs:
        name, offset, packed, size, key, label, start, digest = row.split(b"\t")
        if packed != size or len(index[key].split(b"\t")) != 7:
            raise ValueError("Invalid indexed pair")
        seen.add(key)
        rows.extend(b"\t".join((key, index[key], name, offset, size, label, start, digest)) + b"\n")
    if seen != index.keys() or len(rows) > 16 << 20:
        raise ValueError("Unmatched updates or oversized catalog")
    return b"WikiDict\n" + zlib.compress(rows, 9)


if __name__ == "__main__":
    Path("dictionaries.list").write_bytes(pack(Path(sys.argv[1])))
