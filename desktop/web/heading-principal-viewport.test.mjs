import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {decode,buildIndex,RawSource} from './blob.js';
import {validateHeadingContentDestinations} from './validate.js';
import {renderEntry} from './renderer.js';
import {dictionaryBlob} from './alias-fixtures.mjs';

// Native codec exchange from dated tiwiktionary 20261001, page3311/revision9248.
// This qualifies the reader contract, not a whole-edition publication.
const wire=readFileSync(new URL('./testdata/ti-heading-principal.dpr',import.meta.url));
assert.equal(createHash('sha256').update(wire).digest('hex'),'70ed92ab3d23cfccc834ec139425d2b21636d1988851b961eb5ec3204d02c291');
const metadata={title:'☉',kind:'language',language:'Multiple languages',language_code:'mul'};
const actual=()=>decode(wire,metadata);
function tables(entry){
 const result=[];
 const visit=value=>{
  if(!value||typeof value!=='object')return;
  if(value.principal_viewport!=null)result.push(value);
  for(const child of Object.values(value))visit(child);
 };
 visit(entry);return result;
}
test('dated Sun heading and principal viewport decode and index together',async()=>{
 assert.deepEqual([...wire.subarray(0,9)],[68,80,82,99,0,0,0,64,2]);
 const entry=actual(),owners=entry.sections.filter(s=>s.heading_content_destination);
 assert.equal(owners.length,1);assert.equal(owners[0].heading_content_destination,'toc');
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 assert(tables(entry).length>0);
 const data=dictionaryBlob(1,[['☉',wire]],{code:'mul',language:'Multiple languages'});
 const source=new RawSource(new Blob([data]));
 const index=await buildIndex(source);assert.equal(index.rows.length,1);
 const row=index.rows[0];assert.equal(row.title,'☉');
 assert.deepEqual(decode(await source.read(row.offset,row.length),{...index.metadata,title:row.title}),entry);
});
test('heading principal wire accepts only the native exact feature pair',()=>{
 for(const census of [0,1,3,4,5,6,7,0x82]){
  const bad=Buffer.from(wire);bad[8]=census;assert.throws(()=>decode(bad,metadata));
 }
 for(const flags of [0,0x02000000,0x42000000,0x40001000,0x40800000,0xc0000000]){
  const bad=Buffer.from(wire);bad.writeUInt32LE(flags,4);assert.throws(()=>decode(bad,metadata));
 }
 assert.throws(()=>decode(wire.subarray(0,-1),metadata));
 assert.throws(()=>decode(Buffer.concat([wire,Buffer.of(0)]),metadata));
});
test('direct heading principal JSON refuses missing, spoofed and incompatible carriers before DOM effects',()=>{
 const entry=actual();
 let effects=0;const previous=Object.getOwnPropertyDescriptor(globalThis,'document');
 Object.defineProperty(globalThis,'document',{configurable:true,get(){effects++;throw Error('DOM before refusal');}});
 try{
  for(const mutate of [
   e=>{for(const t of tables(e))delete t.principal_viewport;},
   e=>{const t=tables(e)[0];e.spoof=structuredClone(t);for(const v of tables(e).filter(v=>v!==e.spoof))delete v.principal_viewport;},
   e=>{tables(e)[0].principal_viewport.max_viewport_width_px=0;},
   e=>{tables(e)[0].rows[0].cells[0].box_height={value:4,font_scale_basis:'css_px',box_sizing:'border_box'};},
   e=>{e.references.push({blocks:[{kind:'paragraph',spans:[{inline_box_group:{spans:[{audio_control:{}}]}}]}]});},
   e=>{e.references.push({blocks:[{kind:'paragraph',figure:{video_content:{}}}]});},
   e=>{const s=e.sections.find(s=>s.heading_content_destination);s.heading_content_destination=s.anchor;},
  ]){
   const bad=structuredClone(entry);mutate(bad);const before=structuredClone(bad);
   assert.throws(()=>validateHeadingContentDestinations(bad));
   assert.throws(()=>renderEntry(bad,()=>{effects++;}),error=>error.message!=='DOM before refusal');
   assert.deepEqual(bad,before);
  }
  assert.equal(effects,0);
 }finally{if(previous)Object.defineProperty(globalThis,'document',previous);else delete globalThis.document;}
});
test('principal viewport census follows nested tables, captions and references',()=>{
 const entry=actual(),principal=structuredClone(tables(entry)[0]);
 for(const t of tables(entry))delete t.principal_viewport;
 for(const owner of [
  e=>e.references.push({blocks:[{kind:'table',table:principal}]}),
  e=>e.sections[0].blocks.push({kind:'container',container:{blocks:[{kind:'table',table:principal}]}}),
  e=>e.sections[0].blocks.push({kind:'table',table:{rows:[{cells:[{nested_table:principal}]}]}}),
  e=>e.sections[0].blocks.push({kind:'paragraph',figure:{caption_blocks:[{kind:'table',table:principal}]}}),
  e=>e.sections[0].blocks.push({kind:'paragraph',flow:[{scope:{parts:[{figure:{caption_blocks:[{kind:'table',table:principal}]}}]}}]}),
 ]){
  const nested=structuredClone(entry);owner(nested);
  assert.deepEqual([...validateHeadingContentDestinations(nested)],['toc']);
 }
});

