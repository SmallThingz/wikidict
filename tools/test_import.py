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
