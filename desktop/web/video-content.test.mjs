// Finite structural controls. These constructed objects do not grant source authority.
import test from 'node:test';
import assert from 'node:assert/strict';
import {decode} from './blob.js';
import {renderEntry} from './renderer.js';
import {validate} from './validate.js';
import {validateVideoControl,validateVideoContent,videoFileComponent,validateVideoHeader,validateVideoEntry,validateVideoBand} from './video-content.js';
const control={
  "width_px": 250,
  "height_px": 141,
  "requested": {
    "start_ms": 1000,
    "end_ms": 4000
  },
  "observed": {
    "start_ms": 1000,
    "end_ms": 1817
  },
  "poster_url": "https://thumb.wikimedia.org/wikipedia/commons/thumb/8/84/C_dalam_BISINDO.webm/250px-seek%3D1-C_dalam_BISINDO.webm.jpg?utm_source=id.wiktionary.org&utm_campaign=parser",
  "sources": [
    {
      "url": "https://upload.wikimedia.org/wikipedia/commons/transcoded/8/84/C_dalam_BISINDO.webm/C_dalam_BISINDO.webm.240p.vp9.webm#t=00:00:01,00:00:01.817",
      "mime": "video/webm; codecs=\"vp9, opus\"",
      "transcode_key": "240p.vp9.webm",
      "width_px": 426,
      "height_px": 240
    }
  ]
};
const content=()=>({action:{kind:'link',text:'C dalam BISINDO.webm',target:'File:C dalam BISINDO.webm'},control:structuredClone(control)});
test('video preserves requested and source-fragment bounds with an independent File action',()=>{
  const value=content(),before=structuredClone(value);
  validateVideoContent(value);
  assert.deepEqual(value,before);
  assert.equal(value.control.requested.end_ms,4000);
  assert.equal(value.control.observed.end_ms,1817);
  assert.equal(videoFileComponent('C dalam BISINDO.webm'),'C_dalam_BISINDO.webm');
  assert.equal(videoFileComponent('Č.webm'),'%C4%8C.webm');
});
test('video control rejects open MIME URL clip and source-owner shapes',()=>{
  const mutate=[
    c=>c.sources[0].mime='video/webm',
    c=>c.sources[0].mime+=';extra=x',
    c=>c.sources[0].url=c.sources[0].url.replace('upload.wikimedia.org','example.invalid'),
    c=>c.sources[0].url=c.sources[0].url.replace('upload.wikimedia.org','upload.wikimedia.org:443'),
    c=>c.sources[0].url=c.sources[0].url.replace('#','?x=1#'),
    c=>c.sources[0].url=c.sources[0].url.replace('01.817','04'),
    c=>c.sources[0].transcode_key='480p.vp9.webm',
    c=>c.sources.push(structuredClone(c.sources[0])),
    c=>c.poster_url+='&other=1',
    c=>c.poster_url+='\n',
    c=>c.poster_url=c.poster_url.replace('250px','251px'),
    c=>c.poster_url=c.poster_url.replace('8/84','8/85'),
    c=>c.observed.end_ms=4001,
    c=>c.observed.start_ms=0,
    c=>c.requested.end_ms=0x100000000,
    c=>c.width_px=0,
    c=>c.width_px=2.5,
    c=>c.autoplay=true,
    c=>c.sources[0].extra='unexpected',
    c=>delete c.requested,
  ];
  for(const change of mutate){const candidate=structuredClone(control);change(candidate);assert.throws(()=>validateVideoControl(candidate));}
});
test('video File action binds one authored UTF8 spelling without active span effects',()=>{
  const mutate=[
    v=>v.action.text='other.webm',
    v=>v.action.target='File:other.webm',
    v=>v.action.target='file:C dalam BISINDO.webm',
    v=>v.action.trail='suffix',
    v=>v.action.trail=null,
    v=>v.action.bold=true,
    v=>v.action.bold=null,
    v=>v.action.tooltip='hidden',
    v=>v.action.image={file:'C dalam BISINDO.webm'},
    v=>v.action.audio_control={presentation:'transport'},
    v=>v.action.inline_box_group={spans:[]},
    v=>v.action.target_fragment='clip',
    v=>v.action.extra=null,
    v=>v.extra=null,
  ];
  for(const change of mutate){const candidate=content();change(candidate);assert.throws(()=>validateVideoContent(candidate));}
  const decorated=content();decorated.action.role='normal';decorated.action.trail='';decorated.action.bold=false;decorated.action.tooltip=null;
  validateVideoContent(decorated);
  for(const file of ['C%20dalam.webm','C/dalam.webm','C\\dalam.webm','C\u0000.webm',' C.webm','C.webm '])
    assert.throws(()=>videoFileComponent(file));
});

