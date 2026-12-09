// Requires a packaged native Reader with the three-argument direct lexical binding.
// Isolated Worker storage, genuine member bytes, application, and WASM renderer.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {directMembers,indexURL,serveActions} from './direct-reader.browser-fixture.mjs';

const label='ᏗᏲᎯᏍᏗ';
const digest=async locator=>createHash('sha256').update(await locator.screenshot({animations:'disabled'})).digest('hex');
export async function compareDirectLexical(browser,stock,native) {
  const books=await directMembers(), english=books.find(book=>book.id==='english'), result={};
  const extent=title=>{const row=english.rows.find(row=>row.title===title);return [english.id,row.offset,row.length];};
  for(const width of [390,900])for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const ctx=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,colorScheme:'light',
      locale:'en-US',serviceWorkers:'block',reducedMotion:'reduce'});
    try {
      await ctx.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
      const page=await ctx.newPage(), reads=[],lookups=[],errors=[];
      page.on('pageerror',e=>errors.push(e.message));page.setDefaultTimeout(6500);
      await serveActions(page,books,reads,{onAction(type,args){if(type==='exact')lookups.push(args.title);}});
      await page.goto(url.href);
      const entry=page.getByRole('article',{name:'Dictionary entry'});
      const open=async()=>{
        await page.getByRole('button',{name:'Open abandon',exact:true}).press('Enter');
        if(role==='native')await page.locator('#entry[data-native-article=native]').waitFor();
        const title=entry.getByRole('heading',{name:'abandon',exact:true});
        await title.waitFor();
        assert.deepEqual(await title.evaluate(h=>[h.lang,h.dir]),['en','auto']);
      };
      await page.getByRole('searchbox',{name:'Find a word'}).fill('abandon');await open();
      await page.evaluate(()=>document.fonts.ready.then(()=>{}));
      const details=entry.locator('details').filter({has:page.getByRole('link',{name:label,exact:true,includeHidden:true})});
      assert.equal(await details.count(),2);
      const sections=[];
      for(const d of await details.all()) {
        const summary=d.locator('summary'), link=d.getByRole('link',{name:label,exact:true});
        assert.ok(await d.evaluate(el=>el.open));sections.push(await digest(d));
        for(const [key,visible] of [['Enter',false],['Space',true]]) {
          await summary.press(key);
          assert.equal(await link.isVisible(),visible);
          assert.ok(await summary.evaluate(el=>el===document.activeElement));
        }
      }
      await entry.focus();const article=await digest(entry);
      // A saved row carries its clue. It must select the same physical record
      // and retain both distinct link occurrences just like a Search result.
      await entry.getByRole('button',{name:'Bookmark',exact:true}).press('Enter');
      await page.waitForFunction(()=>document.querySelector('.article-bookmark')?.getAttribute('aria-pressed')==='true');
      await page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name:'Saved',exact:true}).press('Enter');
      await open();
      const first=details.first().getByRole('link',{name:label,exact:true});
      await first.press('Enter');
      await page.waitForFunction(()=>document.getElementById('status').textContent==='Word is not installed in this dictionary.');
      assert.ok(await first.evaluate(el=>el===document.activeElement));
      // Only direct language records are installed. Returning from the
      // second same-label link must restore that occurrence, not the first.
      await details.first().locator('summary').press('Space');
      assert.equal(await details.first().evaluate(el=>el.open),false);
      const second=details.last().getByRole('link',{name:label,exact:true});
      await second.press('Enter');
      await entry.getByRole('heading',{name:'abuse',exact:true}).first().waitFor({state:'attached'});
      if(role==='native')await page.locator('#entry[data-native-article=unsupported]').waitFor();
      await entry.getByRole('button',{name:'Back',exact:true}).press('Enter');
      await entry.getByRole('heading',{name:'abandon',exact:true}).first().waitFor({state:'attached'});
      const returned=details.last().getByRole('link',{name:label,exact:true});
      await page.waitForFunction(a=>a===document.activeElement,await returned.elementHandle(),{timeout:4500}).catch(error=>{
        throw Error(width+'px '+role+' Back did not restore the actual activated link',{cause:error});
      });
      assert.deepEqual(await details.evaluateAll(ds=>ds.map(d=>d.open)),[false,true]);
      assert.deepEqual(lookups,[label,'abuse']);
      assert.deepEqual(reads,[extent('abandon'),extent('abandon'),extent('abuse'),extent('abandon')]);
      assert.deepEqual(errors,[]);
      result[width+'/'+role]={article,sections,returned:await digest(entry)};
      if(role==='native')assert.deepEqual(result[width+'/native'],result[width+'/stock'],width+'px direct article pixels');
      if(role==='native'&&width===900){
        // A trusted pointer can activate a link without moving DOM focus.
        // Compare the activated occurrence, not screenshots from different
        // pointer/keyboard states.
        await details.first().locator('summary').focus();
        await second.evaluate(a=>{
          a.addEventListener('mousedown',e=>e.preventDefault(),{once:true});
          a.addEventListener('click',()=>{window.focusAtActivation=document.activeElement.tagName;},{once:true});
        });
        await second.click();
        assert.equal(await page.evaluate(()=>window.focusAtActivation),'SUMMARY');
        await page.locator('#entry[data-native-article=unsupported]').waitFor();
        await entry.getByRole('button',{name:'Back',exact:true}).press('Enter');
        await page.locator('#entry[data-native-article=native]').waitFor();
        assert.ok(await returned.evaluate(a=>a===document.activeElement));
        assert.deepEqual(await details.evaluateAll(ds=>ds.map(d=>d.open)),[false,true]);
        // A user choosing another control during the second Back keeps that
        // focus. It does not invalidate the direct document's section state.
        for(const focus of ['.article-bookmark','details > summary','details .body a']){
          await returned.press('Enter');
          await page.locator('#entry[data-native-article=unsupported]').waitFor();
          await entry.evaluate((el,selector)=>{
            const obs=new MutationObserver(()=>{
              const target=el.dataset.nativeArticle==='native'&&el.querySelector(selector);
              if(target){obs.disconnect();target.focus({preventScroll:true});}
            });
            obs.observe(el,{childList:true,subtree:true,attributes:true,attributeFilter:['data-native-article']});
          },focus);
          await entry.getByRole('button',{name:'Back',exact:true}).press('Enter');
          await page.locator('#entry[data-native-article=native]').waitFor();
          assert.ok(await entry.locator(focus).first().evaluate(b=>b===document.activeElement));
          assert.deepEqual(await details.evaluateAll(ds=>ds.map(d=>d.open)),[focus==='details .body a',true]);
        }
        assert.deepEqual(reads.slice(4),Array.from({length:4},()=>[extent('abuse'),extent('abandon')]).flat());
        assert.deepEqual(errors,[]);
      }
    } finally {await ctx.close();}
  }
  return result;
}
if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url) {
  assert.equal(process.argv.length,4,'usage: node direct-lexical.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try {console.log(JSON.stringify(await compareDirectLexical(browser,...process.argv.slice(2))));}
  finally {await browser.close();}
}
