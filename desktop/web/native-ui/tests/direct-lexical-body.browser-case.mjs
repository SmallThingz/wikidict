import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {mkdir,writeFile} from 'node:fs/promises';
import {join,resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {directMembers,indexURL,serveActions} from './direct-reader.browser-fixture.mjs';
const sha=b=>createHash('sha256').update(b).digest('hex');
const states={open:[true,true],'first-closed':[false,true],'second-closed':[true,false],closed:[false,false],reopened:[true,true]};
export async function compareDirectLexicalBody(browser,stock,native,{artifacts}={}){
 if(artifacts)await mkdir(artifacts,{recursive:true});
 const books=await directMembers(),english=books.find(m=>m.id==='english'),row=english.rows.find(r=>r.title==='abandon');
 assert.ok(row);
 const result={browser:browser.version(),record:[english.id,row.offset,row.length],states,views:{}};
 for(const width of [390,900]){
  const clips={};
  for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]){
   const ctx=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,colorScheme:'light',
    reducedMotion:'reduce',locale:'en-US',serviceWorkers:'block'});
   try{
    const reads=[],blocked=[],errors=[];
    await ctx.route('**/*',r=>{if(new URL(r.request().url()).origin===url.origin)return r.continue();blocked.push(r.request().url());return r.abort();});
    const p=await ctx.newPage();p.setDefaultTimeout(5500);p.on('pageerror',e=>errors.push(e.message));
    await serveActions(p,books,reads);await p.goto(url.href);
    await p.getByRole('searchbox',{name:'Find a word'}).fill('abandon');
    await p.getByRole('button',{name:'Open abandon',exact:true})
      .and(p.locator('[aria-description='+JSON.stringify(english.metadata.language+' · chr.wiktionary.org')+']')).press('Enter');
    const article=p.getByRole('article',{name:'Dictionary entry'}), heading=article.getByRole('heading',{name:'abandon',level:1,exact:true});
    await heading.waitFor();
    if(role==='native')await p.locator('#entry[data-native-article=native]').waitFor();
    await p.evaluate(()=>document.fonts.ready.then(()=>{}));
    const sections=article.locator('details'),summaries=sections.locator(':scope > summary');
    assert.equal(await summaries.count(),2);
    assert.deepEqual(await sections.evaluateAll(ds=>ds.map(d=>d.open)),states.open);
    const captured={};
    for(const [name,state] of Object.entries(states)){
     for(const [i,s] of (await summaries.all()).entries())
      if(await s.evaluate(s=>s.parentElement.open)!==state[i]) await s.press('Space');
     await article.evaluate(a=>{a.focus({preventScroll:true});window.scrollTo(0,0);});
     await p.evaluate(()=>new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r))));
     const geometry=await article.evaluate(a=>{
      const rect=r=>[r.x+scrollX,r.y+scrollY,r.width,r.height];
      const box=el=>rect(el.getBoundingClientRect());
      const body=[...a.querySelectorAll('details')].map(d=>{
       const heading=d.querySelector(':scope > summary'), runs=[];
       // Chromium can return Range boxes for content hidden by a closed
       // <details>; those boxes are not part of the visible body.
       const iter=document.createTreeWalker(d.open?d:heading,NodeFilter.SHOW_TEXT);
       for(let t;(t=iter.nextNode());){
        if(!t.data.trim()) continue;
        const range=document.createRange();range.selectNodeContents(t);
        const lines=[...range.getClientRects()].filter(r=>r.width>0&&r.height>0).map(rect);
        if(lines.length)runs.push({text:t.data,lines});
       }
       return {open:d.open,box:box(d),summary:box(heading),runs};
      });
      return {article:box(a),head:box(a.querySelector('h1')),foot:box(a.querySelector('footer')),
       scroll:[scrollX,scrollY],viewport:[document.documentElement.clientWidth,innerHeight],body,
       neutralFocus:document.activeElement===a,native:a.dataset.nativeArticle??null};
     });
     assert.deepEqual(geometry.scroll,[0,0]);assert.equal(geometry.neutralFocus,true);
     assert.deepEqual(geometry.body.map(d=>d.open),state);
     // Full article column. Begin just after title and stop just before the
     // attribution; both intervening margins and every inter-section gap
     // count. Only stock chooses the CSS-pixel rectangle, not native boxes.
     if(role==='stock'){
      const x=Math.floor(geometry.article[0]), y=Math.ceil(geometry.head[1]+geometry.head[3]);
      clips[name]={x,y,width:Math.ceil(geometry.article[0]+geometry.article[2])-x,height:Math.floor(geometry.foot[1])-y};
     }
     const clip=clips[name];
     assert.ok(clip.width>0&&clip.height>0&&clip.y+clip.height<=760);
     const png=width+'-'+name+'-'+role+'.png',pixels=await p.screenshot({clip,animations:'disabled',
       ...(artifacts?{path:join(artifacts,png)}:{})});
     captured[name]={geometry,clip,png,sha256:sha(pixels)};
    }
    assert.deepEqual(reads,[result.record]);assert.deepEqual(blocked,[]);assert.deepEqual(errors,[]);
    result.views[width+'/'+role]={states:captured,reads,blocked,errors};
   } finally{await ctx.close();}
  }
 }
 if(artifacts)await writeFile(join(artifacts,'body.json'),JSON.stringify(result,null,2)+'\n');
 for(const width of [390,900]){
  const left=result.views[width+'/stock'].states,right=result.views[width+'/native'].states;
  assert.equal(new Set(Object.keys(states).slice(0,-1).map(s=>left[s].sha256)).size,4,'disclosure masks must differ');
  for(const [role,captured] of [['stock',left],['native',right]])
   assert.equal(captured.reopened.sha256,captured.open.sha256,width+'px '+role+' reopened body');
  for(const name of Object.keys(states)){
   const {native:state,...geometry}=right[name].geometry;
   const {native:stockState,...expected}=left[name].geometry;
   assert.equal(state,'native');assert.equal(stockState,null);
   assert.deepEqual(right[name].clip,left[name].clip);
   assert.deepEqual(geometry,expected,width+'px '+name+' visible geometry');
   assert.equal(right[name].sha256,left[name].sha256,width+'px '+name+' entire article body');
  }
 }
 return {browser:result.browser,record:result.record,comparedWidths:[390,900],matchedStates:Object.keys(states)};
}

if(process.argv[1]&&pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
 assert.equal(process.argv.length,4,'usage: node direct-lexical-body.browser-case.mjs STOCK_URL NATIVE_URL');
 const {chromium}=await import('playwright');
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
 try {console.log(JSON.stringify(await compareDirectLexicalBody(browser,...process.argv.slice(2),
   {artifacts:process.env.WIKIDICT_DIRECT_BODY_ARTIFACTS}),null,2));}
 finally {await browser.close();}
}