test('DPRb is nine bytes and excludes every authored carrier recursively',()=>{
  assert.equal(validateVideoHeader(0,1),0);
  assert.equal(validateVideoHeader(0x80000000,1),0x80000000);
  for(const [word,cap] of [[0,0],[0,2],[2,1],[0x100000,1],[1,1],[0x100000000,1]])
    assert.throws(()=>validateVideoHeader(word,cap));
  const entry=()=>({presentation_version:'DPRb',presentation_features:0,sections:[{blocks:[{figure:{video_content:content()}}]}]});
  validateVideoEntry(entry());
  for(const carrier of [{box_height:{}},{principal_viewport:{}},{inline_box_group:{spans:[{audio_control:{presentation:'phonos_button'}}]}}]){
    const value=entry();value.references=[{blocks:[{table:{rows:[{cells:[carrier]}]}}]}];
    assert.throws(()=>validateVideoEntry(value));
  }
  const old=entry();old.presentation_version='DPRc';assert.throws(()=>validateVideoEntry(old));
  const missing=entry();missing.sections=[];assert.throws(()=>validateVideoEntry(missing));
  const debt=entry();debt.presentation_features=0x80000000;assert.throws(()=>validateVideoEntry(debt));
  const coexist=entry();coexist.presentation_features=0x80000000;
  coexist.sections[0].blocks.push({table:{caption_disclosure:{initially_collapsed:true}}});
  validateVideoEntry(coexist);
});


