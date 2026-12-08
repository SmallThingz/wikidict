import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import {RawSource,buildIndex} from './blob.js';
import {openSource} from './xz.js';
import {publicationGroup,publicationMemberStem,readEntry,validatePublicationName} from './library.js';
import {dictionaryBlob,presentation} from './alias-fixtures.mjs';
import test from 'node:test';

const source=fs.readFileSync(new URL('./import-worker.js',import.meta.url),'utf8');
const start=source.indexOf('const dbp=');
assert.ok(start>0);
assert.match(source.slice(0,start),/^(?:import [^\n]+\n)+$/);
const turn=()=>new Promise(resolve=>setImmediate(resolve));
function observe(promise){
  const result={pending:true};
  result.done=Promise.resolve(promise).then(
    value=>{result.pending=false;result.value=value;},
    error=>{result.pending=false;result.error=error;});
  return result;
}

// Controlled transaction/event ports, not IndexedDB persistence. Execute the
// actual dbcall, state actions and serialized dispatcher, omitting only imports.
function worker(initial,onMessage,ports={}){
  let stored=initial,waiting;
  const transactions=[],attempts=[],messages=[],open={};
  const db={transaction(store,mode){
    assert.equal(store,'state');
    const request={},tx={error:null,store,mode,request};
    let write=false,value;
    tx.objectStore=name=>{
      assert.equal(name,store);
      return {
        get(key){assert.equal(key,'learning');assert.equal(mode,'readonly');attempts.push('get');request.result=stored;return request;},
        put(next,key){assert.equal(key,'learning');assert.equal(mode,'readwrite');attempts.push('put');write=true;value=next;request.result=key;return request;}
      };
    };
    tx.requestSuccess=()=>request.onsuccess?.({target:request});
    tx.requestError=error=>{
      request.error=error;
      request.onerror?.({target:request});
      // A request error bubbles before the transaction's abort algorithm.
      tx.onerror?.({target:request});
    };
    tx.abort=error=>{tx.error=error;tx.onabort?.({target:tx});};
    tx.complete=()=>{if(write)stored=value;tx.oncomplete?.({target:tx});};
    if(waiting){const resolve=waiting;waiting=undefined;resolve(tx);}else transactions.push(tx);
    return tx;
  }};
  const self={postMessage:value=>{messages.push(value);onMessage?.(value);}};
  const context=vm.createContext({...ports,indexedDB:{open(name,version){
    assert.equal(name,'wikidict-binary');assert.equal(version,1);return open;
  }},self});
  vm.runInContext(source.slice(start),context,{timeout:1000});
  open.result=db;open.onsuccess();
  return {
    messages,attempts,
    stored:()=>stored,
    next(){if(transactions.length)return Promise.resolve(transactions.shift());assert.equal(waiting,undefined);return new Promise(resolve=>{waiting=resolve;});},
    save(value){context.input=value;return observe(vm.runInContext("dbcall('state','readwrite',s=>s.put(input,'learning'))",context,{timeout:1000}));},
    send(id,type,args){self.onmessage({data:{id,type,args}});return observe(vm.runInContext('queue',context,{timeout:1000}));}
  };
}

test('storage success waits for transaction commit, not request success',{timeout:1000},async()=>{
  const before={history:['old']},after={history:['new']},w=worker(before),out=w.save(after),tx=await w.next();
  tx.requestSuccess();await turn();
  assert.equal(out.pending,true);
  assert.equal(w.stored(),before);
  tx.complete();await out.done;
  assert.equal(out.error,undefined);
  assert.equal(out.value,'learning');
  assert.equal(w.stored(),after);
});

test('bubbled request failure waits for abort and preserves its error',{timeout:1000},async()=>{
  const before={history:['old']},w=worker(before),out=w.save({history:['failed']}),tx=await w.next();
  const cause=new Error('controlled quota failure');
  tx.requestError(cause);
  assert.equal(tx.error,null);
  try{
    await turn();
    assert.equal(out.pending,true,'request error is not a transaction outcome');
  }finally{
    tx.abort(cause);await out.done;
  }
  assert.equal(out.error,cause);
  assert.equal(w.stored(),before);
});

