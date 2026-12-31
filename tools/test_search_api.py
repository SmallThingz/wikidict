#!/usr/bin/env python3
"""Synthetic native reader tests; no real dictionaries or network."""
import ctypes as c
import json
import pathlib
import struct
import sys
import tempfile
import threading
import zlib

class Buffer(c.Structure):
    _fields_ = [('data',c.c_void_p),('length',c.c_size_t)]

Handle = c.c_void_p
Cancel = c.CFUNCTYPE(c.c_int,c.c_void_p)
OK, INVALID, CANCELED = 0,2,6

def load(path):
    lib=c.CDLL(str(path))
    S=c.c_size_t; H=Handle; B=c.POINTER(Buffer)
    signatures={
        'dict_open':([c.c_char_p,S,c.POINTER(H)],c.c_int),
        'dict_close':([H],None),
        'dict_select':([H,c.c_char_p,S,c.c_char_p,S],c.c_int),
        'dict_search_json':([H,c.c_char_p,S,S,S,B],c.c_int),
        'dict_stats_json':([H,B],c.c_int),
        'dict_buffer_free':([H,B],None),
        'dict_last_error':([H,c.POINTER(S)],c.c_void_p),
        'dict_status_name':([c.c_int],c.c_char_p),
    }
    if hasattr(lib,'dict_clone'):
        signatures['dict_clone']=([H,c.POINTER(H)],c.c_int)
        signatures['dict_search_cancelable_json']=([H,c.c_char_p,S,S,S,Cancel,c.c_void_p,B],c.c_int)
    for name,(args,result) in signatures.items():
        fn=getattr(lib,name);fn.argtypes=args;fn.restype=result
    return lib

def dictionary(titles,language,invalid=False):
    titles=sorted(t.encode() for t in titles)
    record=b'KAI1noun\0\x02synthetic\0\0'
    header=b'WIKBLB09\x01en\0'+language.encode()+b'\0'
    names=bytearray();rows=bytearray()
    for i,title in enumerate(titles):
        offset=0xffffffff if invalid and i==1 else len(names)
        rows+=struct.pack('<III',offset,0,i*len(record))
        names+=title+b'\0'
    packed=zlib.compress(record*len(titles))
    start=len(header)+8+len(rows)+8+len(names)
    return header+struct.pack('<II',len(titles),1)+rows+struct.pack('<II',start,start+len(packed))+names+packed

def open_selected(lib,root):
    h=Handle();p=bytes(root)
    assert lib.dict_open(p,len(p),c.byref(h))==OK
    assert lib.dict_select(h,b'',0,b'library',7)==OK
    return h

def take(lib,h,status,buffer):
    assert status==OK,status
    try:return json.loads(c.string_at(buffer.data,buffer.length))
    finally:lib.dict_buffer_free(h,c.byref(buffer))

def query(lib,h,key,limit=40,offset=0,callback=None,context=None):
    buffer=Buffer()
    if callback is None:
        status=lib.dict_search_json(h,key,len(key),limit,offset,c.byref(buffer))
    else:
        status=lib.dict_search_cancelable_json(h,key,len(key),limit,offset,callback,context,c.byref(buffer))
    return take(lib,h,status,buffer)

def error(lib,h):
    size=c.c_size_t();ptr=lib.dict_last_error(h,c.byref(size));return c.string_at(ptr,size.value)

def stats(lib,h):
    b=Buffer();return take(lib,h,lib.dict_stats_json(h,c.byref(b)),b)

def mappings(path):
    return sum(str(path) in line for line in pathlib.Path('/proc/self/maps').read_text().splitlines())

def fixture(root):
    directory=root/'languages';directory.mkdir()
    a=directory/'one.wikblb';b=directory/'two.wikblb'
    a.write_bytes(dictionary(['alpha','alpine','cat','dog','café']+[f'word{i:06d}' for i in range(60000)],'Synthetic A'))
    b.write_bytes(dictionary(['alpha','cat','café']+[f'word{i:06d}' for i in range(0,60000,3)],'Synthetic B'))
    return a,b

