import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const app=fs.readFileSync(new URL('./app.js',import.meta.url),'utf8');
function slice(start,end){
  const a=app.indexOf(start),b=app.indexOf(end,a+start.length);
  assert.ok(a>=0&&a===app.lastIndexOf(start)&&b>a);return app.slice(a,b);
}
const source=slice('const $=','const defaults=')+
  slice('const node=','// Only obsolete')+
  slice('function title(','let searchMount')+
  slice('let libraryReads=','function allowedCatalogueURL(')+
  slice('function libraryDetails(','async function nativeDictionaries')+
  slice('function stockDictionaries()','// Shared fetch');
const turn=()=>new Promise(resolve=>setImmediate(resolve));
const record=(id='old')=>({id,name:id+'.wikblb',language:'English',kind:'language',count:2,bytes:263});
const listed=action=>action==='remove'?[]:[record(),record('new')];
function observe(promise){
  const result={pending:true};
  result.done=Promise.resolve(promise).then(value=>{result.pending=false;result.value=value;},error=>{result.pending=false;result.error=error;});
  return result;
}
// Actual app transport, refresh, import completion and installed Remove callback.
// Route turns, tree ports and reply delivery are controlled; no file is imported.
function fixture(){
  class Element {
    constructor(tag){this.tag=tag;this.children=[];this.attrs=new Map();}
    append(...nodes){this.children.push(...nodes);}
    setAttribute(name,value){this.attrs.set(name,value);}
  }
  const panel=new Element('main'),entry=new Element('article'),navigated=[],statuses=[],posts=[],queued=[];
  let instance,waiting,pickerClicks=0;
  let file;
  class Picker {
    files=[]; connected=true; inputValue='';
    click(){pickerClicks++;}
    cloneNode(deep){assert.equal(deep,false);return new Picker();}
    replaceWith(next){assert.equal(file,this);this.connected=false;file=next;}
    get value(){return this.inputValue;}
    set value(value){this.inputValue=value;if(value==='')this.files=[];}
  }
  file=new Picker();
  const status={textContent:'',classList:{toggle(name,error){assert.equal(name,'error');statuses.push([status.textContent,error]);}}};
  const document={createElement:tag=>new Element(tag),getElementById:id=>({panel,entry,status,file})[id]};
  class Worker {
    constructor(url,options){assert.equal(url,'./import-worker.js');assert.equal(options.type,'module');instance=this;}
    postMessage(message){const copy=structuredClone(message);posts.push(copy);if(waiting){const resolve=waiting;waiting=undefined;resolve(copy);}else queued.push(copy);}
  }
  const context=vm.createContext({document,Worker,page:'dictionaries',renderVersion:10,libraries:[record()],
    sourceLabel:()=>'',catalogueControls(){},navigate(next){navigated.push(next);context.page=next;context.renderVersion++;}});
  vm.runInContext(source,context,{timeout:1000});
  const api=vm.runInContext('({importFile,stockDictionaries,refresh})',context,{timeout:1000});
  api.stockDictionaries();
  const descendants=node=>node.children.flatMap(child=>typeof child==='object'?[child,...descendants(child)]:[]);
  const removals=descendants(panel).filter(node=>node.attrs.get('aria-label')==='Remove English');
  assert.equal(removals.length,1);
  const imports=descendants(panel).filter(node=>node.attrs.get('aria-label')==='Import dictionary');
  assert.equal(imports.length,1);
  return {context,posts,navigated,statuses,
    get picker(){return file;},
    remount(){panel.children=[];api.stockDictionaries();},
    choose:()=>imports[0].onclick(),get pickerClicks(){return pickerClicks;},
    start(action){return observe(action==='remove'?removals[0].onclick():api.importFile({name:'modeled-only.wikblb'}));},
    next(){if(queued.length)return Promise.resolve(queued.shift());assert.equal(waiting,undefined);return new Promise(resolve=>{waiting=resolve;});},
    reply(request,reply){instance.onmessage({data:{id:request.id,...structuredClone(reply)}});},
    go(page){context.page=page;context.renderVersion++;status.textContent='new owner feedback';},
    get feedback(){return status.textContent;}
  };
}
async function mutation(f,action){
  const task=f.start(action),request=await f.next();assert.equal(request.type,action);
  if(action==='remove')assert.deepEqual(request.args,{id:'old'});
  else assert.deepEqual(request.args,{file:{name:'modeled-only.wikblb'}});
  return {task,request};
}
async function accept(f,action,request){
  f.reply(request,{value:action==='remove'?true:'new'});
  const list=await f.next();assert.equal(list.type,'list');assert.deepEqual(list.args,{});return list;
}

