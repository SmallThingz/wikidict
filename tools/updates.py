"""Recompile pinned JSONL, checking every original field against the published WDB.

Run from a scratch directory: python tools/updates.py RELEASE_DIR WDB_DIR
Needs build/kaikki, zstd and Python zstandard.
"""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
from pathlib import Path
import re
import struct
import subprocess as sp
import sys
import zstandard as zstd

ROOT = Path(__file__).resolve().parents[1]
SOURCE, INDEX = map(Path, sys.argv[1:])
HELPER = Path.cwd()/'updates'


def tasks():
    needed = set((INDEX/'dictionaries-v2.list').read_text().splitlines()[1:])
    for manifest in INDEX.glob('*.json'):
        ed = manifest.stem
        source = SOURCE if ed == 'en' else SOURCE/'editions'/ed
        rows = sorted(json.loads((source/'index.json').read_bytes()), key=lambda r: -r[3])
        results = json.loads((source/'results.json').read_bytes())
        for original, fresh, member in zip(rows, results, json.loads(manifest.read_bytes()), strict=True):
            i, raw_code, _, n, senses = original
            _, code, name, count, total, titles = fresh
            assert (raw_code or 'und', n, senses, titles) == (code, count, total, member[0])
            assert member[1].endswith(f'{name} ({code} → {ed})')
            needed.remove(member[1])
            db, offset, length, _, digest, _ = member[1].split('\t')
            yield source/'parts'/str(i), code, name, count, titles, INDEX/db, offset, length, digest
    assert not needed


def generate(task):
    source, code, name, count, titles, db, offset, length, digest = task
    with db.open('rb') as file:
        file.seek(int(offset))
        assert sha256(file.read(int(length))).hexdigest() == digest
    compiler = [ROOT/'build/kaikki', code, name]
    split = [HELPER, db, offset, length]
    if source.stat().st_size > 1_000_000:
        with sp.Popen(['zstd','-dc',source], stdout=sp.PIPE) as inp, \
                sp.Popen(compiler, stdin=inp.stdout, stdout=sp.PIPE, stderr=sp.PIPE) as proc:
            inp.stdout.close()
            data = sp.check_output(split, stdin=proc.stdout)
            proc.stdout.close()
            log = proc.stderr.read()
            assert proc.wait() == inp.wait() == 0, (task, log)
    else:
        with zstd.open(source, 'rb') as inp:
            built = sp.run(compiler, input=inp.read(), capture_output=True, check=True)
        data = sp.check_output(split, input=built.stdout)
        log = built.stderr
    assert list(map(int, re.findall(rb'\d+',log))) == [count,count,titles], (task,log)
    return task, data


def publish(task, data, bundle, listing):
    fields = [task[-1], str(bundle.tell())]
    view = memoryview(data)
    for _ in range(3):
        n, = struct.unpack_from('<I',view)
        part = view[4:4+n]
        fields += [str(n), sha256(part).hexdigest()]
        bundle.write(part)
        view = view[4+n:]
    titles, count, extras, parents, links = struct.unpack('<5I',view)
    assert (count, titles) == task[3:5], task
    assert not (parents & ~0b10111), (task, parents)
    listing.write('\t'.join(fields)+'\n')
    return titles, count, extras, parents, links


def build(work):
    with open('updates-v1.bin','wb') as out, open('updates-v1.list','w') as listing, \
            ThreadPoolExecutor(3) as pool:
        listing.write('WikiDictUpdates/1\n')
        totals = [0]*5
        for i,(task,data) in enumerate(pool.map(generate,work),1):
            stats = publish(task, data, out, listing)
            for j,num in enumerate(stats):
                if j==3: totals[j] |= num
                else: totals[j] += num
            if i < 20 or i%500==0 or i==len(work):
                print(i, totals, out.tell(), flush=True)


if __name__ == '__main__':
    sp.run(['c++','-std=c++20','-O3',ROOT/'tools/updates.cpp','-lz','-o',HELPER], check=True)
    build(sorted(tasks(), key=lambda t:-t[0].stat().st_size))
