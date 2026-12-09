// Same-edition homographs, not three copies of one search hit. These are
// retained Writer article payloads, not a full archive or an IndexedDB import.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {serveActions,indexURL} from './direct-reader.browser-fixture.mjs';
import {publicationMemberStem} from '../../library.js';
const sha=b=>createHash('sha256').update(b).digest('hex');
const raw=await readFile(new URL('../../testdata/za-heading-destinations.json',import.meta.url));
assert.equal(sha(raw),'f004bb380e3c5a6eba70ff45e2ff610bd2bdf51b332ba96d17c14504e8e9e943');
const fixture=JSON.parse(raw);
const cases=fixture.records.filter(r=>r.title==='Canton');
assert.deepEqual(cases.map(r=>r.code),['fr','en','nl']);
const members=cases.map(({code:id,title,language,sha256,payload_b64})=>{
 const b=Buffer.from(payload_b64,'base64');assert.equal(sha(b),sha256);
 const metadata={language,kind:'language',language_code:id};
 return {id,name:'zawiktionary-20261001-'+publicationMemberStem(metadata)+'.wikblb',metadata,
  rows:[{title,offset:0,length:b.length}],file:{size:b.length,id,source:{read(offset,len){assert.equal(offset,0);assert.equal(len,b.length);return b;}}}};
});
export async function compareSameTitleOwners(browser,stock,native){
 const results={};
 for(const width of [390,900])for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]){
  const ctx=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,colorScheme:'light',reducedMotion:'reduce',locale:'en-US',serviceWorkers:'block'});
  const rec={states:[],reads:[],actions:[],panels:[]};results[width+'/'+role]=rec;
  try{
   await ctx.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
   const page=await ctx.newPage(),errors=[];page.on('pageerror',e=>errors.push(e.message));page.setDefaultTimeout(5000);
   const lookups=[];
   await serveActions(page,members,rec.reads,{onAction(type,args){if(type==='exact')lookups.push(args);}});
   await page.goto(url.href);
   const nav=name=>page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name,exact:true});
   const article=page.locator('#entry'),flag=article.getByRole('button',{name:'Bookmark',exact:true});
   const item=(r,action='Open')=>page.getByRole('button',{name:action+' Canton',exact:true}).and(page.locator('[aria-description^="'+r.language+' · za.wiktionary.org"]'));
   const check=async({code,language},saved)=>{
    await article.locator('h1[lang="'+code+'"]').first().waitFor({state:'attached'});assert.equal(await article.locator('.entry-language').textContent(),language);
    await flag.waitFor();assert.equal(await flag.getAttribute('aria-pressed'),String(saved));
    if(role==='native')await page.waitForFunction(()=>['native','unsupported','error'].includes(document.querySelector('#entry').dataset.nativeArticle));
    const state=await article.getAttribute('data-native-article')||'stock';assert.notEqual(state,'error');
    rec.states.push([code,state,await article.getByRole('status').allTextContents()]);return state;
   };
   for(const r of cases){
    await nav('Search').press('Enter');await page.locator('#query').fill('Canton');await item(r).press('Enter');const articleState=await check(r,false);
    if(articleState!=='unsupported'){
     const link=article.getByRole('link',{name:'Gvangjcouh',exact:true,includeHidden:true});assert.equal(await link.count(),1);
     for(const d of await link.locator('xpath=ancestor::details').all())if(!await d.evaluate(n=>n.open))await d.locator(':scope > summary').press('Enter');
     const n=lookups.length;await link.press('Enter');
     await page.waitForFunction(()=>document.getElementById('status').textContent==='Word is not installed in this dictionary.');
     assert.ok(await link.evaluate(e=>e===document.activeElement));
     assert.equal(lookups.length,n+1);const {title,context,fragment}=lookups[n];
     assert.deepEqual([title,context,fragment],['Gvangjcouh',r.code,undefined]);rec.actions.push([context,title]);
    }
    await flag.press('Enter');await page.waitForFunction(()=>document.querySelector('#entry [aria-label=Bookmark]')?.getAttribute('aria-pressed')==='true');
   }
   async function panel(r,expected){
    await nav('Saved').press('Enter');await item(r).focus();assert.equal(await page.getByRole('button',{name:'Open Canton',exact:true}).count(),expected);
    await page.evaluate(()=>document.fonts.ready.then(()=>{}));
    const el=page.locator('.word-list'),rect=await el.boundingBox();rec.panels.push({rect,sha256:sha(await el.screenshot({animations:'disabled'})),labels:await el.getByRole('button',{name:'Open Canton',exact:true}).evaluateAll(es=>es.map(e=>e.getAttribute('aria-description')))});
   }
   for(const r of cases.toReversed()){
    await panel(r,3);await item(r).press('Enter');await check(r,true);
   }
   const r=cases[1];await panel(r,3);await item(r,'Remove').press('Enter');
   await page.waitForFunction(()=>document.querySelectorAll('.word-row').length===2);
   assert.equal(await item(r).count(),0);
   const focus=await page.evaluate(()=>[document.activeElement?.getAttribute('aria-label'),document.activeElement?.getAttribute('aria-description')]);
   assert.equal(focus[0],'Remove Canton');rec.focus=focus;
   for(const x of [cases[0],cases[2]]){
    await panel(x,2);await item(x).press('Enter');await check(x,true);
   }
   assert.deepEqual(rec.reads.map(row=>row[0]),[...cases,...cases.toReversed(),cases[0],cases[2]].map(r=>r.code));
   assert.deepEqual(errors,[]);
  }finally{await ctx.close();}
 }
 for(const width of [390,900]){
  const stock=results[width+'/stock'],native=results[width+'/native'];
  assert.deepEqual(native.panels,stock.panels,width+'px Saved list pixels, geometry and accessible descriptions');
  assert.deepEqual(native.focus,stock.focus,width+'px removal keyboard focus');
 }
 return results;
}

if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
 assert.equal(process.argv.length,4,'usage: node reading-same-title-owners.browser-case.mjs STOCK_URL NATIVE_URL');
 const {chromium}=await import('playwright');
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
 try{console.log(JSON.stringify(await compareSameTitleOwners(browser,...process.argv.slice(2))));}finally{await browser.close();}
}
