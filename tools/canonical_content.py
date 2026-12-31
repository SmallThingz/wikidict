"""Repack verified v3 content and the unique tag-16 column only.

Offline acquisition tool. No network, no release mutation. Run with an input
directory containing the exact published catalogs, .sections, updates-v1.bin
and provenance metadata. The destination must not exist. A complete canonical
directory is published only after every source extent and derived column agree.
"""
import argparse
import ctypes
import os
from hashlib import sha256
from pathlib import Path
import re
import shutil
import struct
import zlib

LIMIT = 64 << 20
CHUNK = 256 << 10
MAX_EDITION = 32 << 30
TAGS = [0, *range(3, 17)]
DIGEST = re.compile(r"[a-f0-9]{64}")
ASSET = re.compile(r"[a-z0-9_-]+wiktionary-[0-9]{8}\.wdb")
EMPTY = sha256(b"").digest()


def require(valid, detail):
    if not valid:
        raise ValueError(detail)


def exact(file, size):
    data = file.read(size)
    require(len(data) == size, "Truncated canonical source")
    return data


def number(data):
    return struct.unpack("<I", data)[0]


def at(file, offset, size):
    file.seek(offset)
    return exact(file, size)


def walk_ranges(file, start, size, digest, output=None, aggregate=None):
    require(0 <= start <= file.seek(0, 2) - size and size >= 0, "Invalid source extent")
    file.seek(start)
    h = sha256()
    while size:
        data = exact(file, min(CHUNK, size))
        h.update(data)
        if aggregate is not None:
            aggregate.update(data)
        if output is not None:
            output.write(data)
        size -= len(data)
    require(h.digest() == digest, "Published column checksum mismatch")


class Frames:
    """One bounded frame of one immutable compressed column."""
    def __init__(self, path, start, size, digest):
        self.file = path.open("rb")
        self.file.seek(start)
        self.remaining = size
        self.digest = digest
        self.hash = sha256()
        self.data = b""
        self.pos = 0

    def close(self):
        self.file.close()

    def fill(self):
        if self.pos < len(self.data):
            return True
        if self.remaining == 0:
            return False
        require(self.remaining >= 8, "Truncated column frame")
        header=exact(self.file,8)
        self.hash.update(header)
        packed, raw = struct.unpack("<II", header)
        require(0 < packed <= LIMIT and 0 < raw <= LIMIT and packed <= self.remaining-8,
                "Invalid column frame size")
        decoder = zlib.decompressobj()
        data=exact(self.file,packed)
        self.hash.update(data)
        self.data = decoder.decompress(data, raw+1)
        require(len(self.data) == raw and decoder.eof and not decoder.unused_data and
                not decoder.unconsumed_tail, "Invalid column compressed data")
        self.remaining -= 8+packed
        self.pos = 0
        return True

    def read(self, size):
        result = bytearray()
        while len(result) < size:
            require(self.fill(), "Truncated column")
            n = min(size-len(result), len(self.data)-self.pos)
            result += self.data[self.pos:self.pos+n]
            self.pos += n
        return bytes(result)

    def byte(self):
        require(self.fill(), "Truncated column")
        value = self.data[self.pos]
        self.pos += 1
        return value

    def field(self, keep=False):
        result = bytearray() if keep else None
        length = 0
        while True:
            require(self.fill(), "Truncated column field")
            end = self.data.find(b"\0", self.pos)
            stop = len(self.data) if end < 0 else end+1
            length += stop-self.pos
            require(length <= (32 << 20)+1, "Oversize field")
            if keep:
                result.extend(self.data[self.pos:stop])
            self.pos = stop
            if end >= 0:
                return bytes(result) if keep else length

    def word(self):
        return number(self.read(4))

    def finish(self):
        require(not self.fill(), "Trailing derived or content column bytes")
        require(self.hash.digest()==self.digest,"Column bytes changed during logical verification")


