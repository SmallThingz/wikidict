import {validateVideoTableLayout,validateVideoTableFigure} from './video-table-layout.js';
// Closed semantic video data. Source selection and wire allocation belong to the producer.
const invalid=()=>{throw Error('Invalid compiled video figure');};
const object=(value,allowed,required=allowed)=>{
  if(!value||typeof value!=='object'||Array.isArray(value)||
     Object.keys(value).some(key=>!allowed.includes(key))||
     required.some(key=>!Object.hasOwn(value,key)))invalid();
  return value;
};
const scalar=value=>typeof value==='string'&&!/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(value);
const axis=value=>Number.isInteger(value)&&value>0&&value<=65535;
const clip=value=>{
  object(value,['start_ms','end_ms']);
  if(!Number.isInteger(value.start_ms)||!Number.isInteger(value.end_ms)||
     value.start_ms<0||value.start_ms>=value.end_ms||value.end_ms>0xffffffff)invalid();
};
function clockText(ms){
  const seconds=Math.floor(ms/1000),whole=[Math.floor(seconds/3600),Math.floor(seconds/60)%60,seconds%60].map(n=>String(n).padStart(2,'0')).join(':');
  return whole+(ms%1000?'.'+String(ms%1000).padStart(3,'0').replace(/0+$/,''):'');
}
function fileComponent(value){
  if(typeof value!=='string'||value.length===0||value.length>1024||!value.endsWith('.webm'))return false;
  for(let i=0;i<value.length;i++){
    const c=value[i];
    if(/[A-Za-z0-9_().-]/.test(c))continue;
    if(c!=='%'||! /^[0-9A-F]{2}$/.test(value.slice(i+1,i+3)))return false;
    const decoded=parseInt(value.slice(i+1,i+3),16);
    if(decoded<32||decoded===127||'/\\?#%'.includes(String.fromCharCode(decoded)))return false;
    i+=2;
  }
  return true;
}
function repositoryPath(value){
  const parts=value.split('/');
  if(parts.length!==4||parts[0].length!==1||parts[1].length!==2||!/^[0-9a-f]$/.test(parts[0])||!/^[0-9a-f]{2}$/.test(parts[1])||
     parts[1][0]!==parts[0]||!fileComponent(parts[2])||!parts[3])invalid();
  return {directory:parts.slice(0,3).join('/'),file:parts[2],output:parts[3]};
}
function sourceRepository(source,observed){
  object(source,['url','mime','transcode_key','width_px','height_px']);
  if(!axis(source.width_px)||!axis(source.height_px))invalid();
  const suffix=source.mime==='video/webm; codecs="vp9, opus"'?'.vp9.webm':
    source.mime==='video/quicktime; codecs="mp4v"'?'.mpeg4.mov':null;
  if(suffix===null||source.transcode_key!==source.height_px+'p'+suffix)invalid();
  const prefix='https://upload.wikimedia.org/wikipedia/commons/transcoded/';
  if(typeof source.url!=='string'||source.url.length>4096||!source.url.startsWith(prefix))invalid();
  const rest=source.url.slice(prefix.length),at=rest.indexOf('#');
  if(at<0||rest.slice(at+1)!=='t='+clockText(observed.start_ms)+','+clockText(observed.end_ms))invalid();
  const repo=repositoryPath(rest.slice(0,at));
  if(repo.output!==repo.file+'.'+source.transcode_key)invalid();
  return repo;
}
export function validateVideoControl(control){
  object(control,['width_px','height_px','requested','observed','poster_url','sources']);
  if(!axis(control.width_px)||!axis(control.height_px))invalid();
  clip(control.requested);clip(control.observed);
  if(control.observed.start_ms!==control.requested.start_ms||control.observed.end_ms>control.requested.end_ms||
     !Array.isArray(control.sources)||control.sources.length===0||control.sources.length>8)invalid();
  let first;
  const urls=new Set(),keys=new Set();
  for(const source of control.sources){
    const repo=sourceRepository(source,control.observed);
    if(first&&first.directory!==repo.directory||urls.has(source.url)||keys.has(source.transcode_key))invalid();
    first??=repo;urls.add(source.url);keys.add(source.transcode_key);
  }
  const prefix='https://thumb.wikimedia.org/wikipedia/commons/thumb/';
  if(typeof control.poster_url!=='string'||control.poster_url.length>4096||!control.poster_url.startsWith(prefix))invalid();
  const rest=control.poster_url.slice(prefix.length),at=rest.indexOf('?');
  if(at<0||control.requested.start_ms%1000!==0)invalid();
  const poster=repositoryPath(rest.slice(0,at));
  if(poster.directory!==first.directory||
     poster.output!==control.width_px+'px-seek%3D'+control.requested.start_ms/1000+'-'+poster.file+'.jpg'||
     !/^utm_source=[a-z0-9-]+\.wiktionary\.org&utm_campaign=parser$/.test(rest.slice(at+1))||!rest.endsWith('parser'))invalid();
  return first;
}
const textFields=['trail','language','classes','direction','explanation'];
const flags=['bold','italic','code','small','superscript','subscript','strike','underline'];
const absent=['target_fragment','tooltip','foreground','background','image','audio_control','ruby',
  'inline_padding_group','inline_action_group','inline_box_group','clipped_absolute','link_paint',
  'font_scale','font_scale_basis','font_family','font_features','inline_style'];
