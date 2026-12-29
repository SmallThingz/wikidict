from io import BytesIO
from itertools import combinations
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from zipfile import ZipFile, ZIP_DEFLATED
from selective import ALL, extract, languages, pack

entry = dict(word='घर', pos='noun', lang_code='hi', etymology_text='origin',
             sounds=[dict(ipa='sound')], head_templates=[dict(expansion='form')],
             senses=[dict(glosses=['house'], examples=[dict(text='usage')])],
             sections=[dict(heading='Custom', text='kept')], synonyms=[dict(word='syn')], antonyms=[dict(word='opposite')])
raw = json.dumps(entry).encode()
blob = subprocess.check_output(['build/kaikki','hi','Hindi'], input=raw)
archive = BytesIO()
with ZipFile(archive,'w',ZIP_DEFLATED) as z:
    pack(z, blob)
with ZipFile(archive) as z, TemporaryDirectory() as tmp:
    prefix, = languages(z)
    markers = dict(zip(ALL, [b'usage',b'origin',b'sound',b'form',b'syn',b'opposite']))
    for n in range(len(markers)+1):
        for selected in combinations(markers,n):
            path = Path(tmp)/'out.wikblb'
            extract(z,prefix,selected,path)
            result = path.read_bytes()
            path.unlink()
            assert b'house' in result and b'Custom: kept' in result
            for field,text in markers.items():
                assert (text in result) == (field in selected)
            if n==len(markers):
                assert result == blob
