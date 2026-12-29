import {validateContainerStyle} from './validate.js';

const sides = ['top','right','bottom','left'];
export const linkStates = ['normal','hover','active','visited','visited_hover','visited_active'];
function check(value) {
  if (!value) throw Error('Invalid compiled missing figure');
}
function fields(value,allowed) {
  check(value && typeof value === 'object' && !Array.isArray(value) && Object.keys(value).every(key=>allowed.includes(key)));
}
function length(value,signed=false) {
  fields(value,['unit','value']);
  check(['em','px'].includes(value.unit) && Number.isFinite(value.value) && (signed || value.value>=0));
}
function color(value) {
  fields(value,['kind','value']);
  check(value.kind==='rgb' ? rgb(value.value) : ['native_theme','transparent'].includes(value.kind) && value.value==null);
}
const rgb = value=>typeof value==='string' && value.length===7 && /^#[0-9a-f]{6}$/.test(value);

export function readMissingTableLayout({tag,byte,u32,f32,string,presence,count,styleLength,signedLength,figureColor,containerStyle,ready=false}) {
  function borders() {
    return Object.fromEntries(sides.map(side=>{
      const kind=tag(['none','hidden','solid','dotted']);
      return [side,{[kind]:kind==='none'||kind==='hidden'?{}:{width:styleLength(),color:figureColor()}}];
    }));
  }
  function media() {
    const font_scale=f32(), flags=byte();
    check((flags & ~15)===0);
    const strut={font_scale,bold:!!(flags&1),italic:!!(flags&2),code:!!(flags&4),language:string(),direction:tag(['ltr','rtl'])};
    if(flags&8) strut.font_features=tag(['normal','seven_on']);
    if(ready){
      const vertical_align=tag(['baseline','middle','top']);
      const max_width=presence()?{percent:f32(),subtract:styleLength()}:null;
      const positioning=presence()?tag(['relative_auto']):null;
      const after=presence()?{width:styleLength(),height:styleLength(),side:tag(['left','right']),inset:styleLength(),
        bottom:signedLength(),paint:presence()?{graphic:tag(['magnify_clip_ltr_v1','magnify_clip_rtl_v1']),invert:presence()}:null}:null;
      const focus_outline=presence()?{width:styleLength(),color:figureColor(),radius:styleLength(),offset:signedLength()}:null;
      return {strut,vertical_align,max_width,positioning,after,focus_outline};
    }
    const vertical_align=tag(['baseline']);
    // max_width, positioning, after and media focus belong to real image actions.
    for(let i=0;i<4;i++) check(!presence());
    return {strut,vertical_align,max_width:null,positioning:null,after:null,focus_outline:null};
  }
  function state() {
    return {wrapper:containerStyle(),media:media(),caption_before:presence()?containerStyle():null};
  }
  function paint() {
    if(!presence()) return null;
    const result=Object.fromEntries(linkStates.map(name=>[name,{foreground:string()}]));
    const flags=byte();
    check(!(flags & 128));
    linkStates.forEach((name,i)=>{result[name].underline=!!(flags&(1<<i));});
    result.underline_on_focus=!!(flags&64);
    if(presence()) result.focus_outline={width:styleLength(),color:figureColor(),radius:styleLength(),offset:signedLength()};
    return result;
  }
  const collapse=tag(['separate','collapse']),wrapper=containerStyle();
  const table_border=borders(),caption_border=borders(),baseMedia=media();
  const caption_before=presence()?containerStyle():null;
  const n=count(24);
  check(n<=16);
  const layout={collapse,wrapper,table_border,caption_border,media:baseMedia,caption_before,
    viewport_states:Array.from({length:n},()=>({max_width_px:u32(),...state()}))};
  for(const field of ['missing_link_paint','caption_link_paint']) {
    const value=paint();
    if(value) layout[field]=value;
  }
  return layout;
}

