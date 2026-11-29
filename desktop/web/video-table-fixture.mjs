// Constructed finite wire/JSON controls; these values are not source authority.
import {neutralVideoTableFigure} from './video-table-layout.js';
export const control={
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

const px=value=>({unit:'px',value}),edges=()=>Object.fromEntries(['top','right','bottom','left'].map(s=>[s,px(0)]));
const margins=()=>Object.fromEntries(['top','right','bottom','left'].map(s=>[s,{length:px(0)}]));
const paint=()=>({foreground:{rgb:'#101010'},background:{transparent:{}},borders:Object.fromEntries(['top','right','bottom','left'].map(s=>[s,{none:{}}]))});
const font=()=>({metric:{font_scale:1,font_scale_basis:'normal_body',small:false,superscript:false,subscript:false,font_normalized:true,bold:false,italic:false,code:false,language:'id',classes:'',role:'normal',font_features:'normal',font_family:'sans_serif'},direction:'ltr',line_height:{normal:{}}});
export function tableLayout(){
  const wide={
    wrapper:{display:'table',collapse:'collapse',text_align:'center',font:font(),width:{auto:{}},max_width:{none:{}},min_width:px(0),box_sizing:'content_box',margins:margins(),padding:edges(),float_side:'right',clear:'right',paint:paint()},
    holder:{display:'inline',positioning:'static_flow',vertical_align:'baseline',font:font(),margins:edges(),padding:edges(),paint:paint(),containing_width:'figure_content_box'},
    media:{display:'inline',vertical_align:'baseline',font:font(),width:{auto:{}},height:{auto:{}},max_width:{length:{unit:'percent',value:100}},max_height:{none:{}},box_sizing:'content_box',containing_width:'figure_content_box',object_fit:'fill',margins:edges(),padding:edges(),paint:paint()},
    caption:{display:'table_caption',side:'bottom',width:{auto:{}},max_width:{none:{}},box_sizing:'content_box',text_align:'start',word_break:'normal',overflow_wrap:'anywhere',white_space:'normal',font:font(),margins:margins(),padding:edges(),paint:paint()},
    caption_before:{empty_box:{content:'empty_string',display:'block',positioning:'static_flow',resource:'none',width:px(15),height:px(11),box_sizing:'content_box',font:font(),margins:margins(),padding:edges(),float_side:'left',clear:'none',paint:paint()}}
  };
  const narrow=structuredClone(wide);narrow.wrapper.float_side='none';narrow.wrapper.margins.left={auto:{}};narrow.wrapper.margins.right={auto:{}};
  narrow.caption_before={absent:{}};
  return {table:{wide,max_width_px:639,narrow}};
}
export function tableFigure(){
  return {...neutralVideoTableFigure(),caption:[{kind:'text',text:'table video caption'}],
    video_content:{action:{kind:'link',text:'C dalam BISINDO.webm',target:'File:C dalam BISINDO.webm'},control:structuredClone(control),layout:tableLayout()}};
}
// Independent explicit field-order fixture writer. It deliberately permits bad
// values at mutation sites, so decoder refusal tests do not share its validator.
function writeLayout(layout,{byte,u32,f32,string,mark}){
  const tags=(v,names)=>byte(names.indexOf(v)),sides=['top','right','bottom','left'];
  const len=v=>{tags(v.unit,['px','em','percent']);f32(v.value);};
  const edges=v=>{for(const s of sides)len(v[s]);};
  const margins=v=>{for(const s of sides){const auto=Object.hasOwn(v[s],'auto');byte(auto?0:1);if(!auto)len(v[s].length);}};
  const dimension=v=>{const has=Object.hasOwn(v,'length');byte(has?1:0);if(has)len(v.length);};
  const color=v=>{const k=Object.keys(v)[0];tags(k,['transparent','rgb','light_dark']);if(k==='rgb')string(v[k]);else if(k==='light_dark'){string(v[k].light);string(v[k].dark);}};
  const paint=v=>{color(v.foreground);color(v.background);for(const s of sides){
    const k=Object.keys(v.borders[s])[0];mark('edges');tags(k,['none','hidden','solid','dotted','dashed']);
    if(k!=='none'&&k!=='hidden'){len(v.borders[s][k].width);color(v.borders[s][k].color);}
  }};
  const line=v=>{const k=Object.keys(v)[0];tags(k,['normal','multiplier','length']);if(k==='multiplier')f32(v[k]);else if(k==='length')len(v[k]);};
  const font=v=>{
    const m=v.metric;f32(m.font_scale);tags(m.font_scale_basis,['context','normal_body','css_px']);byte(+m.bold);byte(+m.italic);
    string(m.language);tags(m.font_features,['normal','seven_on']);
    if(m.font_family==='sans_serif')byte(0);else{byte(1);u32(m.font_family.stack.names.length);for(const n of m.font_family.stack.names)string(n);tags(m.font_family.stack.fallback,['sans_serif','serif','css_default']);}
    tags(v.direction,['ltr','rtl']);line(v.line_height);
  };
  const box=v=>tags(v,['content_box','border_box']),align=v=>tags(v,['start','end','left','center','right']);
  const float=v=>tags(v,['none','left','right']),clear=v=>tags(v,['none','left','right','both']),vertical=v=>tags(v,['baseline','middle','top']);
  const state=v=>{
    const w=v.wrapper;tags(w.display,['table']);tags(w.collapse,['collapse']);align(w.text_align);font(w.font);dimension(w.width);dimension(w.max_width);len(w.min_width);box(w.box_sizing);margins(w.margins);edges(w.padding);float(w.float_side);clear(w.clear);paint(w.paint);
    const h=v.holder;tags(h.display,['inline']);tags(h.positioning,['static_flow']);vertical(h.vertical_align);font(h.font);edges(h.margins);edges(h.padding);paint(h.paint);tags(h.containing_width,['figure_content_box']);
    const m=v.media;tags(m.display,['inline']);vertical(m.vertical_align);font(m.font);dimension(m.width);dimension(m.height);dimension(m.max_width);dimension(m.max_height);box(m.box_sizing);tags(m.containing_width,['figure_content_box']);tags(m.object_fit,['fill']);edges(m.margins);edges(m.padding);paint(m.paint);
    const c=v.caption;tags(c.display,['table_caption']);tags(c.side,['bottom']);dimension(c.width);dimension(c.max_width);box(c.box_sizing);align(c.text_align);tags(c.word_break,['normal','break_all','keep_all','break_word']);tags(c.overflow_wrap,['normal','break_word','anywhere']);tags(c.white_space,['normal']);font(c.font);margins(c.margins);edges(c.padding);paint(c.paint);
    const b=v.caption_before.empty_box;byte(b?1:0);
    if(b){tags(b.content,['empty_string']);tags(b.display,['block']);tags(b.positioning,['static_flow']);tags(b.resource,['none']);len(b.width);len(b.height);box(b.box_sizing);font(b.font);margins(b.margins);edges(b.padding);float(b.float_side);clear(b.clear);paint(b.paint);}
  };
  state(layout.table.wide);u32(layout.table.max_width_px);state(layout.table.narrow);
}
export function tableVideoWire({scope='section',word=0,videoByte=1,magic='DPRb',missing=false,band=null,layout=tableLayout()}={}){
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
    const tableVideo=!nest;
    offsets.tags??=[];offsets.tags.push(offset);byte(tableVideo?10:9);
    if(!tableVideo){byte(0);byte(0);byte(0);for(let i=0;i<12;i++)length(0);f32(1);length(16);for(let i=0;i<6;i++)byte(0);}
    span('C dalam BISINDO.webm','File:C dalam BISINDO.webm');
    if(nest){u32(0);byte(1);u32(1);block('figure');}
    else{listSpan('video caption');byte(0);}
    if(!tableVideo){byte(0);byte(0);} // plain9 caption alignment and frame minimum only
    const c=control;
    for(const v of [c.width_px,c.height_px,c.requested.start_ms,c.requested.end_ms,c.observed.start_ms,c.observed.end_ms])u32(v);
    string(c.poster_url);offsets.counts??=[];offsets.counts.push(offset);u32(c.sources.length);
    for(const s of c.sources){string(s.url);string(s.mime);string(s.transcode_key);u32(s.width_px);u32(s.height_px);}
    if(tableVideo){
      offsets.layouts??=[];offsets.layouts.push(offset);
      writeLayout(layout,{byte,u32,f32,string,mark:key=>{offsets[key]??=[];offsets[key].push(offset);}});return;
    }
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

export const metadata={title:'table video control',kind:'language',language:'Test',language_code:'und',source_edition:'idwiktionary'};
