import ctypes as c
import gzip
import json
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

class Buffer(c.Structure):
    _fields_ = [('data', c.c_void_p), ('size', c.c_size_t)]

lib = c.CDLL('./build/libdictffi.so')
with TemporaryDirectory() as folder:
    source, target = Path(folder, 'in.gz'), Path(folder, 'out')
    def load(text):
        source.write_bytes(gzip.compress(text.encode()))
        return run(['tools/import.sh', source, target, 'en', 'English'], capture_output=True).returncode
    assert load('{') and load('{}')
    words = ['é', 'a', 'é', 'excluded']
    assert not load('\n'.join(json.dumps(dict(word=w, lang_code='fr' if i==3 else 'en', pos=str(i),
        senses=[dict(glosses=[w], examples=[dict(text=w)])])) for i,w in enumerate(words)))
    handle, buf = c.c_void_p(), Buffer()
    root = bytes(target)
    assert not lib.dict_open(root, len(root), c.byref(handle))
    assert not lib.dict_select(handle,b'English',7,b'language',8)
    def result(status):
        assert not status
        data = json.loads(c.string_at(buf.data, buf.size))
        lib.dict_buffer_free(handle, c.byref(buf))
        return data
    assert result(lib.dict_search_json(handle,b'',0,10,0,c.byref(buf)))['total_matches']==2
    entry = result(lib.dict_lookup_json(handle,'é'.encode(),2,c.byref(buf)))['entries'][0]
    assert [s['title'] for s in entry['sections']] == ['0','2']
    blocks = entry['sections'][0]['blocks']
    assert blocks[0]['spans'][0]['text']=='é' and blocks[1]['kind']=='example'
    lib.dict_close(handle)

    from pack import indexed
    from catalogue import members
    from zipfile import ZipFile, ZIP_DEFLATED
    from selective import ALL, extract, languages, pack
    rich = dict(word="help",lang_code="en",pos="noun",etymology_text="From helper",
                etymology_links=[["helper","helper"]],usage_notes=["useful note"],
                senses=[dict(glosses=["offer aid"],links=[["aid","aid#English"]],examples=[dict(text="help me")])])
    target = Path(folder, "rich")
    root = bytes(target)
    assert not load(json.dumps(rich))
    path = next((target/"languages").glob("*.wikblb"))
    raw = path.read_bytes()
    with ZipFile(Path(folder,"fields.zip"),"w", ZIP_DEFLATED) as archive:
        pack(archive,raw)
    with ZipFile(Path(folder,"fields.zip")) as archive:
        prefix, = languages(archive)
        extract(archive,prefix,ALL,Path(folder,"full"))
        assert Path(folder,"full").read_bytes() == raw
        extract(archive,prefix,["links"],Path(folder,"links"))
        assert b"helper" not in Path(folder,"links").read_bytes()
    packed=indexed(raw)
    path.write_bytes(packed)
    assert list(members(path))[0][3:] == (1,"en","English")
    assert not lib.dict_open(root,len(root),c.byref(handle))
    assert not lib.dict_select(handle,b'',0,b'library',7)
    entry=result(lib.dict_lookup_json(handle,b'help',4,c.byref(buf)))['entries'][0]
    sections=entry["sections"]
    assert [s['title'] for s in sections]==['noun','Etymology','Usage notes']
    assert sections[0]['blocks'][0]['spans'][-1]['target']=='aid'
    assert sections[1]['blocks'][0]['spans'][-1]['target']=='helper'
    lib.dict_close(handle)
    # Share the same compressed test entry across the release packer and native clients.
    from hashlib import sha256
    from struct import iter_unpack
    from section_catalog import catalog
    stage = Path(folder, 'stage')
    stage.mkdir()
    (stage/'test.wdb').write_bytes(packed)
    listing = stage/'list'
    listing.write_text(f'WikiDict/2\ntest.wdb\t0\t{len(packed)}\t{len(packed)}\t{sha256(packed).hexdigest()}\tEnglish\n')
    run([Path('build/sections').resolve(), 'test.wdb', 'list'], cwd=stage, check=True)
    assert catalog(listing, stage).startswith('WikiDict/3\n')
    archive = stage/'test.sections'
    data = archive.read_bytes()
    pos = 504
    for tag, (size, digest) in zip([0, *range(3,16)], iter_unpack('<I32s', data[:504])):
        if size:
            (stage/str(tag)).write_bytes(data[pos:pos+size])
            pos += size
    assemble = c.CDLL('./build/test-sections.so').wd_assemble
    assemble.restype = c.c_bool
    out = stage/'out.wikblb'
    assert assemble(bytes(stage)) and out.read_bytes() == packed
    # Offline removal must work without access to the catalog or any streams.
    native = c.CDLL('./build/test-sections.so')
    native.wd_reselect.restype = c.c_bool
    edit = Path(folder, 'edit')
    edit.mkdir()
    mask = native.wd_section_mask(bytes(out))
    assert mask & (1 << 3) and mask & (1 << 4)
    assert native.wd_reselect(bytes(edit), bytes(out), mask, 0)
    minimal = edit/'out.wikblb'
    assert native.wd_section_mask(bytes(minimal)) == 0
    out.unlink()
    # Add only examples, then reuse them while adding all remaining fields.
    from struct import pack as binary
    import zlib
    def column(raw):
        payload = zlib.compress(raw)
        return binary('<II',len(payload),len(raw)) + payload
    # One section. No titles, glosses or previously downloaded strings.
    (edit/'map').write_bytes(column(bytes([4,15,2,15,3,9,0])))
    (stage/'map').hardlink_to(edit/'map')
    (stage/'0').rename(stage/'backup')
    (edit/'3').hardlink_to(stage/'3')
    minimal.rename(edit/'core')
    assert native.wd_reselect(bytes(edit), bytes(edit/'core'), 0, 8)
    assert native.wd_section_mask(bytes(minimal)) == 8
    (stage/'3').unlink()
    assert native.wd_reselect(bytes(stage), bytes(minimal), 8, mask)
    assert out.read_bytes() == packed
    out.unlink()
    assert not native.wd_reselect(bytes(stage), bytes(edit/'core'), 0, mask)
    assert not out.exists()
    assert native.wd_reselect(bytes(stage), bytes(minimal), 8, mask)
    out.unlink()
    (stage/'backup').rename(stage/'0')
    # Attaching Other does not even require the map.
    minimal = minimal.rename(edit/"with-examples")
    (edit/'map').unlink()
    (edit/'3').unlink()
    (edit/'16').write_bytes(column(binary('<II',1,1)+b'Field notes: extra\0'+binary('<I',0)))
    assert native.wd_reselect(bytes(edit),bytes(minimal),8,65544)
    overlay=edit/'out.wikblb'
    assert native.wd_section_mask(bytes(overlay))==65544
    overlay.rename(edit/'expanded')
    assert native.wd_reselect(bytes(edit),bytes(edit/'expanded'),65544,8)
    assert overlay.read_bytes()==minimal.read_bytes()
    overlay.unlink()
    (edit/'16').write_bytes(column(binary('<II',2,1)+b'bad\0'+binary('<I',0)))
    assert not native.wd_reselect(bytes(edit),bytes(minimal),8,65544)
    assert not overlay.exists()
    for tag in range(3,16):
        (stage/str(tag)).unlink(missing_ok=True)
    assert assemble(bytes(stage))
    path.write_bytes(out.read_bytes())
    assert not lib.dict_open(root,len(root),c.byref(handle))
    assert not lib.dict_select(handle,b'',0,b'library',7)
    entry = result(lib.dict_lookup_json(handle,b'help',4,c.byref(buf)))['entries'][0]
    assert [s['title'] for s in entry['sections']] == ['noun']
    assert len(entry['sections'][0]['blocks']) == 1
    lib.dict_close(handle)
    out.unlink()
    core = stage/'0'
    core.write_bytes(core.read_bytes()[:-1])
    assert not assemble(bytes(stage)) and not out.exists()
    archive.write_bytes(data[:-1])
    try:
        catalog(listing, stage)
    except ValueError:
        pass
    else:
        raise AssertionError('Accepted truncated release')

    # Multiple senses, examples and repeated parts of speech must stay in order.
    target = Path(folder, "edge")
    root = bytes(target)
    gloss = '東京で一日, cat in scatter, e\u0301, "🦁"'
    rows = [
        dict(word="edge", pos="noun", etymology_links=[["水", "水#Chinese"]],
             senses=[dict(glosses=["first", gloss], examples=[dict(text="一", english="one"), dict(text="二")],
                          links=[["東", "east"], ["東京", "東京#Japanese"], ["cat", "cat"], ["e", "letter"]]),
                     dict(raw_glosses=["second"])],
             translations=[dict(lang="Arabic", word="مُسَاعَدَة", tags=["Hijazi-Arabic", "feminine"])]),
        dict(word="edge", pos="noun", senses=[dict(glosses=["third"])]),
        dict(word="edge", redirect="help"),
    ]
    assert not load("\n".join(map(json.dumps, rows)))
    assert not lib.dict_open(root,len(root),c.byref(handle))
    assert not lib.dict_select(handle,b'',0,b'library',7)
    entry = result(lib.dict_lookup_json(handle,b'edge',4,c.byref(buf)))['entries'][0]
    noun, origin, translations, repeated, redirect = entry['sections']
    blocks = noun['blocks']
    assert [b.get('number') for b in blocks] == ['1', None, None, '2']
    assert [''.join(s['text'] for s in b['spans']) for b in blocks] == ['first › '+gloss, '一 / one', '二', 'second']
    assert [s['target'] for s in blocks[0]['spans'] if 'target' in s] == ['東京', 'cat']
    assert origin['blocks'][0]['spans'] == [dict(text='水',target='水')]
    assert translations['blocks'][0]['spans'] == [
        dict(text='Arabic: '), dict(text='مُسَاعَدَة',target='مُسَاعَدَة'), dict(text=' (Hijazi-Arabic, feminine)')]
    assert repeated['title'] == 'noun' and repeated['blocks'][0]['number'] == '1'
    assert redirect['blocks'][0]['spans'][-1]['target'] == 'help'
    lib.dict_close(handle)

    target = Path(folder, "unclassified")
    root = bytes(target)
    assert not load(json.dumps(dict(word="cloud", pos="unknown",
        senses=[dict(glosses=["a visible mass"], hypernyms=[dict(word="aerosol")])],
        sections=[dict(heading="空の色", content=["first","second"])],
        headings={"Field notes": "third"}, categories=["metadata"])))
    assert not lib.dict_open(root,len(root),c.byref(handle))
    assert not lib.dict_select(handle,b'',0,b'library',7)
    sections = result(lib.dict_lookup_json(handle,b'cloud',5,c.byref(buf)))['entries'][0]['sections']
    assert [s['title'] for s in sections] == ['Other','Other']
    assert [b['spans'][0]['text'] for b in sections[1]['blocks']] == [
        'hypernyms: aerosol', '空の色: first', '空の色: second', 'Field notes: third']
    lib.dict_close(handle)

    # Revision patches must handle changes to both titles and definitions.
    import delta
    from io import BytesIO
    def revision(name, words):
        global target
        target = Path(folder,name)
        assert not load('\n'.join(json.dumps(dict(word=word, pos='noun',
            senses=[dict(glosses=[text])])) for word,text in words))
        return indexed(next((target/'languages').glob('*.wikblb')).read_bytes())
    old = revision('old',[('a','keep'),('b','drop'),('d','old'),('z','last')])
    new = revision('new',[('a','keep'),('c','insert'),('d','changed'),('z','last')])
    patch = BytesIO()
    delta.create(old,new,patch)
    assert delta.apply(old,BytesIO(patch.getvalue())) == new
    try:
        delta.apply(new,BytesIO(patch.getvalue()))
    except ValueError:
        pass
    else:
        raise AssertionError('Applied patch to wrong base')
