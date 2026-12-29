import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';
import {articleDefaults} from './article-defaults.js';

const app=fs.readFileSync(new URL('./app.js',import.meta.url),'utf8');
function slice(start,end){
  const a=app.indexOf(start),b=app.indexOf(end,a+start.length);
  assert.ok(a>=0&&a===app.lastIndexOf(start)&&b>a);
  return app.slice(a,b);
}
const source=slice('const $=','const node=')+slice('const status=','let readingTrail=')+slice('async function initialize(){','\nawait initialize();');
const boot=app.lastIndexOf("\nawait initialize();");
assert.ok(boot>0);
const startup=app.slice(boot);
const failure='Reader connection failed. Pending changes may have completed; reload before trying again.';
const turn=()=>new Promise(resolve=>setImmediate(resolve));
function observe(promise){
  const result={pending:true};
  result.done=Promise.resolve(promise).then(value=>{result.pending=false;result.value=value;},error=>{result.pending=false;result.error=error;});
  return result;
}
// Actual app transport, read freshness and action error handling. Native clone
// semantics and controlled Worker callbacks only, not a browser/Worker instance.
function fixture({constructError}={}){
  const sent=[],statuses=[];let instance,constructed=0,terminated=0;
  class Worker {
    constructor(url,options){
      constructed++;assert.equal(url,'./import-worker.js');assert.equal(options.type,'module');
      if(constructError)throw constructError;
      instance=this;
    }
    postMessage(value){sent.push(structuredClone(value));}
    terminate(){terminated++;}
  }
  const status={textContent:'',classList:{toggle(name,error){assert.equal(name,'error');statuses.push([status.textContent,error]);}}};
  const context=vm.createContext({articleDefaults,Worker,document:{getElementById:id=>id==='status'?status:{} }});
  vm.runInContext(source,context,{timeout:1000});
  const api=vm.runInContext('({call,readForView,performAction,pending})',context,{timeout:1000});
  return {...api,sent,statuses,
    startup:()=>vm.runInContext('(async()=>{'+startup+'})()',context,{timeout:1000}),
    get constructed(){return constructed;},get terminated(){return terminated;},
    get startupBlocked(){return vm.runInContext('startupBlocked',context,{timeout:1000});},
    reply(data){instance.onmessage({data});},
    fail(kind='error'){instance?.['on'+kind]?.({message:'controlled worker failure'});}
  };
}

test('correlated replies settle only their request and preserve raw operands',{timeout:1000},async()=>{
  const f=fixture(),query=" \uFEFF's-Gravenhage ";
  const first=observe(f.call('search',{query})),second=observe(f.call('state'));
  assert.equal(f.sent[0].args.query,query);assert.equal(f.pending.size,2);
  f.reply({id:999,value:'unrelated'});assert.equal(f.pending.size,2);
  f.reply({id:f.sent[1].id,value:false});await second.done;
  assert.equal(second.value,false);assert.equal(first.pending,true);
  f.reply({id:f.sent[0].id,error:'controlled search failure'});await first.done;
  assert.equal(first.error.message,'controlled search failure');assert.equal(f.pending.size,0);
  const later=observe(f.call('list'));f.reply({id:f.sent[2].id,value:[]});await later.done;
  assert.equal(later.error,undefined);assert.equal(f.constructed,1);
});

test('synchronous clone failure releases only its own pending request',{timeout:1000},async()=>{
  const f=fixture(),valid=observe(f.call('state'));
  const invalid=observe(f.call('saveState',{unsupported:()=>{}}));await invalid.done;
  assert.equal(invalid.error.name,'DataCloneError');assert.equal(f.sent.length,1);
  try{assert.equal(f.pending.size,1,'a request never sent must not remain pending');}
  finally{f.reply({id:f.sent[0].id,value:{saved:[]}});await valid.done;}
  assert.equal(valid.error,undefined);assert.equal(f.pending.size,0);
  const next=observe(f.call('list'));f.reply({id:f.sent[1].id,value:[]});await next.done;
  assert.equal(next.error,undefined);assert.equal(f.sent.length,2);
});

