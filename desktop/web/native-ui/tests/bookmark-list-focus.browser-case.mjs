// While a write for French is pending, the reader can move to the other
// Canton in Saved. A refused write must not retire the other row's focus.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {serveActions,indexURL} from './direct-reader.browser-fixture.mjs';
import {cases,members} from './zhuang-homographs.browser-fixture.mjs';

export async function compareBookmarkListFocus(browser,stock,native) {
 const evidence={};
 for(const width of [390,900]) for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
  const ctx=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,colorScheme:'light',locale:'en-US',reducedMotion:'reduce',serviceWorkers:'block'});
  const reads=[],checks=[],errors=[];let rejectNext=false,release;
  try {
   await ctx.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
   const page=await ctx.newPage();page.setDefaultTimeout(6000);page.on('pageerror',e=>errors.push(e.message));
   await serveActions(page,members,reads,{beforeSave:async()=>{
    if(!rejectNext)return;
    rejectNext=false;
    const blocked=new Promise(resolve=>{release=resolve;});
    await page.evaluate(()=>{window.pendingBookmark=true;});await blocked;
    throw Error('Bookmark storage unavailable.');
   }});
   await page.goto(url.href);
   const nav=name=>page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name,exact:true});
   const item=(record,action='Open')=>page.getByRole('button',{name:action+' Canton',exact:true}).and(page.locator('[aria-description^="'+record.language+' · za.wiktionary.org"]'));
   const flag=page.locator('#entry').getByRole('button',{name:'Bookmark',exact:true});
   const open=async r=>{
    await nav('Search').press('Enter');
    await page.getByRole('searchbox',{name:'Find a word'}).fill('Canton');
    await item(r).press('Enter');
    await page.locator('#entry h1[lang="'+r.code+'"]').first().waitFor({state:'attached'});
    if(role==='native') await page.waitForFunction(()=>document.querySelector('#entry').dataset.nativeArticle==='unsupported');
   };
   const [fr,en]=cases;
   const commitFlag=async()=>{await flag.press('Enter');await page.waitForFunction(()=>document.querySelector('#entry .article-bookmark')?.getAttribute('aria-pressed')==='true');};
   await open(en);await commitFlag();
   for(const alreadySaved of [false,true]){
    await open(fr);
    if(alreadySaved)await commitFlag();
    rejectNext=true;await flag.press('Enter');await page.waitForFunction(()=>window.pendingBookmark);
    await nav('Saved').press('Enter');
    const target=item(en,alreadySaved?'Remove':'Open');
    await target.focus();await target.press('Tab');await page.keyboard.press('Shift+Tab');
    assert.ok(await target.evaluate(e=>e===document.activeElement));
    assert.equal(await item(fr).count(),alreadySaved?0:1);
    release();await page.locator('#status').filter({hasText:'Bookmark storage unavailable.'}).waitFor();
    assert.equal(await item(fr).count(),alreadySaved?1:0);
    assert.ok(await target.evaluate(e=>e===document.activeElement),'lost surviving '+en.language+' '+(alreadySaved?'Remove':'Open')+' at '+role+'/'+width);
    await page.evaluate(()=>{window.pendingBookmark=false;});
    await page.evaluate(()=>document.fonts.ready.then(()=>{}));
    const list=page.locator('.word-list'),rect=await list.boundingBox();
    checks.push({rect,description:await target.getAttribute('aria-description'),sha:createHash('sha256').update(await list.screenshot({animations:'disabled'})).digest('hex')});
   }
   assert.deepEqual(reads.map(r=>r[0]),[en.code,fr.code,fr.code]);
   assert.deepEqual(errors,[]);evidence[width+'/'+role]=checks;
   if(role==='native')assert.deepEqual(checks,evidence[width+'/stock']);
  }finally{release?.();await ctx.close();}
 }
 return evidence;
}

if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
 assert.equal(process.argv.length,4,'usage: node bookmark-list-focus.browser-case.mjs STOCK_URL NATIVE_URL');
 const {chromium}=await import('playwright');
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
 try{console.log(JSON.stringify(await compareBookmarkListFocus(browser,...process.argv.slice(2))));}finally{await browser.close();}
}
