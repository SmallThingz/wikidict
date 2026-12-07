import assert from 'node:assert/strict';
import test from 'node:test';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {RawSource,buildIndex} from './blob.js';
import {collections,search,exact,readEntry,validatePublicationName} from './library.js';
import {mountDecodedEntry} from './native-ui/entry.mjs';

const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const root = new URL('./testdata/sr-america/',import.meta.url);
const oracleBytes = readFileSync(new URL('oracle.json',root));
assert.equal(hash(oracleBytes),'3e9c48824d398b177a3ba037f32a4ce4b10f20ed6e6eeae0d207bd33063c1a8a');
const oracle = JSON.parse(oracleBytes), actionsBytes = readFileSync(new URL('ordered-actions.json',root));
assert.equal(hash(actionsBytes),oracle.all_actions_sha256);
const actions = JSON.parse(actionsBytes), at = (value,path) => path.reduce((v,k) => v[k],value);
assert.equal(oracle.candidate.file,'america-dpra.wikblb');
const raw = readFileSync(new URL(oracle.candidate.file,root));
assert.equal(hash(raw),oracle.candidate.file_sha256);
assert.equal(raw.length,46363);

// This is the original ordinary Writer's raw member, not a synthesized wrapper.
// The owner ID below is explicitly test-local; no import, database or native provider.
test('source anchor reader: original America keeps indexed identity and every action through the consumer boundary',{timeout:1500},async t => {
  assert.deepEqual([oracle.title,oracle.page_id,oracle.revision_id],['America',11827,711271]);
  const source = new RawSource(new Blob([raw])), index = await buildIndex(source);
  assert.deepEqual(index.metadata,{kind:'language',language_code:'en',language:'Енглески'});
  assert.equal(index.rows.length,1);
  const row = index.rows[0], spec = oracle.candidate;
  assert.deepEqual([row.title,row.offset,row.length],['America',spec.payload_offset,spec.payload_length]);
  assert.equal(row.offset+row.length,raw.length);
  validatePublicationName(spec.filename,index.metadata);
  const member = {id:'source-anchor-test-owner',name:spec.filename,...index};
  const views = collections([member]), expected = {
    dictionary:member.id,context:member.id,raw_key:'America',title:'America',
    language:'Енглески',kind:'language',source_edition:'srwiktionary',
  };
  assert.deepEqual(search(views,'america',1),[expected]);
  assert.deepEqual(search(views,'Amer',1),[expected]);
  const hit = exact(views,{context:member.id,title:'America'});assert.deepEqual(hit,expected);
  assert.equal(exact(views,{context:member.id,title:'america'}),null);
  const loads = [], before = JSON.stringify(index.rows);
  const load = async(owner,record) => {
    assert.equal(owner,member);assert.equal(record,row);
    const bytes = await source.read(record.offset,record.length);
    assert.equal(hash(bytes),spec.payload_sha256);
    loads.push({offset:record.offset,bytes:record.length,sha256:hash(bytes)});return bytes;
  };
  const entry = await readEntry([member],hit,load);
  assert.equal(loads.length,1);assert.equal(entry.title,'America');assert.equal(entry.source_title,'America');
  assert.equal(entry.source_edition,'srwiktionary');assert.equal(entry.navigation_context,member.id);
  assert.equal(entry.language,'Енглески');assert.equal(entry.kind,'language');assert.equal(entry.redirect,undefined);
  assert.equal(entry.presentation_version,'DPRa');
  assert.equal(Object.keys(oracle.owners).length,4);
  for(const [id,owner] of Object.entries(oracle.owners)) {
    const value = at(entry,owner.path);
    assert.deepEqual([value.kind,value.anchor,value.anchor_fallback],[owner.kind,id,'']);
    assert.equal(value.spans.map(span => span.text+(span.trail??'')).join('').trim(),owner.visible);
    assert.deepEqual(value.spans.filter(span => span.kind==='link').map(span => span.target),[owner.outgoing]);
  }
  assert.equal(actions.length,116);
  const observed = actions.map(({path}) => {
    const {kind,text,target,target_fragment,trail,explanation} = at(entry,path);
    return {path,kind,text,target,target_fragment:target_fragment??null,trail,explanation};
  });
  assert.deepEqual(observed,actions);
  assert.equal(JSON.stringify(index.rows),before);

  // Actual adapter validation/serialization, but a controlled mount port, not WASM.
  // No renderer simplification or fake title-only result may hide unsupported data.
  const calls = [];let delivered,freed=0;
  class Host {
    ownerDocument={defaultView:{HTMLElement:Host}};isConnected=true;firstChild=null;
    addEventListener(type,listener){calls.push(['add',type]);this.listener=listener;}
    removeEventListener(type,listener){assert.equal(listener,this.listener);calls.push(['remove',type]);this.listener=null;}
  }
  const host = new Host(), snapshot = JSON.stringify(entry);
  const wasm = {mountArticle(actual,json,width,height,first){
    assert.equal(actual,host);assert.deepEqual([width,height,first],[390,720,0]);
    delivered=json;
    return {firstRow:0,endRow:1,rowCount:1,free(){freed++;}};
  }};
  const mounted = mountDecodedEntry(wasm,host,entry,{width:390,height:720,onLink(){assert.fail('No click admitted');}});
  assert.equal(mounted.status,'mounted');assert.equal(delivered,snapshot);
  assert.deepEqual(JSON.parse(delivered),entry);assert.equal(JSON.stringify(entry),snapshot);
  mounted.dispose();mounted.dispose();assert.equal(freed,1);assert.deepEqual(calls,[['add','click'],['remove','click']]);

  await assert.rejects(readEntry([],hit,load),/Dictionary was removed/);
  await assert.rejects(readEntry([member],{...hit,context:'retired-owner'},load),/Selected dictionary was removed/);
  await assert.rejects(readEntry([member],{...hit,raw_key:'America\uFEFF'},load),/Word not found/);
  assert.equal(loads.length,1,'refused selection cannot acquire another row');
  t.diagnostic(JSON.stringify({fixture:spec.file,file_sha256:hash(raw),hit,loads,anchors:Object.keys(oracle.owners),
    actions:observed.length,action_export_sha256:hash(actionsBytes),forwarded_json_sha256:hash(snapshot),
    scope:'Original raw Web read + current adapter controlled-port forwarding; not native rendering, installed identity, visual order or whole-edition qualification.'}));
});
