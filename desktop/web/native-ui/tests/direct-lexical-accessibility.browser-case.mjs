import assert from 'node:assert/strict';
import {writeFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {directMembers,indexURL,serveActions} from './direct-reader.browser-fixture.mjs';
export async function compareDirectLexicalAccessibility(browser,stock,native){
 const members=await directMembers(),en=members.find(m=>m.id==='english'),row=en.rows.find(r=>r.title==='abandon');
 assert.ok(row);const result={browser:browser.version(),record:[en.id,row.offset,row.length],roles:{}};
 for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]){
  const ctx=await browser.newContext({viewport:{width:390,height:760},locale:'en-US',serviceWorkers:'block',reducedMotion:'reduce'});
  try {
   const blocked=[], errors=[],reads=[];
   await ctx.route('**/*',r=>{if(new URL(r.request().url()).origin===url.origin)return r.continue();blocked.push(r.request().url());return r.abort();});
   const page=await ctx.newPage();page.setDefaultTimeout(6000);page.on('pageerror',e=>errors.push(e.message));
   await serveActions(page,members,reads);await page.goto(url.href);
   await page.getByRole('searchbox',{name:'Find a word'}).fill(row.title);
   await page.getByRole('button',{name:'Open '+row.title,exact:true}).and(page.locator('[aria-description='+JSON.stringify(en.metadata.language+' · chr.wiktionary.org')+']')).press('Enter');
   const entry=page.locator('#entry');
   if(role==='native')await page.locator('#entry[data-native-article=native]').waitFor();
   await entry.getByRole('heading',{name:'abandon',level:1,exact:true}).first().waitFor();
   const cdp=await ctx.newCDPSession(page);
   await cdp.send('DOM.enable');await cdp.send('Accessibility.enable');
   const {root}=await cdp.send('DOM.getDocument');
   const {nodeId}=await cdp.send('DOM.querySelector',{nodeId:root.nodeId,selector:'#entry'});
   const {node:{backendNodeId}}=await cdp.send('DOM.describeNode',{nodeId});
   const summaries=entry.locator('details > summary');assert.ok(await summaries.count()>0);
   async function capture(){
    const {nodes}=await cdp.send('Accessibility.getFullAXTree'), index=new Map(nodes.map(n=>[n.nodeId,n]));
    const ax=nodes.find(n=>n.backendDOMNodeId===backendNodeId && n.role?.value==='article');assert.ok(ax);
    const project=id=>{
     const n=index.get(id);if(!n)return [];
     const children=(n.childIds??[]).flatMap(project);
     const role=n.role?.value;
     if(n.ignored)return children;
     if(role==='InlineTextBox')return [];
     const item={role};
     if(n.name?.value)item.name=n.name.value;
     if(n.description?.value)item.description=n.description.value;
     for(const p of n.properties??[])if(['level','expanded','disabled','pressed','url','roledescription'].includes(p.name))item[p.name]=p.value.value;
     if(children.length)item.children=children;
     return [item];
    };
    return {tree:project(ax.nodeId)[0],disclosures:await summaries.evaluateAll(a=>a.map(s=>({text:s.innerText,open:s.parentElement.open,focused:s===document.activeElement})))};
   }
   const initial=await capture();
   for(const s of await summaries.all())if(await s.evaluate(e=>!e.parentElement.open))await s.press('Enter');
   const expanded=await capture();assert.ok(expanded.disclosures.every(x=>x.open));
   for(const s of (await summaries.all()).reverse())if(await s.evaluate(e=>e.parentElement.open))await s.press('Space');
   const collapsed=await capture();assert.ok(collapsed.disclosures.every(x=>!x.open));
   for(const s of await summaries.all())if(await s.evaluate(e=>!e.parentElement.open))await s.press('Enter');
   const reopened=await capture();assert.deepEqual(reopened.tree,expanded.tree);
   assert.deepEqual(reads,[[en.id,row.offset,row.length]]);assert.deepEqual(blocked,[]);assert.deepEqual(errors,[]);
   result.roles[role]={initial,expanded,collapsed,reopened,reads,blocked,errors};
  } finally {await ctx.close();}
 }
 if(process.env.WIKIDICT_DIRECT_AX_RECEIPT)
  await writeFile(process.env.WIKIDICT_DIRECT_AX_RECEIPT,JSON.stringify(result,null,2)+'\n');
 return assertDirectLexicalAccessibility(result);
}

export function assertDirectLexicalAccessibility(result) {
 const states=['initial','expanded','collapsed','reopened'];
 const compact=node=>{
  const {children,...item}=node;
  if(item.url){
   const u=new URL(item.url);
   if(['127.0.0.1','localhost','[::1]'].includes(u.hostname)){
    assert.ok(u.pathname.endsWith('/index.html'));
    item.url=u.hash; // The same-document destination, not the harness mount path.
   }
  }
  const descendants=(children??[]).flatMap(child=>compact(child));
  // Ignore layout-only wrappers, folded text's standalone space runs, and
  // the router's intentionally empty live region; keep a populated status.
  if((['generic','sectionheader'].includes(item.role)&&!item.name)||
     (item.role==='StaticText'&&!item.name?.trim())||
     (item.role==='status'&&!item.name&&!descendants.length))return descendants;
  return [{...item,...(descendants.length?{children:descendants}:{})}];
 };
 const flat=({children=[],...node})=>[node,...children.flatMap(flat)];
 for(const state of states){
  const stock=compact(result.roles.stock[state].tree)[0];
  const native=compact(result.roles.native[state].tree)[0];
  assert.deepEqual(native,stock,state+' AX semantics and reading order');
  const nodes=flat(stock),open=state!=='collapsed';
  assert.deepEqual(nodes.filter(n=>n.role==='heading').map(n=>[n.level,n.name]),
    [[1,'abandon'],[1,'ᎩᎵᏏ (en)'],[1,'ᎩᎵᏏ (en)']]);
  assert.deepEqual(nodes.filter(n=>n.role==='DisclosureTriangle').map(n=>[n.name,n.expanded]),
    Array.from({length:2},()=>['ᎩᎵᏏ (en)',open]));
  assert.deepEqual(nodes.filter(n=>n.role==='button').map(n=>n.name),['Pronounce word offline','Bookmark']);
  assert.deepEqual(nodes.filter(n=>n.role==='link').map(n=>n.name),open?
    ['ᎩᎵᏏ','ᏗᏲᎯᏍᏗ','ᎩᎵᏏ','ᏗᏲᎯᏍᏗ','Wiktionary contributors','CC BY-SA 4.0']:
    ['ᎩᎵᏏ','ᎩᎵᏏ','Wiktionary contributors','CC BY-SA 4.0']);
  assert.equal(nodes.some(n=>n.role==='StaticText'&&n.name==='to abandon'),open);
  assert.equal(nodes.some(n=>n.role==='StaticText'&&n.name.includes('di-yo-hi-s-di')),open);
  assert.deepEqual(result.roles.native[state].disclosures,result.roles.stock[state].disclosures,state+' disclosure focus');
  assert.deepEqual(result.roles.stock[state].disclosures.map(d=>d.focused),
    state==='collapsed'?[true,false]:state==='reopened'?[false,true]:[false,false]);
 }
 return {record:result.record,browser:result.browser,states};
}

if(process.argv[1]&&pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
 assert.equal(process.argv.length,4,'usage: node direct-lexical-accessibility.browser-case.mjs STOCK_URL NATIVE_URL');
 const {chromium}=await import('playwright');
 const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
 try{console.log(JSON.stringify(await compareDirectLexicalAccessibility(browser,...process.argv.slice(2))));}
 finally{await browser.close();}
}