def load_updates(path):
    by_hash = {}
    extents = []
    with path.open(encoding="utf-8") as source:
        require(source.readline() == "WikiDictUpdates/1\n", "Wrong updates catalog")
        for line in source:
            f = line.rstrip("\n").split("\t")
            require(len(f) == 8 and DIGEST.fullmatch(f[0]), "Invalid update row")
            at_offset = int(f[1])
            start = at_offset
            parts = []
            for index in range(3):
                n, digest = int(f[2+2*index]), f[3+2*index]
                require(0 <= n <= (1 << 31)-1 and DIGEST.fullmatch(digest) and
                        0 <= at_offset <= MAX_EDITION-n, "Invalid update extent")
                parts.append((at_offset, n, bytes.fromhex(digest)))
                at_offset += n
            # Equal old indexed content may occur in several editions. It is
            # safe to share only if all update bytes are identical.
            prior = by_hash.setdefault(f[0], parts)
            require([(n,h) for _,n,h in prior] == [(n,h) for _,n,h in parts],
                    "Ambiguous duplicate updates key")
            extents.append((start, at_offset, parts))
    require(by_hash, "Missing updates")
    return by_hash, extents


def verify_derived(section_path, parts, updates_path, update_parts):
    core = Frames(section_path, *parts[0])
    # The position map must reconstruct from core tags exactly. Link values
    # are already in the tag-15 stream, never unique extra content.
    positions = Frames(updates_path, *update_parts[0])
    notes = Frames(updates_path, *update_parts[1]) if update_parts[1][1] else None
    links = Frames(updates_path, *update_parts[2]) if update_parts[2][1] else None
    fields = {tag: Frames(section_path, *part) for tag,part in zip(TAGS[:-1],parts)
              if tag and part[1]}
    stream15 = fields.get(15)
    try:
        require(core.read(9) == b"WIKBLB09\1", "Wrong source core")
        require(core.field() > 1 and core.field() > 1, "Missing dictionary metadata")
        count = core.word()
        require(0 < count <= 10_000_000, "Invalid source word count")
        section = 0
        etymology = False
        relevant_links = 0
        next_note = notes.word() if notes else 0
        require(notes is None or next_note>0,"Invalid empty notes stream")
        previous = b""
        for _ in range(count):
            title = core.field(True)
            require(1 < len(title) <= 1_048_577 and title > previous, "Unsorted title")
            title[:-1].decode("utf-8")
            previous = title
            while core.field() > 1:
                section += 1
                parent = 0
                while True:
                    tag = core.byte()
                    require(tag < 16 and positions.byte() == tag, "Position map differs from source core")
                    if not tag:
                        break
                    if tag < 3:
                        core.field()
                    else:
                        require(tag in fields, "Missing selected source column")
                        if tag == 15:
                            # The old links column is empty iff no etymology
                            # exists anywhere in this dictionary (checked below).
                            if parent in (0, 4):
                                relevant_links += 1
                            if parent in (0, 4) and links:
                                require(stream15.field(True) == links.field(True),
                                        "Derived link values differ from source")
                            else:
                                stream15.field()
                        else:
                            fields[tag].field()
                    if tag != 15:
                        parent = tag
                    etymology |= tag == 4
                if notes and next_note == section:
                    n = notes.word()
                    require(0 < n <= 1_000_000, "Invalid notes ordinal count")
                    for _ in range(n):
                        notes.field()
                    next_note = notes.word()
                    require(next_note == 0 or next_note > section, "Invalid notes ordinal")
        require(next_note == 0, "Notes beyond source")
        require((links is not None) == (etymology and relevant_links > 0), "Missing or unexpected derived links")
        # When etymology exists and relevant links are present, verify exact
        # absence too: missing old links may not conceal unique content.
        core.finish()
        positions.finish()
        for reader in fields.values():
            reader.finish()
        if notes:
            notes.finish()
        if links:
            links.finish()
    finally:
        for reader in [core, positions, notes, links, *fields.values()]:
            if reader:
                reader.close()


def emit_content_member(path,start,header_digest,update_path,update,output,source_hash=None):
    """Validate one original content pair and emit the byte-exact V4 member.

    Both whole-corpus and bounded-edition acquisitions share this operation.
    source_hash, if supplied, sees old header+parts in exact original order.
    """
    with path.open("rb") as section:
        header=at(section,start,504)
        require(sha256(header).hexdigest()==header_digest,"Source header checksum mismatch")
        parts=[]
        offset=start+504
        for i in range(14):
            n=number(header[i*36:i*36+4])
            digest=header[i*36+4:(i+1)*36]
            require(n<=(1<<31)-1 and (n or digest==EMPTY) and (i or n) and
                    0<=offset<=MAX_EDITION-n,"Invalid source part")
            parts.append((offset,n,digest))
            offset+=n
        # Exact logical verification and independently hashed sequential copy.
        verify_derived(path,parts,update_path,update)
        ext=update[1]
        canonical_header=header+struct.pack("<I",ext[1])+ext[2]
        size=len(canonical_header)+sum(part[1] for part in parts)+ext[1]
        pos=output.tell()
        require(pos+size<=MAX_EDITION,"Canonical edition too large")
        output.write(canonical_header)
        if source_hash is not None:
            source_hash.update(header)
        for part in parts:
            walk_ranges(section,*part,output,source_hash)
        with update_path.open("rb") as upd:
            walk_ranges(upd,*ext,output)
        require(output.tell()==pos+size,"Canonical extent differs")
    return offset,size,sha256(canonical_header).hexdigest()


