import test from 'node:test';
import assert from 'node:assert/strict';
import {decode} from './blob.js';
import {validateHeadingContentDestinations} from './validate.js';
import {renderEntry} from './renderer.js';
// Constructed capability controls, not source-page or browser qualification.
function wire(id='toc',title='Title',includeText=true){
 const out=[];const byte=n=>out.push(n);
 const u32=n=>{const b=Buffer.alloc(4);b.writeUInt32LE(n);out.push(...b);};
 const text=s=>{const b=Buffer.from(s);u32(b.length);out.push(...b);};
 const span=(s,kind=0)=>{
  byte(kind);byte(0);byte(0);for(const x of [s,'','','','','',''])text(x);
  for(let i=0;i<9;i++)byte(0);
 };
 out.push(...Buffer.from('DPRa'));u32(0x40000000);
 u32(0);u32(1);byte(1);text(title);text('Title');text('');text(id);u32(1);
 byte(9);byte(0);byte(1);u32(includeText?2:1);if(includeText)span(title);span('\n',3);
 byte(0);text('');text('');byte(0);text('Title');text('');
 byte(0);byte(0);byte(0);byte(0);
 u32(0);u32(0);u32(0);u32(0);u32(0);byte(0);
 return Buffer.from(out);
}
const metadata={title:'entry',kind:'supplemental',language:null,language_code:''};
test('heading content destination wire preserves separate identity and exact capability census',()=>{
 const data=wire(),entry=decode(data,metadata);
 assert.equal(entry.sections[0].anchor,'Title');
 assert.equal(entry.sections[0].heading_content_destination,'toc');
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 assert.equal(entry.sections[0].blocks[0].spans.at(-1).kind,'line_break');
 assert.throws(()=>decode(wire(''),metadata));
 assert.throws(()=>decode(wire('Title'),metadata));
 for(const word of [0,0x40800000]){
  const bad=Buffer.from(data);bad.writeUInt32LE(word,4);assert.throws(()=>decode(bad,metadata));
 }
 assert.throws(()=>decode(data.subarray(0,-1),metadata));
 const trailing=Buffer.concat([data,Buffer.from([0])]);assert.throws(()=>decode(trailing,metadata));
});
test('heading content destination requires visible title content before the closing break',()=>{
 for(const includeText of [true,false]){
  assert.throws(()=>decode(wire('toc','',includeText),metadata),/Invalid heading content destination/);
 }
 const entry=decode(wire('toc','𐌰ies'),metadata);
 const [run,end]=entry.sections[0].blocks[0].spans;
 entry.sections[0].blocks[0].spans=[{...run,text:'𐌰',trail:'i'},{...run,text:'e',trail:'s'},end];
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 entry.sections[0].blocks[0].spans[1].trail='x';
 assert.throws(()=>validateHeadingContentDestinations(entry),/Invalid heading content destination/);
});
test('linked flag retains its heading destination without adding title text',()=>{
 const entry=decode(wire('toc','Aragonés'),metadata);
 const flag={kind:'link',text:'',target:'File:Flag of Aragon.svg',image:{file:'Flag of Aragon.svg',width_px:40}};
 const spans=entry.sections[0].blocks[0].spans;
 spans.unshift(flag);
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 for(const change of [{target:'File:Other.svg'},{kind:'text'},{text:'x'},{trail:'x'},{image:{...flag.image,map:{}}}]){
  spans[0]={...flag,...change};
  assert.throws(()=>validateHeadingContentDestinations(entry));
 }
});
test('linked heading allows one plain equals suffix beyond its DIV boundary',()=>{
 const entry=decode(wire('toc','Language'),metadata),section=entry.sections[0];
 const spans=section.blocks[0].spans;
 spans.unshift({kind:'link',text:'',target:'File:Flag.svg',image:{file:'Flag.svg',width_px:50}});
 spans.push({kind:'text',text:' ='});
 section.title='Language\n =';
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 for(const change of [{bold:true},{kind:'link',target:'Other'},{tooltip:'extra'},{text:' =='}]){
  spans[3]={kind:'text',text:' =',...change};
  section.title='Language\n'+spans[3].text;
  assert.throws(()=>validateHeadingContentDestinations(entry));
 }
 spans[3]={kind:'text',text:' ='};
 section.title='Language';
 assert.throws(()=>validateHeadingContentDestinations(entry));
 section.title='Language\n =';
 spans.shift();
 assert.throws(()=>validateHeadingContentDestinations(entry));
});
test('heading content destination rejects a repeated section object',()=>{
 const entry=decode(wire(),metadata);
 entry.sections.push(entry.sections[0]);
 assert.throws(()=>validateHeadingContentDestinations(entry),/Invalid heading content destination/);
});
test('heading content destination refuses malformed source-owner shapes before renderer effects',()=>{
 const entry=decode(wire(),metadata),original=structuredClone(entry);
 for(const mutate of [
  e=>e.sections[0].heading_content_destination=null,
  e=>e.sections[0].heading_content_destination='',
  e=>e.sections[0].heading_content_destination='Title',
  e=>e.sections.push(structuredClone(e.sections[0])),
  e=>e.sections[0].blocks[0].heading_content_destination='x',
  e=>e.sections[0].blocks[0].spans.at(-1).text='literal',
  e=>e.sections[0].blocks[0].spans.at(-1).classes='styled',
  e=>e.sections[0].blocks[0].spans.unshift({kind:'line_break',text:'\n'}),
  e=>e.sections[0].blocks[0].spans[0].audio_control={},
  e=>e.sections[0].heading_style={},
  e=>e.presentation_version='DPRb',
  e=>e.presentation_version='DPRc',
 ]){
  const bad=structuredClone(entry);mutate(bad);
  assert.throws(()=>validateHeadingContentDestinations(bad));
  assert.throws(()=>renderEntry(bad,()=>{throw Error('must not dispatch');}),/Invalid heading content destination/);
 }
 assert.deepEqual(entry,original);
});

