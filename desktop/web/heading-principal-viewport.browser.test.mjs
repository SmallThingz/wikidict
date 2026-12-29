import assert from 'node:assert/strict';
import {readFile,writeFile} from 'node:fs/promises';
import {chromium} from 'playwright';
import {verifyHeadingContentDestination} from './heading-content-destination-controls.mjs';
const fixture=await readFile(new URL('./testdata/ti-heading-principal.dpr',import.meta.url));
const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',args:['--no-sandbox','--disable-dev-shm-usage','--disable-background-networking','--disable-component-update']});
const samples=[];
try{
 const page=await browser.newPage(),errors=[],outside=[];
 page.on('pageerror',e=>errors.push(e.message));
 await page.route('**/*',async route=>{
  const url=new URL(route.request().url());
  if(url.origin!=='http://reader.test'){outside.push(url.href);return route.abort();}
  if(url.pathname==='/')return route.fulfill({contentType:'text/html',body:'<meta charset="utf-8"><link rel="stylesheet" href="/style.css"><main class="entry"></main>'});
  const name=url.pathname.slice(1);
  if(!/^[\w-]+\.js$/.test(name)&&name!=='style.css'&&name!=='reader.ttf')return route.abort();
  return route.fulfill({contentType:name.endsWith('.js')?'text/javascript':name==='style.css'?'text/css':'font/ttf',body:await readFile(new URL(name,import.meta.url))});
 });
 await page.goto('http://reader.test/');
 const schema=await page.evaluate(async base64=>{
  const {decode}=await import('/blob.js');
  const {renderEntry,revealFragment}=await import('/renderer.js');
  const entry=decode(Uint8Array.from(atob(base64),c=>c.charCodeAt(0)),{title:'☉',kind:'language',language:'Multiple languages',language_code:'mul'});
  const owners=entry.sections.filter(s=>s.heading_content_destination);if(owners.length!==1)throw Error('Wrong heading owner');
  document.querySelector('main').replaceChildren(renderEntry(entry,()=>{},{allowImages:false}));
  window.revealFragment=revealFragment;await document.fonts.ready;
  const tables=[];
  const visit=value=>{if(!value||typeof value!=='object')return;if(value.principal_viewport)tables.push(value.principal_viewport);for(const child of Object.values(value))visit(child);};
  visit(entry);return {generated:owners[0].anchor,policies:tables,rows:[...document.querySelectorAll('main tr')].map(r=>r.textContent)};
 },fixture.toString('base64'));
 assert(schema.policies.length>0);const threshold=schema.policies[0].max_viewport_width_px;
 for(const width of [...new Set([390,threshold,threshold+1,1000])]){
  await page.setViewportSize({width,height:720});
  await verifyHeadingContentDestination(page,{generated:schema.generated});
  const sample=await page.evaluate(()=>{
   const tables=[...document.querySelectorAll('table')].filter(t=>[...t.classList].some(c=>c.startsWith('compiled-principal-')));
   return {tables:tables.map(t=>{const s=getComputedStyle(t);return {display:s.display,overflowX:s.overflowX,boxSizing:s.boxSizing,width:t.getBoundingClientRect().width,scrollWidth:t.scrollWidth,clientWidth:t.clientWidth};}),rows:[...document.querySelectorAll('main tr')].map(r=>r.textContent),toc:document.querySelectorAll('[id="toc"]').length};
  });
  assert.equal(sample.toc,1);assert.deepEqual(sample.rows,schema.rows);assert.equal(sample.tables.length,schema.policies.length);
  sample.tables.forEach((t,i)=>{const narrow=width<=schema.policies[i].max_viewport_width_px;assert.equal(t.display,narrow?'block':'table');assert.equal(t.overflowX,narrow?'auto':'visible');assert.equal(t.boxSizing,'border-box');assert(t.width>0);});
  samples.push({width,...sample});
 }
 assert.deepEqual(errors,[]);assert.deepEqual(outside,[]);
 const result={browser:browser.version(),threshold,samples,networkOutside:outside,errors};
 if(process.env.RESULT_PATH)await writeFile(process.env.RESULT_PATH,JSON.stringify(result));
 console.log(JSON.stringify(result));
}finally{await browser.close();}