// A finite constructed wire, not the dated c page or a producer qualification.
function videoWire({scope='section',word=0,videoByte=1,magic='DPRb',missing=false,band=null}={}){
  const parts=[],offsets={};let offset=0;
  const put=b=>{parts.push(b);offset+=b.length;};
  const byte=v=>put(Buffer.from([v]));
  const u16=v=>{const b=Buffer.alloc(2);b.writeUInt16LE(v);put(b);};
  const u32=v=>{const b=Buffer.alloc(4);b.writeUInt32LE(v);put(b);};
  const f32=v=>{const b=Buffer.alloc(4);b.writeFloatLE(v);put(b);};
  const string=v=>{const b=Buffer.from(v);u32(b.length);put(b);};
  const length=v=>{byte(0);f32(v);};
  const span=(text,target='')=>{
    byte(target?1:0);byte(0);byte(0);
    for(const v of [text,target,'','','','',''])string(v);
    // foreground/background/font/image/fragment/tooltip/ruby/padding/action
    for(let i=0;i<9;i++)byte(0);
  };
  const listSpan=text=>{u32(1);span(text);};
  const figure=nest=>{
    offsets.tags??=[];offsets.tags.push(offset);byte(9);byte(0);byte(0);byte(0);
    for(let i=0;i<12;i++)length(0);
    f32(1);length(16);
    for(let i=0;i<6;i++)byte(0);
    span('C dalam BISINDO.webm','File:C dalam BISINDO.webm');
    if(nest){u32(0);byte(1);u32(1);block('figure');}
    else{listSpan('video caption');byte(0);}
    byte(0);byte(0); // caption alignment, common frame minimum
    const c=control;
    for(const v of [c.width_px,c.height_px,c.requested.start_ms,c.requested.end_ms,c.observed.start_ms,c.observed.end_ms])u32(v);
    string(c.poster_url);offsets.counts??=[];offsets.counts.push(offset);u32(c.sources.length);
    for(const s of c.sources){string(s.url);string(s.mime);string(s.transcode_key);u32(s.width_px);u32(s.height_px);}
    offsets.tails??=[];offsets.tails.push(offset);byte(band?1:0);
    if(band){
      u32(band.max_width_px);byte(['none','left','right'].indexOf(band.float_side));
      for(const side of ['top','right','bottom','left']){
        const margin=band.margins[side];byte(Object.hasOwn(margin,'auto')?0:1);
        if(Object.hasOwn(margin,'length')){byte(margin.length.unit==='px'?0:1);f32(margin.length.value);}
      }
      byte(['none','left','right','both'].indexOf(band.clear));
    }
  };
  const table=disclosure=>{
    byte(disclosure?0x40:1);byte(0);listSpan('Table caption');
    u32(1);u32(1);byte(1);u16(1);u16(1);byte(0);u32(0);byte(0);
    byte(1);u32(1);block('figure');byte(0); // blocks, absent CellStyle
    byte(0);byte(0); // absent TableStyle/caption_blocks
    if(disclosure){byte(1);string('Tèmprakin');string('Gulung');}
  };
  const block=kind=>{
    byte(kind==='table'||kind==='disclosure'?12:0);byte(0);byte(0);u32(0);byte(0);string('');string('');
    if(kind==='table'||kind==='disclosure')table(kind==='disclosure');else byte(0);
    string('');string('');byte(0);byte(0); // no table/anchors/alignment/style
    if(kind==='flow'){
      byte(0);byte(1);u32(1);byte(2); // flow with one bidi scope
      byte(0);byte(1);byte(0);byte(0);u32(1);byte(1);figure(false);
    }else{
      if(kind==='figure'||kind==='caption')figure(kind==='caption');else byte(0);
      byte(0);
    }
  };
  put(Buffer.from(magic));u32(word);byte(videoByte);
  u32(0);u32(scope==='reference'?0:1);
  if(scope!=='reference'){byte(2);string('Test');string('');string('');u32(1);block(missing?'empty':scope==='caption'?'caption':scope==='flow'?'flow':scope==='table'?'table':scope==='disclosure'?'disclosure':'figure');}
  u32(0);u32(0);u32(0); // preamble, lexemes, other_sections
  u32(scope==='reference'?1:0);
  if(scope==='reference'){byte(0);u32(1);u32(1);string('');string('');u32(0);byte(1);u32(1);block('figure');}
  u32(0);byte(0); // media, mandatory pending-feature byte
  return {bytes:Buffer.concat(parts),offsets};
}
const metadata={title:'video control',kind:'language',language:'Test',language_code:'und',source_edition:'idwiktionary'};
test('DPRb Figure9 decodes the complete common tail and ordered Control at body9',()=>{
  for(const scope of ['section','flow','reference','caption','table','disclosure']){
    const word=scope==='disclosure'?0x80000000:0;
    const {bytes}=videoWire({scope,word}),entry=decode(bytes,metadata);
    assert.equal(entry.presentation_version,'DPRb');assert.equal(entry.presentation_features,word);
    validate({schema:'dict.results.v1',entries:[entry]});
    assert.equal(validateVideoEntry(entry),word);
    const figures=[];const visit=v=>{if(v&&typeof v==='object'){if(v.video_content)figures.push(v);for(const child of Object.values(v))visit(child);}};visit(entry);
    assert.equal(figures.length,scope==='caption'?2:1);
    for(const figure of figures){
      assert.equal(figure.video_content.action.target,'File:C dalam BISINDO.webm');
      assert.deepEqual(figure.video_content.control,control);
      assert(!Object.hasOwn(figure,'image_span'));assert(!Object.hasOwn(figure,'sizing'));
    }
  }
});
test('DPRb rejects old magic tag9 short headers stale flags source bounds and trailing bytes',()=>{
  const {bytes,offsets}=videoWire();
  for(let n=0;n<9;n++)assert.throws(()=>decode(bytes.subarray(0,n),metadata));
  for(const cap of [0,2,8,255]){const b=Buffer.from(bytes);b[8]=cap;assert.throws(()=>decode(b,metadata));}
  for(const magic of ['DPRa','DPRc','DPRV']){
    const b=Buffer.concat([Buffer.from(magic),bytes.subarray(4,magic==='DPRa'?8:magic==='DPRV'?4:9),bytes.subarray(9)]);
    if(magic==='DPRa')b.writeUInt32LE(0x80000000,4);
    assert.throws(()=>decode(b,metadata),/figure discriminator/i);
  }
  for(const word of [2,0x80000000,0x100000,0x1000]){
    const b=Buffer.from(bytes);b.writeUInt32LE(word,4);assert.throws(()=>decode(b,metadata));
  }
  for(const count of [0,9,0x100001,0xffffffff]){
    const b=Buffer.from(bytes);b.writeUInt32LE(count,offsets.counts[0]);assert.throws(()=>decode(b,metadata));
  }
  for(const n of [1,2,4,8,20,80])assert.throws(()=>decode(bytes.subarray(0,bytes.length-n),metadata));
  assert.throws(()=>decode(Buffer.concat([bytes,Buffer.from([0])]),metadata));
  assert.throws(()=>decode(videoWire({missing:true}).bytes,metadata),/video.*census/i);
});
test('DPRb JSON version and exclusive Figure arms are presence-aware',()=>{
  const entry=decode(videoWire().bytes,metadata),figure=entry.sections[0].blocks[0].figure;
  for(const key of ['image_span','missing_content','sizing','intrinsic_size','table_caption_layout','block_media_layout']){
    const changed=structuredClone(entry);changed.sections[0].blocks[0].figure[key]=null;
    assert.throws(()=>validate({schema:'dict.results.v1',entries:[changed]}),key);
  }
  for(const version of [98,'DPRa','DPRc',null]){
    const changed=structuredClone(entry);changed.presentation_version=version;assert.throws(()=>validateVideoEntry(changed));
  }
  for(const features of [null,-1,0x100000000,1.5,'0']){
    const changed=structuredClone(entry);changed.presentation_features=features;assert.throws(()=>validateVideoEntry(changed));
  }
  const absent=structuredClone(figure);absent.video_content=null;
  const changed=structuredClone(entry);changed.sections[0].blocks[0].figure=absent;assert.throws(()=>validateVideoEntry(changed));
});