def test(lib,root):
    a,b=fixture(root)
    empty=Handle();empty_clone=Handle();path=bytes(root)
    assert lib.dict_open(path,len(path),c.byref(empty))==OK
    assert lib.dict_clone(empty,c.byref(empty_clone))==OK
    try:
        invalid=Buffer()
        assert lib.dict_search_json(empty_clone,b'',0,1,0,c.byref(invalid))==INVALID
        assert not invalid.data and not invalid.length and error(lib,empty)==b''
        assert lib.dict_select(empty_clone,b'',0,b'library',7)==OK
        assert query(lib,empty_clone,b'alp',100)['total_matches']==3
        assert lib.dict_stats_json(empty,c.byref(invalid))==INVALID
        assert not invalid.data and not invalid.length
    finally:
        lib.dict_close(empty_clone);lib.dict_close(empty)
    h=open_selected(lib,root);clone=Handle();thread=None
    expected=stats(lib,h)
    before=(mappings(a),mappings(b));assert before[0]>0 and before[1]>0
    assert lib.dict_clone(h,c.byref(clone))==OK
    assert (mappings(a),mappings(b))==before, 'clone remapped dictionary'
    assert stats(lib,clone)==expected
    try:
        # Prefix and fuzzy ordering/paging, including beyond the final result.
        full=query(lib,h,b'alp',100)
        assert [x['title'] for x in full['matches']]==['alpha','alpha','alpine']
        assert query(lib,clone,b'alp',2,0)['matches']+query(lib,clone,b'alp',2,2)['matches']==full['matches']
        assert query(lib,clone,b'alp',2,99)['matches']==[]
        fuzzy=query(lib,h,b'cta',100)
        assert fuzzy['match_mode']=='edit-distance' and any(x['title']=='cat' for x in fuzzy['matches'])
        assert query(lib,clone,b'cta',1,0)['matches']+query(lib,clone,b'cta',99,1)['matches']==fuzzy['matches']
        # ABI uses size_t. An overflowing limit+offset must not suppress a
        # valid fuzzy page, and count-only/out-of-range pages retain no rows.
        largest=(1 << (8*c.sizeof(c.c_size_t)))-1
        for limit,offset in ((largest,1),(largest,2),(largest,largest),(0,1),(0,largest)):
            page=query(lib,clone,b'cta',limit,offset)
            assert page['matches']==fuzzy['matches'][offset:offset+limit]
            assert page['total_matches']==fuzzy['total_matches']
            assert page['has_more']==(offset<fuzzy['total_matches'] and fuzzy['total_matches']-offset>limit)
        assert query(lib,clone,'café'.encode(),10)['total_matches']==2
        null_callback=Cancel()
        assert query(lib,clone,b'word000',20,25,null_callback)==query(lib,h,b'word000',20,25)
        # A cooperative callback can abort prefix OFFSET traversal or fuzzy
        # scanning, and canceled output must remain byte-for-byte unmodified.
        for key,offset,threshold in [(b'word',50000,64),(b'wrod000100',0,64)]:
            calls=0
            @Cancel
            def cancel(_):
                nonlocal calls
                calls+=1
                return calls>=threshold
            out=Buffer(0x1234,0x5678)
            assert lib.dict_search_cancelable_json(clone,key,len(key),40,offset,cancel,None,c.byref(out))==CANCELED
            assert calls==threshold and (out.data,out.length)==(0x1234,0x5678)
            assert error(lib,clone)==b''
        # Separate last-error storage and concurrently usable clones.
        bad=Buffer()
        assert lib.dict_search_json(h,None,0,1,0,c.byref(bad))==INVALID
        prior=error(lib,h);assert prior and error(lib,clone)==b''
        assert query(lib,clone,b'alp',100)==full
        assert error(lib,h)==prior and error(lib,clone)==b''
        results=[];failures=[]
        def work():
            try:results.append(query(lib,clone,b'word',20,50000))
            except BaseException as exc:failures.append(exc)
        thread=threading.Thread(target=work,daemon=True);thread.start()
        first=query(lib,h,b'word',20,50000)
        thread.join(10);assert not thread.is_alive() and not failures and results==[first]
        # Selection changes only the handle that owns them; original mapping
        # outlives its handle while clone remains.
        lang=b'Synthetic A'
        assert lib.dict_select(h,lang,len(lang),b'language',8)==OK
        assert stats(lib,h)['records']<stats(lib,clone)['records']
        lib.dict_close(h);h=Handle()
        assert query(lib,clone,b'alp',100)==full
        assert lib.dict_status_name(CANCELED)==b'canceled'
    finally:
        if h:lib.dict_close(h)
        # A failing concurrency regression must not free a handle that the
        # daemon test thread may still be using. The failed test process exits.
        if thread is None or not thread.is_alive():lib.dict_close(clone)
    # Mapped malformed offset validation remains identical for normal and
    # noncanceling search: no skipped-row shortcut or relaxed check.
    badroot=root/'malformed';(badroot/'languages').mkdir(parents=True)
    (badroot/'languages'/'bad.wikblb').write_bytes(dictionary(['a','b','c'],'Bad',True))
    h=open_selected(lib,badroot)
    try:
        @Cancel
        def never(_):return 0
        for callback in (None,never):
            out=Buffer()
            if callback is None:status=lib.dict_search_json(h,b'',0,10,0,c.byref(out))
            else:status=lib.dict_search_cancelable_json(h,b'',0,10,0,callback,None,c.byref(out))
            assert status==INVALID and not out.data and not out.length and error(lib,h)
    finally:lib.dict_close(h)
    print('search_api=pass prefix_fuzzy_paging=pass cancel_prefix_fuzzy=pass clone_maps_errors_concurrency=pass malformed=pass')

if __name__=='__main__':
    lib=load(pathlib.Path(sys.argv[1] if len(sys.argv)>1 else 'build/libdictffi.so').resolve())
    with tempfile.TemporaryDirectory(prefix='wikidict-search-api-') as d:
        test(lib,pathlib.Path(d))
