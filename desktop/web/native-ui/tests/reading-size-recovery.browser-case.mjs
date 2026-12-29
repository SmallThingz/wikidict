// Recover a mounted article after its containing pane had no drawable width.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
import {openPublicationIndex} from '../../check-edition-publication.mjs';
import {indexURL,serveActions} from './direct-reader.browser-fixture.mjs';

export async function compareReadingSizeRecovery(browser,stock,native) {
  const name='ilmo-cunug.wikblb',id='somali-unclassified';
  const {source,index}=await openPublicationIndex(fileURLToPath(new URL('.',import.meta.url)),name,
    {size:435,sha256:'85ad430424d88ddebe65b4abe4a0fea3340e12f0beb5f8e102fe7dd091259be2'});
  const book={...index,id,name:'sowiktionary-20261001-1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6.wikblb',file:{id,source,size:435}};
  const expected=['ilmo','cunug'].map(title=>{const row=index.rows.find(r=>r.title===title);return [id,row.offset,row.length];});
  const result={};
  for (const width of [390,900]) for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const ctx=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,colorScheme:'light',
      reducedMotion:'reduce',locale:'en-US',serviceWorkers:'block'});
    try {
      await ctx.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
      const reads=[],lookups=[],errors=[],page=await ctx.newPage();
      page.setDefaultTimeout(5000);page.on('pageerror',e=>errors.push(e.message));
      await serveActions(page,[book],reads,{onAction(type,args){if(type==='exact')lookups.push(args.title);}});
      await page.goto(url.href);await page.getByRole('button',{name:'Open ilmo',exact:true}).press('Enter');
      const entry=page.getByRole('article',{name:'Dictionary entry'}),actions=entry.locator('.word-actions');
      const link=entry.getByRole(role==='stock'?'link':'button',{name:'cunug',exact:true,includeHidden:true});
      for (const d of await link.locator('xpath=ancestor::details').all())
        if (!await d.evaluate(el=>el.open)) await d.locator(':scope > summary').press('Enter');
      await link.waitFor();await page.evaluate(()=>document.fonts.ready.then(()=>{}));
      // Compare the same focused control: the stock link survives reflow,
      // whereas freeing the native page correctly returns focus to the entry.
      const bookmark=actions.getByRole('button',{name:'Bookmark',exact:true});
      const toolbar=async()=>{
        await bookmark.focus();assert.ok(await bookmark.evaluate(el=>el.matches(':focus-visible') && document.activeElement===el));
        return {rect:await actions.boundingBox(),pixels:createHash('sha256').update(await actions.screenshot({animations:'disabled'})).digest('hex')};
      };
      const before=await toolbar();
      const collapseAndRestore=async()=>{
        await link.focus();
        const original=await entry.evaluate(el=>{const width=el.style.width;el.style.width='0px';return width;});
        if(role==='native'){
          await page.locator('#entry[data-native-article=error]').waitFor({state:'attached'});
          assert.match(await entry.getByRole('status',{includeHidden:true}).textContent(),/visible, nonempty page area/);
          assert.ok(await entry.evaluate(el=>el===document.activeElement));
        }else await page.evaluate(()=>new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r))));
        await entry.evaluate((el,w)=>{el.style.width=w;},original);
        if(role==='native'){
          await page.locator('#entry[data-native-article=native]').waitFor();
          assert.ok(await entry.evaluate(el=>el===document.activeElement));
        }
        await link.waitFor();assert.deepEqual(reads,expected.slice(0,1),'resize must not read again');
      };
      await collapseAndRestore();
      assert.deepEqual(lookups,[]);await page.evaluate(()=>window.scrollTo(0,0));
      const restored=await toolbar();assert.deepEqual(restored,before,'restored toolbar moved or changed');
      if(role==='native'){
        // A restored short tail is not the beginning. Keep the actual page,
        // including its keyboard link, on a second collapse and recovery.
        await page.setViewportSize({width,height:176});
        await entry.getByText('Rows 1–2 of 3.',{exact:true}).waitFor();
        await entry.getByRole('button',{name:'Next page',exact:true}).press('Enter');
        await entry.getByText('Rows 3–3 of 3.',{exact:true}).waitFor();
        await collapseAndRestore();
        assert.equal(await entry.getByRole('status').textContent(),'Rows 3–3 of 3.');
      }
      await link.press('Enter');
      await entry.getByRole('heading',{level:1,name:'cunug',exact:true}).first().waitFor({state:'attached'});
      if(role==='native'){
        await page.locator('#entry[data-native-article=unsupported]').waitFor();
        assert.match(await entry.getByRole('status').textContent(),/Unsupported decoded entry: Destination/);
      }
      assert.deepEqual(reads,expected);assert.deepEqual(lookups,['cunug']);assert.deepEqual(errors,[]);
      result[width+'/'+role]={restored,target:await entry.getAttribute('data-native-article')||'stock',reads};
      if(role==='native')assert.deepEqual(restored,result[width+'/stock'].restored,width+'px stock/native reading toolbar');
    } finally {await ctx.close();}
  }
  return result;
}
if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
  assert.equal(process.argv.length,4,'usage: node reading-size-recovery.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try{console.log(JSON.stringify(await compareReadingSizeRecovery(browser,...process.argv.slice(2))));}
  finally{await browser.close();}
}
