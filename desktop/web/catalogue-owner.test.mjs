import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const app=fs.readFileSync(new URL('./app.js',import.meta.url),'utf8');
function slice(start,end){
  const a=app.indexOf(start),b=app.indexOf(end,a+start.length);
  assert.ok(a>=0&&a===app.lastIndexOf(start)&&b>a);return app.slice(a,b);
}
const source=slice('const $=','const defaults=')+slice('const node=','// Only obsolete')+
  slice('let libraryReads=','async function importFile(')+
  slice('function allowedCatalogueURL(','async function nativeDictionaries(){')+
  slice('// Shared fetch','function nativeCatalogue(')+slice('function catalogueControls(){','let game=');
const A='https://catalogue.example/a.list',B='https://catalogue.example/b.list';
const asset=n=>'https://catalogue.example/'+n+'.wikblb';
const hash='ab'.repeat(32),row=n=>asset(n)+'\tSame label\t3\t'+hash;
const turn=()=>new Promise(resolve=>setImmediate(resolve));
const bounded=(name,fn)=>test(name,{timeout:1000},fn);
function deferred(){const d=Promise.withResolvers();return d;}
function channel(){
  const pending=[],seen=[];let waiter;
  return {seen,push(value){seen.push(value);if(waiter){const resolve=waiter;waiter=undefined;resolve(value);}else pending.push(value);},
    next(){if(pending.length)return Promise.resolve(pending.shift());assert.equal(waiter,undefined);return new Promise(resolve=>{waiter=resolve;});}};
}
// Production transport, catalogue read/download policy and installed controls;
// in-memory tree, fetch and Worker ports only. No URL or dictionary is opened.
function fixture(sources=[A]){
  class Element {
    children=[];attrs=new Map();textContent='';value='';
    constructor(tag){this.tag=tag;}
    setAttribute(k,v){this.attrs.set(k,v);}
    append(...nodes){this.children.push(...nodes);}
    replaceChildren(...nodes){this.children=nodes;}
    descendants(){return this.children.flatMap(n=>[n,...n.descendants()]);}
  }
  const panel=new Element('main'),entry=new Element('article'),statuses=[],navigated=[],saves=[];
  const requests=channel(),fetches=channel();let worker;
  const status={textContent:'',classList:{toggle(_,error){statuses.push([status.textContent,error]);}}};
  const document={createElement:tag=>new Element(tag),getElementById:id=>({panel,entry,status})[id]};
  class Worker {
    constructor(){worker=this;}
    postMessage(request){requests.push(request);}
  }
  const context=vm.createContext({document,Worker,URL,File,Blob,page:'dictionaries',renderVersion:1,
    state:{sources:sources.slice()},libraries:[],
    fetch(url,options){const response=deferred();fetches.push({url,options,...response});return response.promise;},
    save(){saves.push([...context.state.sources]);},
    navigate(page){navigated.push(page);context.page=page;context.renderVersion++;}});
  vm.runInContext(source,context,{timeout:1000});
  const mount=vm.runInContext('catalogueControls',context,{timeout:1000});mount();
  const controls=label=>panel.descendants().filter(n=>n.attrs.get('aria-label')===label);
  const control=label=>{const found=controls(label);assert.equal(found.length,1,label);return found[0];};
  return {context,panel,statuses,navigated,saves,requests,fetches,control,
    offers:()=>controls('Download Same label'),click:label=>control(label).onclick(),
    reply(request,reply){worker.onmessage({data:{id:request.id,...reply}});},
    go(page){context.page=page;context.renderVersion++;panel.replaceChildren();status.textContent='new owner feedback';},
    remount(){mount();},get feedback(){return status.textContent;},
    texts:()=>panel.descendants().map(n=>n.textContent).filter(Boolean),
  };
}
const listResponse=text=>({ok:true,text:async()=>text});
const assetResponse=blob=>({ok:true,headers:{get:()=> '3'},blob:async()=>blob??new Blob(['abc'])});
async function listed(f){
  const done=f.click('Refresh lists');
  for(const [i,url] of f.context.state.sources.entries()){
    const request=await f.fetches.next();assert.equal(request.url,url);request.resolve(listResponse(row(i)));
  }
  await done;return f.offers();
}
async function accepted(f,request){
  assert.equal(request.type,'import');assert.equal(request.args.file.name,'0.wikblb');assert.equal(request.args.sha256,hash);
  assert.equal(await request.args.file.text(),'abc');
  f.reply(request,{value:'modeled-owner'});
  const read=await f.requests.next();assert.equal(read.type,'list');
  f.reply(read,{value:[{id:'modeled-owner'}]});
}

