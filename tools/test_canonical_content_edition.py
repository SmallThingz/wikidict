"""Synthetic multi-edition bounded/whole reconstruction and strict receipts."""
import json
import base64
import gzip
import zipfile
from pathlib import Path
import tempfile
import unittest
from canonical_content import build, TAGS
from canonical_content_edition import prepare, edition, aggregate, PROVENANCE_NAME, validate_catalogue_headings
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
    for ed,title,label in ((EN,b"alpha",b"English"),(FR,b"beta",b"French"),(EN,b"gamma",b"German (dialect)")):
        data,header_hash,parts=pair(title,label)
        raw=old_raw[title]
        key=sha(raw).hex();prior=len(old_raw[b"gamma"]) if title==b"alpha" else 0
        path=source/(ed+".sections");pos=path.stat().st_size if path.exists() else 0
        with path.open("ab") as file:file.write(data)
        decorated=f"{label.decode()} (test code → {ed.split('wiktionary-')[0]})"
        catalog.append(f"{ed}.wdb\t{prior}\t{len(raw)}\t{len(raw)}\t{key}\t{decorated}\t{pos}\t{header_hash}")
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

def named_fixture(source,inventory,root):
    prior=json.loads(inventory.read_text())
    records=[]
    for ed,headings in ((EN,["English","German (dialect)"]),(FR,["French"])):
        path=root/(ed+".zip");raw=("heading\n"+"\n".join(headings)+"\n").encode()
        with zipfile.ZipFile(path,"w",compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr("languages.tsv",raw)
        packed=path.read_bytes()
        asset={"name":path.name,"id":len(prior["assets"])+1,"size":len(packed),
               "digest":"sha256:"+sha(packed).hex()}
        prior["assets"].append(asset)
        with zipfile.ZipFile(path) as z:
            info=z.getinfo("languages.tsv")
            records.append({"asset":path.name,"asset_id":asset["id"],"source_asset_sha256":sha(packed).hex(),
                            "member":"languages.tsv","local_header_offset":info.header_offset,
                            "central_entry_offset":z.start_dir,"compressed_size":info.compress_size,
                            "raw_size":info.file_size,"crc32":f"{info.CRC:08x}","sha256":sha(raw).hex(),
                            "expected_catalog_rows":len(headings),"heading_rows":len(headings),
                            "unique_heading_rows":len(headings),"base64":base64.b64encode(raw).decode()})
    inventory.write_text(json.dumps(prior))
    return {"schema":"WikiDictOriginalLanguageManifestProvenance/1","release_id":prior["release_id"],
            "tag":prior["tag"],"manifests":records}


class EditionTest(unittest.TestCase):
    def setup(self,root):
        source=root/"source";inventory=root/"inventory.json";fixture(source,inventory)
        prep=root/"prepare";prepare(source,inventory,prep)
        first=root/"en";second=root/"fr"
        return source,inventory,prep,first,second

    def test_exact_catalogue_producer_decoration_not_raw_label_normalization(self):
        validate_catalogue_headings(["English (en → simple)"],"simple",["English"])
        validate_catalogue_headings(["German (dialect) (test code → en)"],"en",["German (dialect)"])
        validate_catalogue_headings(["(베트남어) (unknown → ko)"],"ko",["(베트남어)"])
        # Actual source names AND codes contain parentheses. Lala has
        # two possible exact prefixes; its other row fixes the unique
        # assignment, regardless of catalogue order.
        labels=["Lala (Afrique du Sud) (lala (Afrique du Sud) → fr)",
                "Tep (Nigeria) (tep (Nigeria) → fr)","Lala (lala → fr)"]
        headings=["Lala","Tep (Nigeria)","Lala (Afrique du Sud)"]
        validate_catalogue_headings(labels,"fr",headings)
        validate_catalogue_headings(list(reversed(labels)),"fr",headings)
        for label in ("English","English (en → fr)","English ( → en)","English (en → en) "):
            with self.assertRaises(ValueError):validate_catalogue_headings([label],"en",["English"])
        # Two possible complete assignments are unqualified, not
        # silently resolved by whichever delimiter comes first/last.
        with self.assertRaises(ValueError):
            validate_catalogue_headings(["A (B) (x → en)","A (B) (y → en)"],"en",["A","A (B)"])
        with self.assertRaises(ValueError):
            validate_catalogue_headings(["A (x → en)","A (y → en)"],"en",["A","B"])

    def test_verified_named_provenance_published_exactly_and_required_for_raw(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source=root/"source";inv=root/"inventory.json";fixture(source,inv)
            bundle=named_fixture(source,inv,root)
            prep=root/"prepare";prepare(source,inv,prep)
            first=root/"en";second=root/"fr";edition(source,inv,prep,EN,first);edition(source,inv,prep,FR,second)
            with self.assertRaises(ValueError):aggregate(source,inv,prep,[first,second],root/"missing")
            self.assertFalse((root/"missing").exists())
            path=root/"provenance.gz";raw=gzip.compress(json.dumps(bundle).encode(),mtime=0)
            path.write_bytes(raw);final=root/"final"
            aggregate(source,inv,prep,[first,second],final,None,path,sha(raw).hex())
            self.assertEqual((final/PROVENANCE_NAME).read_bytes(),raw)
            result=json.loads((final/"canonical-release.json").read_bytes())
            self.assertEqual(result["metadata"][PROVENANCE_NAME],{"size":len(raw),"sha256":sha(raw).hex()})
            self.assertFalse(list(final.glob("*.content")))

    def test_named_provenance_rejects_foreign_duplicate_corrupt_wrong_headings_and_extra_stream(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent) as tmp:
            root=Path(tmp);source=root/"source";inv=root/"inventory.json";fixture(source,inv)
            bundle=named_fixture(source,inv,root)
            prep=root/"prepare";prepare(source,inv,prep)
            first=root/"en";second=root/"fr";edition(source,inv,prep,EN,first);edition(source,inv,prep,FR,second)
            payload=json.dumps(bundle)
            variants=[]
            for field,value in (("asset_id",0),("crc32","00000000"),("central_entry_offset",0),("member","other.tsv")):
                changed=json.loads(payload);changed["manifests"][0][field]=value;variants.append(changed)
            changed=json.loads(payload);changed["manifests"][1]=changed["manifests"][0];variants.append(changed)
            changed=json.loads(payload);changed["release_id"]+=1;variants.append(changed)
            changed=json.loads(payload);m=changed["manifests"][0];new=b"heading\nEnglish\nSpanish\n"
            import zlib
            m.update(raw_size=len(new),sha256=sha(new).hex(),crc32=f"{zlib.crc32(new):08x}",
                     base64=base64.b64encode(new).decode())
            variants.append(changed)
            streams=[gzip.compress(json.dumps(v).encode(),mtime=0) for v in variants]
            original=gzip.compress(payload.encode(),mtime=0)
            streams.extend((original+gzip.compress(b"extra",mtime=0),gzip.compress(b"x"*(2*(1<<20)+1),mtime=0)))
            for i,data in enumerate(streams):
                path=root/"provenance.gz";path.write_bytes(data);target=root/f"bad-provenance-{i}"
                with self.assertRaises(ValueError):aggregate(source,inv,prep,[first,second],target,None,path,sha(data).hex())
                self.assertFalse(target.exists())
            path.write_bytes(original)
            with self.assertRaises(ValueError):aggregate(source,inv,prep,[first,second],root/"wrong-sha",None,path,"0"*64)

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
