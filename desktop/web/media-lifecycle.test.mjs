import assert from 'node:assert/strict';
import test from 'node:test';
import {readFileSync} from 'node:fs';
import {mediaView} from './media.js';

// Callback/ownership controls only: no browser, network, media decoding or cache.
// The one-byte bodies are modeled transport operands, not dictionary/media fixtures.
const canonical=JSON.parse(readFileSync(new URL('./testdata/media-source/sd-imageinfo.json',import.meta.url),'utf8'));
function harness() {
 const observers=[],fetches=[],created=[],revoked=[],gates=new Map();
 class Element {
  constructor(tag){this.tagName=tag;this.children=[];this.events=new Map();this.textContent='';this.open=false;this.pauses=0;}
  get isConnected(){return this===body||!!this.parent?.isConnected;}
  append(...nodes){for(const n of nodes){n.remove();n.parent=this;this.children.push(n);}}
  remove(){if(this.parent)this.parent.children.splice(this.parent.children.indexOf(this),1);this.parent=null;}
  addEventListener(name,fn){const callbacks=this.events.get(name)??[];callbacks.push(fn);this.events.set(name,callbacks);}
  async emit(name){for(const fn of [...(this.events.get(name)??[])])await fn();}
  pause(){this.pauses++;}
 }
 const body=new Element('body');
 class Observer {
  constructor(callback){this.callback=callback;this.active=false;observers.push(this);}
  observe(target,options){assert.equal(target,body);assert.deepEqual(options,{childList:true,subtree:true});this.active=true;}
  disconnect(){this.active=false;}
 }
 const saved=new Map(['document','MutationObserver','fetch','caches'].map(k=>[k,Object.getOwnPropertyDescriptor(globalThis,k)]));
 const originalCreate=URL.createObjectURL,originalRevoke=URL.revokeObjectURL;
 Object.assign(globalThis,{
  document:{body,createElement:tag=>new Element(tag)},MutationObserver:Observer,
  caches:{async open(){return {async match(){return undefined;}};}},
  async fetch(url){
   fetches.push(url);const u=new URL(url);
   if(u.pathname==='/w/api.php'){
    const file=u.searchParams.get('titles').slice(5);
    if(u.hostname==='sd.wiktionary.org'){assert.equal(file,'antenna.jpg');return {ok:true,json:async()=>structuredClone(canonical)};}
    return {ok:true,json:async()=>({query:{pages:[{imageinfo:[{url:'https://media.example.test/'+encodeURIComponent(file),descriptionurl:'https://example.test/source'}]}]}})};
   }
   const file=decodeURIComponent(u.pathname.split('/').at(-1)),gate=gates.get(file);
   assert.ok(gate,'only modeled requested resource may be loaded');gate.started.resolve();await gate.reply.promise;
   return new Response(new Uint8Array([1]),{headers:{'content-type':'application/octet-stream'}});
  },
 });
 URL.createObjectURL=blob=>{assert.ok(blob instanceof Blob);const url='blob:model-'+created.length;created.push(url);return url;};
 URL.revokeObjectURL=url=>revoked.push(url);
 function transport(file){const gate={started:Promise.withResolvers(),reply:Promise.withResolvers()};gates.set(file,gate);return gate;}
 function media(file,kind='audio',allowed=true,shared=false){
  const {started,reply}=gates.get(file)??transport(file);
  const root=mediaView({file,kind},{allowAudio:allowed,allowImages:allowed,mediaCacheMb:0},shared?'sdwiktionary':'enwiktionary',shared);body.append(root);
  return {root,started:started.promise,reply,async load(){root.open=true;return root.emit('toggle');}};
 }
 return {media,transport,fetches,created,revoked,observers,remount:root=>body.append(root),
  notify(){for(const o of observers)if(o.active)o.callback();},
  async close(){
   for(const g of gates.values())g.reply.resolve();
   for(const n of [...body.children])n.remove();this.notify();
   for(const [k,v]of saved)if(v)Object.defineProperty(globalThis,k,v);else delete globalThis[k];
   URL.createObjectURL=originalCreate;URL.revokeObjectURL=originalRevoke;
  }};
}

