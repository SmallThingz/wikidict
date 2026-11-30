import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {dictionaryBlob} from './alias-fixtures.mjs';
import {chromium} from 'playwright';
const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',args:['--no-sandbox']});
try {
 const page=await browser.newPage();
 const errors=[];
 page.on('pageerror',e=>errors.push(e.message));
 await page.route('**/*',async route=>{
   const url=new URL(route.request().url());
   if(url.origin!=='http://reader.test')return route.abort();
   if(url.pathname==='/')return route.fulfill({contentType:'text/html',body:'<html><head><link rel="stylesheet" href="/style.css"></head><body><main></main></body></html>'});
   const name=url.pathname.slice(1);
   if(!/^[a-z][a-z-]*\.js$/.test(name)&&name!=='style.css'&&name!=='reader.ttf')return route.abort();
   const body=await readFile(new URL('./'+name,import.meta.url));
   return route.fulfill({contentType:name.endsWith('.js')?'text/javascript':name==='style.css'?'text/css':'font/ttf',body});
 });
 await page.goto('http://reader.test/');
 // Inherited text follows the paint of its own cell across screen and print.
 await page.evaluate(async()=>{
   const {renderEntry}=await import('./renderer.js');
   const span=(text,extra={})=>({kind:'text',text,...extra});
   const cell=(text,extra={})=>({spans:[span(text)],...extra});
   const table=cells=>({kind:'table',table:{rows:[{cells}]}});
   const nested=table([cell('Inherited ink'),cell('Opaque ink',{background:'#ffffff'})]);
   const colorful={header:true,background:'#e8eeff',style:{background_alternates:{dark:0x1b223d,print:0xf1f4fd}},
     blocks:[{kind:'paragraph',spans:[span('Plain ink'),span('Authored ink',{foreground:'#a10000'}),
       span('Inline fill',{background:'#000000'})]},nested]};
   const darkOnly=cell('Dark only',{background:'#ffffff',style:{background_alternates:{dark:0}}});
   const printOnly=cell('Print only',{background:'#000000',style:{background_alternates:{print:0xffffff}}});
   const host=document.querySelector('main');
   host.replaceChildren(renderEntry({title:'Paint',sections:[{title:'S',blocks:[table([colorful,darkOnly,printOnly])]}]},()=>{}));
 });
 for(const [media,theme,fill,ink,darkOnly,printOnly] of [
   ['screen','light','rgb(232, 238, 255)','rgb(0, 0, 0)','rgb(255, 255, 255)','rgb(0, 0, 0)'],
   ['screen','dark','rgb(27, 34, 61)','rgb(255, 255, 255)','rgb(0, 0, 0)','rgb(0, 0, 0)'],
   ['print','dark','rgb(241, 244, 253)','rgb(0, 0, 0)','rgb(255, 255, 255)','rgb(255, 255, 255)'],
   ['print','light','rgb(241, 244, 253)','rgb(0, 0, 0)','rgb(255, 255, 255)','rgb(255, 255, 255)'],
   ['screen','dark','rgb(27, 34, 61)','rgb(255, 255, 255)','rgb(0, 0, 0)','rgb(0, 0, 0)']
 ]) {
   await page.emulateMedia({media});
   const result=await page.evaluate(theme=>{
     document.documentElement.dataset.theme=theme;
     const cells=[...document.querySelector('main table').rows[0].cells];
     const colorOf=text=>{
       const el=[...cells[0].querySelectorAll('span')].find(n=>!n.children.length&&n.textContent===text);
       return getComputedStyle(el).color;
     };
     return {fills:cells.map(c=>getComputedStyle(c).backgroundColor),
       inks:['Plain ink','Authored ink','Inline fill','Inherited ink','Opaque ink'].map(colorOf)};
   },theme);
   assert.deepEqual(result,{fills:[fill,darkOnly,printOnly],inks:[ink,'rgb(161, 0, 0)','rgb(255, 255, 255)',ink,'rgb(0, 0, 0)']});
 }
 // Native codec exchange for tiwiktionary 20261001, ☉ (page 3311, revision 9248).
 // The whole published record supplies its original structure. Only its first
 // header has the resolved day/dark/print values from the dated stylesheet.
 const sun=await readFile(new URL('./testdata/ti-sun-cell-paint.dpr',import.meta.url));
 assert.equal(createHash('sha256').update(sun).digest('hex'),'f2e3ab18a4d6ee52ed43f6433d6b8ffaf792c465e78fcdcb95d89df980324920');
 const file=dictionaryBlob(1,[['☉',sun]],{code:'mul',language:'Multiple languages'});
 const version=await page.evaluate(async base64=>{
   const {buildIndex,RawSource,decode}=await import('/blob.js');
   const {renderEntry}=await import('/renderer.js');
   const data=Uint8Array.from(atob(base64),ch=>ch.charCodeAt(0));
   const source=new RawSource(new Blob([data]));
   const {rows,metadata}=await buildIndex(source);
   if(rows.length!==1||rows[0].title!=='☉')throw Error('Wrong Sun record');
   const row=rows[0];
   const entry=decode(await source.read(row.offset,row.length),{...metadata,title:row.title});
   document.querySelector('main').replaceChildren(renderEntry(entry,()=>{},{collapseOtherSections:false}));
   return entry.presentation_version;
 }, file.toString('base64'));
 assert.equal(version,'DPRa');
 for(const [media,theme,expected] of [
   ['screen','light','rgb(232, 238, 255)'],['screen','dark','rgb(27, 34, 61)'],
   ['print','dark','rgb(241, 244, 253)'],['print','light','rgb(241, 244, 253)'],
   ['screen','light','rgb(232, 238, 255)']
 ]) {
   await page.emulateMedia({media});
   const state=await page.evaluate(theme=>{
     document.documentElement.dataset.theme=theme;
     const headers=document.querySelectorAll('th.compiled-cell-paint');
     if(headers.length!==1)throw Error('Expected one painted header');
     const th=headers[0],td=th.closest('table').rows[1].cells[0];
     return [th.textContent.trim(),getComputedStyle(th).backgroundColor,getComputedStyle(td).backgroundColor];
   },theme);
   assert.deepEqual(state,['ፕላነትትን: ትእምርቲትን',expected,'rgba(0, 0, 0, 0)']);
 }
 const validation=await page.evaluate(async()=>{
   const {renderEntry}=await import('/renderer.js');
   const render=alternates=>{
     const cell={header:true,background:'#e8eeff',style:{background_alternates:alternates},spans:[]};
     return renderEntry({title:'Paint',sections:[{title:'S',blocks:[{kind:'table',table:{rows:[{cells:[cell]}]}}]}]},()=>{});
   };
   const invalid=[{}, {dark:null,print:null},{light:1},{dark:-1},{print:0x1000000},{dark:1.5}];
   const refused=invalid.every(a=>{try{render(a);return false;}catch(e){return /cell background alternates|alternate cell RGB/.test(e.message);}});
   const explicitNull=render({dark:null,print:0}).querySelector('th').style.getPropertyValue('--wikidict-cell-print');
   return {refused,explicitNull};
 });
 assert.deepEqual(validation,{refused:true,explicitNull:'#000000'});
 assert.deepEqual(errors,[]);
}finally{await browser.close();}
