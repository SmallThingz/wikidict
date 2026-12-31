"""Synthetic multi-edition bounded/whole reconstruction and strict receipts."""
import json
from pathlib import Path
import tempfile
import unittest
from canonical_content import build, TAGS
from canonical_content_edition import prepare, edition, aggregate
from test_canonical_content import word, sha, frame, extent

EN="enwiktionary-20261030"
FR="frwiktionary-20261030"

def pair(title,label):
    core=b"WIKBLB09\1en\0"+label+b"\0"+word(1)+title+b"\0noun\0\1sense\0\x04\x0f\0\0"
    parts={0:frame(core),4:frame(b"origin\0"),15:frame(b"related\t"+title+b"\0")}
    ordered=[parts.get(tag,b"") for tag in TAGS[:-1]]
    header=b"".join(map(extent,ordered))
    updates=[frame(b"\1\x04\x0f\0"),frame(word(1)+word(1)+b"note-"+title+b"\0"+word(0)),
             frame(b"related\t"+title+b"\0")]
    return header+b"".join(ordered),sha(header).hex(),updates

def fixture(source,inventory):
    source.mkdir()
    (source/"snapshot.json").write_text('{"synthetic":true}')
    (source/"languages.tsv").write_text("heading\nEnglish\nFrench\n")
    assets=[];wdb={EN:bytearray(),FR:bytearray()}
    def asset(name,data):
        assets.append({"name":name,"size":len(data),"digest":"sha256:"+sha(data).hex(),"id":len(assets)+1})
    updates=bytearray();update_rows=[];catalog=["WikiDict/3"]
    members=[]
    # Old WDB order is intentionally different from global query popularity
    # order; source sections still follow the global catalog.
    old_raw={title:(b"indexed-"+title)*13 for title in (b"alpha",b"beta",b"gamma")}
    wdb[EN]+=old_raw[b"gamma"]+old_raw[b"alpha"];wdb[FR]+=old_raw[b"beta"]
    # Interleave editions in global list; their per-edition extents remain
    # ordered, so aggregate must not concatenate per-edition catalogs blindly.
    for ed,title,label in ((EN,b"alpha",b"English"),(FR,b"beta",b"French"),(EN,b"gamma",b"German")):
        data,header_hash,parts=pair(title,label)
        raw=old_raw[title]
        key=sha(raw).hex();prior=len(old_raw[b"gamma"]) if title==b"alpha" else 0
        path=source/(ed+".sections");pos=path.stat().st_size if path.exists() else 0
        with path.open("ab") as file:file.write(data)
        catalog.append(f"{ed}.wdb\t{prior}\t{len(raw)}\t{len(raw)}\t{key}\t{label.decode()}\t{pos}\t{header_hash}")
        members.append((key,parts))
    # Different update bundle order must not alter original catalog order.
    for key,parts in reversed(members):
        start=len(updates);updates+=b"".join(parts)
        update_rows.append(key+"\t"+str(start)+"\t"+"\t".join(f"{len(p)}\t{sha(p).hex()}" for p in parts))
    (source/"updates-v1.bin").write_bytes(updates)
    (source/"updates-v1.list").write_text("WikiDictUpdates/1\n"+"\n".join(update_rows)+"\n")
    (source/"dictionaries-v3.list").write_text("\n".join(catalog)+"\n")
    for ed in (EN,FR):
        asset(ed+".sections",(source/(ed+".sections")).read_bytes())
        asset(ed+".wdb",wdb[ed]) # only the immutable inventory; old WDB is never downloaded
    for name in ("snapshot.json","languages.tsv","updates-v1.bin","updates-v1.list","dictionaries-v3.list"):
        asset(name,(source/name).read_bytes())
    inventory.write_text(json.dumps({"release_id":123,"tag":"wiktionaries-kaikki-20261030","assets":assets}))

