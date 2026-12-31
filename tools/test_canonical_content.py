"""Small synthetic exact canonical release reconstruction; no user corpus."""
import hashlib
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch
import zlib
from canonical_content import build, TAGS, publish_directory

def word(n): return struct.pack("<I",n)
def sha(data): return hashlib.sha256(data).digest()
def frame(data):
    if not data: return b""
    packed=zlib.compress(data,4)
    return word(len(packed))+word(len(data))+packed
def extent(data): return word(len(data))+sha(data)

ASSET="enwiktionary-20261030"
KEY="1"*64

def fixture(root, *, map_bad=False, links_bad=False, no_etymology=False, update_extra=False,
            bad_hash=False, bad_extent=False, note_bad=False, duplicate=None):
    # One etymology/linked field and one sense/linked field; only the first
    # linked field belongs in the old special derived link column.
    first_tag=3 if no_etymology else 4
    core=b"WIKBLB09\1en\0English\0"+word(2)+b"alpha\0noun\0"+bytes([1])+b"sense\0"+bytes([first_tag,15,0,0])+b"beta\0verb\0"+bytes([2])+b"meaning\0"+bytes([15,0,0])
    cols={0:frame(core),first_tag:frame(b"etymology\0"),15:frame(b"link-a\0link-b\0")}
    parts=[cols.get(tag,b"") for tag in TAGS[:-1]]
    header=b"".join(map(extent,parts))
    (root/(ASSET+".sections")).write_bytes(header+b"".join(parts)+(b"junk" if bad_extent else b""))
    map_bits=bytes([1,first_tag,15,0,2,15,0])
    if map_bad: map_bits=map_bits[:-1]+b"\1"
    notes=frame(word(3 if note_bad else 2)+word(1)+b"unique tag sixteen\0"+word(0))
    links=b"" if no_etymology else frame(b"link-b\0" if links_bad else b"link-a\0")
    updates=[frame(map_bits),notes,links]
    (root/"updates-v1.bin").write_bytes(b"".join(updates)+(b"ignored" if update_extra else b""))
    def row(key, parts, start=0):
        return key+"\t"+str(start)+"\t"+"\t".join(f"{len(p)}\t{sha(p).hex()}" for p in parts)+"\n"
    (root/"updates-v1.list").write_text("WikiDictUpdates/1\n"+row(KEY,updates))
    if duplicate is not None:
        with (root/"updates-v1.list").open("a") as f:
            f.write(row(KEY,duplicate,sum(map(len,updates))))
        with (root/"updates-v1.bin").open("ab") as f:
            f.write(b"".join(duplicate))
    d="0"*64 if bad_hash else sha(header).hex()
    (root/"dictionaries-v3.list").write_text(f"WikiDict/3\n{ASSET}.wdb\t0\t100\t100\t{KEY}\tEnglish (en → en)\t0\t{d}\n")
    (root/"snapshot.json").write_text('{"synthetic":true}')
    (root/"languages.tsv").write_text("en\tEnglish\n")
    return header+extent(notes)+b"".join(parts)+notes

class CanonicalContentTest(unittest.TestCase):
    def case(self, **kwargs):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp); source=root/"source"; source.mkdir(); target=root/"out"
            expected=fixture(source,**kwargs)
            build(source,target)
            returned=(target/(ASSET+".content")).read_bytes()
            self.assertEqual(returned,expected)
            fields=(target/"dictionaries-v4.list").read_text().splitlines()[1].split("\t")
            self.assertEqual(fields[:4],[ASSET+".content","0",str(len(expected)),sha(expected[:540]).hex()])
            self.assertEqual((target/"snapshot.json").read_bytes(),(source/"snapshot.json").read_bytes())
            self.assertFalse(list(target.glob("*.wdb")))
            self.assertFalse(list(target.glob("updates*")))

    def failed(self, **kwargs):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp); source=root/"source"; source.mkdir(); target=root/"out"
            fixture(source,**kwargs)
            with self.assertRaises(ValueError): build(source,target)
            self.assertFalse(target.exists())
            self.assertFalse(target.with_name("out.part").exists())

    def test_exact_content_and_derived(self): self.case()
    def test_no_etymology_no_link_derivative(self): self.case(no_etymology=True)
    def test_bad_map(self): self.failed(map_bad=True)
    def test_bad_link(self): self.failed(links_bad=True)
    def test_unclaimed_update(self): self.failed(update_extra=True)
    def test_unclaimed_section(self): self.failed(bad_extent=True)
    def test_bad_header(self): self.failed(bad_hash=True)
    def test_bad_notes_ordinal(self): self.failed(note_bad=True)
    def test_ambiguous_updates(self): self.failed(duplicate=[frame(b"\0"),b"",b""])
    def test_no_replace_concurrent_destination(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source=root/"source";source.mkdir();target=root/"out"
            fixture(source)
            def race(stage,destination):
                destination.mkdir()
                (destination/"keep").write_text("other publisher")
                publish_directory(stage,destination)
            with patch("canonical_content.publish_directory",side_effect=race), self.assertRaises(FileExistsError):
                build(source,target)
            self.assertEqual((target/"keep").read_text(),"other publisher")
            self.assertFalse(target.with_name("out.part").exists())


    def test_empty_competing_destination_inode_is_preserved(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source=root/"source";source.mkdir();target=root/"out"
            fixture(source)
            identity=[]
            def race(stage,destination):
                destination.mkdir()
                st=destination.stat()
                identity.append((st.st_dev,st.st_ino))
                publish_directory(stage,destination)
            with patch("canonical_content.publish_directory",side_effect=race), self.assertRaises(FileExistsError):
                build(source,target)
            st=target.stat()
            self.assertEqual((st.st_dev,st.st_ino),identity[0])
            self.assertFalse(list(target.iterdir()))
            self.assertFalse(target.with_name("out.part").exists())

if __name__=="__main__": unittest.main()