test('heading content destination rejects legacy synthesized collisions before effects',()=>{
 const direct=()=>{const e=decode(wire(),metadata);delete e.presentation_version;delete e.presentation_features;return e;};
 const own=direct();own.sections[0].title='toc';own.sections[0].anchor='';
 own.sections[0].blocks[0].anchor='';own.sections[0].blocks[0].spans[0].text='toc';
 const sibling=direct();sibling.sections.push({level:1,title:'toc',anchor:'',anchor_fallback:'',blocks:[]});
 const nested=direct();nested.sections.push({level:1,title:'Other',anchor:'',anchor_fallback:'',blocks:[
  {kind:'heading',level:2,depth:0,anchor:'',anchor_fallback:'',spans:[{kind:'text',text:'toc'}]}
 ]});
 let effects=0;const previous=Object.getOwnPropertyDescriptor(globalThis,'document');
 Object.defineProperty(globalThis,'document',{configurable:true,get(){effects++;throw Error('DOM effect before refusal');}});
 try{
  for(const entry of [own,sibling,nested]){
   const before=structuredClone(entry);
   assert.throws(()=>renderEntry(entry,()=>{effects++;}),/Invalid heading content destination/);
   assert.deepEqual(entry,before);
  }
  assert.equal(effects,0);
 }finally{
  if(previous)Object.defineProperty(globalThis,'document',previous);else delete globalThis.document;
 }
 // A direct validator cannot presume absent legacy IDs; actual caller census is mandatory.
 assert.throws(()=>validateHeadingContentDestinations(direct()),/Invalid heading content destination/);
 assert.deepEqual([...validateHeadingContentDestinations(direct(),[])],['toc']);
 assert.throws(()=>validateHeadingContentDestinations(direct(),['toc']),/Invalid heading content destination/);
});

test('dated Inupiaq heading destinations preserve source-edge spacing across runs',()=>{
 const title='Icelandic (Please translate "Icelandic" here)';
 const entry=decode(wire('toc',title),metadata), section=entry.sections[0];
 const [plain,end]=section.blocks[0].spans;
 const runs=section.blocks[0].spans=[
  {...plain,text:' Icelandic '},{...plain,text:'(Please translate "Icelandic" '},
  {...plain,kind:'external_link',text:'here',target:'https://ik.wiktionary.org/'},
  {...plain,text:')'},{...plain,text:' '},end,
 ];
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 runs[0].text='\t\r\n\u00a0 Icelandic ';
 runs[3].text='';runs[3].trail=')\u00a0';
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
 for(const wrong of [title.replace(' (','  ('),title+' ',title.replace('here','there')]){
  section.title=wrong;
  assert.throws(()=>validateHeadingContentDestinations(entry),/Invalid heading content destination/);
 }
 section.title=title;runs[0].text='\u2003Icelandic ';
 assert.throws(()=>validateHeadingContentDestinations(entry),/Invalid heading content destination/);
 section.title=' \t';section.blocks[0].spans=[{...plain,text:' \t'},end];
 assert.deepEqual([...validateHeadingContentDestinations(entry)],['toc']);
});
