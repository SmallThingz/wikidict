import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {publicationMemberStem} from '../../library.js';
const sha=b=>createHash('sha256').update(b).digest('hex');
const raw=await readFile(new URL('../../testdata/za-heading-destinations.json',import.meta.url));
assert.equal(sha(raw),'f004bb380e3c5a6eba70ff45e2ff610bd2bdf51b332ba96d17c14504e8e9e943');
const fixture=JSON.parse(raw);
export const cases=fixture.records.filter(r=>r.title==='Canton');
assert.deepEqual(cases.map(r=>r.code),['fr','en','nl']);
export const members=cases.map(({code:id,title,language,sha256,payload_b64})=>{
 const b=Buffer.from(payload_b64,'base64');assert.equal(sha(b),sha256);
 const metadata={language,kind:'language',language_code:id};
 return {id,name:'zawiktionary-20261001-'+publicationMemberStem(metadata)+'.wikblb',metadata,
  rows:[{title,offset:0,length:b.length}],file:{size:b.length,id,source:{read(offset,len){assert.equal(offset,0);assert.equal(len,b.length);return b;}}}};
});
