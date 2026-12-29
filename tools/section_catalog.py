"""Join verified per-edition ranges to the existing indexed catalog."""
from hashlib import sha256
from pathlib import Path
from struct import iter_unpack
import sys

def catalog(source, directory):
    rows = source.read_text().splitlines()
    if rows.pop(0) != "WikiDict/2":
        raise ValueError("Expected indexed catalog")
    parts = {}
    for archive in {row.split("\t",1)[0] for row in rows}:
        stem = directory / Path(archive).stem
        with stem.with_suffix(".sections").open("rb") as f:
            for line in stem.with_suffix(".tsv").read_text().splitlines():
                key, offset, checksum = line.rsplit("\t", 2)
                if key in parts or not key.startswith(archive+"\t") or int(offset) != f.tell():
                    raise ValueError("Unexpected language offset")
                header = f.read(504)
                if len(header) != 504 or sha256(header).hexdigest() != checksum:
                    raise ValueError("Invalid section header")
                for size, expected in iter_unpack("<I32s", header):
                    digest = sha256()
                    while size:
                        chunk = f.read(min(size, 1 << 20))
                        if not chunk:
                            raise ValueError("Truncated section")
                        size -= len(chunk)
                        digest.update(chunk)
                    if digest.digest() != expected:
                        raise ValueError("Invalid section checksum")
                parts[key] = line
            if f.read(1):
                raise ValueError("Unexpected trailing data")
    if len(parts) != len(rows):
        raise ValueError("Catalog size mismatch")
    return "WikiDict/3\n" + "".join(parts.pop(row)+"\n" for row in rows)

if __name__ == "__main__":
    print(catalog(Path(sys.argv[1]), Path.cwd()), end="")