for(const action of ['import','remove']){
  test(action+' refreshes and revisits Dictionaries while its original route remains current',{timeout:1000},async()=>{
    const f=fixture(),{task,request}=await mutation(f,action),list=await accept(f,action,request);
    f.reply(list,{value:listed(action)});await task.done;
    assert.equal(task.error,undefined);assert.deepEqual(f.context.libraries,listed(action));
    assert.deepEqual(f.navigated,['dictionaries']);assert.deepEqual(f.posts.map(p=>p.type),[action,'list']);
  });
  test(action+' completion refreshes shared data without reclaiming a later Search route',{timeout:1000},async()=>{
    const f=fixture(),{task,request}=await mutation(f,action);f.go('search');
    const version=f.context.renderVersion,list=await accept(f,action,request);
    f.reply(list,{value:listed(action)});await task.done;
    assert.equal(task.error,undefined);assert.deepEqual(f.context.libraries,listed(action));
    assert.deepEqual(f.navigated,[]);assert.equal(f.context.page,'search');assert.equal(f.context.renderVersion,version);
    assert.equal(f.feedback,'new owner feedback');assert.deepEqual(f.posts.map(p=>p.type),[action,'list']);
  });
  test(action+' list completion cannot repaint a different visit with the same route name',{timeout:1000},async()=>{
    const f=fixture(),{task,request}=await mutation(f,action),list=await accept(f,action,request);
    f.go('search');f.go('dictionaries');const version=f.context.renderVersion;
    f.reply(list,{value:listed(action)});await task.done;
    assert.equal(task.error,undefined);assert.deepEqual(f.context.libraries,listed(action));
    assert.deepEqual(f.navigated,[]);assert.equal(f.context.renderVersion,version);assert.equal(f.feedback,'new owner feedback');
  });
  test(action+' failure does not refresh, navigate or retry the mutation',{timeout:1000},async()=>{
    const f=fixture(),{task,request}=await mutation(f,action);
    f.reply(request,{error:'controlled mutation refusal'});await task.done;
    assert.deepEqual(f.context.libraries,[record()]);assert.deepEqual(f.navigated,[]);assert.equal(f.posts.length,1);
    if(action==='remove')assert.deepEqual(f.statuses,[['controlled mutation refusal',true]]);
    else assert.equal(task.error.message,'controlled mutation refusal'); // Caller owns import error presentation.
  });
}

test('a retired installed Remove callback cannot submit into a new Dictionaries visit',{timeout:1000},async()=>{
  const f=fixture();f.go('search');f.go('dictionaries');
  const task=f.start('remove');await turn();
  assert.equal(f.posts.length,0);assert.equal(task.pending,false);assert.equal(task.error,undefined);
  assert.deepEqual(f.navigated,[]);assert.equal(f.feedback,'new owner feedback');
});


test('a current installed Import callback opens the chooser synchronously without submitting a mutation',async()=>{
  const f=fixture(),task=f.choose();
  assert.equal(f.pickerClicks,1);assert.equal(f.posts.length,0);await task;
});

test('a retired installed Import callback cannot open the newer visit chooser',async()=>{
  const f=fixture();f.go('search');f.go('dictionaries');
  const task=f.choose();assert.equal(f.pickerClicks,0);await task;
  assert.equal(f.posts.length,0);assert.equal(f.feedback,'new owner feedback');
});

async function selected(f,picker,chosen={name:'modeled-only.wikblb'}){
  picker.value='selected file';picker.files=[chosen];
  picker.onchange({currentTarget:picker});
  const request=await f.next();assert.equal(request.type,'import');assert.deepEqual(request.args,{file:chosen});
  assert.equal(picker.value,'');assert.deepEqual(picker.files,[]);
  const list=await accept(f,'import',request);f.reply(list,{value:listed('import')});await turn();
  return request;
}

test('current installed file-change handler imports its own file once and clears the picker',{timeout:1000},async()=>{
  const f=fixture(),picker=f.picker;
  f.choose();assert.equal(f.picker,picker);assert.equal(f.pickerClicks,1);
  await selected(f,picker);
  assert.deepEqual(f.posts.map(p=>p.type),['import','list']);assert.deepEqual(f.navigated,['dictionaries']);
});

test('empty file choice has no mutation or status effect',async()=>{
  const f=fixture(),picker=f.picker;picker.files=[];
  picker.onchange({currentTarget:picker});await turn();
  assert.equal(f.posts.length,0);assert.equal(f.statuses.length,0);assert.equal(picker.value,'');
});

test('file-change handler refuses a different input even in the current route',async()=>{
  const f=fixture(),picker=f.picker;picker.value='unconsumed';picker.files=[{name:'not-an-event-owner'}];
  picker.onchange({currentTarget:{}});await turn();
  assert.equal(f.posts.length,0);assert.equal(f.statuses.length,0);assert.equal(picker.value,'unconsumed');
});

test('a chooser completing after navigation cannot start an import on Search',async()=>{
  const f=fixture(),picker=f.picker,change=picker.onchange;f.choose();f.go('search');
  picker.value='retired';picker.files=[{name:'retired-only'}];change({currentTarget:picker});await turn();
  assert.equal(f.posts.length,0);assert.deepEqual(f.navigated,[]);assert.equal(f.feedback,'new owner feedback');
});

test('a new Dictionaries visit owns a distinct picker; retained old callback cannot borrow its file',{timeout:1000},async()=>{
  const f=fixture(),old=f.picker,change=old.onchange;f.go('search');f.go('dictionaries');f.remount();
  const current=f.picker;assert.notEqual(current,old);assert.equal(old.connected,false);assert.equal(old.onchange,null);
  old.value='retired';old.files=[{name:'old-choice'}];current.value='fresh';current.files=[{name:'new-choice'}];
  change({currentTarget:old});await turn();
  assert.equal(f.posts.length,0);assert.equal(current.value,'fresh');assert.equal(f.feedback,'new owner feedback');
  await selected(f,current,{name:'new-choice'});
  assert.deepEqual(f.posts.map(p=>p.type),['import','list']);
});