test('direct DPRc heading principal JSON refuses inherited column layout',()=>{
 const entry=actual();
 entry.sections[0].blocks.push({kind:'paragraph',depth:0,path:'',spans:[{kind:'text',text:'Body'}],column_break_inside:'avoid'});
 assert.throws(()=>validateHeadingContentDestinations(entry),/Invalid heading content destination/);
});

test('direct DPRc heading principal JSON rejects inherited carriers in references',()=>{
 const carriers=[
  {column_break_inside:'avoid'},
  {container:{style:{columns:{count:2,gap:8,width:{unit:'px',value:100}}},blocks:[]}},
  {spans:[{audio_control:{}}]},
  {spans:[{inline_box_group:{spans:[{kind:'text',text:'Box'}]}}]},
  {spans:[{clipped_absolute:{}}]},
  {spans:[{image:{occurrence_layout:{}}}]},
  {container:{style:{screen_max_width:{max_width_px:640,layout:'flow'}},blocks:[]}},
  {container:{style:{screen_max_width:{max_width_px:640,width:{unit:'px',value:100},following_rules:[{max_width_px:390,layout:'flow'}]}},blocks:[]}},
 ];
 let effects=0;const previous=Object.getOwnPropertyDescriptor(globalThis,'document');
 Object.defineProperty(globalThis,'document',{configurable:true,get(){effects++;throw Error('DOM before refusal');}});
 try{
  for(const carrier of carriers){
   const entry=actual();entry.references.push({blocks:[{kind:'paragraph',depth:0,path:'',spans:[],...carrier}]});
   const before=structuredClone(entry);
   assert.throws(()=>validateHeadingContentDestinations(entry),/Invalid heading content destination/);
   assert.throws(()=>renderEntry(entry,()=>{effects++;}),error=>error.message!=='DOM before refusal');
   assert.deepEqual(entry,before);
  }
  assert.equal(effects,0);
 }finally{if(previous)Object.defineProperty(globalThis,'document',previous);else delete globalThis.document;}
});
test('heading principal guard preserves legacy flow, count-only columns and catalogue rows',()=>{
 const entry=actual();
 entry.sections[0].blocks.push({kind:'container',container:{style:{columns:{count:2,gap:8},screen_max_width:{max_width_px:640,width:{unit:'px',value:100}}},blocks:[]}});
 entry.sections[0].blocks.push({kind:'paragraph',flow:[{spans:[{kind:'text',text:'Flow'}]}]});
 entry.audio=[{file:'Example.ogg'}];
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 const legacy=structuredClone(entry);legacy.presentation_version='DPRa';
 legacy.references.push({blocks:[{kind:'paragraph',column_break_inside:'avoid',spans:[]}]});
 assert.deepEqual([...validateHeadingContentDestinations(legacy)],['toc']);
});

test('heading principal JSON refuses positioned owners and ignored feature operands',()=>{
 const mutations=[
  e=>{e.body_typography={};},
  e=>{e.references.push({blocks:[{kind:'container',container:{style:{owner_font:{}},blocks:[]}}]});},
  ...['flex_column','ordered_list'].map(layout=>e=>e.sections[0].blocks.push({kind:'container',container:{style:{layout},blocks:[]}})),
  e=>{e.sections[0].blocks.push({kind:'container',container:{style:{width:{max_content:{}}},blocks:[]}});},
  e=>{e.sections[0].blocks.push({kind:'container',container:{style:{corner_radius_px:0},blocks:[]}});},
  e=>{e.references.push({blocks:[{kind:'paragraph',description_body:{box:{blocks:[]}}}]});},
  e=>{e.references.push({spans:[{kind:'text',text:'Dark',inline_style:{dark_foreground:'#ffffff'}}]});},
  e=>{e.sections.push({level:2,title:'Other',heading_style:{wrappers:[]},blocks:[]});},
  ...['box_style','grid_style'].flatMap(key=>[
   e=>e.sections[0].blocks.push({kind:'table',table:{block_viewport:{[key]:{min_width:{unit:'px',value:1}}},rows:[]}}),
   e=>e.sections[0].blocks.push({kind:'table',table:{block_viewport:{[key]:{border:{resolved_edges:{}}}},rows:[]}}),
  ]),
 ];
 let effects=0;const previous=Object.getOwnPropertyDescriptor(globalThis,'document');
 Object.defineProperty(globalThis,'document',{configurable:true,get(){effects++;throw Error('DOM before refusal');}});
 try{
  for(const mutate of mutations){
   const entry=actual();mutate(entry);const before=structuredClone(entry);
   assert.throws(()=>validateHeadingContentDestinations(entry),/Invalid heading content destination/);
   assert.throws(()=>renderEntry(entry,()=>{effects++;}),error=>error.message!=='DOM before refusal');
   assert.deepEqual(entry,before);
  }
  assert.equal(effects,0);
 }finally{if(previous)Object.defineProperty(globalThis,'document',previous);else delete globalThis.document;}
});
test('heading principal guard preserves legacy geometry and border operands',()=>{
 const entry=actual(),table=tables(entry)[0];
 table.rows[0].cells[0].style={min_width:{unit:'px',value:1},border:{edges:{}}};
 entry.sections[0].blocks.push({kind:'container',container:{style:{positioning:'relative_auto',owner_font_scale:1},blocks:[]}});
 entry.sections[0].blocks.push({kind:'paragraph',figure:{frame_min_width:{unit:'px',value:1}}});
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
});
