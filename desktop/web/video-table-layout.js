import {validateFontFamily,fontFamilyCSS} from './font-family.js';

const bad=()=>{throw Error('Invalid table video layout');};
const sides=['top','right','bottom','left'];
const aligns=['start','end','left','center','right'];
const floatSides=['none','left','right'],clears=['none','left','right','both'];
const boxes=['content_box','border_box'],vertical=['baseline','middle','top'];
const scalar=v=>typeof v==='string'&&!/\u0000|[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(v);
function record(v,keys,charge=()=>{}){
  if(!v||typeof v!=='object'||Array.isArray(v)||Object.keys(v).length!==keys.length||
     keys.some(k=>!Object.hasOwn(v,k)))bad();
  charge();return v;
}
function one(v,keys,charge=()=>{}){
  if(!v||typeof v!=='object'||Array.isArray(v)||Object.keys(v).length!==1)bad();
  const k=Object.keys(v)[0];if(!keys.includes(k))bad();charge();return k;
}
const member=(v,values)=>{if(!values.includes(v))bad();};
const number=(v,signed=false)=>{if(typeof v!=='number'||!Number.isFinite(v)||Math.abs(v)>3.4028234663852886e38||!signed&&v<0)bad();};
const uint=v=>{if(!Number.isInteger(v)||v<0||v>0xffffffff)bad();};
function length(v,width=false,signed=false,c=()=>{}){
  record(v,['unit','value'],c);member(v.unit,width?['px','em','percent']:['px','em']);number(v.value,signed);
}
function edges(v,c){record(v,sides,c);for(const s of sides)length(v[s],false,false,c);}
function margins(v,c){
  record(v,sides,c);
  for(const s of sides){const k=one(v[s],['auto','length'],c);if(k==='auto')record(v[s][k],[],c);else length(v[s][k],false,true,c);}
}
function dimension(v,limit,percent,c){
  const k=one(v,[limit?'none':'auto','length'],c);
  if(k==='length'){length(v[k],true,false,c);if(!percent&&v[k].unit==='percent')bad();}
  else record(v[k],[],c);
}
function color(v,c){
  const k=one(v,['transparent','rgb','light_dark'],c),rgb=x=>{if(typeof x!=='string'||!/^#[0-9a-f]{6}$/.test(x))bad();};
  if(k==='transparent')record(v[k],[],c);
  else if(k==='rgb')rgb(v[k]);
  else {record(v[k],['light','dark'],c);rgb(v[k].light);rgb(v[k].dark);}
}
function paint(v,c){
  record(v,['foreground','background','borders'],c);color(v.foreground,c);color(v.background,c);record(v.borders,sides,c);
  for(const s of sides){
    // This initial video arm refuses dashed even when a real positioned owner
    // elsewhere elects the generic inherited feature. No capability laundering.
    const edge=v.borders[s],k=one(edge,['none','hidden','solid','dotted'],c);
    if(k==='none'||k==='hidden')record(edge[k],[],c);
    else {record(edge[k],['width','color'],c);length(edge[k].width,false,false,c);color(edge[k].color,c);}
  }
}
function lineHeight(v,c){
  const k=one(v,['normal','multiplier','length'],c);
  if(k==='normal')record(v[k],[],c);else if(k==='multiplier')number(v[k]);else length(v[k],false,false,c);
}
function font(v,c){
  record(v,['metric','direction','line_height'],c);
  const m=record(v.metric,['font_scale','font_scale_basis','small','superscript','subscript','font_normalized','bold','italic','code','language','classes','role','font_features','font_family'],c);
  number(m.font_scale);if(m.font_scale<=0)bad();member(m.font_scale_basis,['normal_body','css_px']);
  if(m.font_normalized!==true||m.small!==false||m.superscript!==false||m.subscript!==false||m.code!==false||
     typeof m.bold!=='boolean'||typeof m.italic!=='boolean'||m.classes!==''||m.role!=='normal')bad();
  if(!scalar(m.language)||!m.language||new TextEncoder().encode(m.language).length>128)bad();
  member(m.font_features,['normal','seven_on']);validateFontFamily(m.font_family);
  c();if(typeof m.font_family==='object'){c();for(const unused of m.font_family.stack.names)c();}
  member(v.direction,['ltr','rtl']);lineHeight(v.line_height,c);
}
function state(v,c){
  record(v,['wrapper','holder','media','caption','caption_before'],c);
  const w=record(v.wrapper,['display','collapse','text_align','font','width','max_width','min_width','box_sizing','margins','padding','float_side','clear','paint'],c);
  member(w.display,['table']);member(w.collapse,['collapse']);member(w.text_align,aligns);font(w.font,c);
  dimension(w.width,false,true,c);dimension(w.max_width,true,true,c);length(w.min_width,false,false,c);
  member(w.box_sizing,boxes);margins(w.margins,c);edges(w.padding,c);member(w.float_side,floatSides);member(w.clear,clears);paint(w.paint,c);
  const h=record(v.holder,['display','positioning','vertical_align','font','margins','padding','paint','containing_width'],c);
  member(h.display,['inline']);member(h.positioning,['static_flow']);member(h.vertical_align,vertical);font(h.font,c);
  edges(h.margins,c);edges(h.padding,c);paint(h.paint,c);member(h.containing_width,['figure_content_box']);
  const m=record(v.media,['display','vertical_align','font','width','height','max_width','max_height','box_sizing','containing_width','object_fit','margins','padding','paint'],c);
  member(m.display,['inline']);member(m.vertical_align,vertical);font(m.font,c);
  dimension(m.width,false,true,c);dimension(m.height,false,false,c);dimension(m.max_width,true,true,c);dimension(m.max_height,true,false,c);
  member(m.box_sizing,boxes);member(m.containing_width,['figure_content_box']);member(m.object_fit,['fill']);edges(m.margins,c);edges(m.padding,c);paint(m.paint,c);
  const p=record(v.caption,['display','side','width','max_width','box_sizing','text_align','word_break','overflow_wrap','white_space','font','margins','padding','paint'],c);
  member(p.display,['table_caption']);member(p.side,['bottom']);dimension(p.width,false,true,c);dimension(p.max_width,true,true,c);
  member(p.box_sizing,boxes);member(p.text_align,aligns);member(p.word_break,['normal','break_all','keep_all','break_word']);
  member(p.overflow_wrap,['normal','break_word','anywhere']);member(p.white_space,['normal']);font(p.font,c);margins(p.margins,c);edges(p.padding,c);paint(p.paint,c);
  const before=one(v.caption_before,['absent','empty_box'],c);
  if(before==='absent')record(v.caption_before.absent,[],c);
  else{
    const b=record(v.caption_before.empty_box,['content','display','positioning','resource','width','height','box_sizing','font','margins','padding','float_side','clear','paint'],c);
    member(b.content,['empty_string']);member(b.display,['block']);member(b.positioning,['static_flow']);member(b.resource,['none']);
    length(b.width,false,false,c);length(b.height,false,false,c);member(b.box_sizing,boxes);font(b.font,c);
    margins(b.margins,c);edges(b.padding,c);member(b.float_side,floatSides);member(b.clear,clears);paint(b.paint,c);
  }
}
export function validateVideoTableLayout(layout,charge=()=>{}){
  record(layout,['table'],charge);const t=record(layout.table,['wide','max_width_px','narrow'],charge);
  uint(t.max_width_px);state(t.wide,charge);state(t.narrow,charge);return layout;
}
export function videoTableState(layout,viewport){
  validateVideoTableLayout(layout);
  if(typeof viewport!=='number'||!Number.isFinite(viewport)||viewport<0)bad();
  return viewport<=layout.table.max_width_px?layout.table.narrow:layout.table.wide;
}
export function neutralVideoTableFigure(){
  const zero=()=>({unit:'px',value:0}),e=()=>Object.fromEntries(sides.map(s=>[s,zero()]));
  return {format:'thumbnail',placement:'none',clear:'none',margins:e(),image_insets:e(),caption_padding:e(),
    caption_font_scale:1,caption_line_height:zero(),frame_background:{kind:'transparent'},frame_border:{kind:'none'},
    image_background:{kind:'transparent'},image_border:{kind:'none'},caption_foreground:{kind:'transparent'},caption_background:{kind:'transparent'}};
}
export function validateVideoTableFigure(figure){
  validateVideoTableLayout(figure.video_content.layout);
  if(Object.hasOwn(figure.video_content,'screen_max_width')||figure.format!=='thumbnail'||figure.placement!=='none'||figure.clear!=='none'||figure.caption_font_scale!==1)bad();
  const zero=v=>{record(v,['unit','value']);if(v.unit!=='px'||!Object.is(v.value,0))bad();};
  for(const key of ['margins','image_insets','caption_padding']){record(figure[key],sides);for(const s of sides)zero(figure[key][s]);}
  zero(figure.caption_line_height);
  for(const key of ['frame_background','image_background','caption_foreground','caption_background']){
    record(figure[key],['kind']);if(figure[key].kind!=='transparent')bad();
  }
  for(const key of ['frame_border','image_border']){record(figure[key],['kind']);if(figure[key].kind!=='none')bad();}
  for(const key of ['intrinsic_size','frame_min_width','table_caption_layout','block_media_layout','caption_text_align'])
    if(figure[key]!=null)bad();
  for(const key of ['image_span','missing_content','sizing'])if(Object.hasOwn(figure,key))bad();
  return figure;
}

// Fixed helpers mirror the selected core Figure10 contract. This is not a
// reflected schema or JSON-in-wire. Font deliberately uses the compact order.
export function readVideoTableLayout(r){
  const tag=values=>{const n=r.byte();if(n>=values.length)bad();return values[n];};
  const bool=()=>{const n=r.byte();if(n>1)bad();return n===1;};
  const rec=fn=>{r.charge();return fn();};
  const str=max=>r.string(max);
  const len=(width=false)=>rec(()=>({unit:tag(width?['px','em','percent']:['px','em']),value:r.f32()}));
  const edge=()=>rec(()=>Object.fromEntries(sides.map(s=>[s,len()])));
  const margin=()=>rec(()=>Object.fromEntries(sides.map(s=>[s,rec(()=>bool()?{length:len()}:{auto:{}})])));
  const dim=limit=>rec(()=>bool()?{length:len(true)}:{[limit?'none':'auto']:{}});
  const col=()=>rec(()=>{
    const k=tag(['transparent','rgb','light_dark']);
    return {[k]:k==='transparent'?{}:k==='rgb'?str(7):rec(()=>({light:str(7),dark:str(7)}))};
  });
  const border=()=>rec(()=>{
    const k=tag(['none','hidden','solid','dotted']);
    return {[k]:k==='none'||k==='hidden'?{}:rec(()=>({width:len(),color:col()}))};
  });
  const ink=()=>rec(()=>({foreground:col(),background:col(),borders:rec(()=>Object.fromEntries(sides.map(s=>[s,border()])))}));
  const family=()=>rec(()=>{
    if(!bool())return 'sans_serif';
    const n=r.u32();if(n>16)bad();
    const names=Array.from({length:n},()=>{r.charge();return str(128);});
    return {stack:rec(()=>({names,fallback:tag(['sans_serif','serif','css_default'])}))};
  });
  const line=()=>rec(()=>{
    const k=tag(['normal','multiplier','length']);return {[k]:k==='normal'?{}:k==='multiplier'?r.f32():len()};
  });
  const face=()=>rec(()=>{
    const metric=rec(()=>({font_scale:r.f32(),font_scale_basis:tag(['context','normal_body','css_px']),
      small:false,superscript:false,subscript:false,font_normalized:true,bold:bool(),italic:bool(),code:false,
      language:str(128),classes:'',role:'normal',font_features:tag(['normal','seven_on']),font_family:family()}));
    return {metric,direction:tag(['ltr','rtl']),line_height:line()};
  });
  const wrapper=()=>rec(()=>({display:tag(['table']),collapse:tag(['collapse']),text_align:tag(aligns),font:face(),
    width:dim(false),max_width:dim(true),min_width:len(),box_sizing:tag(boxes),margins:margin(),padding:edge(),
    float_side:tag(floatSides),clear:tag(clears),paint:ink()}));
  const holder=()=>rec(()=>({display:tag(['inline']),positioning:tag(['static_flow']),vertical_align:tag(vertical),
    font:face(),margins:edge(),padding:edge(),paint:ink(),containing_width:tag(['figure_content_box'])}));
  const media=()=>rec(()=>({display:tag(['inline']),vertical_align:tag(vertical),font:face(),width:dim(false),height:dim(false),
    max_width:dim(true),max_height:dim(true),box_sizing:tag(boxes),containing_width:tag(['figure_content_box']),
    object_fit:tag(['fill']),margins:edge(),padding:edge(),paint:ink()}));
  const caption=()=>rec(()=>({display:tag(['table_caption']),side:tag(['bottom']),width:dim(false),max_width:dim(true),
    box_sizing:tag(boxes),text_align:tag(aligns),word_break:tag(['normal','break_all','keep_all','break_word']),
    overflow_wrap:tag(['normal','break_word','anywhere']),white_space:tag(['normal']),font:face(),margins:margin(),padding:edge(),paint:ink()}));
  const before=()=>rec(()=>{
    if(!bool())return {absent:{}};
    return {empty_box:rec(()=>({content:tag(['empty_string']),display:tag(['block']),positioning:tag(['static_flow']),resource:tag(['none']),
      width:len(),height:len(),box_sizing:tag(boxes),font:face(),margins:margin(),padding:edge(),
      float_side:tag(floatSides),clear:tag(clears),paint:ink()}))};
  });
  const readState=()=>rec(()=>({wrapper:wrapper(),holder:holder(),media:media(),caption:caption(),caption_before:before()}));
  const layout=rec(()=>({table:rec(()=>({wide:readState(),max_width_px:r.u32(),narrow:readState()}))}));
  validateVideoTableLayout(layout);return layout;
}

const cssLength=v=>v.unit==='em'?'calc(var(--wikidict-normal-body-size) * '+v.value+')':v.value+(v.unit==='percent'?'%':'px');
const cssDimension=v=>Object.hasOwn(v,'length')?cssLength(v.length):Object.keys(v)[0];
const cssColor=(v,dark)=>Object.hasOwn(v,'rgb')?v.rgb:Object.hasOwn(v,'light_dark')?v.light_dark[dark?'dark':'light']:'transparent';
const cssLine=v=>Object.hasOwn(v,'normal')?'normal':Object.hasOwn(v,'multiplier')?String(v.multiplier):cssLength(v.length);
function cssFont(v){
  const m=v.metric;
  return {'font-size':m.font_scale_basis==='css_px'?m.font_scale+'px':'calc(var(--wikidict-normal-body-size) * '+m.font_scale+')',
    'font-family':fontFamilyCSS(m.font_family),'font-weight':m.bold?'bold':'normal','font-style':m.italic?'italic':'normal',
    'font-variant':'normal','font-feature-settings':m.font_features==='normal'?'normal':'"liga" 1, "clig" 1, "kern" 1, "ccmp" 1, "dist" 1, "mark" 1, "mkmk" 1',
    'direction':v.direction,'line-height':cssLine(v.line_height)};
}
function cssEdges(v,prefix,auto=false){
  return Object.fromEntries(sides.map(s=>[prefix+'-'+s,auto?(Object.hasOwn(v[s],'auto')?'auto':cssLength(v[s].length)):cssLength(v[s])]));
}
function cssPaint(v,dark){
  const out={color:cssColor(v.foreground,dark),'background-color':cssColor(v.background,dark)};
  for(const s of sides){const k=Object.keys(v.borders[s])[0],l=v.borders[s][k];out['border-'+s]=k==='none'||k==='hidden'?k:cssLength(l.width)+' '+k+' '+cssColor(l.color,dark);}
  return out;
}
function boxStyle(v,dark,auto){
  return {...cssFont(v.font),...cssEdges(v.margins,'margin',auto),...cssEdges(v.padding,'padding'),...cssPaint(v.paint,dark)};
}
// Pure complete state projection. Callers attach it to the original Figure,
// SPAN, VIDEO, FIGCAPTION and FIGCAPTION::before; never to an image wrapper.
export function videoTableStyles(value,dark=false){
  state(value,()=>{});
  const w=value.wrapper,h=value.holder,m=value.media,c=value.caption,b=value.caption_before.empty_box;
  return {
    wrapper:{...boxStyle(w,dark,true),display:'table','border-collapse':'collapse','text-align':w.text_align,width:cssDimension(w.width),
      'max-width':cssDimension(w.max_width),'min-width':cssLength(w.min_width),'box-sizing':w.box_sizing.replace('_','-'),float:w.float_side,clear:w.clear},
    holder:{...boxStyle(h,dark,false),display:'inline',position:'static','vertical-align':h.vertical_align},
    media:{...boxStyle(m,dark,false),display:'inline','vertical-align':m.vertical_align,width:cssDimension(m.width),height:cssDimension(m.height),
      'max-width':cssDimension(m.max_width),'max-height':cssDimension(m.max_height),'box-sizing':m.box_sizing.replace('_','-'),'object-fit':'fill'},
    caption:{...boxStyle(c,dark,true),display:'table-caption','caption-side':'bottom',width:cssDimension(c.width),'max-width':cssDimension(c.max_width),
      'box-sizing':c.box_sizing.replace('_','-'),'text-align':c.text_align,'word-break':c.word_break.replaceAll('_','-'),
      'overflow-wrap':c.overflow_wrap.replaceAll('_','-'),'white-space':'normal'},
    before:b?{...boxStyle(b,dark,true),content:'""',display:'block',position:'static',width:cssLength(b.width),height:cssLength(b.height),
      'box-sizing':b.box_sizing.replace('_','-'),float:b.float_side,clear:b.clear}:{content:'none',display:'none'}
  };
}