export function videoFileComponent(filename){
  if(!scalar(filename)||!filename||filename.startsWith(' ')||filename.endsWith(' ')||
     /[\u0000-\u001f\u007f-\u009f/\\?#%]/u.test(filename))invalid();
  // Encode the authored UTF-8 spelling once. Never decode or normalize an untrusted URL.
  return encodeURIComponent(filename.replaceAll(' ','_')).replace(/[!'*]/g,c=>'%'+c.charCodeAt(0).toString(16).toUpperCase());
}
export function validateVideoBand(band){
  object(band,['max_width_px','float_side','margins','clear']);
  if(!Number.isInteger(band.max_width_px)||band.max_width_px<0||band.max_width_px>0xffffffff||
     !['none','left','right'].includes(band.float_side)||!['none','left','right','both'].includes(band.clear))invalid();
  object(band.margins,['top','right','bottom','left']);
  for(const margin of Object.values(band.margins)){
    object(margin,['auto','length'],[]);
    const keys=Object.keys(margin);if(keys.length!==1)invalid();
    if(keys[0]==='auto')object(margin.auto,[]);
    else{
      object(margin.length,['unit','value']);
      if(!['px','em'].includes(margin.length.unit)||typeof margin.length.value!=='number'||
         !Number.isFinite(margin.length.value)||Math.abs(margin.length.value)>3.4028234663852886e38)invalid();
    }
  }
  return band;
}

export function validateVideoContent(content){
  object(content,['action','control','screen_max_width','layout'],['action','control']);
  if(Object.hasOwn(content,'layout')){
    if(Object.hasOwn(content,'screen_max_width'))invalid();
    validateVideoTableLayout(content.layout);
  }
  if(Object.hasOwn(content,'screen_max_width'))validateVideoBand(content.screen_max_width);
  const action=object(content.action,['kind','text','target','role',...textFields,...flags,...absent],['kind','text','target']);
  if(action.kind!=='link'||!scalar(action.target)||!action.target.startsWith('File:')||
     action.text!==action.target.slice(5)||textFields.some(key=>Object.hasOwn(action,key)&&action[key]!=='')||
     flags.some(key=>Object.hasOwn(action,key)&&action[key]!==false)||absent.some(key=>action[key]!=null)||
     Object.hasOwn(action,'role')&&action.role!=='normal')invalid();
  const repo=validateVideoControl(content.control);
  if(videoFileComponent(action.text)!==repo.file)invalid();
  return content;
}

export function validateVideoHeader(word,capability){
  const known=(0x2184|0x1000|0x20|1|0x100000|0x01000000|0x08000000|0x10000000|0x02000000|0x80000000)>>>0;
  if(!Number.isInteger(word)||word<0||word>0xffffffff||capability!==1||(word&~known)!==0||
     (word&0x100000)&&!(word&0x100)||(word&1)&&(!(word&0x08000000)||!(word&0x100)))invalid();
  return word;
}
// This is an independent bounded semantic census, not a header-derived claim.
export function videoEntryCensus(entry){
  const stack=[[entry,0]],closedLayouts=new WeakSet();let remaining=1<<20,video=0,authored=0,features=0,positioned=false;
  while(stack.length){
    const [value,depth]=stack.pop();
    if(!value||typeof value!=='object'||closedLayouts.has(value))continue;
    if(depth>64||--remaining<0)invalid();
    // Count each semantic occurrence; depth/work limits also reject cycles.
    if(Object.hasOwn(value,'video_content')){
      validateVideoContent(value.video_content);
      if(Object.hasOwn(value.video_content,'layout')){
        validateVideoTableFigure(value);
        // Validated table states are a closed video capability, not generic
        // inherited fields. Action/caption/entry carriers are still walked.
        closedLayouts.add(value.video_content.layout);
      }
      if(['image_span','sizing','missing_content','intrinsic_size','table_caption_layout','block_media_layout'].some(key=>Object.hasOwn(value,key)))invalid();
      video++;
    }
    if(value.box_height!=null||value.principal_viewport!=null)authored++;
    if(value.inline_box_group?.spans?.some(span=>span.audio_control?.presentation==='phonos_button'))authored++;
    if(value.caption_disclosure!=null)features|=0x80000000;
    if(value.caption_viewport!=null)features|=0x02000000;
    if(value.inline_destinations?.length)features|=0x10000000;
    if(Array.isArray(value.spans)&&typeof value.kind==='string'&&value.kind!=='heading'&&(value.anchor||value.anchor_fallback))features|=0x08000000;
    if(value.layout==='flow'&&Object.hasOwn(value,'max_width_px'))features|=0x01000000;
    if(value.column_break_inside!=null||value.columns?.width!=null)features|=0x1000;
    if(value.occurrence_layout!=null)features|=0x20;
    if(value.audio_control!=null)features|=0x2000;
    if(value.clipped_absolute!=null)features|=0x80;
    if(value.inline_box_group!=null)features|=4;
    if(Array.isArray(value.blocks)&&value.style?.owner_font!=null)features|=1;
    if(value.disclosure?.button!=null){features|=0x100000;positioned=true;}
    if(value.description_body!=null||value.heading_style!=null||value.positioning!=null||value.translated_absolute!=null||
       value.corner_radius_px!=null||value.inline_atomic!=null||value.dark_foreground!=null||
       value.layout==='flex_column'||value.layout==='ordered_list'||value.width?.max_content!=null)positioned=true;
    for(const child of Object.values(value))if(child&&typeof child==='object')stack.push([child,depth+1]);
  }
  return {video,authored,features:features>>>0,positioned};
}
export function validateVideoEntry(entry){
  const census=videoEntryCensus(entry);
  if(entry.presentation_version!=='DPRb'){
    if(census.video!==0||Object.hasOwn(entry,'presentation_features'))invalid();
    return null;
  }
  const word=validateVideoHeader(entry.presentation_features,1);
  if(census.video===0||census.authored!==0||
     (word&~0x100)!==(census.features&~0x100)||!!(word&0x100)!==census.positioned)invalid();
  return word;
}
