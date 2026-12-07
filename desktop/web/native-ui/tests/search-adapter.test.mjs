import assert from 'node:assert/strict';
import test from 'node:test';
import {bindSearch} from '../results-adapter.mjs';

// Actual adapter and EventTarget; controlled native handles, not DOM/WASM or
// physical focus. Port calls below are not accessibility-delivery evidence.
function fixture({focusError,freeError}={}){
  const host=new EventTarget(),queries=[],hits=[],mounted=[],events=[],focus=[];
  const inputValues=new WeakMap(),resultHits=new WeakMap();
  let queryMounts=0,queryFrees=0,failMount;
  const query={
    valueForInput(event){events.push(['input',event]);return inputValues.get(event);},
    focus(){focus.push(query);if(focusError)throw focusError;},
    free(){queryFrees++;}
  };
  const wasm={
    mountSearchQuery(actual){assert.equal(actual,host);queryMounts++;return query;},
    mountSearchResults(actual,values,labels){
      assert.equal(actual,host);
      if(failMount)throw failMount;
      const handle={values,labels,focused:false,freed:0,
        containsFocus(){return handle.focused;},
        hitForClick(event){events.push([handle,event]);return resultHits.get(event)?.get(handle);},
        free(){handle.freed++;if(freeError)throw freeError;}};
      mounted.push(handle);return handle;
    }
  };
  return {
    host,query,queries,hits,mounted,events,focus,
    get queryMounts(){return queryMounts;},get queryFrees(){return queryFrees;},
    bind:()=>bindSearch(wasm,host,{onQuery:value=>queries.push(value),onHit:hit=>hits.push(hit)}),
    input(value){const event=new Event('input');if(value!==undefined)inputValues.set(event,value);host.dispatchEvent(event);return event;},
    click(pairs=[]){const event=new Event('click');resultHits.set(event,new Map(pairs));host.dispatchEvent(event);return event;},
    refuseMount(error){failMount=error;}
  };
}

test('search binds once and forwards complete raw queries without replacing the editor',()=>{
  const f=fixture(),binding=f.bind(),raw=" \uFEFF's-Gravenhage ";
  assert.equal(f.queryMounts,1);assert.deepEqual(f.focus,[f.query]);
  const event=f.input(raw);f.input('');f.input(undefined);
  assert.deepEqual(f.queries,[raw,'']);assert.equal(f.events[0][1],event);
  const values=[{title:'same',key:'one'}],labels=['owner one'];
  binding.replace(values,labels);
  assert.equal(f.mounted[0].values,values);assert.equal(f.mounted[0].labels,labels);
  binding.replace([],[]);
  assert.equal(f.queryMounts,1);assert.deepEqual(f.focus,[f.query]);
  assert.equal(f.mounted[0].freed,1);
  binding.dispose();assert.equal(f.queryFrees,1);assert.equal(f.mounted[1].freed,1);
});

test('clicks consult only the current result handle, preserving exact hit identity',()=>{
  const f=fixture(),binding=f.bind();
  const oldHit={title:'same',key:'old'},newHit={title:'same',key:'new'};
  f.click();assert.equal(f.hits.length,0);
  binding.replace([oldHit],['A']);const old=f.mounted[0];
  f.click([[old,oldHit]]);assert.equal(f.hits[0],oldHit);
  binding.replace([newHit],['B']);const current=f.mounted[1];
  f.click([[old,oldHit]]);assert.equal(f.hits.length,1);
  const event=f.click([[old,oldHit],[current,newHit]]);
  assert.equal(f.hits.length,2);assert.equal(f.hits[1],newHit);
  assert.deepEqual(f.events.at(-1),[current,event]);
  binding.dispose();
});

test('replacement requests focus restoration only when the previous result handle owned focus',()=>{
  const f=fixture(),binding=f.bind();binding.replace([],[]);
  const first=f.mounted[0];first.focused=true;
  binding.replace([],[]);
  assert.equal(first.freed,1);assert.deepEqual(f.focus,[f.query,f.query]);
  binding.replace([],[]);
  assert.equal(f.focus.length,2);assert.equal(f.queryMounts,1);
  binding.dispose();
});

test('a rejected result mount keeps the existing result handle actionable',()=>{
  const f=fixture(),binding=f.bind(),hit={key:'retained'};
  binding.replace([hit],['owner']);const old=f.mounted[0];old.focused=true;
  const failure=new Error('controlled result mount failure');f.refuseMount(failure);
  assert.throws(()=>binding.replace([],[]),error=>error===failure);
  assert.equal(old.freed,0);assert.equal(f.focus.length,1);
  f.click([[old,hit]]);assert.equal(f.hits[0],hit);
  binding.dispose();assert.equal(old.freed,1);assert.equal(f.queryFrees,1);
});

test('disposal withdraws events and frees the retained query even if result free fails',()=>{
  const failure=new Error('controlled result free failure'),f=fixture({freeError:failure}),binding=f.bind();
  binding.replace([{key:'old'}],['owner']);const result=f.mounted[0];
  assert.throws(()=>binding.dispose(),error=>error===failure);
  assert.equal(result.freed,1);assert.equal(f.queryFrees,1);
  f.input('late');f.click([[result,{key:'old'}]]);
  assert.deepEqual(f.events,[]);assert.deepEqual(f.queries,[]);assert.deepEqual(f.hits,[]);
  binding.replace([],[]);binding.dispose();
  assert.equal(f.mounted.length,1);assert.equal(result.freed,1);assert.equal(f.queryFrees,1);
});

test('failed initial focus removes the installed listeners and releases the query',()=>{
  const failure=new Error('controlled initial focus failure'),f=fixture({focusError:failure});
  assert.throws(()=>f.bind(),error=>error===failure);
  assert.equal(f.queryMounts,1);assert.equal(f.queryFrees,1);
  f.input('late');f.click();
  assert.deepEqual(f.events,[]);assert.deepEqual(f.queries,[]);assert.deepEqual(f.hits,[]);
});