bounded('current refresh preserves same-label source order and exact chosen URL/checksum',async()=>{
  const f=fixture([A,B]),offers=await listed(f);assert.equal(offers.length,2);
  const done=offers[1].onclick(),request=await f.fetches.next();assert.equal(request.url,asset(1));
  request.resolve(assetResponse());
  const imported=await f.requests.next();assert.equal(imported.type,'import');
  assert.equal(imported.args.file.name,'1.wikblb');assert.equal(imported.args.sha256,hash);
  f.reply(imported,{value:'second-owner'});const read=await f.requests.next();assert.equal(read.type,'list');
  f.reply(read,{value:[{id:'second-owner'}]});await done;
  assert.deepEqual(f.navigated,['dictionaries']);assert.deepEqual(f.fetches.seen.map(r=>r.url),[A,B,asset(1)]);
});

bounded('current source error is retained while the next source still provides its offer',async()=>{
  const f=fixture([A,B]),done=f.click('Refresh lists');
  (await f.fetches.next()).resolve({ok:false,status:503});
  const next=await f.fetches.next();assert.equal(next.url,B);next.resolve(listResponse(row(1)));await done;
  assert.equal(f.offers().length,1);assert.ok(f.texts().includes('Catalogue unavailable (503)'));
});

for(const error of [false,true])bounded('retired catalogue '+(error?'failure':'success')+' cannot continue into another source or paint',async()=>{
  const f=fixture([A,B]),done=f.click('Refresh lists'),request=await f.fetches.next();
  const old=f.panel.children.at(-1),before=old.children.slice();f.go('search');f.go('dictionaries');f.remount();
  if(error)request.reject(Error('old source error'));else request.resolve(listResponse(row(0)));
  await turn();
  assert.deepEqual(f.fetches.seen.map(r=>r.url),[A]);
  assert.deepEqual(old.children,before);assert.equal(f.feedback,'new owner feedback');await done;
});

bounded('new refresh retires earlier same-visit offers and delayed source results',async()=>{
  const f=fixture(),first=f.click('Refresh lists'),old=await f.fetches.next();
  const second=f.click('Refresh lists'),current=await f.fetches.next();current.resolve(listResponse(row(1)));await second;
  const offer=f.offers()[0];old.resolve(listResponse(row(0)));await first;
  assert.equal(f.offers()[0],offer);assert.equal(f.offers().length,1);
});

for(const label of ['Add list','Remove source','Refresh lists'])bounded('retired '+label+' cannot change the new visit',async()=>{
  const f=fixture(),button=f.control(label);f.control('Catalogue URL').value=B;
  f.go('search');f.go('dictionaries');f.remount();const done=button.onclick();await turn();
  assert.equal(f.fetches.seen.length,0);assert.deepEqual([...f.context.state.sources],[A]);
  assert.equal(f.saves.length,0);assert.deepEqual(f.navigated,[]);await done;
});

bounded('a retained Download button is retired by a newer list refresh',async()=>{
  const f=fixture(),[old]=await listed(f);await listed(f);
  const before=f.fetches.seen.length,done=old.onclick();await turn();
  assert.equal(f.fetches.seen.length,before);assert.equal(f.requests.seen.length,0);await done;
});

for(const stage of ['headers','body','network-error','body-error'])bounded('download retired at '+stage+' cannot import or overwrite Search feedback',async()=>{
  const f=fixture(),[offer]=await listed(f),done=offer.onclick(),request=await f.fetches.next(),body=deferred();
  if(stage.startsWith('body')){request.resolve({...assetResponse(),blob:()=>body.promise});await turn();}
  f.go('search');
  if(stage==='headers')request.resolve(assetResponse());
  else if(stage==='network-error')request.reject(Error('offline'));
  else if(stage==='body')body.resolve(new Blob(['abc']));
  else body.reject(Error('old body failure'));
  await turn();
  assert.equal(f.requests.seen.length,0);assert.equal(f.feedback,'new owner feedback');
  assert.equal(f.panel.children.length,0);await done;
});

