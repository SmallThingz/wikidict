"""Bounded offline migration of the exact one Wikidict release.

prepare: validates original immutable release inventory, catalogs, all WDB and
section member ranges, and every update byte once.
edition: needs only that edition's .sections and the prepared shared updates;
emits exactly the same .content bytes as the all-corpus repacker plus receipt.
aggregate: revalidates all receipt identities/order and reconstructs the global
V4 catalog in original row order, without duplicating canonical content files.
No command downloads, uploads, deletes source assets or activates the release.
"""
import argparse
import base64
import binascii
from collections import deque
from contextlib import contextmanager
from hashlib import sha256
import json
from pathlib import Path
import re
import shutil
import zlib

from canonical_content import (
    ASSET, DIGEST, MAX_EDITION, CHUNK, require, load_updates, walk_ranges,
    emit_content_member, publish_directory,
)

METADATA=("dictionaries-v3.list","updates-v1.list","snapshot.json","languages.tsv")
TAG=re.compile(r"wiktionaries-kaikki-[0-9]{8}")
SECTION=re.compile(r"[a-z0-9_-]+wiktionary-[0-9]{8}[.]sections")


def json_bytes(value):
    return (json.dumps(value,ensure_ascii=False,sort_keys=True,separators=(",",":"))+"\n").encode()


def read_small(path,limit=16<<20):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size<=limit,
            f"Invalid or oversized metadata file: {path.name}")
    return path.read_bytes()


def inventory(path):
    raw=read_small(path,2<<20)
    value=json.loads(raw)
    require(isinstance(value,dict),"Invalid release inventory object")
    require(type(value.get("release_id")) is int and value["release_id"]>0 and
            isinstance(value.get("tag"),str) and TAG.fullmatch(value["tag"]),"Invalid release inventory identity")
    rows=value.get("assets")
    require(isinstance(rows,list) and 0<len(rows)<=1000,"Invalid release asset roster")
    assets={}
    ids=set()
    for row in rows:
        require(isinstance(row,dict),"Invalid release asset record")
        name=row.get("name")
        aid=row.get("id");size=row.get("size");digest=row.get("digest")
        require(isinstance(name,str) and name not in assets and Path(name).name==name and
                name not in (".","..") and type(aid) is int and aid>0 and aid not in ids and
                type(size) is int and 0<=size<=MAX_EDITION and
                isinstance(digest,str) and digest.startswith("sha256:") and DIGEST.fullmatch(digest[7:]),
                "Invalid or duplicate release asset")
        ids.add(aid)
        assets[name]={"id":aid,"size":size,"sha256":digest[7:]}
    return value["release_id"],value["tag"],assets,sha256(raw).hexdigest()


def file_identity(path):
    require(path.is_file() and not path.is_symlink(),f"Missing regular input: {path.name}")
    st=path.stat()
    return [st.st_dev,st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns]


def verify_metadata(source,assets):
    for name in METADATA:
        require(name in assets,f"Missing original inventory: {name}")
        raw=read_small(source/name)
        expected=assets[name]
        require(len(raw)==expected["size"] and sha256(raw).hexdigest()==expected["sha256"],
                f"Original metadata digest mismatch: {name}")


