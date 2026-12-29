import test from 'node:test';
import assert from 'node:assert/strict';
import {decode} from './blob.js';
import {renderEntry} from './renderer.js';
import {videoControlView} from './media.js';
import {validate} from './validate.js';
import {validateVideoContent,validateVideoEntry,videoEntryCensus} from './video-content.js';
import {validateVideoTableLayout,validateVideoTableFigure,readVideoTableLayout,videoTableState,videoTableStyles} from './video-table-layout.js';
import {validateVideoTableWebLayout} from './video-table-view.js';
import {tableLayout,tableFigure,tableVideoWire,metadata} from './video-table-fixture.mjs';

const entry=()=>({presentation_version:'DPRb',presentation_features:0,sections:[{blocks:[{figure:tableFigure()}]}]});
function figures(value,out=[]){
  if(value&&typeof value==='object'){
    if(value.video_content)out.push(value);
    for(const child of Object.values(value))figures(child,out);
  }
  return out;
}
test('Figure10 reads action caption Control and complete states without common geometry or plain9 tail',()=>{
  for(const scope of ['section','table','flow','reference','caption','disclosure']){
    const word=scope==='disclosure'?0x80000000:0;
    const result=decode(tableVideoWire({scope,word}).bytes,metadata);
    validate({schema:'dict.results.v1',entries:[result]});
    assert.equal(validateVideoEntry(result),word);
    const found=figures(result),tables=found.filter(f=>f.video_content.layout);
    assert.equal(tables.length,1);assert.equal(found.length,scope==='caption'?2:1);
    assert.deepEqual(tables[0].video_content.layout,tableLayout());
    validateVideoTableFigure(tables[0]);assert.equal(tables[0].video_content.action.target,'File:C dalam BISINDO.webm');
    assert.equal(tables[0].video_content.control.requested.end_ms,4000);
    assert.equal(tables[0].video_content.control.observed.end_ms,1817);
  }
});
test('Table video compact Font preserves family features direction and independent complete values',()=>{
  const layout=tableLayout(),f=layout.table.narrow.caption.font;
  f.metric.font_scale=14;f.metric.font_scale_basis='css_px';f.metric.bold=true;f.metric.italic=true;
  f.metric.language='ar';f.metric.font_features='seven_on';
  f.metric.font_family={stack:{names:['Example Face'],fallback:'serif'}};f.direction='rtl';f.line_height={multiplier:1.5};
  layout.table.narrow.media.height={length:{unit:'px',value:133}};
  layout.table.narrow.media.max_width={length:{unit:'percent',value:90}};
  const result=figures(decode(tableVideoWire({layout}).bytes,metadata))[0].video_content.layout;
  assert.deepEqual(result,layout);
});
test('Table static_flow creates no inherited positioned debt and stale header bit refuses',()=>{
  const value=entry();assert.equal(videoEntryCensus(value).positioned,false);assert.equal(validateVideoEntry(value),0);
  const wire=tableVideoWire({word:0x100}).bytes;assert.throws(()=>decode(wire,metadata));
  value.sections[0].blocks.push({container:{style:{positioning:'relative_auto'},blocks:[]}});
  value.presentation_features=0x100;assert.equal(videoEntryCensus(value).positioned,true);assert.equal(validateVideoEntry(value),0x100);
});
test('Table dashed edges refuse in every wide narrow and generated paint even with positioned capability',()=>{
  for(const band of ['wide','narrow'])for(const owner of ['wrapper','holder','media','caption','before'])for(const side of ['top','right','bottom','left']){
    const layout=tableLayout();
    if(owner==='before'&&!layout.table[band].caption_before.empty_box)
      layout.table[band].caption_before=structuredClone(layout.table.wide.caption_before);
    const p=owner==='before'?layout.table[band].caption_before.empty_box.paint:layout.table[band][owner].paint;
    p.borders[side]={dashed:{width:{unit:'px',value:1},color:{rgb:'#000000'}}};
    assert.throws(()=>validateVideoTableLayout(layout));
    for(const word of [0,0x100])assert.throws(()=>decode(tableVideoWire({layout,word}).bytes,metadata));
  }
});
test('Figure10 rejects old magic unknown discriminator malformed state and truncated table body',()=>{
  const {bytes,offsets}=tableVideoWire();
  for(const magic of ['DPRa','DPRc']){
    const changed=Buffer.concat([Buffer.from(magic),bytes.subarray(4,magic==='DPRa'?8:9),bytes.subarray(9)]);
    if(magic==='DPRa')changed.writeUInt32LE(0x80000000,4);
    assert.throws(()=>decode(changed,metadata));
  }
  const changed=Buffer.from(bytes);changed[offsets.tags[0]]=11;assert.throws(()=>decode(changed,metadata));
  for(const edge of offsets.edges){const bad=Buffer.from(bytes);bad[edge]=4;assert.throws(()=>decode(bad,metadata));}
  for(const cut of [0,1,3,12,100,400]){
    const n=offsets.layouts[0]+cut;assert.throws(()=>decode(bytes.subarray(0,n),metadata));
  }
  assert.throws(()=>decode(Buffer.concat([bytes,Buffer.from([0])]),metadata));
  assert.throws(()=>readVideoTableLayout({charge(){throw Error('budget');}}),/budget/);
  let budget=50;const layout=tableLayout();assert.throws(()=>validateVideoTableLayout(layout,()=>{if(--budget<0)throw Error('budget');}),/budget/);
});
test('Table JSON refuses absent null unknown double authority and nonneutral negative zero',()=>{
  for(const mutate of [
    f=>f.margins.top.value=-0,f=>f.image_insets.left.value=1,f=>f.caption_font_scale=2,
    f=>f.frame_background={kind:'rgb',value:'#000000'},f=>f.caption_text_align='left',
    f=>f.frame_min_width={unit:'px',value:0},f=>f.video_content.screen_max_width={},
    f=>f.video_content.layout=null,f=>f.video_content.layout.extra={},
    f=>delete f.video_content.layout.table.narrow,f=>f.video_content.layout.table.narrow.holder.positioning='relative',
    f=>f.video_content.layout.table.wide.caption_before={absent:{},empty_box:{}},
    f=>f.video_content.layout.table.wide.media.height={length:{unit:'percent',value:50}},
    f=>f.video_content.layout.table.wide.media.font.metric.font_normalized=false,
    f=>f.video_content.layout.table.wide.media.font.metric.font_scale_basis='context',
    f=>f.video_content.layout.table.wide.media.font.metric.language='',
  ]){
    const figure=tableFigure();mutate(figure);assert.throws(()=>{validateVideoContent(figure.video_content);validateVideoTableFigure(figure);});
  }
});
test('Table inherited census still refuses authored carriers in real captions references and nested content',()=>{
  for(const carrier of [{box_height:{}},{principal_viewport:{}},{inline_box_group:{spans:[{audio_control:{presentation:'phonos_button'}}]}}]){
    for(const place of ['caption','reference']){
      const e=entry();
      if(place==='caption')e.sections[0].blocks[0].figure.caption_blocks=[carrier];
      else e.references=[{blocks:[carrier]}];
      assert.throws(()=>validateVideoEntry(e));
    }
  }
});
test('Table complete state projection preserves fractional boundary auto margins clear media sizing and empty decoration',()=>{
  const layout=tableLayout(),before=structuredClone(layout);
  assert.equal(videoTableState(layout,639),layout.table.narrow);
  for(const width of [639.001,640])assert.equal(videoTableState(layout,width),layout.table.wide);
  for(const width of [-1,NaN,Infinity])assert.throws(()=>videoTableState(layout,width));
  const wide=videoTableStyles(layout.table.wide),narrow=videoTableStyles(layout.table.narrow);
  assert.equal(wide.wrapper.display,'table');assert.equal(wide.wrapper.width,'auto');assert.equal(wide.wrapper.float,'right');
  assert.equal(narrow.wrapper.float,'none');assert.equal(narrow.wrapper.clear,'right');
  assert.equal(narrow.wrapper['margin-top'],'0px');assert.equal(narrow.wrapper['margin-left'],'auto');
  assert.equal(wide.media.height,'auto');assert.equal(wide.media['max-width'],'100%');
  assert.equal(wide.caption.display,'table-caption');assert.equal(wide.caption['caption-side'],'bottom');
  assert.equal(wide.before.content,'""');assert.equal(narrow.before.content,'none');
  assert.deepEqual(layout,before);
});
test('Table independent generated language refuses at Web boundary before DOM or media effects',()=>{
  const layout=tableLayout();validateVideoTableWebLayout(layout);
  layout.table.wide.caption_before.empty_box.font.metric.language='ja';
  validateVideoTableLayout(layout);assert.throws(()=>validateVideoTableWebLayout(layout),/language/);
});

test('Table unsupported projection and decoration fail before DOM action or resource effects',()=>{
  const content=tableFigure().video_content;
  assert.throws(()=>videoControlView(content,{allowVideo:true},'idwiktionary'),/qualified Figure projection/);
  assert.throws(()=>videoControlView(content,{allowVideo:true},'idwiktionary',{}),/qualified Figure projection/);
  const decoded=decode(tableVideoWire().bytes,metadata);
  figures(decoded)[0].video_content.layout.table.wide.caption_before.empty_box.font.metric.language='ja';
  // The Node control has no DOM. A ReferenceError would expose late validation.
  assert.throws(()=>renderEntry(decoded,()=>{throw Error('action effect');},{allowVideo:true}),/language/);
});
