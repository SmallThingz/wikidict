// Exercise async paging in both served shells with the product Worker actions.
// Only two direct members participate; no dictionary import or persisted state.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import * as api from '../../library.js';

import {directMembers,serveActions,indexURL} from './direct-reader.browser-fixture.mjs';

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
      await serveActions(page,members,reads,{holdSecondPage:true});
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
  await compareResetFocus(browser,stock,native);
  return reference;
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url) {
  assert.equal(process.argv.length,4,'usage: node paged-results.browser-case.mjs STOCK_INDEX_URL NATIVE_INDEX_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try {console.log(await comparePagedResults(browser,...process.argv.slice(2)));}
  finally {await browser.close();}
}

// The old row, the dock and Load more have different focus owners. A catalog
// revision while the next reply is pending must not mix or renumber selections.
export async function compareResetFocus(browser,stock,native){
  const members=await directMembers();
  const smaller=members.reduce((a,b)=>a.rows.length<b.rows.length?a:b),removed=members.find(m=>m!==smaller);
  const before=api.searchPage(api.collections(members),'').hits,after=api.searchPage(api.collections([smaller]),'');
  assert.ok(after.total>0 && after.total<80);
  const stale=before.findIndex(h=>h.dictionary===removed.id);assert.ok(stale>=0);
  const evidence={};
  for(const width of [390,900])for(const [mode,root] of [['stock',indexURL(stock)],['native',indexURL(native)]]){
    const ctx=await browser.newContext({viewport:{width,height:760},locale:'en-US',serviceWorkers:'block',reducedMotion:'reduce'});
    try{
      await ctx.route('**/*',r=>new URL(r.request().url()).origin===root.origin?r.continue():r.abort());
      for(const focus of ['stale','dock','more']){
        const page=await ctx.newPage(),reads=[],errors=[];
        page.on('pageerror',e=>errors.push(e.message));
        await serveActions(page,members,reads,{holdSecondPage:true,removeBeforeSecondPage:removed.id});
        await page.goto(root.href);
        const rows=page.locator('#matches .word'),more=page.getByRole('button',{name:'Load more search results',exact:true});
        const dock=page.getByRole('button',{name:'Search',exact:true});
        await more.press('Enter');
        await page.waitForFunction(()=>typeof window.releaseSearchPage==='function');
        if(focus==='stale')await rows.nth(stale).focus();
        else if(focus==='dock')await dock.focus();
        await page.evaluate(()=>window.releaseSearchPage());
        await page.getByText('Dictionary collection changed.',{exact:true}).waitFor();
        assert.deepEqual(await rows.evaluateAll(els=>els.map(el=>el.getAttribute('aria-label'))),after.hits.map(h=>'Open '+h.title));
        const expected=focus==='stale'?page.locator('#query'):focus==='dock'?dock:rows.first();
        assert.ok(await expected.evaluate(el=>el===document.activeElement),width+'/'+mode+'/'+focus);
        assert.equal(await more.count(),0);assert.deepEqual(errors,[]);assert.deepEqual(reads,[]);
        evidence[width+'/'+mode+'/'+focus]=focus==='stale'?'query':focus==='dock'?'dock':'first';
        await page.close();
      }
    }finally{await ctx.close();}
  }
  return evidence;
}
