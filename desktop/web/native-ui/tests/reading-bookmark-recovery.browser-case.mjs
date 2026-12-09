// Reopen a real Reader selection while its earlier bookmark transaction is in flight.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
import {openPublicationIndex} from '../../check-edition-publication.mjs';
import {indexURL,serveActions} from './direct-reader.browser-fixture.mjs';

export async function compareBookmarkRecovery(browser,stock,native) {
  const root=fileURLToPath(new URL('../../../tests/fixtures/bew-pisany/',import.meta.url));
  const spec=JSON.parse(await readFile(resolve(root,'../bew-pisany-contract01.json')));
  const name=spec.member_relative, id='betawi-polish', size=spec.member.bytes;
  const {source,index}=await openPublicationIndex(root,name,{size,sha256:spec.member.sha256});
  const book={...index,id,name:'bewwiktionary-20261001-'+name,file:{id,size,source}};
  const [row]=index.rows;assert.equal(row.title,'pisany');
  const result={};
  for(const width of [390,900]) for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const context=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,colorScheme:'light',reducedMotion:'reduce',locale:'en-US',serviceWorkers:'block'});
    let release;
    try {
      await context.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
      const page=await context.newPage(),reads=[],attempts=[],errors=[];
      page.setDefaultTimeout(10000);page.on('pageerror',e=>errors.push(e.message));
      let hold=false;
      await serveActions(page,[book],reads,{beforeSave:async state=>{
        attempts.push(state.saved.some(x=>x.title===row.title));
        if(!hold)return;
        hold=false;
        const blocked=new Promise(ok=>{release=ok;});
        await page.evaluate(()=>{window.bookmarkWriteStarted=true;});await blocked;
        throw Error('Test storage did not save this bookmark.');
      }});
      await page.goto(url.href);
      const entry=page.getByRole('article',{name:'Dictionary entry'});
      const search=page.getByRole('button',{name:'Search',exact:true});
      const open=page.getByRole('button',{name:'Open pisany',exact:true});
      const button=entry.getByRole('button',{name:'Bookmark',exact:true});
      await open.press('Enter');await button.waitFor();
      if(role==='native')await page.waitForFunction(()=>['native','unsupported','error'].includes(document.querySelector('#entry').dataset.nativeArticle));
      const article=await entry.getAttribute('data-native-article'),sections=await entry.locator('details').count();
      assert.ok(role!=='stock' || sections>0);
      const outcomes=[];
      for(const wasSaved of [false,true]){
        if(wasSaved){
          await button.press('Enter');
          await page.waitForFunction(()=>document.querySelector('#entry [aria-label=Bookmark]')?.getAttribute('aria-pressed')==='true');
        }
        await page.evaluate(()=>{window.bookmarkWriteStarted=false;});hold=true;
        const attemptCount=attempts.length;
        await button.press('Enter');await page.waitForFunction(()=>window.bookmarkWriteStarted);
        await search.press('Enter');await open.press('Enter');
        await button.waitFor();await button.focus();
        assert.equal(await button.getAttribute('aria-pressed'),String(!wasSaved));
        const before=reads.length;
        release();release=null;
        await page.waitForFunction(()=>document.getElementById('status').textContent==='Test storage did not save this bookmark.');
        assert.equal(await button.getAttribute('aria-pressed'),String(wasSaved),'Reopened bookmark must reflect the failed save');
        assert.equal(await button.textContent(),wasSaved?'◆':'◇');
        assert.ok(await button.evaluate(el=>el===document.activeElement));
        assert.equal(reads.length,before,'settling the old write must not remount the article');
        assert.equal(attempts.length,attemptCount+1,'recovery must not retry the failed write');
        await page.evaluate(()=>document.fonts.ready.then(()=>{}));
        assert.ok(await button.evaluate(el=>el.matches(':focus-visible')));
        const rect=await entry.locator('.word-actions').boundingBox();
        // Include the focus outline, not just the inside of the button.
        const x=Math.floor(rect.x)-4,y=Math.floor(rect.y)-4;
        const clip={x,y,width:Math.ceil(rect.x+rect.width)+4-x,height:Math.ceil(rect.y+rect.height)+4-y};
        const png=await page.screenshot({clip,animations:'disabled'});
        outcomes.push({wasSaved,pressed:await button.getAttribute('aria-pressed'),rect,sha256:createHash('sha256').update(png).digest('hex')});
      }
      assert.deepEqual(reads,Array.from({length:3},()=>[id,row.offset,row.length]));
      assert.deepEqual(errors,[]);
      if(role==='native') assert.deepEqual(outcomes,result[width+'/stock'].outcomes,width+'px focused bookmark toolbar after recovery');
      result[width+'/'+role]={article,disclosureCount:sections,reason:await entry.getByRole('status').allTextContents(),outcomes,reads:reads.length};
    } finally { release?.();await context.close(); }
  }
  return result;
}

if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
  assert.equal(process.argv.length,4,'usage: node reading-bookmark-recovery.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try{console.log(JSON.stringify(await compareBookmarkRecovery(browser,...process.argv.slice(2))));}
  finally{await browser.close();}
}