function validateState({wrapper,media,caption_before:before},ready) {
  fields(wrapper,['float_side','clear','margin_values','margins']);
  validateContainerStyle(wrapper,{containerFonts:true,positioned:true});
  for(const side of sides) {
    if(wrapper.margins) length(wrapper.margins[side]);
    if(wrapper.margin_values) {
      const edge=wrapper.margin_values[side];
      if(edge.auto) check(side==='left'||side==='right');
      else length(edge.length);
    }
  }
  fields(media,['strut','vertical_align','max_width','positioning','after','focus_outline']);
  if(ready){
    check(media.vertical_align==='middle'&&media.positioning==='relative_auto');
    fields(media.max_width,['percent','subtract']);
    check(media.max_width.percent===100);
    length(media.max_width.subtract);
    const box=media.after;
    fields(box,['width','height','side','inset','bottom','paint']);
    length(box.width);length(box.height);length(box.inset);length(box.bottom,true);
    check(box.side==='right');
    if(box.paint){
      fields(box.paint,['graphic','invert']);
      check(box.paint.graphic==='magnify_clip_ltr_v1'&&typeof box.paint.invert==='boolean');
    }
    if(media.focus_outline){
      const o=media.focus_outline;
      fields(o,['width','color','radius','offset']);
      length(o.width);length(o.radius);length(o.offset,true);color(o.color);check(o.color.kind==='rgb');
    }
  }else check(media.vertical_align==='baseline' && media.max_width==null && media.positioning==null && media.after==null && media.focus_outline==null);
  const strut=media.strut;
  fields(strut,['font_scale','bold','italic','code','language','direction','font_features']);
  check(Number.isFinite(strut.font_scale)&&strut.font_scale>=0 && typeof strut.language==='string' && ['ltr','rtl'].includes(strut.direction));
  check(['bold','italic','code'].every(key=>typeof strut[key]==='boolean') && (strut.font_features==null||['seven_on','normal'].includes(strut.font_features)));
  if(before) {
    fields(before,['width','height','float_side','margins','layout','box_sizing','background','border']);
    validateContainerStyle(before,{containerFonts:true,positioned:true});
    length(before.width?.length); length(before.height);
    check(before.float_side && (!before.layout||before.layout==='flow') && (!before.box_sizing||before.box_sizing==='content_box'));
    check((!before.background||before.background.transparent) && (!before.border||before.border.none));
    if(before.margins) for(const side of sides) length(before.margins[side]);
  }
}
function validatePaint(paint) {
  fields(paint,[...linkStates,'underline_on_focus','focus_outline']);
  for(const name of linkStates) {
    fields(paint[name],['foreground','underline']);
    check(rgb(paint[name].foreground) && typeof paint[name].underline==='boolean');
  }
  check(typeof paint.underline_on_focus==='boolean');
  if(paint.focus_outline) {
    const o=paint.focus_outline;
    fields(o,['width','color','radius','offset']);
    length(o.width); length(o.radius); length(o.offset,true); color(o.color); check(o.color.kind==='rgb');
  }
}
export function validateMissingFigure(value) {
  const missing=value.missing_content,layout=value.table_caption_layout;
  fields(missing,['label','width','line_height','link_paint']);
  const label=missing.label;
  check(label && ['text','link','external_link'].includes(label.kind) && typeof label.text==='string' && label.text.length && !label.trail && !label.image);
  check(typeof label.target==='string' && (label.kind==='text'?label.target==='':label.target.length>0||label.kind==='link'&&label.target_fragment!=null));
  check(!(label.classes??'').split(/[ \t\r\n\f]+/u).includes('wikidict-media'));
  check(!label.audio_control&&!label.ruby&&!label.inline_action_group&&!label.inline_box_group&&!label.clipped_absolute&&!label.inputbox_create);
  length(missing.width); length(missing.line_height);
  check(missing.width.value>0 && missing.line_height.value>0);
  if(missing.link_paint!=null) check(missing.link_paint==='vector_new_link_v1' && label.kind!=='text' && !label.foreground && !label.link_paint);
  if(!Object.hasOwn(value,'table_caption_layout')) return;
  validateCaptionLayout(value,layout,false);
}
export function validateReadyTableFigure(value){
  check(value.format==='thumbnail'&&value.image_span?.image&&value.intrinsic_size==null&&!value.video_content&&!value.missing_content);
  validateCaptionLayout(value,value.table_caption_layout,true);
}
function validateCaptionLayout(value,layout,ready){
  check(value.frame_border?.kind==='none');
  fields(layout,['collapse','wrapper','table_border','caption_border','media','caption_before','viewport_states','missing_link_paint','caption_link_paint']);
  check(layout.collapse==='collapse' && Array.isArray(layout.viewport_states) && layout.viewport_states.length<=16);
  validateState(layout,ready);
  for(const borders of [layout.table_border,layout.caption_border]) {
    fields(borders,sides);
    for(const side of sides) {
      const edge=borders[side];
      fields(edge,['none','hidden','solid','dotted']); check(Object.keys(edge).length===1);
      const line=edge.solid||edge.dotted;
      if(line) {fields(line,['width','color']); length(line.width); color(line.color);}
      else fields(edge.none||edge.hidden,[]);
    }
  }
  let previous=Infinity;
  for(const state of layout.viewport_states) {
    fields(state,['max_width_px','wrapper','media','caption_before']);
    check(Number.isInteger(state.max_width_px)&&state.max_width_px>=0&&state.max_width_px<=0xffffffff&&state.max_width_px<previous);
    validateState(state,ready); previous=state.max_width_px;
  }
  if(layout.missing_link_paint) {
    check(!ready);
    const missing=value.missing_content,label=missing.label;
    check(!missing.link_paint && !label.link_paint && label.kind!=='text' && label.target);
    validatePaint(layout.missing_link_paint);
    check(!label.foreground||label.foreground===layout.missing_link_paint.normal.foreground);
  }
  if(layout.caption_link_paint) validatePaint(layout.caption_link_paint);
}