def parse_rows(source,assets,updates):
    """Read only global catalog metadata; validate both old asset coverages."""
    rows=[];by_edition={};wdb_ranges={};section_starts={};seen_keys=set()
    with (source/"dictionaries-v3.list").open(encoding="utf-8",newline="") as file:
        require(file.readline()=="WikiDict/3\n","Wrong original catalog")
        for line in file:
            f=line.rstrip("\n").split("\t")
            require(len(f)==8 and ASSET.fullmatch(f[0]) and DIGEST.fullmatch(f[4]) and
                    DIGEST.fullmatch(f[7]) and f[5] and len(rows)<50000,"Invalid original catalog row")
            name=f[0];edition=name.removesuffix(".wdb");section=edition+".sections"
            require(name in assets and section in assets and f[4] in updates,"Uncatalogued original member")
            old_at,packed,size=int(f[1]),int(f[2]),int(f[3])
            require(packed==size and size>0 and 0<=old_at<=assets[name]["size"]-size,
                    "Invalid original WDB extent")
            wdb_ranges.setdefault(name,[]).append((old_at,old_at+size))
            start=int(f[6])
            prior=section_starts.get(edition)
            require(0<=start<=assets[section]["size"]-504 and
                    (start==0 if prior is None else start>=prior+504),"Unordered original section extent")
            section_starts[edition]=start
            row={"fields":f,"edition":edition,"start":start,"line":line}
            rows.append(row);by_edition.setdefault(edition,[]).append(row);seen_keys.add(f[4])
    require(rows and seen_keys==set(updates),"Missing unique update content or original member")
    expected_sections={name for name in assets if name.endswith(".sections")}
    expected_wdb={name for name in assets if name.endswith(".wdb")}
    require(all(SECTION.fullmatch(n) for n in expected_sections) and
            expected_sections=={edition+".sections" for edition in by_edition} and
            expected_wdb==set(wdb_ranges),"Uncatalogued original edition")
    # The published catalog is sorted globally by word count, not by old WDB
    # offset. Ties can legitimately reorder old members; validate coverage
    # in offset order while preserving catalog order for canonical content.
    for name,ranges in wdb_ranges.items():
        end=0
        for start,stop in sorted(ranges):
            require(start==end,"Uncatalogued or overlapping original WDB extent")
            end=stop
        require(end==assets[name]["size"],"Uncatalogued original WDB tail")
    descriptions=[]
    for edition,items in by_edition.items():
        name=edition+".sections"
        for i,row in enumerate(items):
            stop=items[i+1]["start"] if i+1<len(items) else assets[name]["size"]
            require(stop-row["start"]>=504,"Truncated original section extent")
            row["stop"]=stop
        row_hash=sha256("".join(row["line"] for row in items).encode()).hexdigest()
        descriptions.append({"edition":edition,"source":assets[name],"rows":len(items),
                             "row_sha256":row_hash})
    return rows,by_edition,descriptions


def source_plan(source,inventory_path,verify_updates=False):
    rid,tag,assets,inventory_hash=inventory(inventory_path)
    verify_metadata(source,assets)
    require("updates-v1.bin" in assets,"Missing original update asset")
    updates,extents=load_updates(source/"updates-v1.list")
    rows,by_edition,descriptions=parse_rows(source,assets,updates)
    update_path=source/"updates-v1.bin";identity=file_identity(update_path)
    expected=assets["updates-v1.bin"]
    require(identity[2]==expected["size"],"Original update asset size mismatch")
    if verify_updates:
        aggregate=sha256()
        with update_path.open("rb") as upd:
            end=0
            for start,stop,parts in sorted(extents):
                require(start==end,"Uncatalogued or overlapping update extent")
                for part in parts:
                    walk_ranges(upd,*part,aggregate=aggregate)
                end=stop
            require(end==expected["size"] and aggregate.hexdigest()==expected["sha256"],
                    "Original update asset digest or extent mismatch")
        require(file_identity(update_path)==identity,"Original update asset changed during preparation")
    plan={"schema":"WikiDictCanonicalPreparation/1","release_id":rid,"tag":tag,
          "inventory_sha256":inventory_hash,"rows":len(rows),"unique_update_keys":len(updates),
          "updates":expected,"updates_identity":identity,"editions":descriptions,
          "metadata":{name:assets[name] for name in METADATA}}
    return plan,rows,by_edition,updates,assets


@contextmanager
def stage_directory(destination):
    require(not destination.exists(),"Destination already exists")
    stage=destination.with_name(destination.name+".part")
    stage.mkdir()
    owner=stage.stat(follow_symlinks=False)
    try:
        yield stage
        publish_directory(stage,destination)
    except BaseException:
        try:current=stage.stat(follow_symlinks=False)
        except FileNotFoundError:current=None
        if current is not None and (current.st_dev,current.st_ino)==(owner.st_dev,owner.st_ino):
            shutil.rmtree(stage)
        raise


def prepare(source,inventory_path,destination):
    plan,*_=source_plan(source,inventory_path,True)
    with stage_directory(destination) as stage:
        (stage/"preparation.json").write_bytes(json_bytes(plan))


def prepared(source,inventory_path,preparation):
    raw=read_small(preparation/"preparation.json")
    plan,rows,by_edition,updates,assets=source_plan(source,inventory_path)
    require(raw==json_bytes(plan),"Preparation identity differs; revalidate the source inventory")
    return plan,rows,by_edition,updates,assets,sha256(raw).hexdigest()


class DigestWriter:
    def __init__(self,file):
        self.file=file;self.hash=sha256()
    def write(self,data):
        require(self.file.write(data)==len(data),"Cannot write complete canonical content")
        self.hash.update(data)
        return len(data)
    def tell(self):
        return self.file.tell()


