import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';
import {gzipSync} from 'node:zlib';
import {buildIndex, decode} from '../desktop/web/blob.js';

const dir = mkdtempSync(join(tmpdir(), 'kaikki-'));
const input = join(dir, 'input.gz'), out = join(dir, 'out');
function run(text) {
    writeFileSync(input, gzipSync(text));
    execFileSync(fileURLToPath(new URL('./import.sh', import.meta.url)), [input, out, 'en', 'English'], {stdio:'pipe'});
}
try {
    assert.throws(() => run('{'));
    assert.throws(() => run('{}'));
    const words = ['é', 'a', 'é', 'excluded'];
    run(words.map((word,i) => JSON.stringify({word, lang_code:i===3?'fr':'en', pos:String(i),
        senses:[{glosses:[word], examples:[{text:word}]}]})).join('\n'));
    const folder = join(out,'languages');
    const bytes = readFileSync(join(folder,readdirSync(folder)[0]));
    const {rows, metadata} = await buildIndex({size:bytes.length, read:(p,n)=>bytes.subarray(p,p+n)});
    assert.deepEqual(rows.map(r=>r.title), ['a','é']);
    const {title,offset,length} = rows[1];
    assert.equal(bytes.subarray(offset,offset+4).toString(), "KAI1");
    assert.throws(() => decode(bytes.subarray(offset,offset+length-1), {...metadata,title}));
    const {sections} = decode(bytes.subarray(offset,offset+length), {...metadata,title});
    assert.deepEqual(sections.map(s=>s.title), ['0','2']);
    assert.equal(sections[0].blocks[0].spans[0].text, title);
    assert.equal(sections[0].blocks[1].kind, 'example');
} finally {
    rmSync(dir, {recursive:true,force:true});
}