def publish_directory(stage,destination):
    # Linux renameat2 with NOREPLACE preserves atomic whole-directory publication
    # without clobbering a destination created while a large corpus was processed.
    libc=ctypes.CDLL(None,use_errno=True)
    rename=getattr(libc,"renameat2",None)
    require(rename is not None,"Atomic no-replace directory publication is unavailable")
    rename.argtypes=[ctypes.c_int,ctypes.c_char_p,ctypes.c_int,ctypes.c_char_p,ctypes.c_uint]
    rename.restype=ctypes.c_int
    if rename(-100,os.fsencode(stage),-100,os.fsencode(destination),1)!=0:
        error=ctypes.get_errno()
        raise OSError(error,os.strerror(error),str(destination))


def build(source, destination):
    require(not destination.exists(), "Destination already exists")
    stage = destination.with_name(destination.name+".part")
    stage.mkdir()
    owned=stage.stat(follow_symlinks=False)
    try:
        updates_path = source/"updates-v1.bin"
        updates, extents = load_updates(source/"updates-v1.list")
        with updates_path.open("rb") as upd:
            end = 0
            for start, stop, parts in sorted(extents):
                require(start == end, "Uncatalogued or overlapping update bytes")
                for part in parts:
                    walk_ranges(upd, *part)
                end = stop
            require(end == upd.seek(0,2), "Uncatalogued trailing update bytes")
        seen = set()
        coverage = {}
        assets = {}
        with (source/"dictionaries-v3.list").open(encoding="utf-8") as catalog, \
                (stage/"dictionaries-v4.list").open("x", encoding="utf-8") as listing:
            require(catalog.readline() == "WikiDict/3\n", "Wrong source catalog")
            listing.write("WikiDict/4\n")
            for line in catalog:
                f = line.rstrip("\n").split("\t")
                require(len(f)==8 and ASSET.fullmatch(f[0]) and DIGEST.fullmatch(f[4]) and
                        DIGEST.fullmatch(f[7]) and f[5], "Invalid source catalog row")
                asset = f[0].removesuffix(".wdb")
                path = source/(asset+".sections")
                start = int(f[6])
                require(start == coverage.get(asset,0), "Uncatalogued or overlapping section bytes")
                require(f[4] in updates, "Missing unique content update")
                update = updates[f[4]]
                seen.add(f[4])
                name=asset+".content"
                with (stage/name).open("ab") as output:
                    pos=output.tell()
                    offset,size,digest=emit_content_member(path,start,f[7],updates_path,update,output)
                coverage[asset]=offset
                listing.write("\t".join((name,str(pos),str(size),digest,f[5]))+"\n")
                assets[name]=pos+size
        require(seen == set(updates), "Uncatalogued unique content update")
        require(assets, "No canonical content")
        require({p.name for p in source.glob("*.sections")} == {asset+".sections" for asset in coverage},
                "Uncatalogued source edition")
        for asset, stop in coverage.items():
            require((source/(asset+".sections")).stat().st_size==stop,
                    "Uncatalogued trailing section bytes")
        # Provenance is content metadata, not a precomputed search index.
        # Preserve exact unique release sources required to audit reconstruction.
        for name in ("snapshot.json","languages.tsv"):
            shutil.copyfile(source/name,stage/name)
        publish_directory(stage,destination)
    except BaseException:
        # Retire only this invocation's exact newly created directory even if
        # a concurrent process created/replaced another destination.
        try: current=stage.stat(follow_symlinks=False)
        except FileNotFoundError: current=None
        if current is not None and (current.st_dev,current.st_ino)==(owned.st_dev,owned.st_ino):
            shutil.rmtree(stage)
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    build(args.source, args.destination)
