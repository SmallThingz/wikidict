import assert from 'node:assert/strict';
import test from 'node:test';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {mediaView,loadInlineImage,audioControlView,trimMedia} from './media.js';

// Callback/ownership controls only: no browser, network, media decoding or cache.
// The one-byte bodies are modeled transport operands, not dictionary/media fixtures.
const canonical=JSON.parse(readFileSync(new URL('./testdata/media-source/sd-imageinfo.json',import.meta.url),'utf8'));
function harness({cache}={}) {
 const observers=[],fetches=[],created=[],revoked=[],elements=[],gates=new Map(),metadataGates=new Map();let cacheWait;
 class Element {
  constructor(tag){this.tagName=tag;this.children=[];this.events=new Map();this.textContent='';this.open=false;this.pauses=0;this.style={display:'inline',cssText:''};this.dataset={};this.attributes={};}
  get isConnected(){return this===body||!!this.parent?.isConnected;}
  append(...nodes){for(const n of nodes){n.remove();n.parent=this;this.children.push(n);}}
  remove(){if(this.parent)this.parent.children.splice(this.parent.children.indexOf(this),1);this.parent=null;}
  addEventListener(name,fn,options={}){const callbacks=this.events.get(name)??[];const invoke=options.once?(...args)=>{this.events.set(name,this.events.get(name).filter(f=>f!==invoke));return fn(...args);}:fn;callbacks.push(invoke);this.events.set(name,callbacks);}
  dispatchEvent(event){for(const fn of [...(this.events.get(event.type)??[])])fn(event);return !event.defaultPrevented;}
  setAttribute(name,value){this.attributes[name]=String(value);}
  getAttribute(name){return this.attributes[name];}
  removeAttribute(name){delete this.attributes[name];if(name==='src')delete this.src;}
  insertAdjacentElement(where,node){assert.equal(where,'afterend');assert.ok(this.parent);node.remove();node.parent=this.parent;this.parent.children.splice(this.parent.children.indexOf(this)+1,0,node);}
  async emit(name){for(const fn of [...(this.events.get(name)??[])])await fn();}
  pause(){this.pauses++;this.dispatchEvent(new Event('pause'));}
  play(){this.plays=(this.plays??0)+1;const pending=this.pendingPlays?.shift();if(pending){pending.started.resolve();return pending.reply.promise;}this.dispatchEvent(new Event('playing'));return Promise.resolve();}
  load(){this.loads=(this.loads??0)+1;}
 }
 const body=new Element('body');
 async function waitResource(gate,signal){
  gate.begun=true;gate.started.resolve();let aborted;
  try{await Promise.race([gate.reply.promise,new Promise((_,reject)=>{
   aborted=()=>{gate.aborts++;reject(new DOMException('Controlled transport aborted','AbortError'));};
   signal?.addEventListener('abort',aborted,{once:true});if(signal?.aborted)aborted();
  })]);}finally{signal?.removeEventListener('abort',aborted);}
 }

 class Observer {
  constructor(callback){this.callback=callback;this.active=false;observers.push(this);}
  observe(target,options){assert.equal(target,body);assert.deepEqual(options,{childList:true,subtree:true});this.active=true;}
  disconnect(){this.active=false;}
 }
 const saved=new Map(['document','MutationObserver','fetch','caches'].map(k=>[k,Object.getOwnPropertyDescriptor(globalThis,k)]));
 const originalCreate=URL.createObjectURL,originalRevoke=URL.revokeObjectURL;
 Object.assign(globalThis,{
  document:{body,createElement:tag=>{const el=new Element(tag);elements.push(el);return el;}},MutationObserver:Observer,
  caches:{async open(){if(cache)return cache;return {async match(){if(cacheWait){cacheWait.started.resolve();await cacheWait.reply.promise;}return undefined;}};}},
  async fetch(url,options={}){
   const signal=options.signal;signal?.throwIfAborted();fetches.push(url);const u=new URL(url);
   if(u.pathname==='/w/api.php'){
    const file=u.searchParams.get('titles').slice(5);
    if(metadataGates.has(file))await waitResource(metadataGates.get(file),signal);
    if(u.hostname==='sd.wiktionary.org'){assert.equal(file,'antenna.jpg');return {ok:true,json:async()=>structuredClone(canonical)};}
    return {ok:true,json:async()=>({query:{pages:[{imageinfo:[{url:'https://media.example.test/'+encodeURIComponent(file),descriptionurl:'https://example.test/source'}]}]}})};
   }
   const file=decodeURIComponent(u.pathname.split('/').at(-1)),gate=gates.get(file);
   assert.ok(gate,'only modeled requested resource may be loaded');await waitResource(gate,signal);
   return new Response(new Uint8Array([1]),{headers:{'content-type':'application/octet-stream'}});
  },
 });
 URL.createObjectURL=blob=>{assert.ok(blob instanceof Blob);const url='blob:model-'+created.length;created.push(url);return url;};
 URL.revokeObjectURL=url=>revoked.push(url);
 function transport(file){const gate={started:Promise.withResolvers(),reply:Promise.withResolvers(),begun:false,aborts:0};gates.set(file,gate);return gate;}
 function media(file,kind='audio',allowed=true,shared=false,cacheMb=0,caption){
  const {started,reply}=gates.get(file)??transport(file);
  const root=mediaView({file,kind,caption},{allowAudio:allowed,allowImages:allowed,mediaCacheMb:cacheMb},shared?'sdwiktionary':'enwiktionary',shared);body.append(root);
  return {root,started:started.promise,reply,async load(){root.open=true;return root.emit('toggle');}};
 }
 function inline({attach=true,allowed=true}={}){
  const gate=gates.get('antenna.jpg')??transport('antenna.jpg'),el=new Element('img');
  const geometry=[];el.addEventListener('wikidict-image-geometry',event=>geometry.push(event.detail));
  const image={file:'antenna.jpg',width_px:15,alt:'Literal inline alternative',tooltip:'Original tooltip'};
  loadInlineImage(el,image,{allowImages:allowed,mediaCacheMb:0},'sdwiktionary');
  if(attach)body.append(el);
  return {el,geometry,started:gate.started.promise,reply:gate.reply,status:()=>body.children.filter(n=>n.className==='compiled-image-status')};
 }
 function audio(file,presentation='phonos_button',span,edition='enwiktionary'){
  const gate=gates.get(file)??transport(file),label=new Element('span');
  const root=audioControlView(span??{text:'',target:'File:'+file,tooltip:'Play model audio',audio_control:{presentation}},label,{allowAudio:true,mediaCacheMb:0},edition);body.append(root);
  const element=elements.findLast(el=>el.tagName==='audio');
  return {root,element,reply:gate.reply,started:gate.started.promise,get begun(){return gate.begun;},get aborts(){return gate.aborts;},
   holdPlay(){const play={started:Promise.withResolvers(),reply:Promise.withResolvers()};(element.pendingPlays??=[]).push(play);return play;},
   load:()=>root.children[presentation==='phonos_button'?0:1].emit('click')};
 }
 return {media,inline,audio,transport,fetches,created,revoked,observers,remount:root=>body.append(root),
  holdMetadata(file){const gate={started:Promise.withResolvers(),reply:Promise.withResolvers(),aborts:0,begun:false};metadataGates.set(file,gate);return gate;},
  holdCache(){cacheWait={started:Promise.withResolvers(),reply:Promise.withResolvers()};return cacheWait;},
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


const inlineTick=()=>new Promise(resolve=>setImmediate(resolve));
async function inlineSource(image){
 const deadline=Date.now()+1000;
 while(typeof image.el.src!=='string'){assert.ok(Date.now()<deadline,'Current inline resource did not reach src');await inlineTick();}
}

test('inline lifetime: an occurrence never attached in its render turn starts no request',{timeout:1500},async()=>{
 const h=harness(),image=h.inline({attach:false});
 try{image.reply.resolve();await inlineTick();assert.deepEqual(h.fetches,[]);assert.deepEqual(h.created,[]);assert.equal(h.observers.filter(o=>o.active).length,0);}
 finally{image.reply.resolve();await inlineTick();await h.close();}
});

test('inline lifetime: retired decoding events cannot revive a loaded resource owner',{timeout:1500},async()=>{
 const h=harness(),image=h.inline();
 try{
  await image.started;image.reply.resolve();await inlineSource(image);
  image.el.remove();h.notify();const before=JSON.stringify([image.el.dataset,image.el.style]);h.remount(image.el);
  await image.el.emit('load');await image.el.emit('error');
  assert.equal(JSON.stringify([image.el.dataset,image.el.style]),before);assert.deepEqual(image.geometry,[]);
  assert.deepEqual(image.status(),[]);assert.deepEqual(h.revoked,h.created);assert.equal(h.created.length,1);
  assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{image.reply.resolve();await inlineTick();await h.close();}
});

test('inline lifetime: a retired rejected request cannot change reattached occurrence feedback',{timeout:1500},async()=>{
 const h=harness(),image=h.inline();
 try{
  await image.started;image.el.remove();h.notify();const before=JSON.stringify([image.el.dataset,image.el.style]);h.remount(image.el);
  image.reply.reject(Error('controlled inline failure'));await inlineTick();
  assert.deepEqual(image.status(),[]);assert.equal(JSON.stringify([image.el.dataset,image.el.style]),before);
  assert.deepEqual(h.created,[]);assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{image.reply.resolve();await inlineTick();await h.close();}
});

test('inline lifetime: current success preserves literal alternative and emits geometry once',{timeout:1500},async()=>{
 const h=harness(),image=h.inline();
 try{
  await image.started;assert.equal(image.status()[0].textContent,'Literal inline alternative');assert.equal(image.status()[0].title,'Original tooltip');
  image.reply.resolve();await inlineSource(image);await image.el.emit('load');
  const info=canonical.query.pages[0].imageinfo[0];
  assert.deepEqual(image.geometry,[{original:{width:info.width,height:info.height},layout:{width:15,height:Math.max(1,Math.round(info.height*15/info.width))}}]);
  assert.equal(image.el.dataset.mediaState,'loaded');assert.equal(image.el.hidden,false);assert.equal(image.el.style.display,'inline');assert.deepEqual(image.status(),[]);
  await image.el.emit('load');assert.equal(image.geometry.length,1);
  image.el.remove();h.notify();h.notify();assert.deepEqual(h.revoked,h.created);assert.equal(h.created.length,1);
 }finally{image.reply.resolve();await inlineTick();await h.close();}
});

test('inline lifetime: retiring one shared occurrence keeps its current sibling live',{timeout:1500},async()=>{
 const h=harness(),a=h.inline(),current=h.inline();
 try{
  await a.started;assert.equal(h.fetches.length,2);a.el.remove();h.notify();a.reply.resolve();await inlineSource(current);
  assert.equal(a.el.src,undefined);assert.equal(h.created.length,1);assert.deepEqual(h.revoked,[]);
  await current.el.emit('load');assert.equal(current.el.dataset.mediaState,'loaded');assert.equal(current.geometry.length,1);
  current.el.remove();h.notify();assert.deepEqual(h.revoked,h.created);assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{a.reply.resolve();await inlineTick();await h.close();}
});

test('inline lifetime: final queued consumer retires before canonical acquisition',{timeout:1500},async()=>{
 const h=harness(),holders=Array.from({length:4},(_,i)=>h.media('inline-holder-'+i));let loads=[],image;
 try{
  loads=holders.map(m=>m.load());await Promise.all(holders.map(m=>m.started));image=h.inline();await inlineTick();
  image.el.remove();h.notify();for(const m of holders)m.reply.resolve();image.reply.resolve();await Promise.all(loads);await inlineTick();
  assert.equal(h.fetches.some(url=>url.includes('antenna.jpg')),false);assert.deepEqual(image.geometry,[]);
  assert.equal(image.el.src,undefined);assert.equal(h.created.length,4);
 }finally{for(const m of holders)m.reply.resolve();image?.reply.resolve();await Promise.all(loads);await inlineTick();await h.close();}
});

test('inline lifetime: disabled occurrence preserves feedback without acquisition',{timeout:1500},async()=>{
 const h=harness(),image=h.inline({allowed:false});
 try{await inlineTick();assert.equal(image.el.dataset.mediaState,'disabled');assert.equal(image.status()[0].textContent,'Literal inline alternative');assert.deepEqual(h.fetches,[]);assert.deepEqual(h.observers,[]);assert.deepEqual(h.created,[]);}
 finally{await h.close();}
});


test('inline lifetime: catalogue and inline owners share acquisition without cross-release',{timeout:1500},async()=>{
 const h=harness(),catalogue=h.media('antenna.jpg','image',true,true),image=h.inline();let loading;
 try{
  loading=catalogue.load();await image.started;assert.equal(h.fetches.length,2);
  image.el.remove();h.notify();image.reply.resolve();await loading;await inlineTick();
  assert.equal(image.el.src,undefined);assert.deepEqual(image.geometry,[]);assert.equal(h.created.length,1);assert.deepEqual(h.revoked,[]);
  assert.equal(catalogue.root.children.find(n=>n.tagName==='img').src,h.created[0]);
  catalogue.root.remove();h.notify();assert.deepEqual(h.revoked,h.created);assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{image.reply.resolve();await loading;await inlineTick();await h.close();}
});


test('audio recovery: retired active requests release capacity for a current control',{timeout:1500},async()=>{
 const h=harness(),old=Array.from({length:4},(_,i)=>h.audio('abandoned-'+i+'.ogg')),current=h.audio('current.ogg');let loads=[];
 try{
  loads=old.map(m=>m.load());await Promise.all(old.map(m=>m.started));loads.push(current.load());
  for(const m of old)m.root.remove();h.notify();await inlineTick();await inlineTick();
  assert.equal(old.every(m=>m.aborts===1),true,'Each retired exclusive request must abort its own transport');
  assert.equal(current.begun,true,'Current request must acquire before abandoned bodies are released');
  current.reply.resolve();await Promise.all(loads);assert.equal(current.element.plays,1);
  assert.equal(h.created.length,1);assert.equal(old.every(m=>!m.element.src),true);
 }finally{for(const m of [...old,current])m.reply.resolve();await Promise.all(loads);await h.close();}
});

test('audio recovery: queued retired control settles without waiting for active downloads',{timeout:1500},async()=>{
 const h=harness(),holders=Array.from({length:4},(_,i)=>h.audio('holder-'+i+'.ogg')),queued=h.audio('withdrawn.ogg');let loads=[],settled=false;
 try{
  loads=holders.map(m=>m.load());await Promise.all(holders.map(m=>m.started));loads.push(queued.load().then(()=>{settled=true;}));
  queued.root.remove();h.notify();await inlineTick();
  assert.equal(settled,true);assert.equal(queued.begun,false);assert.equal(h.fetches.some(url=>url.includes('withdrawn.ogg')),false);
 }finally{for(const m of [...holders,queued])m.reply.resolve();await Promise.all(loads);await h.close();}
});

test('audio recovery: current controls retain play pause and single-acquisition behavior',{timeout:1500},async()=>{
 const h=harness(),current=h.audio('current-control.ogg');let loading;
 try{
  loading=current.load();await current.started;current.reply.resolve();await loading;
  assert.equal(current.root.dataset.mediaState,'playing');assert.equal(current.root.children[0].getAttribute('aria-pressed'),'true');
  await current.load();assert.equal(current.root.dataset.mediaState,'paused');
  await current.load();assert.equal(current.root.dataset.mediaState,'playing');assert.equal(current.element.plays,2);
  assert.equal(h.fetches.length,2);assert.equal(h.created.length,1);assert.equal(current.aborts,0);
  current.root.remove();h.notify();h.notify();assert.deepEqual(h.revoked,h.created);assert.equal(current.element.src,undefined);
 }finally{current.reply.resolve();await loading;await h.close();}
});

test('audio recovery: shared image transport aborts only after its last owner retires',{timeout:1500},async()=>{
 const h=harness(),gate=h.transport('antenna.jpg'),first=h.inline(),last=h.inline();
 try{
  await first.started;first.el.remove();h.notify();await inlineTick();assert.equal(gate.aborts,0);
  last.el.remove();h.notify();await inlineTick();assert.equal(gate.aborts,1);
  assert.deepEqual(h.created,[]);assert.equal(h.fetches.length,2);assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{gate.reply.resolve();await inlineTick();await h.close();}
});


test('audio recovery: retirement during metadata cannot start the media body',{timeout:1500},async()=>{
 const h=harness(),metadata=h.holdMetadata('metadata.ogg'),current=h.audio('metadata.ogg');let loading;
 try{
  loading=current.load();await metadata.started.promise;current.root.remove();h.notify();await loading;
  assert.equal(metadata.aborts,1);assert.equal(current.begun,false);assert.equal(h.fetches.length,1);assert.deepEqual(h.created,[]);
 }finally{metadata.reply.resolve();current.reply.resolve();await loading;await h.close();}
});

test('audio recovery: noncancellable cache settlement cannot start a retired download',{timeout:1500},async()=>{
 const h=harness(),cache=h.holdCache(),current=h.audio('cache-wait.ogg');let loading,settled=false;
 try{
  loading=current.load().then(()=>{settled=true;});await cache.started.promise;current.root.remove();h.notify();await inlineTick();
  assert.equal(settled,false,'Cache operations are not falsely reported as cancellable');
  cache.reply.resolve();await loading;assert.equal(current.begun,false);assert.equal(h.fetches.length,1);assert.deepEqual(h.created,[]);
 }finally{cache.reply.resolve();current.reply.resolve();await loading;await h.close();}
});

test('audio recovery: a current failure allows one explicit retry on a fresh request',{timeout:1500},async()=>{
 const h=harness(),current=h.audio('retry-control.ogg');let loading,next;
 try{
  loading=current.load();await current.started;current.reply.reject(Error('controlled first failure'));await loading;
  assert.equal(current.root.dataset.mediaState,'error');assert.deepEqual(h.created,[]);
  next=h.transport('retry-control.ogg');loading=current.load();await next.started.promise;next.reply.resolve();await loading;
  assert.equal(current.root.dataset.mediaState,'playing');assert.equal(current.element.plays,1);assert.equal(h.fetches.length,4);assert.equal(h.created.length,1);
  current.root.remove();h.notify();assert.deepEqual(h.revoked,h.created);
 }finally{current.reply.resolve();next?.reply.resolve();await loading;await h.close();}
});

// Model Cache API snapshots and response sizes only, never user cache/storage.
function trimCache(rows, {holdSnapshot=false, fail}={}) {
 const entries=new Map(rows),calls=[],started=Promise.withResolvers(),release=Promise.withResolvers();let snapshots=0;
 const original=Object.getOwnPropertyDescriptor(globalThis,'caches');
 function step(op,key){calls.push([op,...(key===undefined?[]:[key])]);if(fail?.op===op)throw fail.error;}
 const cache={
  async keys(){step('keys');const keys=[...entries.keys()];if(holdSnapshot&&++snapshots===1){started.resolve();await release.promise;}return keys;},
  async match(key){step('match',key);if(!entries.has(key))return;const size=entries.get(key);return {async blob(){step('blob',key);return {size};}};},
  async delete(key){step('delete',key);return entries.delete(key);},
 };
 globalThis.caches={async open(name){assert.equal(name,'wikidict-media-v1');step('open');return cache;}};
 return {entries,calls,started:started.promise,release:()=>release.resolve(),close(){if(original)Object.defineProperty(globalThis,'caches',original);else delete globalThis.caches;}};
}

for(const secondBudget of [0,2])test('cache trim: overlapping snapshots tolerate removal at budget '+secondBudget,{timeout:1500},async()=>{
 const h=trimCache([['old',3],['middle',1],['new',2]],{holdSnapshot:true});let first;
 try{
  first=trimMedia(2/1048576);const outcome=first.then(()=>null,error=>error);
  await h.started;await trimMedia(secondBudget/1048576);
  const deletions=h.calls.filter(([op])=>op==='delete').length;
  h.release();assert.equal(await outcome,null,'a stale cache-key snapshot is not a storage failure');
  assert.deepEqual([...h.entries],secondBudget===0?[]:[['new',2]]);
  assert.equal(h.calls.filter(([op])=>op==='delete').length,deletions,'missing entries must not be deleted or counted twice');
 }finally{h.release();await first?.catch(()=>{});h.close();}
});

test('cache trim: an absent middle key does not hide an older over-budget entry',{timeout:1500},async()=>{
 const h=trimCache([['old',3],['middle',1],['new',2]],{holdSnapshot:true});let trimming;
 try{
  trimming=trimMedia(2/1048576);const outcome=trimming.then(()=>null,error=>error);await h.started;
  h.entries.delete('middle');h.release();assert.equal(await outcome,null);
  assert.deepEqual([...h.entries],[['new',2]]);
  assert.deepEqual(h.calls.filter(([op])=>op==='match'||op==='delete'),[['match','new'],['match','middle'],['match','old'],['delete','old']]);
 }finally{h.release();await trimming?.catch(()=>{});h.close();}
});

for(const [budget,remaining] of [[0,[]],[2,[['new',2]]],[3,[['middle',1],['new',2]]],[6,[['old',3],['middle',1],['new',2]]]])test('cache trim: keeps the newest prefix within '+budget+' bytes',{timeout:1500},async()=>{
 const h=trimCache([['old',3],['middle',1],['new',2]]);
 try{await trimMedia(budget/1048576);assert.deepEqual([...h.entries],remaining);assert.deepEqual(h.calls.filter(([op])=>op==='match').map(([,key])=>key),['new','middle','old']);}
 finally{h.close();}
});

test('cache trim: empty snapshots need no match or mutation',{timeout:1500},async()=>{
 const h=trimCache([]);try{await trimMedia(0);assert.deepEqual(h.calls,[['open'],['keys']]);}finally{h.close();}
});

for(const op of ['open','keys','match','blob','delete'])test('cache trim: genuine '+op+' rejection remains an error',{timeout:1500},async()=>{
 const error=Error('controlled cache '+op+' failure'),h=trimCache([['old',3],['new',2]],{fail:{op,error}});
 try{await assert.rejects(trimMedia(0),e=>e===error);assert.equal(h.calls.at(-1)[0],op);assert.deepEqual([...h.entries],[['old',3],['new',2]]);}
 finally{h.close();}
});


for(const kind of ['image','audio'])for(const failure of [false,true])test('cache acquisition: '+kind+' preserves '+(failure?'genuine storage failure':'owned response after concurrent eviction'),{timeout:1500},async()=>{
 const entries=new Map(),started=Promise.withResolvers(),release=Promise.withResolvers();let snapshots=0;
 const cache={
  async keys(){const keys=[...entries.keys()];if(++snapshots===1){started.resolve();await release.promise;}return keys;},
  async match(key){if(failure&&snapshots===2&&!entries.size)throw Error('controlled cache read failed');return entries.get(key)?.clone();},
  async put(key,response){entries.set(key,response);},async delete(key){return entries.delete(key);},
 };
 const h=harness({cache}),m=h.media('cache.'+kind,kind,true,false,1);let loading;
 try{
  loading=m.load();await m.started;m.reply.resolve();await started.promise;
  assert.equal(entries.size,1);await trimMedia(0);assert.equal(entries.size,0);
  release.resolve();await loading;
  if(failure){assert.deepEqual(h.created,[]);assert.equal(m.root.children.find(n=>n.tagName==='small').textContent,'controlled cache read failed');}
  else{
   assert.equal(h.created.length,1);const rendered=m.root.children.find(n=>n.tagName===(kind==='image'?'img':'audio'));
   assert.ok(rendered);assert.equal(rendered.src,h.created[0]);assert.equal(rendered.isConnected,true);
   assert.equal(m.root.children.some(n=>n.tagName==='small'),false);
  }
  assert.equal(h.fetches.length,2,'cache recovery must not refetch metadata or bytes');
  m.root.remove();h.notify();assert.deepEqual(h.revoked,h.created);assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{release.resolve();m.reply.resolve();await loading;await h.close();}
});


// HTML internal pause steps fire pause before rejecting pending play promises.
// Actual production listeners; modeled playback events/promises, no media decoder.
for(const presentation of ['phonos_button','transport'])test('audio play settlement: '+presentation+' keeps a paused resource for explicit resume',{timeout:1500},async()=>{
 const h=harness(),current=h.audio('pause-resume.ogg',presentation),play=current.holdPlay();let loading;
 try{
  loading=current.load();await current.started;current.reply.resolve();await play.started.promise;
  const [url]=h.created;assert.ok(url);assert.equal(current.element.src,url);
  current.element.pause();assert.equal(current.root.dataset.mediaState,'paused');
  play.reply.reject(new DOMException('Playback interrupted by pause','AbortError'));await loading;
  assert.equal(current.root.dataset.mediaState,'paused','intentional pause must not become unavailable');
  assert.equal(current.root.children.at(-1).textContent,'');assert.equal(current.element.src,url);assert.deepEqual(h.revoked,[]);
  if(presentation==='transport'){
   assert.equal(current.root.children[1].hidden,true);assert.equal(current.element.getAttribute('aria-hidden'),undefined);
   await current.element.play(); // Native transport resumes the same loaded element.
  }else{assert.equal(current.root.children[0].getAttribute('aria-pressed'),'false');await current.load();}
  assert.equal(current.root.dataset.mediaState,'playing');assert.equal(current.element.plays,2);assert.equal(h.fetches.length,2);assert.deepEqual(h.created,[url]);
  current.root.remove();h.notify();assert.deepEqual(h.revoked,[url]);
 }finally{play.reply.resolve();current.reply.resolve();await loading;await h.close();}
});

for(const presentation of ['phonos_button','transport'])for(const [name,paused] of [['AbortError',false],['NotAllowedError',true],['NotSupportedError',true]])test('audio play settlement: '+presentation+' preserves '+name+' after pause='+paused,{timeout:1500},async()=>{
 const h=harness(),current=h.audio('play-error.ogg',presentation),play=current.holdPlay();let loading;
 try{
  loading=current.load();await current.started;current.reply.resolve();await play.started.promise;
  if(paused)current.element.pause();play.reply.reject(new DOMException('Controlled playback failure',name));await loading;
  assert.equal(current.root.dataset.mediaState,'error');assert.equal(current.root.children.at(-1).textContent,'Audio unavailable. Activate to retry.');
  assert.equal(current.element.src,undefined);assert.deepEqual(h.revoked,h.created);assert.equal(h.created.length,1);
  if(presentation==='transport'){assert.equal(current.root.children[1].hidden,false);assert.equal(current.root.children[1].textContent,'Retry audio');}
  else assert.equal(current.root.children[0].getAttribute('aria-busy'),'false');
 }finally{play.reply.resolve();current.reply.resolve();await loading;await h.close();}
});


for(const presentation of ['phonos_button','transport'])test('audio play settlement: '+presentation+' does not carry pause into the next attempt',{timeout:1500},async()=>{
 const h=harness(),file='fresh-play.ogg',current=h.audio(file,presentation),first=current.holdPlay();let loading,next,second;
 try{
  loading=current.load();await current.started;current.reply.resolve();await first.started.promise;
  current.element.pause();first.reply.reject(new DOMException('Paused first attempt','AbortError'));await loading;
  assert.equal(current.root.dataset.mediaState,'paused');
  if(presentation==='transport'){
   current.element.dispatchEvent(new Event('error'));assert.equal(current.root.dataset.mediaState,'error');
   assert.equal(current.root.children[1].hidden,false);next=h.transport(file);
  }
  second=current.holdPlay();loading=current.load();
  if(next){await next.started.promise;next.reply.resolve();}await second.started.promise;
  second.reply.reject(new DOMException('Unexplained fresh abort','AbortError'));await loading;
  assert.equal(current.root.dataset.mediaState,'error','a prior pause does not authorize a later abort');
  assert.equal(current.element.src,undefined);assert.deepEqual(h.revoked,h.created);
  assert.equal(h.created.length,presentation==='transport'?2:1);assert.equal(h.fetches.length,presentation==='transport'?4:2);
 }finally{first.reply.resolve();second?.reply.resolve();current.reply.resolve();next?.reply.resolve();await loading;await h.close();}
});

for(const presentation of ['phonos_button','transport'])test('audio play settlement: '+presentation+' retirement owns cleanup before late rejection',{timeout:1500},async()=>{
 const h=harness(),current=h.audio('retired-play.ogg',presentation),play=current.holdPlay();let loading;
 try{
  loading=current.load();await current.started;current.reply.resolve();await play.started.promise;
  current.element.pause();const status=current.root.children.at(-1).textContent;
  current.root.remove();h.notify();assert.equal(current.element.src,undefined);assert.deepEqual(h.revoked,h.created);
  play.reply.reject(new DOMException('Retired interrupted play','AbortError'));await loading;
  assert.equal(current.root.children.at(-1).textContent,status);assert.equal(current.root.dataset.mediaState,'paused');
  await current.load();assert.equal(current.element.plays,1);assert.equal(h.created.length,1);assert.deepEqual(h.revoked,h.created);
  assert.equal(h.observers.filter(o=>o.active).length,0);
 }finally{play.reply.resolve();current.reply.resolve();await loading;await h.close();}
});

for(const presentation of ['phonos_button','transport'])test('audio play settlement: '+presentation+' pause without a resource cannot hide acquisition abort',{timeout:1500},async()=>{
 const h=harness(),file='acquisition-abort.ogg',metadata=h.holdMetadata(file),current=h.audio(file,presentation);let loading;
 try{
  loading=current.load();await metadata.started.promise;current.element.pause();
  metadata.reply.reject(new DOMException('Controlled acquisition abort','AbortError'));await loading;
  assert.equal(current.root.dataset.mediaState,'error');assert.equal(current.root.children.at(-1).textContent,'Audio unavailable. Activate to retry.');
  assert.equal(current.element.plays,undefined);assert.deepEqual(h.created,[]);assert.deepEqual(h.revoked,[]);assert.equal(h.fetches.length,1);
 }finally{metadata.reply.resolve();current.reply.resolve();await loading;await h.close();}
});


// Original Writer24 Odia operands already retained for audio-transport.browser.test.
// These cases use their real reader/declaration, but NOT original recordings or a browser.
for(const spec of [
 {ordinal:686,title:'ଅଂଶ',file:'Or-ଅଂଶ.oga',block:0,bytes:6233,offset:35,length:6198,
  member:'5b3bb900f1fffc38003077b30a707ea1121657df5f39593270a1c6166b5d0e9e',payload:'ed510863431ab7d40bdf1fba6b1b65265fc1bda5515a5e5554cad903d5d06d76'},
 {ordinal:3667,title:"'କ' 'ବ' 'ଚ' କରି ପଢ଼ିବା",file:'Pronunciation of Odia word "\'କ\' \'ବ\' \'ଚ\' କରି ପଢ଼ିବା".ogg',block:2,bytes:2021,offset:72,length:1949,
  member:'fa5327f158ffb72ba90b48b8233f693600c6351ed571726d6d425fc68b450057',payload:'a15177bebc74f6a63517d0945c5f2c7c575ba05c5fa22dd729b7fa493ea54b72'},
])test('audio original reader: Odia '+spec.ordinal+' retains indexed identity and paused transport',{timeout:1500},async t=>{
 const hash=data=>createHash('sha256').update(data).digest('hex');
 const raw=readFileSync(new URL('./testdata/or-audio/'+spec.ordinal+'.wikblb',import.meta.url));
 assert.equal(raw.length,spec.bytes);assert.equal(hash(raw),spec.member);
 const {RawSource,buildIndex}=await import('./blob.js');
 const {collections,search,exact,readEntry,validatePublicationName}=await import('./library.js');
 const source=new RawSource(new Blob([raw])),index=await buildIndex(source);
 const name='orwiktionary-20261001-1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6.wikblb';
 validatePublicationName(name,index.metadata);assert.deepEqual(index.metadata,{kind:'language',language_code:'',language:'Unclassified'});
 assert.equal(index.rows.length,1);const [row]=index.rows;assert.deepEqual([row.title,row.offset,row.length],[spec.title,spec.offset,spec.length]);
 const member={id:'original-odia-'+spec.ordinal,name,...index},views=collections([member]);
 const expected={dictionary:member.id,context:member.id,raw_key:spec.title,title:spec.title,language:'Unclassified',kind:'language',source_edition:'orwiktionary'};
 assert.deepEqual(search(views,spec.title,1),[expected]);const hit=exact(views,{context:member.id,title:spec.title});assert.deepEqual(hit,expected);
 const loads=[];const entry=await readEntry([member],hit,async(owner,record)=>{
  assert.equal(owner,member);assert.equal(record,row);const data=await source.read(record.offset,record.length);assert.equal(hash(data),spec.payload);loads.push([record.offset,record.length,hash(data)]);return data;
 });
 assert.equal(loads.length,1);assert.equal(entry.source_title,spec.title);assert.equal(entry.title,spec.title);assert.equal(entry.source_edition,'orwiktionary');
 assert.equal(entry.navigation_context,member.id);assert.equal(entry.redirect,undefined);
 const cells=entry.sections[0].blocks[spec.block].table.rows[0].cells,span=cells[1].spans[0];
 assert.equal(cells[1].spans.length,1);assert.deepEqual([span.target,span.text],['File:'+spec.file,spec.file]);
 assert.deepEqual([span.audio_control.presentation??'transport',span.audio_control.width,span.audio_control.height??null],['transport',{unit:'px',value:175},null]);
 assert.deepEqual(cells[0].spans.map(s=>s.text),['ଧ୍ୱନି']);
 assert.deepEqual(cells[2].spans.map(s=>[s.text,s.target]),[['(',''],['file','Image:'+spec.file],[')','']]);
 assert.deepEqual(entry.media.filter(m=>m.file===spec.file),[{file:spec.file,kind:'audio',caption:spec.file}]);
 const before=JSON.stringify(entry),h=harness(),current=h.audio(spec.file,'transport',span,entry.source_edition),play=current.holdPlay();let loading;
 try{
  assert.equal(current.element.style.width,'175px');assert.equal(current.element.getAttribute('aria-label'),spec.file);
  loading=current.load();await current.started;current.reply.resolve();await play.started.promise;
  assert.equal(new URL(h.fetches[0]).searchParams.get('titles'),span.target);const [url]=h.created;assert.ok(url);
  current.element.pause();play.reply.reject(new DOMException('Paused original transport','AbortError'));await loading;
  assert.equal(current.root.dataset.mediaState,'paused');assert.equal(current.element.src,url);assert.equal(current.root.children[1].hidden,true);assert.deepEqual(h.revoked,[]);
  await current.element.play();assert.equal(current.root.dataset.mediaState,'playing');assert.equal(h.fetches.length,2);assert.equal(current.element.plays,2);assert.equal(loads.length,1);
  assert.equal(JSON.stringify(entry),before);current.root.remove();h.notify();assert.deepEqual(h.revoked,[url]);
  t.diagnostic(JSON.stringify({member_sha256:spec.member,hit,loads,audio_target:span.target,width:current.element.style.width,
   scope:'Original raw reader + untouched transport declaration + controlled playback pause/resume. Test-local identity; no installed collection, recording, physical rendering/focus/AT or whole-Odia acceptance.'}));
 }finally{play.reply.resolve();current.reply.resolve();await loading;await h.close();}
});

test('loaded catalog images use the same nonblank name as the disclosure',async()=>{
 const h=harness();
 try{
  for(const [file,caption,name] of [['Flag.svg',' \t\u00a0 ','Flag.svg'],['Other.svg','  authored  ','  authored  ']]){
   const m=h.media(file,'image',true,false,0,caption);
   const loading=m.load();m.reply.resolve();await loading;
   assert.equal(m.root.children.find(n=>n.tagName==='img')?.alt,name);
   assert.equal(m.root.children[0].children[0].textContent,name);
  }
 }finally{await h.close();}
});
