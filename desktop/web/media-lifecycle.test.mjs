import assert from 'node:assert/strict';
import test from 'node:test';
import {readFileSync} from 'node:fs';
import {mediaView,loadInlineImage} from './media.js';

// Callback/ownership controls only: no browser, network, media decoding or cache.
// The one-byte bodies are modeled transport operands, not dictionary/media fixtures.
const canonical=JSON.parse(readFileSync(new URL('./testdata/media-source/sd-imageinfo.json',import.meta.url),'utf8'));
function harness() {
 const observers=[],fetches=[],created=[],revoked=[],gates=new Map();
 class Element {
  constructor(tag){this.tagName=tag;this.children=[];this.events=new Map();this.textContent='';this.open=false;this.pauses=0;this.style={display:'inline',cssText:''};this.dataset={};this.attributes={};}
  get isConnected(){return this===body||!!this.parent?.isConnected;}
  append(...nodes){for(const n of nodes){n.remove();n.parent=this;this.children.push(n);}}
  remove(){if(this.parent)this.parent.children.splice(this.parent.children.indexOf(this),1);this.parent=null;}
  addEventListener(name,fn,options={}){const callbacks=this.events.get(name)??[];const invoke=options.once?(...args)=>{this.events.set(name,this.events.get(name).filter(f=>f!==invoke));return fn(...args);}:fn;callbacks.push(invoke);this.events.set(name,callbacks);}
  dispatchEvent(event){for(const fn of [...(this.events.get(event.type)??[])])fn(event);return !event.defaultPrevented;}
  setAttribute(name,value){this.attributes[name]=String(value);}
  insertAdjacentElement(where,node){assert.equal(where,'afterend');assert.ok(this.parent);node.remove();node.parent=this.parent;this.parent.children.splice(this.parent.children.indexOf(this)+1,0,node);}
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
 function inline({attach=true,allowed=true}={}){
  const gate=gates.get('antenna.jpg')??transport('antenna.jpg'),el=new Element('img');
  const geometry=[];el.addEventListener('wikidict-image-geometry',event=>geometry.push(event.detail));
  const image={file:'antenna.jpg',width_px:15,alt:'Literal inline alternative',tooltip:'Original tooltip'};
  loadInlineImage(el,image,{allowImages:allowed,mediaCacheMb:0},'sdwiktionary');
  if(attach)body.append(el);
  return {el,geometry,started:gate.started.promise,reply:gate.reply,status:()=>body.children.filter(n=>n.className==='compiled-image-status')};
 }
 return {media,inline,transport,fetches,created,revoked,observers,remount:root=>body.append(root),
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
