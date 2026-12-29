"""Generate a verified language patch from changed records, independent of block boundaries."""
from argparse import ArgumentParser
import gzip
from hashlib import sha256
from mmap import mmap, ACCESS_READ
from pathlib import Path
from struct import Struct
from subprocess import run
from tempfile import TemporaryDirectory
import os
import zlib
from pack import indexed
from selective import varint

HEADER = Struct('<8s32s32sI')
ROW = Struct('<III')
PAIR = Struct('<II')
WORD = Struct('<I')
MAGIC = b'WDDIFF01'


def require(ok):
    if not ok:
        raise ValueError('Invalid dictionary, patch or source version')


def meta(blob):
    require(blob[:9] == b'WIKBLB09\1')
    code = blob.find(b'\0',9)
    end = blob.find(b'\0',code+1)
    require(9 < code < end < len(blob)-8)
    return blob[:end+1]


def entries(blob):
    h = len(meta(blob))
    count, blocks = PAIR.unpack_from(blob,h)
    require(0 < blocks <= count <= 10_000_000)
    table = h+8+count*12
    names = table+(blocks+1)*4
    previous = raw = b''
    for i in range(count):
        pos = h+8+i*12
        key, block, start = ROW.unpack_from(blob,pos)
        end = blob.find(b'\0',names+key)
        require(0 < end-names-key <= 1<<20)
        title = blob[names+key:end]
        require(previous < title and block < blocks)
        previous = title
        if not start:
            a,b = PAIR.unpack_from(blob,table+4*block)
            require(names < a < b <= len(blob))
            decoder = zlib.decompressobj()
            raw = decoder.decompress(blob[a:b],(64<<20)+1)
            require(decoder.eof and not decoder.unused_data and len(raw)<=64<<20)
        stop = WORD.unpack_from(blob,pos+20)[0] if i+1<count else 0
        row = raw[start:stop or len(raw)]
        require(row.startswith(b'KAI1') and len(row)<=64<<20)
        yield title,row


def create(base,target,output):
    require(meta(base) == meta(target))
    output.write(HEADER.pack(MAGIC,sha256(base).digest(),sha256(target).digest(),len(target)))
    before = entries(base)
    old = next(before,None)
    # Copy an unchanged run then delete, replace or insert one row.
    with gzip.GzipFile(filename='',fileobj=output,mode='wb',mtime=0) as stream:
        skip = 0
        for title,row in entries(target):
            while old and old[0] < title:
                stream.write(PAIR.pack(skip,0))
                skip = 0
                old = next(before,None)
            if old and old[0] == title:
                if row == old[1]:
                    skip += 1
                else:
                    stream.write(PAIR.pack(skip,len(row))+row)
                    skip = 0
                old = next(before,None)
            else:
                data = title+b'\0'+row
                stream.write(PAIR.pack(skip,len(data)|(1<<31))+data)
                skip = 0
        while old:
            stream.write(PAIR.pack(skip,0))
            skip = 0
            old = next(before,None)


def apply(base,patch):
    magic,source,target,size = HEADER.unpack(patch.read(HEADER.size))
    require(magic == MAGIC and sha256(base).digest() == source)
    raw = bytearray(b'WIKBLB08'+meta(base)[8:])
    before = entries(base)
    def emit(title,row):
        require(title and row.startswith(b'KAI1') and len(row)<=64<<20)
        raw.extend(title+b'\0')
        raw.extend(varint(len(row)))
        raw.extend(row)
    with gzip.GzipFile(fileobj=patch) as stream:
        while op := stream.read(PAIR.size):
            n,code = PAIR.unpack(op)
            for _ in range(n):
                emit(*next(before))
            length = code & 0x7fffffff
            require(length <= 65<<20)
            data = stream.read(length)
            require(len(data)==length)
            if code >> 31:
                emit(*data.split(b'\0',1))
            else:
                title,_ = next(before)
                if length:
                    emit(title,data)
    for entry in before:
        emit(*entry)
    result = indexed(bytes(raw))
    require(len(result) == size and sha256(result).digest() == target)
    return result


def main():
    cli = ArgumentParser(description=__doc__)
    cli.add_argument('action',choices=['make','apply'])
    cli.add_argument('base',type=Path)
    cli.add_argument('input',type=Path,help='New dictionary for make, patch for apply')
    cli.add_argument('output',type=Path)
    cli.add_argument('--publish',metavar='RELEASE_TAG',help='Upload a verified smaller patch with gh')
    args = cli.parse_args()
    if args.publish and args.action!='make':
        cli.error('--publish requires make')
    with args.base.open('rb') as source, mmap(source.fileno(),0,access=ACCESS_READ) as base, \
            args.input.open('rb') as inp, TemporaryDirectory(dir=args.output.parent) as tmp:
        stage = Path(tmp)/'staged'
        with stage.open('w+b') as out:
            if args.action=='apply':
                out.write(apply(base,inp))
            else:
                with mmap(inp.fileno(),0,access=ACCESS_READ) as target:
                    create(base,target,out)
                    out.seek(0)
                    apply(base,out)
                if args.publish and stage.stat().st_size>=args.input.stat().st_size:
                    cli.error('Patch is not smaller than the new member')
        os.link(stage,args.output)
    if args.publish:
        run(['gh','release','upload',args.publish,str(args.output)],check=True)


if __name__=='__main__':
    main()
