import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {decode} from './blob.js';

const edition='tiwiktionary', title='☉', file='Sun symbol (fixed width).svg', target='File:'+file;
const origin='https://ti-reader.test';
const sha=b=>createHash('sha256').update(b).digest('hex');
const originalAction='/wiki/ፋይል:Sun_symbol_(fixed_width).svg';
const action='https://ti.wiktionary.org/wiki/'+encodeURIComponent(target);
const px=value=>({unit:'px',value}), em=value=>({unit:'em',value});
const margin={top:px(0),right:px(0),bottom:em(.5),left:em(.5)};
const narrow={top:{length:px(0)},right:{auto:{}},bottom:{length:px(0)},left:{auto:{}}};

async function baseline(){
 const bytes=await readFile(new URL('./testdata/ti-sun-cell-paint.dpr',import.meta.url));
 assert.equal(sha(bytes),'f2e3ab18a4d6ee52ed43f6433d6b8ffaf792c465e78fcdcb95d89df980324920');
 return decode(bytes,{title});
}

function bodyOperation(entry){
 const s=entry.sections[0], [heading,body]=s.blocks;
 assert.equal(s.title,'ዓለም-ለኻዊ');
 assert.equal(s.level,2);
 assert.equal(s.blocks.length,2);
 assert.equal(heading.kind,'heading');
 return body;
}

function project(entry){
 const result=structuredClone(entry), body=bodyOperation(result);
 assert.equal(body.kind,'paragraph');
 assert.equal(body.spans.length,1);
 const [span]=body.spans;
 assert.deepEqual([span.kind,span.target,span.text],['link',target,title]);
 const paragraph={...body,spans:[{...span,text:'',image:{file,width_px:80,height_px:80,alt:title,tooltip:title}}]};
 result.sections[0].blocks[1]={kind:'container',spans:[],container:{
   style:{width:{auto:{}},float_side:'right',clear:'right',margins:margin,
     screen_max_width:{max_width_px:639,float_side:'none',margins:narrow}},
   blocks:[paragraph]
 }};
 // Metadata the ordinary Worker attaches to the old DPR, not part of the body edit.
 return {...result,kind:'language',language:'ዓለም-ለኻዊ',language_code:'mul'};
}

function retainedImages(entry){
 return entry.sections.flatMap(s=>s.blocks).filter(b=>b.kind==='table').flatMap(b=>b.table.rows)
   .flatMap(r=>r.cells).flatMap(c=>c.spans).filter(s=>s.image).map(s=>[s.target,s.image.file]);
}

export function assertTiSunSourceComparison(result,receipt){
 assert.deepEqual([receipt.edition,receipt.page,receipt.revision,receipt.rawSha256],
   [edition,3311,9248,'736eef189265b60031282eb8c66599c089861ce5b686e07b48f59cc8d829e75b']);
 for(const measured of result.views){
   const source=receipt.views.find(v=>v.width===measured.width);
   assert.ok(source);
   assert.deepEqual([source.outsideTable,source.display,source.float,source.clear,source.textAlign,source.alt,source.tooltip,source.htmlDimensions,
     source.action,source.rasterDecoded],[true,measured.display,measured.float,measured.clear,measured.textAlign,measured.alt,measured.tooltip,
     measured.declared,originalAction,false]);
   const sourceSides=source.margin==='0px'?[0,0,0,0]:source.margin.split(' ').map(parseFloat);
   assert.deepEqual(sourceSides.map(v=>v/parseFloat(source.fontSize)),measured.marginInBodyEm);
 }
}