class EditionTest(unittest.TestCase):
    def setup(self,root):
        source=root/"source";inventory=root/"inventory.json";fixture(source,inventory)
        prep=root/"prepare";prepare(source,inventory,prep)
        first=root/"en";second=root/"fr"
        return source,inventory,prep,first,second

    def test_bounded_identical_to_whole_and_interleaved_catalog(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source,inv,prep,first,second=self.setup(root)
            whole=root/"whole";build(source,whole)
            # Each conversion succeeds with only the target edition available.
            other=source/(FR+".sections");held=root/"held-fr";other.rename(held)
            edition(source,inv,prep,EN,first);held.rename(other)
            other=source/(EN+".sections");held=root/"held-en";other.rename(held)
            edition(source,inv,prep,FR,second);held.rename(other)
            self.assertEqual((whole/(EN+".content")).read_bytes(),(first/(EN+".content")).read_bytes())
            self.assertEqual((whole/(FR+".content")).read_bytes(),(second/(FR+".content")).read_bytes())
            final=root/"final";aggregate(source,inv,prep,[first,second],final)
            self.assertEqual((whole/"dictionaries-v4.list").read_bytes(),(final/"dictionaries-v4.list").read_bytes())
            self.assertEqual([x.split("\t")[0] for x in (final/"dictionaries-v4.list").read_text().splitlines()[1:]],
                             [EN+".content",FR+".content",EN+".content"])
            self.assertFalse(list(final.glob("*.content"))) # no duplicate copy

    def receipts(self,root):
        source,inv,prep,first,second=self.setup(root)
        edition(source,inv,prep,EN,first);edition(source,inv,prep,FR,second)
        return source,inv,prep,first,second

    def test_missing_duplicate_and_wrong_order_receipts(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source,inv,prep,first,second=self.receipts(root)
            for i,dirs in enumerate(([first],[first,first],[second,first])):
                target=root/f"bad-{i}"
                with self.assertRaises(ValueError):aggregate(source,inv,prep,dirs,target)
                self.assertFalse(target.exists());self.assertFalse(target.with_name(target.name+".part").exists())

    def test_remote_readback_can_retire_local_content_but_preserves_original_assets(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source,inv,prep,first,second=self.receipts(root)
            expected=json.loads(inv.read_text())
            for directory,ed in ((first,EN),(second,FR)):
                content=directory/(ed+".content");data=content.read_bytes()
                expected["assets"].append({"name":content.name,"size":len(data),"digest":"sha256:"+sha(data).hex(),
                                           "id":len(expected["assets"])+1})
                content.unlink() # synthetic fixture only
            remote=root/"remote.json";remote.write_text(json.dumps(expected))
            final=root/"final";aggregate(source,inv,prep,[first,second],final,remote)
            self.assertTrue((final/"canonical-release.json").is_file())
            expected["assets"][-1]["digest"]="sha256:"+"0"*64
            remote.write_text(json.dumps(expected))
            with self.assertRaises(ValueError):aggregate(source,inv,prep,[first,second],root/"bad-digest",remote)
            expected["assets"].pop(0);remote.write_text(json.dumps(expected))
            with self.assertRaises(ValueError):aggregate(source,inv,prep,[first,second],root/"bad-old",remote)

    def test_wrong_original_wdb_extent_fails_before_any_output(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source=root/"source";inv=root/"inventory.json";fixture(source,inv)
            value=json.loads(inv.read_text())
            next(row for row in value["assets"] if row["name"]==EN+".wdb")["size"]+=1
            inv.write_text(json.dumps(value))
            with self.assertRaises(ValueError):prepare(source,inv,root/"bad")
            self.assertFalse((root/"bad").exists())

    def test_overlapping_old_wdb_members_fail_even_with_valid_catalog_digest(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source=root/"source";inv=root/"inventory.json";fixture(source,inv)
            catalog=source/"dictionaries-v3.list"
            lines=catalog.read_text().splitlines()
            f=lines[1].split("\t");f[1]="0";lines[1]="\t".join(f)
            raw=("\n".join(lines)+"\n").encode();catalog.write_bytes(raw)
            inventory=json.loads(inv.read_text())
            entry=next(row for row in inventory["assets"] if row["name"]==catalog.name)
            entry["size"]=len(raw);entry["digest"]="sha256:"+sha(raw).hex();inv.write_text(json.dumps(inventory))
            with self.assertRaises(ValueError):prepare(source,inv,root/"bad")
    def test_updates_identity_change_and_catalog_receipt_tamper(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source,inv,prep,first,second=self.receipts(root)
            receipt=first/"edition.json";value=json.loads(receipt.read_text());value["row_sha256"]="0"*64
            receipt.write_text(json.dumps(value))
            with self.assertRaises(ValueError):aggregate(source,inv,prep,[first,second],root/"bad-receipt")
            upd=source/"updates-v1.bin";upd.write_bytes(upd.read_bytes()+b"x")
            with self.assertRaises(ValueError):edition(source,inv,prep,EN,root/"bad-updates")

if __name__=="__main__":unittest.main()