for(const kind of ['error','messageerror'])test(kind+' retires pending and future requests without replay',{timeout:1000},async()=>{
  const f=fixture(),read=observe(f.call('read',{title:'old'})),save=observe(f.call('saveState',{saved:['new']}));
  f.fail(kind);await turn();
  assert.equal(read.pending,false,'pending read must settle after an unattributed failure');
  assert.equal(save.pending,false,'pending mutation must settle as uncertain, not hang');
  assert.equal(read.error.message,failure);assert.equal(save.error,read.error);assert.equal(f.pending.size,0);
  const later=observe(f.call('saveState',{saved:['new']}));await turn();
  assert.equal(later.pending,false);assert.equal(later.error,read.error);assert.equal(f.sent.length,2);
  f.reply({id:f.sent[0].id,value:'late'});f.reply({id:f.sent[1].id,value:true});f.fail(kind);
  assert.equal(read.value,undefined);assert.equal(save.value,undefined);assert.equal(f.pending.size,0);
  assert.equal(f.constructed,1);assert.equal(f.terminated,0);assert.deepEqual(f.statuses,[]);
});

test('an acknowledged mutation stays successful when a later request loses its connection',{timeout:1000},async()=>{
  const f=fixture(),saved=observe(f.call('saveState',{saved:['known']}));
  f.reply({id:f.sent[0].id,value:true});await saved.done;
  const read=observe(f.call('state'));f.fail();await turn();
  assert.equal(read.pending,false);assert.equal(read.error.message,failure);
  assert.equal(saved.value,true);assert.equal(saved.error,undefined);
  assert.equal(f.sent.length,2);assert.equal(f.pending.size,0);
});

test('retired read failure stays silent but a pending mutation still reports uncertainty',{timeout:1000},async()=>{
  const f=fixture();let current=true;
  const old=observe(f.performAction(()=>f.readForView('search',{query:'old'},()=>current)));
  const saved=observe(f.performAction(()=>f.call('saveState',{saved:['new']})));
  current=false;f.fail();await turn();
  assert.equal(old.pending,false);assert.equal(saved.pending,false);
  assert.equal(old.error,undefined);assert.equal(saved.error,undefined);
  assert.deepEqual(f.statuses,[[failure,true]]);assert.equal(f.pending.size,0);
  f.reply({id:f.sent[0].id,value:[]});assert.deepEqual(f.statuses,[[failure,true]]);
});

test('a current read reports connection failure through the existing action boundary',{timeout:1000},async()=>{
  const f=fixture(),read=observe(f.performAction(()=>f.readForView('search',{query:'current'},()=>true)));
  f.fail('messageerror');await turn();
  assert.equal(read.pending,false);assert.equal(read.error,undefined);
  assert.deepEqual(f.statuses,[[failure,true]]);assert.equal(f.pending.size,0);
});

test('a failure before any request makes later calls fail without posting or restarting',{timeout:1000},async()=>{
  const f=fixture();f.fail();
  const read=observe(f.performAction(()=>f.call('state')));await turn();
  assert.equal(read.pending,false);assert.equal(f.sent.length,0);assert.equal(f.pending.size,0);
  assert.deepEqual(f.statuses,[[failure,true]]);assert.equal(f.constructed,1);assert.equal(f.terminated,0);
});

test('constructor refusal reaches ordinary startup error handling without a second Worker',{timeout:1000},async()=>{
  const cause=new Error('controlled Worker construction refusal');let f;
  assert.doesNotThrow(()=>{f=fixture({constructError:cause});},'transport setup must retain the constructor failure');
  const read=observe(f.startup());await read.done;
  assert.deepEqual(f.statuses,[['Loading saved state…',false],['Startup failed. Reload before making changes. '+cause.message,true]]);
  assert.equal(f.startupBlocked,true);assert.equal(f.pending.size,0);
  assert.equal(f.sent.length,0);assert.equal(f.constructed,1);assert.equal(f.terminated,0);
});