def edition(source,inventory_path,preparation,edition_name,destination):
    plan,_,by_edition,updates,_,plan_hash=prepared(source,inventory_path,preparation)
    require(edition_name in by_edition,"Edition absent from exact preparation")
    description=next(d for d in plan["editions"] if d["edition"]==edition_name)
    old=source/(edition_name+".sections")
    identity=file_identity(old)
    require(identity[2]==description["source"]["size"],"Original edition size differs")
    update_path=source/"updates-v1.bin"
    with stage_directory(destination) as stage:
        name=edition_name+".content"
        old_hash=sha256()
        with (stage/name).open("xb") as file, (stage/"dictionaries-v4.list").open("x",encoding="utf-8",newline="") as listing:
            output=DigestWriter(file);listing.write("WikiDict/4\n")
            for row in by_edition[edition_name]:
                f=row["fields"];pos=output.tell()
                stop,size,header_hash=emit_content_member(old,row["start"],f[7],update_path,updates[f[4]],output,old_hash)
                require(stop==row["stop"],"Original edition member extent differs from prepared catalog")
                listing.write("\t".join((name,str(pos),str(size),header_hash,f[5]))+"\n")
            size=output.tell();output_hash=output.hash.hexdigest()
        require(old_hash.hexdigest()==description["source"]["sha256"] and file_identity(old)==identity and
                file_identity(update_path)==plan["updates_identity"],"Original edition/update changed during conversion")
        catalog=read_small(stage/"dictionaries-v4.list")
        receipt={"schema":"WikiDictCanonicalEdition/1","preparation_sha256":plan_hash,"edition":edition_name,
                 "source":description["source"],"rows":description["rows"],"row_sha256":description["row_sha256"],
                 "content":{"name":name,"size":size,"sha256":output_hash},
                 "catalog_sha256":sha256(catalog).hexdigest()}
        (stage/"edition.json").write_bytes(json_bytes(receipt))


def verify_content(path,content):
    identity=file_identity(path)
    require(identity[2]==content["size"],"Canonical content size mismatch")
    h=sha256()
    with path.open("rb") as file:
        while data:=file.read(CHUNK):
            h.update(data)
    require(h.hexdigest()==content["sha256"] and file_identity(path)==identity,
            "Canonical content digest mismatch or changed during verification")


PROVENANCE_NAME="original-language-manifest-provenance.json.gz"
RAW_ZIP=re.compile(r"[a-z0-9_-]+wiktionary-[0-9]{8}[.]zip")


def validate_catalogue_headings(labels,edition,headings):
    """Invert the original producer without changing any stored labels.

    tools/catalogue.py emits f"{name} ({code} → {edition})". Both
    name and code can themselves contain " (", so neither first nor
    last delimiter is reliable. Match exact recorded names and require
    a unique one-to-one assignment, not a lossy normalization.
    """
    raw=set(headings)
    require(len(raw)==len(headings)==len(labels),"Original language manifest heading count differs")
    suffix=f" → {edition})"
    choices=[];owners={heading:set() for heading in raw}
    for i,label in enumerate(labels):
        require(label.endswith(suffix),"Original catalogue language edition suffix differs")
        prefix=label[:-len(suffix)]
        candidates=set();pos=prefix.find(" (")
        while pos>=0:
            if pos+2<len(prefix) and prefix[:pos] in raw:
                candidates.add(prefix[:pos])
            pos=prefix.find(" (",pos+2)
        require(candidates,"Original catalogue language label has no exact manifest heading")
        choices.append(candidates)
        for heading in candidates:owners[heading].add(i)
    # Every uniquely matchable finite bipartite graph contains a
    # degree-one row: otherwise following alternate edges from a
    # perfect matching gives a cycle, yielding another matching.
    # Remove singleton rows and their selected headings; if a cycle
    # or impossible assignment remains, fail closed.
    pending=deque(i for i,options in enumerate(choices) if len(options)==1)
    assigned=0
    while pending:
        i=pending.popleft();options=choices[i]
        if options is None:continue
        require(len(options)==1,"Invalid original language manifest assignment")
        heading=next(iter(options));choices[i]=None;assigned+=1
        for other in owners.pop(heading):
            if other==i:continue
            remaining=choices[other]
            require(remaining is not None and heading in remaining,"Invalid original language manifest relation")
            remaining.remove(heading)
            require(remaining,"Original catalogue language heading assigned more than once")
            if len(remaining)==1:pending.append(other)
    require(assigned==len(labels) and not owners,"Ambiguous original catalogue language heading assignment")