for(const kind of ['audio','image'])test('media lifetime: detached pending '+kind+' never allocates or mounts a late result',{timeout:1500},async()=>{
 const h=harness(),m=h.media('late.'+kind,kind);let loading;
 try{
  loading=m.load();await m.started;m.root.remove();h.notify();m.reply.resolve();await loading;
  assert.deepEqual(h.created,[]);assert.deepEqual(h.revoked,[]);
  assert.equal(m.root.children.some(n=>n.tagName===kind||n.tagName==='img'),false);
  assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{m.reply.resolve();await loading;await h.close();}
});

test('media lifetime: a removed queued occurrence never starts a request',{timeout:1500},async()=>{
 const h=harness(),holders=Array.from({length:4},(_,i)=>h.media('active-'+i)),queued=h.media('queued');let loads=[];
 try{
  loads=holders.map(m=>m.load());await Promise.all(holders.map(m=>m.started));
  const pending=queued.load();loads.push(pending);queued.root.remove();h.notify();
  for(const m of holders)m.reply.resolve();queued.reply.resolve();await Promise.all(loads);
  assert.equal(h.fetches.some(url=>url.includes('queued')),false);
  assert.equal(h.created.length,4);
 }finally{for(const m of [...holders,queued])m.reply.resolve();await Promise.all(loads);await h.close();}
});

test('media lifetime: a detached toggle does not start acquisition',{timeout:1500},async()=>{
 const h=harness(),m=h.media('detached');let loading;
 try{
  m.root.remove();m.reply.resolve();loading=m.load();await loading;
  assert.deepEqual(h.fetches,[]);assert.deepEqual(h.created,[]);
  assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{m.reply.resolve();await loading;await h.close();}
});

test('media lifetime: connected success is retained until removal and released once',{timeout:1500},async()=>{
 const h=harness(),m=h.media('current');let loading;
 try{
  loading=m.load();await m.started;m.reply.resolve();await loading;
  assert.equal(h.created.length,1);assert.deepEqual(h.revoked,[]);
  const audio=m.root.children.find(n=>n.tagName==='audio');assert.ok(audio);assert.equal(audio.src,h.created[0]);
  assert.equal(h.observers.filter(o=>o.active).length,1);
  await m.load();assert.equal(h.fetches.length,2);assert.equal(h.created.length,1);
  m.root.open=false;await m.root.emit('toggle');assert.equal(audio.pauses,1);
  m.root.remove();h.notify();h.notify();assert.deepEqual(h.revoked,h.created);
  assert.equal(audio.pauses,2);assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{m.reply.resolve();await loading;await h.close();}
});

test('media lifetime: online opt-out never subscribes or acquires',{timeout:1500},async()=>{
 const h=harness(),m=h.media('disabled','audio',false);
 try{await m.load();assert.deepEqual(h.fetches,[]);assert.deepEqual(h.created,[]);assert.deepEqual(h.observers,[]);}
 finally{await h.close();}
});


test('media retirement: observed removal cannot revive the same pending element',{timeout:1500},async()=>{
 const h=harness(),m=h.media('retired');let loading;
 try{
  loading=m.load();await m.started;m.root.remove();h.notify();h.remount(m.root);
  m.reply.resolve();await loading;await m.load();
  assert.equal(m.root.isConnected,true);assert.deepEqual(h.created,[]);
  assert.equal(h.fetches.length,2);assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{m.reply.resolve();await loading;await h.close();}
});

test('media retirement: a current failure disconnects its observer and permits an explicit retry',{timeout:1500},async()=>{
 const h=harness(),m=h.media('retry');let loading,next;
 try{
  loading=m.load();await m.started;m.reply.reject(Error('controlled resource failure'));await loading;
  assert.equal(h.observers.filter(o=>o.active).length,0);assert.deepEqual(h.created,[]);
  assert.equal(m.root.children.at(-1).textContent,'controlled resource failure');
  next=h.transport('retry');loading=m.load();await next.started.promise;
  assert.equal(m.root.children.filter(n=>n.tagName==='small').length,1,'one current loading/error note');
  assert.equal(m.root.children.at(-1).textContent,'Loading…');next.reply.resolve();await loading;
  assert.equal(m.root.children.some(n=>n.tagName==='small'),false,'success clears the original failure note');
  assert.equal(h.fetches.length,4);assert.equal(h.created.length,1);
  assert.equal(m.root.children.filter(n=>n.tagName==='audio').length,1);
  assert.equal(h.observers.filter(o=>o.active).length,1);
 }finally{m.reply.resolve();next?.reply.resolve();await loading;await h.close();}
});

test('media retirement: removal releases one shared canonical consumer, not its surviving sibling',{timeout:1500},async()=>{
 const h=harness(),a=h.media('antenna.jpg','image',true,true),b=h.media('antenna.jpg','image',true,true);let loads=[];
 try{
  loads=[a.load(),b.load()];await a.started;assert.equal(h.fetches.length,2);
  a.root.remove();h.notify();assert.deepEqual(h.revoked,[]);a.reply.resolve();await Promise.all(loads);
  assert.equal(h.created.length,1);assert.deepEqual(h.revoked,[]);
  assert.equal(a.root.children.some(n=>n.tagName==='img'),false);
  assert.equal(b.root.children.find(n=>n.tagName==='img').src,h.created[0]);
  b.root.remove();h.notify();h.notify();assert.deepEqual(h.revoked,h.created);
  const fresh=h.media('antenna.jpg','image',true,true);await fresh.load();
  assert.equal(h.fetches.length,4);assert.equal(h.created.length,2);assert.equal(h.revoked.length,1);
 }finally{a.reply.resolve();await Promise.all(loads);await h.close();}
});

test('media retirement: final shared consumer removed in queue does not fetch canonical metadata',{timeout:1500},async()=>{
 const h=harness(),holders=Array.from({length:4},(_,i)=>h.media('held-'+i)),queued=h.media('antenna.jpg','image',true,true);let loads=[];
 try{
  loads=holders.map(m=>m.load());await Promise.all(holders.map(m=>m.started));
  loads.push(queued.load());queued.root.remove();h.notify();
  for(const m of holders)m.reply.resolve();queued.reply.resolve();await Promise.all(loads);
  assert.equal(h.fetches.some(url=>url.includes('antenna.jpg')),false);assert.equal(h.created.length,4);
 }finally{for(const m of [...holders,queued])m.reply.resolve();await Promise.all(loads);await h.close();}
});