// Takes the original Reader response or its single Entry, without projecting
// or rewriting any presentation fields. The app's normal provenance envelope
// supplies source_edition if the native JSON has no Worker-added provenance.
export async function acceptTiSunStandalone(browser,nativeJSON){
 const candidate=Array.isArray(nativeJSON.entries)?(assert.equal(nativeJSON.entries.length,1),nativeJSON.entries[0]):nativeJSON;
 const before=JSON.stringify(nativeJSON), original=await baseline();
 assert.equal(candidate.title,title);
 assert.equal(candidate.kind,'language');
 assert.ok(candidate.source_edition==null||candidate.source_edition===edition);
 const runs=spans=>spans.map(s=>[s.kind,s.text,s.trail??'',s.target??'',s.target_fragment??null]);
 assert.deepEqual(runs(candidate.display_title),runs(original.display_title));
 assert.deepEqual(runs(candidate.sections[0].blocks[0].spans),runs(original.sections[0].blocks[0].spans));
 assert.deepEqual(candidate.sections.map(s=>[s.title,s.level]),original.sections.map(s=>[s.title,s.level]));
 assert.deepEqual(candidate.media.map(m=>[m.kind,m.file,m.caption]),original.media.map(m=>[m.kind,m.file,m.caption]));
 const expectedTable=retainedImages(original);
 assert.equal(expectedTable.length,29);
 assert.deepEqual(retainedImages(candidate),expectedTable);
 const operation=bodyOperation(candidate);
 assert.equal(operation.kind,'container');
 const {style,blocks}=operation.container;
 assert.deepEqual([style.float_side,style.clear,style.margins,style.text_align??null],['right','right',margin,null]);
 assert.deepEqual([style.screen_max_width.max_width_px,style.screen_max_width.float_side,style.screen_max_width.margins],
   [639,'none',narrow]);
 assert.equal(blocks.length,1);
 assert.equal(blocks[0].kind,'paragraph');
 assert.equal(blocks[0].spans.length,1);
 const [span]=blocks[0].spans;
 assert.deepEqual([span.kind,span.target,span.target_fragment??null,span.image.file,span.image.width_px,span.image.height_px,
   span.image.alt,span.image.tooltip],['link',target,null,file,80,80,title,title]);

 const context=await browser.newContext({viewport:{width:640,height:760},serviceWorkers:'block',reducedMotion:'reduce'});
 const blocked=[],errors=[],reads=[],views=[],saved=[];
 try{
   await context.route('**/*',async route=>{
     const u=new URL(route.request().url()), name=u.pathname.slice(1);
     if(u.origin!==origin){blocked.push(u.href);return route.abort();}
     if(!/^[\w-]+\.js$/.test(name)&&!['index.html','style.css','reader.ttf'].includes(name))return route.abort();
     const contentType=name.endsWith('.js')?'text/javascript':name.endsWith('.css')?'text/css':name.endsWith('.ttf')?'font/ttf':'text/html';
     return route.fulfill({contentType,body:await readFile(new URL(name,import.meta.url))});
   });
   const page=await context.newPage();page.setDefaultTimeout(6000);
   page.on('pageerror',e=>errors.push(e.message));
   const hit={title,kind:candidate.kind,language:candidate.language,source_edition:edition,dictionary:edition,context:edition};
   await page.exposeFunction('tiReader',({type,args})=>{
     if(type==='state')return {};
     if(type==='saveState'){saved.push(args.history.map(item=>item.title));return true;} // in-memory test port
     if(type==='list')return [{id:edition,name:edition,count:1,bytes:0,source_edition:edition}];
     if(type==='search')return {hits:args.query===title?[hit]:[],hasDictionaries:true};
     assert.equal(type,'read'); assert.deepEqual(args,hit);reads.push(args.title);
     return candidate.source_edition==null?{...candidate,source_edition:edition}:candidate;
   });
   await page.addInitScript(()=>{window.Worker=class{
     async postMessage({id,type,args}){
       try{this.onmessage({data:{id,value:await window.tiReader({type,args})}});}
       catch(error){this.onmessage({data:{id,error:error.message}});}
     }
   };});
   await page.goto(origin+'/index.html');
   await page.getByRole('searchbox',{name:'Find a word'}).fill(title);
   await page.getByRole('button',{name:'Open '+title,exact:true}).press('Enter');
   const article=page.getByRole('article',{name:'Dictionary entry'});
   await article.getByRole('heading',{level:1,name:title,exact:true}).waitFor();
   const container=article.locator('.compiled-container').filter({has:page.locator('img[alt="☉"]')});
   assert.equal(await container.count(),1);
   const section=container.locator('xpath=ancestor::details[1]');
   const summary=section.locator(':scope > summary');
   if(!await section.evaluate(el=>el.open))await summary.press('Enter');
   const fileLink=container.locator('a');
   assert.equal(await fileLink.count(),1);
   await summary.focus();
   // A heading link may precede the image; advance by trusted Tab, not click.
   for(let i=0;i<5&&!await fileLink.evaluate(a=>a===document.activeElement);i++)await page.keyboard.press('Tab');
   assert.ok(await fileLink.evaluate(a=>a===document.activeElement && a.matches(':focus-visible')));
   const linkText=await fileLink.ariaSnapshot();
   assert.match(linkText,/link "☉: Images are disabled\."/);
   // Exercise the browser's keyboard click, but never open the external page.
   await fileLink.evaluate(a=>a.addEventListener('click',e=>{
     e.preventDefault();window.tiActivation={href:a.href,trusted:e.isTrusted,keyboard:e.detail===0};
   },{once:true}));
   await page.keyboard.press('Enter');
   const activation=await page.evaluate(()=>window.tiActivation);
   assert.deepEqual(activation,{href:action,trusted:true,keyboard:true});
   const linkNode=await fileLink.elementHandle();
   for(const width of [640,639,640]){
     await page.setViewportSize({width,height:760});
     await page.evaluate(async()=>{await document.fonts.ready;await new Promise(requestAnimationFrame);});
     const measured=await linkNode.evaluate(a=>{
       const c=a.closest('.compiled-container'),img=a.querySelector('img'),status=a.querySelector('.compiled-image-status');
       const css=getComputedStyle(c),body=document.createElement('div');
       body.style.cssText='position:absolute;visibility:hidden;font-size:var(--wikidict-normal-body-size)';
       c.append(body);const unit=parseFloat(getComputedStyle(body).fontSize);body.remove();
       const sides=['Top','Right','Bottom','Left'].map(s=>parseFloat(css['margin'+s]));
       const rules=[...c.querySelector(':scope > style').sheet.cssRules];
       const responsive=rules.find(r=>r.conditionText==='(max-width: 639px)');
       const override=responsive?.cssRules[0].style;
       return {width:innerWidth,display:css.display,float:css.cssFloat,clear:css.clear,textAlign:css.textAlign,
         narrowMargins:['Top','Right','Bottom','Left'].map(side=>override?.['margin'+side]),
         marginInBodyEm:sides.map(v=>Math.round(v/unit*10000)/10000),
         alt:img.alt,tooltip:img.title,href:a.href,focus:a===document.activeElement&&a.matches(':focus-visible'),
         outsideTable:!a.closest('table'),loaded:img.complete&&img.naturalWidth>0,src:img.getAttribute('src'),
         mediaState:img.dataset.mediaState,hidden:img.hidden,declared:[parseFloat(img.style.width),parseFloat(img.style.height)],
         placeholder:[status.getBoundingClientRect().width,status.getBoundingClientRect().height]};
     });
     assert.deepEqual(measured,{width,display:'block',float:width<=639?'none':'right',clear:'right',textAlign:'start',
       narrowMargins:['0px','auto','0px','auto'],
       marginInBodyEm:width<=639?[0,0,0,0]:[0,0,.5,.5],alt:title,tooltip:title,href:action,focus:true,
       outsideTable:true,loaded:false,src:null,mediaState:'disabled',hidden:true,declared:[80,80],placeholder:[80,80]});
     views.push(measured);
   }
   const table=article.locator('table').filter({has:page.locator('td img')});
   assert.equal(await table.count(),1);
   const tableSection=table.locator('xpath=ancestor::details[1]');
   if(!await tableSection.evaluate(el=>el.open))await tableSection.locator(':scope > summary').press('Enter');
   assert.ok(await table.isVisible());
   assert.equal(await table.locator('td img[data-media-state="disabled"]').count(),29);
   assert.equal(await table.locator('td .compiled-image-status[data-media-state="disabled"]').count(),29);
   assert.equal(await article.locator('img.compiled-inline-image').evaluateAll(imgs=>imgs.filter(i=>!i.closest('table')).length),1);
   assert.deepEqual([reads,saved,blocked,errors],[[title],[[title]],[],[]]);
   assert.equal(await page.locator('#status.error').count(),0);
   assert.equal(JSON.stringify(nativeJSON),before);
   return {browser:browser.version(),views,linkText,activation,reads,tableImages:29,blocked,errors};
 }finally{await context.close();}
}

// Example: CHROMIUM=/usr/bin/chromium WIKIDICT_TI_CANDIDATE=/path/to/reader.json
// node --test desktop/web/test-ti-standalone.browser.test.mjs
if(process.argv[1]&&pathToFileURL(resolve(process.argv[1])).href===import.meta.url)
test('Tigrinya Sun standalone body passes stock article integration',async t=>{
 const {chromium}=await import('playwright');
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',headless:true});
 t.after(()=>browser.close());
 const candidate=process.env.WIKIDICT_TI_CANDIDATE;
 const result=await acceptTiSunStandalone(browser,candidate?JSON.parse(await readFile(candidate)):project(await baseline()));
 if(process.env.WIKIDICT_TI_SOURCE_RECEIPT){
   const sourceBytes=await readFile(process.env.WIKIDICT_TI_SOURCE_RECEIPT);
   assert.equal(sha(sourceBytes),'3535559b8e1d8b0599842010c0047e25596b5d4c9d8f0a32104ab1f002ea9a79');
   assertTiSunSourceComparison(result,JSON.parse(sourceBytes));
 }
 t.diagnostic(JSON.stringify({mode:candidate?'supplied native JSON, unmodified':'controlled projection, not Writer output',...result}));
});