bounded('current failed download exposes the original browser fallback without importing',async()=>{
  const f=fixture(),[offer]=await listed(f),done=offer.onclick();(await f.fetches.next()).reject(Error('offline'));await done;
  assert.equal(f.feedback,'Download unavailable here. Use the browser download, then import the file.');
  const link=f.panel.descendants().find(n=>n.tag==='a'&&n.textContent==='Download Same label in browser');
  assert.equal(link.href,asset(0));assert.equal(link.rel,'noopener noreferrer');assert.equal(f.requests.seen.length,0);
});

bounded('current size mismatch rejects before import',async()=>{
  const f=fixture(),[offer]=await listed(f),done=offer.onclick();
  (await f.fetches.next()).resolve({...assetResponse(),headers:{get:()=> '4'}});await done;
  assert.deepEqual(f.statuses.at(-1),['Size mismatch',true]);assert.equal(f.requests.seen.length,0);
});

for(const move of ['search','same-name-visit'])bounded('accepted import still refreshes but cannot reclaim '+move,async()=>{
  const f=fixture(),[offer]=await listed(f),done=offer.onclick();(await f.fetches.next()).resolve(assetResponse());
  const request=await f.requests.next();f.go('search');if(move==='same-name-visit'){f.go('dictionaries');f.remount();}
  const version=f.context.renderVersion;await accepted(f,request);await done;
  assert.deepEqual(f.context.libraries,[{id:'modeled-owner'}]);assert.deepEqual(f.requests.seen.map(r=>r.type),['import','list']);
  assert.deepEqual(f.navigated,[]);assert.equal(f.context.renderVersion,version);assert.equal(f.feedback,'new owner feedback');
});

bounded('accepted import failure remains visible and is not retried after navigation',async()=>{
  const f=fixture(),[offer]=await listed(f),done=offer.onclick();(await f.fetches.next()).resolve(assetResponse());
  const request=await f.requests.next();f.go('search');f.reply(request,{error:'confirmed import refusal'});await done;
  assert.deepEqual(f.statuses.at(-1),['confirmed import refusal',true]);
  assert.deepEqual(f.requests.seen.map(r=>r.type),['import']);assert.deepEqual(f.navigated,[]);
});

bounded('current source edits retain canonical URLs, order and ordinary persistence/navigation',async()=>{
  const add=fixture();add.control('Catalogue URL').value='https://CATALOGUE.example:443/b.list';
  await add.click('Add list');assert.deepEqual([...add.context.state.sources],[A,B]);
  assert.deepEqual(add.saves,[[A,B]]);assert.deepEqual(add.navigated,['dictionaries']);
  const remove=fixture([A,B]);
  await remove.panel.descendants().find(n=>n.attrs.get('aria-label')==='Remove source').onclick();
  assert.deepEqual([...remove.context.state.sources],[B]);assert.deepEqual(remove.saves,[[B]]);
  assert.deepEqual(remove.navigated,['dictionaries']);assert.equal(remove.fetches.seen.length,0);
});

bounded('current invalid source preserves the source list and reports its original error',async()=>{
  const f=fixture();f.control('Catalogue URL').value='http://catalogue.example/insecure';await f.click('Add list');
  assert.deepEqual([...f.context.state.sources],[A]);assert.equal(f.saves.length,0);assert.deepEqual(f.navigated,[]);
  assert.deepEqual(f.statuses.at(-1),['Use an HTTPS URL',true]);
});

bounded('current body failure is reported without worker submission',async()=>{
  const f=fixture(),[offer]=await listed(f),done=offer.onclick();
  (await f.fetches.next()).resolve({...assetResponse(),blob:async()=>{throw Error('current body failure');}});await done;
  assert.deepEqual(f.statuses.at(-1),['current body failure',true]);assert.equal(f.requests.seen.length,0);
});
