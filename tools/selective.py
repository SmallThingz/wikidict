#!/usr/bin/env python3
"""Build or fetch selected KAI1 fields using the ZIP central directory."""
import argparse
import hashlib
import io
import os
import sys
import time
from urllib.error import HTTPError
from pathlib import Path
import tempfile
from urllib.parse import quote, unquote
from urllib.request import Request, urlopen
from zipfile import ZipFile

FIELDS = {3:'examples', 4:'etymology', 5:'pronunciation', 6:'headwords', 7:'synonyms', 8:'antonyms',
          9:'usage', 10:'related', 11:'derived', 12:'translations', 13:'forms', 14:'references', 15:'links'}
ALL = tuple(FIELDS.values())
ROOT = 'https://github.com/SmallThingz/wikidict/releases/download/wiktionaries-kaikki-20261030/'

def varint(n):
    while n >= 128:
        yield (n & 127) | 128
        n >>= 7
    yield n

def field(data, p):
    return data.index(0, p) + 1

def records(data, p):
    while p < len(data):
        start = p
        p = field(data, p)
        title = data[start:p]
        size = 0
        for shift in range(0, 28, 7):
            b = data[p]
            p += 1
            size |= (b & 127) << shift
            if b < 128:
                break
        else:
            raise ValueError('Invalid record size')
        end = p + size
        if end > len(data) or not data.startswith(b'KAI1', p):
            raise ValueError('Invalid compact record')
        yield title, p + 4, end
        p = end

def transform(data, streams, split=False):
    if not data.startswith(b'WIKBLB08\x01'):
        raise ValueError('Expected a WikiBlob language member')
    head = field(data, field(data, 9))
    yield data[:head]
    cursors = dict.fromkeys(streams, 0)
    for title, p, end in records(data, head):
        row = bytearray(b'KAI1')
        while p < end:
            q = field(data, p)
            row.extend(data[p:q])
            p = q
            parent = None
            while data[p]:
                tag = data[p]
                p += 1
                if tag != 15: parent = tag
                if tag in (1, 2):
                    q = field(data, p)
                    row.extend(data[p-1:q])
                    p = q
                elif tag not in FIELDS:
                    raise ValueError('Unknown block type')
                elif split:
                    q = field(data, p)
                    streams[tag].extend(data[p:q])
                    row.append(tag)
                    p = q
                elif tag in streams:
                    s = streams[tag]
                    a = cursors[tag]
                    b = field(s, a)
                    if tag != 15 or parent in (1,2) or (parent if parent is not None else 4) in streams:
                        row.append(tag)
                        row.extend(s[a:b])
                    cursors[tag] = b
            row.append(0)
            p += 1
        if p != end:
            raise ValueError('Invalid section boundary')
        yield title + bytes(varint(len(row))) + row
    if not split and any(cursors[k] != len(s) for k,s in streams.items()):
        raise ValueError('Unused optional data')

def pack(archive, data):
    code, name = data[9:field(data, field(data, 9))-1].decode().split('\0')
    prefix = quote(code, safe='') + '/' + quote(name, safe='') + '/'
    if prefix+'core' in archive.NameToInfo:
        raise ValueError('Duplicate language')
    streams = {k:bytearray() for k in FIELDS}
    with archive.open(prefix+'core','w') as f:
        for record in transform(data, streams, True):
            f.write(record)
    archive.getinfo(prefix+'core').comment = hashlib.sha256(data).hexdigest().encode()
    for tag,s in streams.items():
        if s:
            archive.writestr(prefix+FIELDS[tag], s)

class RemoteZip(io.RawIOBase):
    """Read only the directory and requested local headers and deflate streams."""
    def __init__(self, url):
        self.url = url
        self.pos = self.received = 0
        self.size = None
        self.cache = b''
        self.fetch('bytes=0-0')
        self.fetch(f'bytes={self.size-42}-{self.size-1}')

    def fetch(self, spec):
        req = Request(self.url, headers={'Range':spec,'Accept-Encoding':'identity'})
        for attempt in range(3):
            try:
                response = urlopen(req,timeout=180)
                break
            except HTTPError as e:
                if e.code not in (429,500,502,503,504) or attempt==2:
                    raise
                time.sleep(2**attempt)
        with response as r:
            if r.status != 206:
                raise OSError('Server ignored Range. Refusing a full download.')
            interval, size = r.headers['Content-Range'].split('/')
            a,b = map(int,interval.removeprefix('bytes ').split('-'))
            if self.size is not None and self.size != int(size):
                raise OSError('Archive changed during download')
            self.size = int(size)
            self.url = r.url
            self.start = a
            self.cache = r.read()
            if len(self.cache) != b-a+1:
                raise OSError('Truncated range')
            self.received += len(self.cache)

    def seekable(self): return True
    def tell(self): return self.pos

    def seek(self, offset, whence=0):
        self.pos = (0,self.pos,self.size)[whence] + offset
        if self.pos < 0:
            raise OSError('Negative seek')
        return self.pos

    def read(self, n=-1):
        end = self.size if n<0 else min(self.size,self.pos+n)
        if self.pos >= end:
            return b''
        if self.pos < self.start or end > self.start+len(self.cache):
            self.fetch(f'bytes={self.pos}-{end-1}')
        if self.pos < self.start or end > self.start+len(self.cache):
            raise OSError('Incorrect byte range')
        data = self.cache[self.pos-self.start:end-self.start]
        self.pos = end
        return data