test('explicit abort without an error rejects instead of committing',{timeout:1000},async()=>{
  const before={history:['old']},w=worker(before),out=w.save({history:['failed']}),tx=await w.next();
  tx.abort(null);await out.done;
  assert.equal(out.error?.message,'Storage transaction failed');
  assert.equal(w.stored(),before);
});

test('failed save replies once and leaves later worker requests usable without replay',{timeout:1000},async()=>{
  const before={history:['old']},after={history:['new']},w=worker(before);
  const failed=w.send(1,'saveState',{history:['failed']}),read=w.send(2,'state');
  const tx=await w.next(),cause=new Error('controlled quota failure');
  tx.requestError(cause);assert.equal(tx.error,null);tx.abort(cause);
  await failed.done;
  assert.equal(failed.error,undefined,'the serialized worker queue must remain fulfilled');
  assert.equal(w.messages.length,1);
  assert.equal(w.messages[0].id,1);
  assert.equal(w.messages[0].error,cause.message);
  assert.equal(w.stored(),before);
  const firstRead=await w.next();firstRead.complete();await read.done;
  assert.equal(read.error,undefined);
  assert.equal(w.messages[1].id,2);assert.equal(w.messages[1].value,before);

  const saved=w.send(3,'saveState',after),lastRead=w.send(4,'state');
  const nextSave=await w.next();nextSave.requestSuccess();await turn();
  assert.equal(w.messages.length,2);
  assert.equal(w.stored(),before);
  nextSave.complete();await saved.done;
  assert.equal(saved.error,undefined);
  const nextRead=await w.next();nextRead.complete();await lastRead.done;
  assert.equal(lastRead.error,undefined);
  assert.equal(w.messages[2].id,3);assert.equal(w.messages[2].value,true);
  assert.equal(w.messages[3].id,4);assert.equal(w.messages[3].value,after);
  assert.equal(w.messages.length,4);
  assert.deepEqual(w.attempts,['put','get','put','get']);
});


test('app and worker keep the connection usable after a confirmed storage abort',{timeout:1000},async()=>{
  const app=fs.readFileSync(new URL('./app.js',import.meta.url),'utf8');
  function slice(start,end){
    const a=app.indexOf(start),b=app.indexOf(end,a+start.length);
    assert.ok(a>=0&&a===app.lastIndexOf(start)&&b>a);return app.slice(a,b);
  }
  const before={saved:['old']},after={saved:['new']},sent=[],runs=[],statuses=[];
  let port,constructed=0,terminated=0;
  const engine=worker(before,reply=>port.onmessage({data:structuredClone(reply)}));
  class Worker {
    constructor(url,options){assert.equal(url,'./import-worker.js');assert.equal(options.type,'module');port=this;constructed++;}
    postMessage(message){
      const copy=structuredClone(message);sent.push(copy);
      runs.push(engine.send(copy.id,copy.type,copy.args));
    }
    terminate(){terminated++;}
  }
  const status={textContent:'',classList:{toggle(name,error){assert.equal(name,'error');statuses.push([status.textContent,error]);}}};
  const context=vm.createContext({Worker,document:{getElementById:id=>id==='status'?status:{}}});
  vm.runInContext(slice('const $=','const defaults=')+slice('const status=','let readingTrail='),context,{timeout:1000});
  const api=vm.runInContext('({call,performAction,pending})',context,{timeout:1000});

  const aborted=observe(api.performAction(()=>api.call('saveState',{saved:['not committed']})));
  const following=observe(api.call('state'));
  const tx=await engine.next(),cause=new Error('controlled confirmed quota abort');
  tx.requestError(cause);assert.equal(tx.error,null);assert.equal(api.pending.size,2);
  tx.abort(cause);await turn();
  assert.equal(aborted.pending,false);assert.equal(aborted.error,undefined);
  assert.deepEqual(statuses,[[cause.message,true]]);
  assert.equal(following.pending,true);assert.equal(engine.stored(),before);
  const read=await engine.next();read.complete();await following.done;
  assert.equal(following.error,undefined);assert.deepEqual(following.value,before);assert.equal(api.pending.size,0);

  // A new explicit save is allowed after a confirmed abort, never a replay.
  const saved=observe(api.call('saveState',after));assert.equal(sent.length,3);
  const next=await engine.next();next.complete();await saved.done;
  assert.equal(saved.value,true);assert.equal(saved.error,undefined);
  const final=observe(api.call('state'));assert.equal(sent.length,4);
  const last=await engine.next();last.complete();await final.done;
  assert.deepEqual(final.value,after);assert.equal(final.error,undefined);
  await Promise.all(runs.map(run=>run.done));
  assert.ok(runs.every(run=>run.error===undefined));
  assert.deepEqual(sent.map(message=>message.type),['saveState','state','saveState','state']);
  assert.deepEqual(engine.attempts,['put','get','put','get']);
  assert.equal(api.pending.size,0);assert.deepEqual(statuses,[[cause.message,true]]);
  assert.equal(constructed,1);assert.equal(terminated,0);
});