def verify_named_provenance(path,expected_hash,plan,by_edition,old_assets):
    """Preserve exact named original metadata, not another dictionary/index.

    The expected gzip SHA is the independent bounded extraction receipt,
    not a self-asserted field from the supplied bundle.
    """
    names={name for name in old_assets if RAW_ZIP.fullmatch(name)}
    if not names:
        require(path is None and expected_hash is None,"Unexpected original ZIP provenance")
        return None
    require(names=={ed+".zip" for ed in by_edition},"Original raw ZIP edition roster differs")
    require(path is not None and isinstance(expected_hash,str) and DIGEST.fullmatch(expected_hash),
            "Required verified original language provenance missing")
    packed=read_small(path,1<<20)
    require(sha256(packed).hexdigest()==expected_hash,"Original language provenance digest mismatch")
    decoder=zlib.decompressobj(16+zlib.MAX_WBITS)
    raw=decoder.decompress(packed,2*(1<<20)+1)
    require(len(raw)<=2*(1<<20) and decoder.eof and not decoder.unused_data and not decoder.unconsumed_tail,
            "Invalid or excessive original language provenance")
    bundle=json.loads(raw)
    require(isinstance(bundle,dict) and bundle.get("schema")=="WikiDictOriginalLanguageManifestProvenance/1"
            and bundle.get("release_id")==plan["release_id"] and bundle.get("tag")==plan["tag"],
            "Foreign original language provenance release")
    manifests=bundle.get("manifests")
    require(isinstance(manifests,list) and len(manifests)==len(names),"Original language provenance roster differs")
    for value in manifests:
        require(isinstance(value,dict),"Invalid original language manifest")
        name=value.get("asset")
        require(isinstance(name,str) and name in names,"Missing, duplicate or foreign original language manifest")
        names.remove(name)
        asset=old_assets[name]
        require(value.get("asset_id")==asset["id"] and value.get("source_asset_sha256")==asset["sha256"]
                and value.get("member")=="languages.tsv","Original language manifest asset differs")
        size=value.get("raw_size");packed_size=value.get("compressed_size")
        local=value.get("local_header_offset");central=value.get("central_entry_offset")
        require(all(type(n) is int for n in (size,packed_size,local,central))
                and 0<size<=1<<20 and 0<packed_size<=1<<20 and 0<=local<central<asset["size"]
                and packed_size<=central-local-30-len("languages.tsv"),
                "Invalid original language manifest extent")
        payload=value.get("base64")
        require(isinstance(payload,str) and len(payload)==4*((size+2)//3),"Invalid original language manifest encoding")
        try: data=base64.b64decode(payload,validate=True)
        except (ValueError,binascii.Error) as e: raise ValueError("Invalid original language manifest base64") from e
        require(len(data)==size and value.get("sha256")==sha256(data).hexdigest()
                and value.get("crc32")==f"{zlib.crc32(data):08x}","Original language manifest content differs")
        lines=data.decode("utf-8").splitlines()
        ed=name.removesuffix(".zip")
        edition=ed.split("wiktionary-",1)[0]
        labels=[row["fields"][5] for row in by_edition[ed]]
        count=len(labels)
        require(lines and lines[0]=="heading" and len(lines)==count+1
                and len(set(lines[1:]))==count
                and value.get("expected_catalog_rows")==count and value.get("heading_rows")==count
                and value.get("unique_heading_rows")==count,
                "Original language manifest headings differ from canonical source catalogue")
        validate_catalogue_headings(labels,edition,lines[1:])
    require(not names,"Missing original language manifest")
    return packed


def aggregate(source,inventory_path,preparation,edition_dirs,destination,remote_inventory=None,
              named_provenance=None,named_provenance_sha256=None):
    plan,rows,by_edition,_,old_assets,plan_hash=prepared(source,inventory_path,preparation)
    descriptions=plan["editions"]
    provenance=verify_named_provenance(named_provenance,named_provenance_sha256,plan,by_edition,old_assets)
    require(len(edition_dirs)==len(descriptions),"Missing or duplicate edition receipts")
    remotes=None
    if remote_inventory is not None:
        rid,tag,remotes,_=inventory(remote_inventory)
        require(rid==plan["release_id"] and tag==plan["tag"],"Canonical asset readback release differs")
        require(all(remotes.get(name)==asset for name,asset in old_assets.items()),
                "Original release asset removed or altered before migration")
        require({name for name in remotes if name.endswith(".content")}==
                {d["edition"]+".content" for d in descriptions},"Unexpected/missing canonical release asset")
    selected={};canonical_assets=[];receipt_hashes=[]
    for root,description in zip(edition_dirs,descriptions,strict=True):
        raw=read_small(root/"edition.json");receipt=json.loads(raw)
        require(isinstance(receipt,dict),"Invalid canonical edition receipt")
        ed=description["edition"];name=ed+".content"
        require(receipt.get("schema")=="WikiDictCanonicalEdition/1" and receipt.get("preparation_sha256")==plan_hash and
                receipt.get("edition")==ed and receipt.get("source")==description["source"] and
                receipt.get("rows")==description["rows"] and receipt.get("row_sha256")==description["row_sha256"],
                "Missing, duplicate, out-of-order or foreign edition receipt")
        content=receipt.get("content",{})
        require(isinstance(content,dict),"Invalid canonical content receipt")
        require(content.get("name")==name and type(content.get("size")) is int and
                540<=content["size"]<=MAX_EDITION and isinstance(content.get("sha256"),str) and
                DIGEST.fullmatch(content["sha256"]),"Invalid canonical edition content identity")
        if remotes is not None:
            remote=remotes.get(name,{})
            require(remote.get("size")==content["size"] and remote.get("sha256")==content["sha256"],
                    "Remote canonical asset digest differs")
            content={**content,"id":remote["id"]}
        else:
            verify_content(root/name,content)
        catalog=read_small(root/"dictionaries-v4.list")
        require(sha256(catalog).hexdigest()==receipt.get("catalog_sha256"),"Canonical catalog digest mismatch")
        lines=catalog.decode("utf-8").splitlines()
        require(lines and lines[0]=="WikiDict/4" and len(lines)==description["rows"]+1,
                "Canonical edition catalog count mismatch")
        offset=0;entries=[]
        for line,row in zip(lines[1:],by_edition[ed],strict=True):
            f=line.split("\t")
            require(len(f)==5 and f[0]==name and f[4]==row["fields"][5] and DIGEST.fullmatch(f[3]),
                    "Canonical edition catalog row differs")
            start,size=int(f[1]),int(f[2])
            require(start==offset and size>=540 and start<=content["size"]-size,
                    "Canonical edition catalog extent differs")
            offset+=size;entries.append(line)
        require(offset==content["size"],"Canonical edition catalog omits content bytes")
        selected[ed]=iter(entries);canonical_assets.append(content);receipt_hashes.append(sha256(raw).hexdigest())
    with stage_directory(destination) as stage:
        listing=stage/"dictionaries-v4.list"
        with listing.open("x",encoding="utf-8",newline="") as file:
            file.write("WikiDict/4\n")
            for row in rows:
                file.write(next(selected[row["edition"]])+"\n")
        require(all(next(items,None) is None for items in selected.values()),"Unconsumed canonical edition row")
        for name in ("snapshot.json","languages.tsv"):
            data=read_small(source/name)
            expected=plan["metadata"][name]
            require(len(data)==expected["size"] and sha256(data).hexdigest()==expected["sha256"],
                    "Original provenance changed during aggregation")
            (stage/name).write_bytes(data)
        result={"schema":"WikiDictCanonicalRelease/1","preparation_sha256":plan_hash,
                "source_inventory_sha256":plan["inventory_sha256"],"release_id":plan["release_id"],"tag":plan["tag"],
                "rows":plan["rows"],"unique_update_keys":plan["unique_update_keys"],
                "assets":canonical_assets,"edition_receipts":receipt_hashes,
                "catalog_sha256":sha256(read_small(listing)).hexdigest(),
                "metadata":{name:plan["metadata"][name] for name in ("snapshot.json","languages.tsv")}}
        if provenance is not None:
            (stage/PROVENANCE_NAME).write_bytes(provenance)
            result["metadata"][PROVENANCE_NAME]={"size":len(provenance),"sha256":named_provenance_sha256}
        (stage/"canonical-release.json").write_bytes(json_bytes(result))


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    commands=parser.add_subparsers(dest="command",required=True)
    for command in ("prepare","edition","aggregate"):
        p=commands.add_parser(command)
        p.add_argument("source",type=Path);p.add_argument("inventory",type=Path)
        if command!="prepare":p.add_argument("preparation",type=Path)
        if command=="edition":p.add_argument("edition")
        p.add_argument("destination",type=Path)
        if command=="aggregate":
            p.add_argument("edition_dirs",nargs="+",type=Path)
            p.add_argument("--remote-inventory",type=Path)
            p.add_argument("--named-provenance",type=Path)
            p.add_argument("--named-provenance-sha256")
    args=parser.parse_args()
    if args.command=="prepare":prepare(args.source,args.inventory,args.destination)
    elif args.command=="edition":edition(args.source,args.inventory,args.preparation,args.edition,args.destination)
    else:aggregate(args.source,args.inventory,args.preparation,args.edition_dirs,args.destination,args.remote_inventory,
                   args.named_provenance,args.named_provenance_sha256)