def member(z, name):
    info = z.getinfo(name)
    if isinstance(z.fp, RemoteZip):
        # Our packer writes ASCII names and no extra fields or data descriptors.
        end = info.header_offset + 30 + len(name) + info.compress_size
        z.fp.fetch(f'bytes={info.header_offset}-{end-1}')
    return z.read(name)

def languages(z):
    return {name[:-4]:tuple(map(unquote,name.split('/')[:2]))
            for name in z.namelist() if name.endswith('/core')}

def extract(z, prefix, fields, dest):
    code, heading = languages(z)[prefix]
    streams = {tag:member(z,prefix+name) for tag,name in FIELDS.items()
               if name in fields and prefix+name in z.NameToInfo}
    core = member(z,prefix+'core')
    if not core.startswith(b'WIKBLB08\x01'+code.encode()+b'\0'+heading.encode()+b'\0'):
        raise ValueError('Language header mismatch')
    digest = hashlib.sha256()
    dest = Path(dest)
    with tempfile.NamedTemporaryFile(dir=dest.parent,delete=False) as f:
        tmp = Path(f.name)
        try:
            for record in transform(core,streams):
                f.write(record)
                digest.update(record)
            if set(fields)==set(ALL) and digest.hexdigest().encode()!=z.getinfo(prefix+'core').comment:
                raise ValueError('Reconstructed dictionary hash mismatch')
        except BaseException:
            f.close()
            tmp.unlink()
            raise
    try:
        os.link(tmp,dest)
    finally:
        tmp.unlink()

def open_zip(source):
    if source in EDITIONS:
        return ZipFile(RemoteZip(ROOT+source+'-select.zip'))
    return ZipFile(source)

EDITIONS = dict(en='English', simple='Simple English', cs='Czech', de='German', el='Greek',
    es='Spanish', fr='French', id='Indonesian', it='Italian', ja='Japanese', ko='Korean',
    ku='Kurdish', ms='Malay', nl='Dutch', pl='Polish', pt='Portuguese', ru='Russian',
    th='Thai', tr='Turkish', vi='Vietnamese', zh='Chinese')

