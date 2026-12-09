import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';
import {collections,search,searchPage} from './library.js';

const make=(id,titles)=>({id,name:id,metadata:{kind:'language',language:id},rows:titles.map(title=>({title}))});
const members=Array.from({length:198},(_,i)=>make('volume-'+i,['Σ','ς','ςίγμα','τ']));
test('paging keeps every literal, case-folded sibling and later prefix in the original collection order',()=>{
  const views=collections(members);
  const expected=['ς','Σ','ςίγμα'].flatMap(title=>members.map(m=>[m.id,title]));
  for(const offset of [0,79,80,160,198,320,396,560,594,595]){
    const {hits,total}=searchPage(views,'ς',offset);
    assert.equal(total,594);assert.deepEqual(hits.map(h=>[h.context,h.title]),expected.slice(offset,offset+80));
    assert.ok(hits.every(h=>!Object.hasOwn(h,'normalized')&&h.raw_key===h.title));
  }
  assert.deepEqual(search(views,'ς'),searchPage(views,'ς').hits);
  assert.deepEqual(searchPage(views,'x'),{hits:[],total:0});
});

test('the worker never appends a changed catalog to an earlier search page',async()=>{
  const source=await readFile(new URL('./import-worker.js',import.meta.url),'utf8');
  let records=members.slice(),reads=0;
  // Real worker action and collection index; only the in-memory storage port changes.
  const context=vm.createContext({self:{},collections,search,searchPage,
    dbcall:async(_store,_mode,use)=>use({getAll(){reads++;return records;},
      delete(id){records=records.filter(r=>r.id!==id);}})});
  const command=vm.runInContext(source.slice(source.indexOf('const loaded=new Map();'))+'\naction',context);
  const query='ς',send=cursor=>command('search',{query,includeCollectionState:true,cursor});
  const a=await send();assert.equal(a.total,594);assert.equal(a.next.offset,80);
  const b=await send(a.next);assert.equal(b.hits[0].dictionary,'volume-80');assert.equal(reads,1);
  await assert.rejects(send({...a.next,query:'Σ'}),/Invalid search continuation/);
  await assert.rejects(send({...a.next,offset:81}),/Invalid search continuation/);
  await command('remove',{id:'volume-0'});
  const reset=await send(a.next);assert.equal(reset.reset,true);assert.equal(reset.total,591);
  assert.equal(reset.hits[0].dictionary,'volume-1');assert.equal(reset.next.offset,80);
  assert.notEqual(reset.next.revision,a.next.revision);assert.equal(reads,2);
  const next=await send(reset.next);assert.equal(next.hits[0].dictionary,'volume-81');assert.equal(reads,2);
});
