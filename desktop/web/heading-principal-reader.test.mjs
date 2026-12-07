import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {buildIndex,RawSource} from './blob.js';
import {collections,search,exact,readEntry} from './library.js';
import {validateHeadingContentDestinations} from './validate.js';
import {dictionaryBlob} from './alias-fixtures.mjs';

// Original codec exchange, inside the same synthetic one-record wrapper as
// heading-principal-viewport.test.mjs. Not an imported edition or saved UUID.
const wire=readFileSync(new URL('./testdata/ti-heading-principal.dpr',import.meta.url));
const digest='70ed92ab3d23cfccc834ec139425d2b21636d1988851b961eb5ec3204d02c291';
assert.equal(createHash('sha256').update(wire).digest('hex'),digest);

test('retained Sun codec reaches readEntry through its exact indexed owner and key',async()=>{
  const source=new RawSource(new Blob([dictionaryBlob(1,[['☉',wire]],
    {code:'mul',language:'Multiple languages'})]));
  const index=await buildIndex(source);
  assert.equal(index.rows.length,1);
  const member={id:'codec-exchange-test-owner',name:'codec-exchange-test.wikblb',...index};
  const views=collections([member]);
  const expected={dictionary:member.id,context:member.id,raw_key:'☉',title:'☉',
    language:'Multiple languages',kind:'language',source_edition:null};
  assert.deepEqual(search(views,'☉',1),[expected]);
  const hit=exact(views,{context:member.id,title:'☉'});
  assert.deepEqual(hit,expected);
  assert.equal(exact(views,{context:member.id,title:'☉x'}),null);
  assert.equal(exact(views,{context:'retired-owner',title:'☉'}),null);
  let loads=0;
  const load=async(owner,row)=>{
    loads++;assert.equal(owner,member);assert.equal(row,index.rows[0]);
    assert.equal(row.title,'☉');assert.equal(row.length,wire.length);
    const bytes=await source.read(row.offset,row.length);
    assert.equal(createHash('sha256').update(bytes).digest('hex'),digest);
    return bytes;
  };
  const entry=await readEntry([member],hit,load);
  assert.equal(loads,1);
  assert.equal(entry.title,'☉');assert.equal(entry.source_title,'☉');
  assert.equal(entry.language,'Multiple languages');assert.equal(entry.kind,'language');
  assert.equal(entry.navigation_context,member.id);assert.equal(entry.source_edition,null);
  assert.equal(entry.redirect,undefined);
  assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
  const principals=[];
  const visit=value=>{
    if(!value||typeof value!=='object')return;
    if(value.principal_viewport!=null)principals.push(value);
    for(const child of Object.values(value))visit(child);
  };
  visit(entry.sections);assert.ok(principals.length>0);
  // These failed selections must not load a different row or reuse old data.
  await assert.rejects(readEntry([],hit,load),/Dictionary was removed/);
  await assert.rejects(readEntry([member],{...hit,raw_key:'☉x'},load),/Word not found/);
  assert.equal(loads,1);
});
