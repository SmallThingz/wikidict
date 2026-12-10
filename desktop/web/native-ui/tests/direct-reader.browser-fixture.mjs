// Isolated Worker transport over the supplied members and real product actions.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {fileURLToPath} from 'node:url';
import vm from 'node:vm';
import {cherokeePins} from '../../cherokee-fixtures.mjs';
import {openPublicationIndex} from '../../check-edition-publication.mjs';
import * as api from '../../library.js';

export async function directMembers() {
  const root=fileURLToPath(new URL('../../testdata/chr-redirect/',import.meta.url)), members=[];
  for (const [id,stem,size,sha256] of cherokeePins) {
    if (id==='aliases') continue;
    const file=stem+'.wikblb.xz',{index,source}=await openPublicationIndex(root,file,{size,sha256});
    members.push({...index,id,name:'chrwiktionary-20261001-'+file,file:{id,size,source}});
  }
  return members;
}

export async function serveActions(page,members,reads,{holdSecondPage=false,beforeSave,onAction,removeBeforeSecondPage}={}) {
  const worker=await readFile(new URL('../../import-worker.js',import.meta.url),'utf8');
  const start=worker.indexOf('const loaded=new Map();');
  assert.ok(start>=0 && worker.lastIndexOf('const loaded=new Map();')===start);
  let state={settings:{historyLimit:0}},snapshot=members;
  const action=vm.runInNewContext(worker.slice(start)+'\naction',{self:{},...api,
    async dbcall(store,mode,use) {
      if (store==='state') return use({get:()=>state,put:async value=>{await beforeSave?.(value);state=value;}});
      assert.equal(store,'dictionaries');
      if(removeBeforeSecondPage!==undefined && mode==='readwrite'){
        // An isolated catalog snapshot: neither the original file nor IndexedDB is writable here.
        return use({delete:id=>{assert.equal(id,removeBeforeSecondPage);snapshot=snapshot.filter(m=>m.id!==id);}});
      }
      assert.equal(mode,'readonly');
      return use({getAll:()=>snapshot,get:id=>snapshot.find(m=>m.id===id)});
    },
    openSource:async({id,source})=>({read(offset,length){
      reads.push([id,offset,length]);return source.read(offset,length);
    }}),
  });
  await page.exposeFunction('pagedAction',async({type,args})=>{
    if(removeBeforeSecondPage!==undefined && type==='search' && args.cursor?.offset===80){
      await action('remove',{id:removeBeforeSecondPage});
      removeBeforeSecondPage=undefined;
    }
    onAction?.(type,args);
    return action(type,args);
  });
  await page.addInitScript(hold=>{window.Worker=class {
    async postMessage(message) {
      let value,error;
      try {
        value=await window.pagedAction(message);
        if (hold && message.type==='search' && message.args.cursor?.offset===80)
          await new Promise(resolve=>{window.releaseSearchPage=resolve;});
      } catch(e) { error=e.message; }
      this.onmessage({data:{id:message.id,value,error}});
    }
  };},holdSecondPage);
}

export function indexURL(url) {
  const root=new URL(url);
  assert.ok(['http:','https:'].includes(root.protocol) && ['localhost','127.0.0.1','[::1]'].includes(root.hostname) &&
    root.pathname.endsWith('/index.html') && !root.search && !root.hash && !root.username && !root.password);
  return root;
}
