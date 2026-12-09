// The presence of a headword in another language does not fill this selected record.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {directMembers,indexURL,serveActions} from './direct-reader.browser-fixture.mjs';

const empty=['abstinence','book','fogo','gato','libro','pedra','poker','water'];
const cases=[...empty.map(title=>[title,'unclassified',true]),['book','english',false],['C','unclassified',false]];
export async function compareEmptySelections(browser,stock,native) {
  const members=await directMembers(),seen=new Map();
  for(const width of [390,900])for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]){
    const ctx=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,locale:'en-US',serviceWorkers:'block'});
    try{
      const reads=[],errors=[];
      await ctx.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
      const page=await ctx.newPage();page.setDefaultTimeout(7000);page.on('pageerror',e=>errors.push(e.message));
      await serveActions(page,members,reads);await page.goto(url.href);
      const field=page.getByRole('searchbox',{name:'Find a word'}),entry=page.getByRole('article',{name:'Dictionary entry'});
      for(const [title,id,blank] of cases){
        const member=members.find(b=>b.id===id),row=member.rows.find(r=>r.title===title);
        await field.fill(title);
        const description=member.metadata.language+' · chr.wiktionary.org';
        const hit=page.getByRole('button',{name:'Open '+title,exact:true}).and(page.locator('[aria-description='+JSON.stringify(description)+']'));
        const before=reads.length;await hit.press('Enter');
        await entry.getByRole('heading',{level:1,name:title,exact:true}).first().waitFor({state:'attached'});
        if(role==='native')await page.waitForFunction(()=>{
          const state=document.querySelector('#entry').dataset.nativeArticle;return state && state!=='pending';
        });
        assert.deepEqual(reads.slice(before),[[id,row.offset,row.length]]);
        const notice=entry.getByText('No visible entry content in this dictionary selection.',{exact:true});
        assert.equal(await notice.count(),Number(blank),id+': '+title);
        if(blank){
          await page.evaluate(()=>document.fonts.ready.then(()=>{}));
          const box=await notice.boundingBox();assert.ok(box?.width>0 && box.height>0);
          const sample={box,pixels:createHash('sha256').update(await notice.screenshot({animations:'disabled'})).digest('hex')};
          const key=width+'/'+title;
          if(role==='stock')seen.set(key,sample);else assert.deepEqual(sample,seen.get(key),key);
        }
        if(await entry.getAttribute('data-native-article')==='unsupported'){
          // The app-owned explanation is not a native projection or a replacement for the rejection.
          assert.match(await entry.getByRole('status').innerText(),/Native article unsupported/);
          await entry.getByRole('button',{name:'Find a word',exact:true}).press('Enter');
        }else await page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name:'Search',exact:true}).press('Enter');
        await field.waitFor();assert.ok(await field.evaluate(f=>f===document.activeElement));
      }
      assert.deepEqual(errors,[]);
    } finally {await ctx.close();}
  }
  return {emptyNoticeMatches:seen.size,selectionsPerRoute:2*cases.length};
}
if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
  assert.equal(process.argv.length,4,'usage: node reading-empty-selection.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try{console.log(await compareEmptySelections(browser,...process.argv.slice(2)));}finally{await browser.close();}
}