const narrowBand=()=>({max_width_px:639,float_side:'none',margins:{
  top:{length:{unit:'px',value:0}},right:{auto:{}},
  bottom:{length:{unit:'px',value:0}},left:{auto:{}},
},clear:'both'});
test('video responsive band retains numeric zero and auto as distinct complete values',()=>{
  const band=narrowBand(),before=structuredClone(band);validateVideoBand(band);assert.deepEqual(band,before);
  for(const mutate of [
    b=>b.max_width_px=-1,b=>b.max_width_px=1.5,b=>b.max_width_px=0x100000000,
    b=>b.float_side='center',b=>b.clear=null,b=>delete b.clear,b=>b.following_rules=[],
    b=>b.width={auto:{}},b=>b.margins.left=null,b=>b.margins.right.auto.value=0,
    b=>b.margins.top={auto:{},length:{unit:'px',value:0}},
    b=>b.margins.top.length.value=Infinity,b=>b.margins.top.length.unit='percent',
  ]){
    const changed=narrowBand();mutate(changed);assert.throws(()=>validateVideoBand(changed));
  }
  const signed=narrowBand();signed.margins.left={length:{unit:'em',value:-.5}};validateVideoBand(signed);
  const value=content();value.screen_max_width=narrowBand();validateVideoContent(value);
  value.screen_max_width=null;assert.throws(()=>validateVideoContent(value));
});
test('Figure9 required responsive tail is strict and old static video wire is truncated',()=>{
  for(const band of [null,narrowBand()]){
    const {bytes,offsets}=videoWire({band}),entry=decode(bytes,metadata);
    const value=entry.sections[0].blocks[0].figure.video_content;
    if(band)assert.deepEqual(value.screen_max_width,band);
    else assert(!Object.hasOwn(value,'screen_max_width'));
    const tail=offsets.tails[0];
    for(const byte of [2,8,255]){const changed=Buffer.from(bytes);changed[tail]=byte;assert.throws(()=>decode(changed,metadata));}
    const omitted=Buffer.concat([bytes.subarray(0,tail),bytes.subarray(tail+1)]);
    assert.throws(()=>decode(omitted,metadata));
  }
  const {bytes,offsets}=videoWire({band:narrowBand()}),tail=offsets.tails[0];
  const wrongFloat=Buffer.from(bytes);wrongFloat[tail+5]=3;assert.throws(()=>decode(wrongFloat,metadata));
  const wrongMargin=Buffer.from(bytes);wrongMargin[tail+6]=2;assert.throws(()=>decode(wrongMargin,metadata));
});

test('Figure9 rejects framed format with either responsive tail',()=>{
  for(const band of [null,narrowBand()]){
    const {bytes,offsets}=videoWire({band}),at=offsets.tags[0]+1;
    assert.equal(bytes[at],0);
    assert.equal(decode(bytes,metadata).sections[0].blocks[0].figure.format,'thumbnail');
    const changed=Buffer.from(bytes);changed[at]=1;
    assert.throws(()=>decode(changed,metadata),/Video figure requires thumbnail format/);
  }
});
test('Figure9 framed JSON refuses before DOM action or resource effects',()=>{
  const descriptor=Object.getOwnPropertyDescriptor(globalThis,'document');
  const reachedDOM=new Error('validated entry reached DOM');
  let domReads=0,callbacks=0;
  const effect=()=>{callbacks++;throw Error('unexpected action or resource effect');};
  Object.defineProperty(globalThis,'document',{configurable:true,get(){domReads++;throw reachedDOM;}});
  try{
    for(const band of [null,narrowBand()]){
      const entry=decode(videoWire({band}).bytes,metadata);
      const settings={allowVideo:true,allowAudio:true,allowImages:true};
      domReads=0;callbacks=0;
      assert.throws(()=>renderEntry(entry,effect,settings,effect,effect,effect),error=>error===reachedDOM);
      assert.equal(domReads,1);assert.equal(callbacks,0);
      const changed=structuredClone(entry);
      changed.sections[0].blocks[0].figure.format='framed';
      domReads=0;
      assert.throws(()=>renderEntry(changed,effect,settings,effect,effect,effect),/Invalid compiled rich content/);
      assert.equal(domReads,0);assert.equal(callbacks,0);
    }
  }finally{
    if(descriptor)Object.defineProperty(globalThis,'document',descriptor);
    else delete globalThis.document;
  }
});
