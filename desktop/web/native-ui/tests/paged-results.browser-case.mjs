// Exercise async paging in both served shells with the product Worker actions.
// Only two direct members participate; no dictionary import or persisted state.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
import vm from 'node:vm';
import {cherokeePins} from '../../cherokee-fixtures.mjs';
import {openPublicationIndex} from '../../check-edition-publication.mjs';
import * as api from '../../library.js';

async function directMembers() {
  const root=fileURLToPath(new URL('../../testdata/chr-redirect/',import.meta.url)), members=[];
  for (const [id,stem,size,sha256] of cherokeePins) {
    if (id==='aliases') continue;
    const file=stem+'.wikblb.xz',{index,source}=await openPublicationIndex(root,file,{size,sha256});
    members.push({...index,id,name:'chrwiktionary-20261001-'+file,file:{id,size,source}});
  }
  return members;
}

async function serveActions(page,members,reads) {
  const worker=await readFile(new URL('../../import-worker.js',import.meta.url),'utf8');
  const start=worker.indexOf('const loaded=new Map();');
  assert.ok(start>=0 && worker.lastIndexOf('const loaded=new Map();')===start);
  let state={settings:{historyLimit:0}};
  const action=vm.runInNewContext(worker.slice(start)+'\naction',{self:{},...api,
    async dbcall(store,mode,use) {
      if (store==='state') return use({get:()=>state,put:value=>{state=value;}});
      assert.equal(store,'dictionaries');assert.equal(mode,'readonly');
      return use({getAll:()=>members,get:id=>members.find(m=>m.id===id)});
    },
    openSource:async({id,source})=>({read(offset,length){
      reads.push([id,offset,length]);return source.read(offset,length);
    }}),
  });
  await page.exposeFunction('pagedAction',({type,args})=>action(type,args));
  await page.addInitScript(()=>{window.Worker=class {
    async postMessage(message) {
      let value,error;
      try {
        value=await window.pagedAction(message);
        if (message.type==='search' && message.args.cursor?.offset===80)
          await new Promise(resolve=>{window.releaseSearchPage=resolve;});
      } catch(e) { error=e.message; }
      this.onmessage({data:{id:message.id,value,error}});
    }
  };});
}

function indexURL(url) {
  const root=new URL(url);
  assert.ok(['http:','https:'].includes(root.protocol) && ['localhost','127.0.0.1','[::1]'].includes(root.hostname) &&
    root.pathname.endsWith('/index.html') && !root.search && !root.hash && !root.username && !root.password);
  return root;
}

export async function comparePagedResults(browser,stock,native) {
  const members=await directMembers(),ordered=api.searchPage(api.collections(members),'',0,500).hits;
  assert.equal(ordered.length,213);assert.equal(ordered[81].title,'humming bird');
  const reference={};
  for (const width of [390,900]) for (const [mode,root] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const ctx=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,reducedMotion:'reduce',
      colorScheme:'light',locale:'en-US',serviceWorkers:'block'});
    try {
      await ctx.route('**/*',r=>new URL(r.request().url()).origin===root.origin?r.continue():r.abort());
      const page=await ctx.newPage(),reads=[],errors=[];
      page.setDefaultTimeout(10000);page.on('pageerror',e=>errors.push(e.message));
      await serveActions(page,members,reads);
      await page.goto(root.href);
      await page.locator(mode==='native'?'#dock[data-native-dock=ready]':'#dock:not([data-native-dock])').waitFor();
      const rows=page.locator('#matches .word'),more=page.getByRole('button',{name:'Load more search results'});
      const editor=await page.getByRole('searchbox',{name:'Find a word',exact:true}).elementHandle();
      async function check(n) {
        await page.locator('#status').getByText(n+' of 213 suggestions',{exact:true}).waitFor();
        assert.deepEqual(await rows.evaluateAll(nodes=>nodes.map(e=>[e.getAttribute('aria-label'),e.querySelector('small')?.textContent])),
          ordered.slice(0,n).map(h=>['Open '+h.title,h.language+' · chr.wiktionary.org']));
        assert.equal(await editor.evaluate(el=>el===document.querySelector('#query')),true);
        assert.deepEqual(reads,[]);
      }
      await check(80);
      await more.press('Enter');
      await page.waitForFunction(()=>typeof window.releaseSearchPage==='function');
      // The user moved off Load more while the next reply was outstanding.
      await rows.nth(78).focus();await page.evaluate(()=>window.releaseSearchPage());await check(160);
      for (const index of [78,160]) {
        if (index===160) {
          await more.press('Enter');await check(213);assert.equal(await more.count(),0);
        }
        const row=rows.nth(index),key=width+'/'+index;
        assert.equal(await row.evaluate(el=>el===document.activeElement),true);
        assert.equal(await row.getAttribute('data-native-ui-action')!==null,mode==='native');
        await page.evaluate(()=>document.fonts.ready.then(()=>undefined));
        const hash=createHash('sha256').update(await row.screenshot({animations:'disabled',caret:'hide'})).digest('hex');
        if (mode==='stock') reference[key]=hash; else assert.equal(hash,reference[key],key);
      }
      const hit=ordered[81],dict=members.find(m=>m.id===hit.dictionary),record=api.findRecord(dict.rows,hit.raw_key);
      await rows.nth(81).press('Enter');
      await page.locator('#entry').getByRole('heading',{level:1,name:hit.title,exact:true}).waitFor();
      assert.deepEqual(reads,[[dict.id,record.offset,record.length]]);assert.deepEqual(errors,[]);
    } finally { await ctx.close(); }
  }
  return reference;
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url) {
  assert.equal(process.argv.length,4,'usage: node paged-results.browser-case.mjs STOCK_INDEX_URL NATIVE_INDEX_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try {console.log(await comparePagedResults(browser,...process.argv.slice(2)));}
  finally {await browser.close();}
}
