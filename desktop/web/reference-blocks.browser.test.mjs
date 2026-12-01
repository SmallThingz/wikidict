// Source-only proposal using the existing Playwright/esbuild test stack.
import {chromium} from 'playwright';
import {build} from 'esbuild';
import assert from 'node:assert/strict';
const bundle=await build({entryPoints:[new URL('./renderer.js',import.meta.url).pathname],bundle:true,format:'iife',globalName:'Renderer',write:false});
const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',headless:true,args:['--no-sandbox']});
try {
 const page=await browser.newPage();
 await page.setContent('<main></main>');await page.addScriptTag({content:bundle.outputFiles[0].text});
 const result=await page.evaluate(()=>{
  const text=text=>({kind:'text',text}),link=(text,target)=>({kind:'link',text,target});
  const paragraph={kind:'paragraph',spans:[text('Četiri prije tablice '),link('Odredište','cilj')]};
  const table={kind:'table',spans:[],table:{caption:[],rows:[{cells:Array.from({length:5},(_,i)=>({header:true,colspan:1,rowspan:1,spans:[text('Glava '+i)]}))},{cells:Array.from({length:5},(_,i)=>({header:false,colspan:1,rowspan:1,spans:[text('Ćelija '+i)]}))}]}};
  const entry={title:'Reference controls',presentation_version:'DPRC',sections:[],references:[{number:7,group_number:2,group:'g',spans:[],blocks:[paragraph,table]},{kind:'fragment',number:8,group:'',spans:[],blocks:[{kind:'heading',level:4,anchor:'Autorska',spans:[text('Autorska')]}]},{number:9,group_number:3,spans:[],blocks:[]},{number:10,group_number:4,spans:[text('Legacy')],blocks:null}]};
  window.followed=[];document.querySelector('main').append(Renderer.renderEntry(entry,t=>window.followed.push(t),{collapseOtherSections:false}));
  let invalid=0;for(const blocks of [{},'bad',[]]){try{Renderer.renderEntry({...entry,references:[{number:1,spans:[text('mixed')],blocks}]},()=>{});}catch{invalid++;}}
  const refs=[...document.querySelectorAll('.reference')];
  return {tags:refs.map(r=>r.tagName),text:refs.map(r=>r.textContent),children:[...refs[0].children].map(c=>c.tagName),rows:refs[0].querySelectorAll('tr').length,headers:refs[0].querySelectorAll('th').length,cells:refs[0].querySelectorAll('td').length,invalid,illegal:document.querySelectorAll('p table').length,fragmentID:refs[1].id,anchor:!!refs[1].querySelector('#Autorska')};
 });
 assert.deepEqual(result.tags,['DIV','DIV','DIV','P']);assert.deepEqual(result.children,['SPAN','DIV','DIV']);
 assert.equal(result.rows,2);assert.equal(result.headers,5);assert.equal(result.cells,5);assert.equal(result.invalid,3);assert.equal(result.illegal,0);assert.equal(result.fragmentID,'');assert.equal(result.anchor,true);
 assert.ok(result.text[0].startsWith('[g 2]Četiri prije tablice'));assert.equal(result.text[2],'[3]');
 await page.getByRole('link',{name:'Odredište',exact:true}).click();assert.deepEqual(await page.evaluate(()=>window.followed),['cilj']);
 assert.ok((await page.locator('#reference-7').ariaSnapshot()).includes('Glava 0'));
 // Constructed compiled-data controls: use the complete entry/caption route,
 // not the direct spans() unit surface. No Worker or corpus result is implied.
 const captionRows=await page.evaluate(()=>{
  const main=document.querySelector('main');
  const text=value=>({kind:'text',text:value,target:'',trail:''});
  const link=(value,target,fragment,scale)=>({kind:'link',text:value,target,trail:'',target_fragment:fragment,font_scale:scale,font_scale_basis:'normal_body'});
  const owner=scale=>({
   font:{font_scale:scale,font_scale_basis:'normal_body',small:false,superscript:false,
    subscript:false,font_normalized:true,bold:false,italic:false,code:false,
    language:'ja',classes:'',role:'normal',font_features:null},
   direction:'ltr',inline_style:null,foreground:null,background:null
  });
  const ruby=()=>({...text(''),ruby:{segments:[{
   gap_before:[],
   bases:[{owner:owner(1),gap_before:[],spans:[link('漢','RubyBaseTarget','base',1)]}],
   annotations:[{base_start:0,base_count:1,level:0,owner:owner(.5),gap_before:[],
    spans:[link('かん','RubyReadingTarget','reading',.5)],
    fallback_before:[text('（')],fallback_after:[text('）')],explicit_fallback:true}]
  }]}});
  const paragraph=run=>({kind:'paragraph',depth:0,level:0,spans:[run]});
  const make=(kind,run,mode='rich')=>{
   const px=value=>({unit:'px',value});
   const edges=()=>({top:px(0),right:px(0),bottom:px(0),left:px(0)});
   const value=kind==='figure'?{
    format:'thumbnail',placement:'none',clear:'none',sizing:'requested_fit',
    margins:edges(),image_insets:edges(),caption_padding:edges(),
    caption_font_scale:1,caption_line_height:px(20),
    frame_background:{kind:'transparent'},frame_border:{kind:'none'},
    image_background:{kind:'transparent'},image_border:{kind:'none'},
    caption_foreground:{kind:'native_theme'},caption_background:{kind:'transparent'},
    image_span:{...text(''),image:{file:'Ruby-control.svg',width_px:40,height_px:20}},
    caption:[]
   }:{caption:[],rows:[{cells:[{header:false,rowspan:1,colspan:1,spans:[text('Grid')]}]}]};
   if(mode==='rich')value.caption_blocks=[paragraph(run)];
   else {
    value.caption=[run];
    if(mode==='flat-null')value.caption_blocks=null;
   }
   return {kind:'language',title:'Ruby caption control',language:'English',language_code:'en',
    presentation_version:run.ruby!=null?'DPRS':'DPRM',display_title:[],preamble_spans:[],
    sections:[{level:2,title:'Caption owner',blocks:[{kind:kind==='figure'?'paragraph':'table',
     depth:0,level:0,spans:[],[kind]:value}]}],references:[],
    media:kind==='figure'?[{kind:'image',file:'Ruby-control.svg',caption:''}]:[]};
  };
  const inspect=(entry,kind)=>{
   const before=JSON.stringify(entry),actions=[];
   main.replaceChildren(Renderer.renderEntry(entry,(...args)=>actions.push(args),
    {collapseOtherSections:false}));
   const caption=main.querySelector(kind==='figure'?'figure > figcaption':'table > caption');
   const links=[...(caption?.querySelectorAll('a')??[])];
   for(const action of links)action.click();
   return {
    caption:caption!==null,text:caption?.textContent??'',
    paragraphs:caption?.querySelectorAll('.block.paragraph').length??0,
    owners:caption?.querySelectorAll('ruby.compiled-ruby').length??0,
    allOwners:main.querySelectorAll('ruby.compiled-ruby').length,
    bases:caption?.querySelectorAll('.compiled-ruby-base').length??0,
    annotations:caption?.querySelectorAll('rt.compiled-ruby-annotation').length??0,
    fallbacks:caption?.querySelectorAll('rp').length??0,
    linkTexts:links.map(action=>action.textContent),actions,
    unchanged:JSON.stringify(entry)===before
   };
  };
  const refused=(entry)=>{
   const before=JSON.stringify(entry);let rejected=false;
   try { Renderer.renderEntry(entry,()=>{},{collapseOtherSections:false}); }
   catch { rejected=true; }
   return {rejected,unchanged:JSON.stringify(entry)===before};
  };
  const rows=[];
  for(const kind of ['figure','table']){
   const rich=inspect(make(kind,ruby()),kind);
   const flat=['flat-absent','flat-null'].map(mode=>inspect(make(kind,ruby(),mode),kind));
   const ordinary=[],whitespace=[];
   for(const present of [false,true]){
    const run=text('Ordinary caption'),blank=text(' \t\r\n');
    if(present){run.ruby=null;blank.ruby=null;}
    ordinary.push(inspect(make(kind,run),kind));
    whitespace.push(inspect(make(kind,blank),kind));
   }
   const empty=make(kind,text(''));
   empty.sections[0].blocks[0][kind].caption_blocks=[];
   const emptyRich=inspect(empty,kind);
   const invalid=[];
   for(const change of [
    run=>{run.ruby={segments:[]};},
    run=>{run.ruby.segments[0].annotations[0].base_count=0;},
    run=>{run.text='Invalid outer text';}
   ]){
    const run=ruby();change(run);
    invalid.push(refused(make(kind,run)));
   }
   const conflicting=make(kind,ruby());
   conflicting.sections[0].blocks[0][kind].caption=[text('Competing flat caption')];
   invalid.push(refused(conflicting));
   rows.push({kind,rich,flat,ordinary,whitespace,emptyRich,invalid});
  }
  return rows;
 });
 assert.deepEqual(captionRows.map(row=>row.kind),['figure','table']);
 const expectedActions=[['RubyBaseTarget','base'],['RubyReadingTarget','reading']];
 for(const row of captionRows){
  assert.equal(row.flat.length,2);assert.equal(row.ordinary.length,2);assert.equal(row.whitespace.length,2);
  for(const [index,result] of [row.rich,...row.flat].entries()){
   assert.equal(result.caption,true,row.kind);
   assert.equal(result.text,'漢（かん）',row.kind);
   assert.equal(result.paragraphs,index===0?1:0,row.kind);
   assert.equal(result.owners,1,row.kind);assert.equal(result.allOwners,1,row.kind);
   assert.equal(result.bases,1,row.kind);
   assert.equal(result.annotations,1,row.kind);assert.equal(result.fallbacks,2,row.kind);
   assert.deepEqual(result.linkTexts,['漢','かん'],row.kind);
   assert.deepEqual(result.actions,expectedActions,row.kind);
   assert.equal(result.unchanged,true,row.kind);
  }
  for(const result of row.ordinary){
   assert.equal(result.caption,true,row.kind);assert.equal(result.text,'Ordinary caption',row.kind);
   assert.equal(result.paragraphs,1,row.kind);assert.equal(result.owners,0,row.kind);
   assert.equal(result.allOwners,0,row.kind);
   assert.deepEqual(result.actions,[],row.kind);assert.equal(result.unchanged,true,row.kind);
  }
  for(const result of [...row.whitespace,row.emptyRich]){
   assert.equal(result.text,'',row.kind);assert.equal(result.paragraphs,0,row.kind);
   assert.equal(result.owners,0,row.kind);assert.equal(result.allOwners,0,row.kind);
   assert.deepEqual(result.actions,[],row.kind);
   assert.equal(result.unchanged,true,row.kind);
  }
  assert.equal(row.invalid.length,4,row.kind);
  for(const result of row.invalid)assert.deepEqual(result,{rejected:true,unchanged:true},row.kind);
 }
} finally {await browser.close();}
