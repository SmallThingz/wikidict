"""Create the release catalogue from concatenated WIKBLB09 members."""
from hashlib import sha256
from mmap import mmap, ACCESS_READ
from pathlib import Path
from struct import unpack_from
from sys import argv

def members(file):
    with file.open("rb") as f, mmap(f.fileno(), 0, access=ACCESS_READ) as data:
        pos = 0
        while pos < len(data):
            if data[pos:pos+9] != b"WIKBLB09\x01":
                raise ValueError(f"Invalid member at {file}:{pos}")
            code_end = data.find(b"\0", pos+9)
            heading_end = data.find(b"\0", code_end+1)
            if code_end <= pos+9 or heading_end <= code_end+1:
                raise ValueError("Missing language or heading")
            code = data[pos+9:code_end].decode()
            heading = data[code_end+1:heading_end].decode()
            count, blocks = unpack_from("<II", data, heading_end+1)
            size, = unpack_from("<I", data, heading_end+9+12*count+4*blocks)
            if not 0 < blocks <= count or not 0 < size <= len(data)-pos:
                raise ValueError("Invalid index")
            digest = sha256(memoryview(data)[pos:pos+size]).hexdigest()
            yield pos,size,digest,count,code,heading
            pos += size

def index(folder):
    rows = []
    for file in folder.glob("*wiktionary-*.wdb"):
        edition = file.name.split("wiktionary-")[0]
        for offset,size,digest,count,code,name in members(file):
            label = f"{name} ({code} → {edition})"
            rows.append((count, f"{file.name}\t{offset}\t{size}\t{size}\t{digest}\t{label}"))
    if not rows:
        raise ValueError("No edition archives")
    print("WikiDict/2")
    for _, line in sorted(rows, reverse=True):
        print(line)

if __name__ == "__main__":
    index(Path(argv[1]))