test('only a new canonically named member requires a resolved language or the reserved bucket',async()=>{
  // Exercise the dispatcher's actual index/name checks, stopping before any
  // persistence. The loose-file path retains its pre-publication semantics.
  let blockChecks=0;
  const w=worker(undefined,undefined,{buildIndex,publicationGroup,validatePublicationName,
    openSource:async file=>Object.assign(new RawSource(file),{async verifyAllBlocks(){
      blockChecks++;throw Error('reached block verification');
    }})});
  const name=h=>'orwiktionary-20261001-'+publicationMemberStem({kind:'language',language:h})+'.wikblb';
  const blocked='Only the Unclassified publication heading may lack a language code';
  for(const [heading,code,fileName,fallback,expected] of [
    ['Pol','','',name('Pol'),blocked],
    ['Pol','',name('Pol'),'loose.wikblb',blocked],
    ['Pol','','loose.wikblb',name('Pol'),'reached block verification'],
    ['Pol','pl','',name('Pol'),'reached block verification'],
    ['Unclassified','','',name('Unclassified'),'reached block verification']
  ]) {
    const file=new Blob([dictionaryBlob(1,[['term',presentation()]],{language:heading,code})]);
    Object.defineProperty(file,'name',{value:fileName});
    const id=w.messages.length+1;
    await w.send(id,'import',{file,name:fallback}).done;
    assert.equal(w.messages.at(-1).id,id);
    assert.equal(w.messages.at(-1).error,expected);
  }
  assert.equal(blockChecks,3);
  assert.deepEqual(w.attempts,[]);
});

test('dated storage is checked before indexing and again on cold saved-hit reads',async()=>{
  const file=new Blob([dictionaryBlob(5,[['term',presentation()]])]);
  const name='testwiktionary-20261001-rhymes.wikblb.xz';
  const record={id:'saved',name,file,...await buildIndex(new RawSource(file))};
  const pick={getAll:()=>[record],get:id=>{assert.equal(id,record.id);return record;}};
  const gets=[];
  // Use only read-only, in-memory record access. No persistence or import succeeds.
  const ctx=vm.createContext({openSource,buildIndex,publicationGroup,validatePublicationName,readEntry,
    dbcall:async(store,mode,get)=>{assert.equal(store,'dictionaries');assert.equal(mode,'readonly');gets.push(1);return get(pick);},
    self:{},file,name,hit:{dictionary:'saved',title:'term'}});
  vm.runInContext(source.slice(source.indexOf('const loaded=')),ctx);
  const call=expression=>vm.runInContext(expression,ctx);
  await assert.rejects(call("action('import',{file,name})"),/storage representation/);
  assert.equal(gets.length,0);
  await assert.rejects(call("action('read',hit)"),/storage representation/);
  assert.equal(gets.length,2);
  // A separately supplied loose record still uses byte detection, regardless
  // of the user's filename. The rejected source was not cached.
  record.name='my-loose-file.xz';
  const entry=await call("action('read',hit)");
  assert.equal(entry.title,'term');assert.equal(entry.source_edition,null);assert.equal(gets.length,3);
});