def picker():
    import tkinter as tk
    from tkinter import ttk, filedialog
    from concurrent.futures import ThreadPoolExecutor

    win=tk.Tk()
    win.title('WikiDict · Kaikki 2026-10-30')
    panel=ttk.Frame(win,padding=18)
    panel.pack(fill='both',expand=True)
    pool=ThreadPoolExecutor(1)
    def label(text):
        ttk.Label(panel,text=text).pack(anchor='w',pady=(8,3))
    label('Definitions in')
    editions=ttk.Combobox(panel,values=list(EDITIONS.values()),state='readonly',width=42)
    editions.current(0)
    editions.pack(fill='x')
    label('Words in · filter by name or code')
    search=ttk.Entry(panel)
    search.pack(fill='x')
    words=tk.Listbox(panel,height=8,exportselection=False)
    words.pack(fill='both',expand=True)
    label('Optional content')
    boxes=ttk.Frame(panel)
    boxes.pack(fill='x')
    fields={}
    for i,name in enumerate(ALL):
        fields[name]=tk.BooleanVar()
        ttk.Checkbutton(boxes,text=name.capitalize(),variable=fields[name],
                        command=lambda:estimate()).grid(row=i//2,column=i%2,sticky='w',padx=(0,24))
    status=tk.StringVar()
    ttk.Label(panel,textvariable=status,wraplength=390).pack(anchor='w',pady=10)
    save=ttk.Button(panel,text='Download WikiBlob…',state='disabled')
    save.pack(fill='x')
    archive=None
    options=[]
    visible=[]
    def estimate(*_):
        if not words.curselection() or not archive:
            save.configure(state='disabled')
            if archive: status.set('No matching language')
            return
        prefix=visible[words.curselection()[0]][1]
        size=0
        for name in ['core',*fields]:
            info=archive.NameToInfo.get(prefix+name)
            if info and (name=='core' or fields[name].get()):
                size+=info.compress_size+30+len(info.filename)
        status.set(f'{size:,} bytes to download')
        save.configure(state='normal')
    def filter_words(*_):
        query=search.get().strip().casefold()
        visible[:]=[row for row in options if query in row[0].casefold()]
        if query:
            visible.sort(key=lambda row: (query not in row[2:],not row[3].startswith(query)))
        words.delete(0,'end')
        if visible: words.insert('end',*(row[0] for row in visible))
        if visible: words.selection_set(0)
        estimate()
    def run(task,done):
        editions.configure(state='disabled')
        save.configure(state='disabled')
        future=pool.submit(task)
        def poll():
            if not future.done():
                win.after(100,poll)
                return
            editions.configure(state='readonly')
            try: done(future.result())
            except Exception as err:
                status.set(str(err))
                if archive: save.configure(state='normal')
        poll()
    def loaded(z):
        nonlocal archive
        archive=z
        options[:]=sorted((f'{name}  [{code}]',key,code.casefold(),name.casefold()) for key,(code,name) in languages(z).items())
        filter_words()
    def load(*_):
        nonlocal archive
        if archive: archive.close()
        archive=None
        options.clear()
        filter_words()
        status.set('Reading ZIP directory…')
        source=list(EDITIONS)[editions.current()]
        run(lambda:open_zip(source),loaded)
    def download():
        if not words.curselection() or str(editions['state'])=='disabled': return
        item=visible[words.curselection()[0]][1]
        digest=hashlib.sha256(languages(archive)[item][1].encode()).hexdigest()
        path=filedialog.asksaveasfilename(initialfile=digest+'.wikblb',defaultextension='.wikblb')
        if not path: return
        if Path(path).exists():
            status.set('Choose a new filename to avoid overwriting an existing dictionary.')
            return
        selected={k for k,v in fields.items() if v.get()}
        status.set('Downloading selected fields…')
        def done(_):
            status.set('Saved '+path)
            save.configure(state='normal')
        run(lambda:extract(archive,item,selected,path),done)
    save.configure(command=download)
    editions.bind('<<ComboboxSelected>>',load)
    search.bind('<KeyRelease>',filter_words)
    words.bind('<<ListboxSelect>>',estimate)
    load()
    win.mainloop()
    pool.shutdown()
    if archive: archive.close()

def main():
    if len(sys.argv)==1:
        return picker()
    if sys.argv[1]=='pack':
        from zipfile import ZIP_DEFLATED
        p=argparse.ArgumentParser(description='Pack KAI1 language blobs for selective download')
        p.add_argument('zip')
        p.add_argument('files',nargs='+',type=Path)
        args=p.parse_args(sys.argv[2:])
        with ZipFile(args.zip,'x',ZIP_DEFLATED) as z:
            for path in args.files:
                pack(z,path.read_bytes())
        return
    p=argparse.ArgumentParser(description='Select a source language and definition edition, e.g. hi en Hindi.wikblb --skip etymology examples')
    p.add_argument('language',help='Source language code or exact heading, or list')
    p.add_argument('edition',help='Definition edition code (en, fr, etc.) or local ZIP')
    p.add_argument('output',nargs='?')
    opt=p.add_mutually_exclusive_group()
    opt.add_argument('--skip',nargs='+',choices=ALL)
    opt.add_argument('--only',nargs='*',choices=ALL,help='Include only these extras. Omit values for definitions only.')
    args=p.parse_args()
    with open_zip(args.edition) as z:
        rows=languages(z)
        if args.language=='list':
            for code,name in sorted(rows.values()):
                print(code,name,sep='\t')
            return
        matches=[key for key,(code,name) in rows.items() if code==args.language]
        if len(matches)!=1:
            matches=[key for key,(code,name) in rows.items() if name==args.language]
        if len(matches)!=1:
            p.error('Choose a unique heading from list '+args.edition)
        if not args.output:
            p.error('Specify a new output .wikblb file')
        fields=args.only if args.only is not None else set(ALL)-set(args.skip or [])
        extract(z,matches[0],fields,args.output)
        if isinstance(z.fp,RemoteZip):
            print(f'Downloaded {z.fp.received:,} of {z.fp.size:,} bytes')

if __name__=='__main__':
    main()
