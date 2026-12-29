import {validateReadyTableFigure,readMissingTableLayout,validateMissingFigure} from './missing-figure.js';
import {validateCreateControl} from './page-creation.js';
import {readVideoTableLayout,neutralVideoTableFigure,validateVideoTableFigure} from './video-table-layout.js';
import {validateFontFamily} from './font-family.js';
import {validateVideoHeader,validateVideoContent,validateVideoEntry} from './video-content.js';
// WIKBLB08 contains compiled semantic pages or typed DAL1 redirect envelopes.
// A leading U+FEFF belongs to a compiled title or field, not a file BOM.
import {validateDescriptionBody,validateDarkForeground,validateContainerBlock,validateCellMetrics,validateRuby,validateRubyOwner,validateRubySpan,validateActionGroupSpan,validateInlineBoxSpan,validateFigureIntrinsicSize,validateClippedSpan,validateAudioControl,validateWrappedHeading,validateTableDisclosure} from './validate.js';
import {validateColumnBreakInside,validateSourceAnchor,validateSourceAnchorDestinations,validateHeadingContentDestinations} from './validate.js';
import {validateInlineDestinationList,validateInlineDestinationEntry} from './validate.js';
import {validateResponsiveCaptionTable,validateTableCaptionDisclosure,validateCellBoxHeight,validateTablePrincipalViewport} from './validate.js';
import {validateContainerDisclosureButton} from './container-disclosure.js';
const utf8 = new TextDecoder('utf-8', {fatal:true,ignoreBOM:true});
const kinds = ['language','thesaurus','citations','reconstruction','rhymes','sign_gloss','supplemental','alias'];
const blocks = ['paragraph','blank','definition','example','quotation','list_item','list_detail','indent','term','heading','preformatted','rule','table','container'];
const validInlineImageFile=value=>typeof value==='string'&&value.length>0&&new TextEncoder().encode(value).length<=32*1024*1024&&!value.startsWith(' ')&&!value.endsWith(' ')&&!/[_\[\]{}<>|#\x00-\x1f\x7f-\x9f]/u.test(value);
const roles = ['normal','label','pronunciation','headword','example','quotation','citation','reference'];
// DPRZ owns a two-byte mask. Each accepted feature must have a real occurrence.
const imageOccurrenceFeature=0x20;
const containerOwnerFontFeature=1;
const columnLayoutFeature=0x1000;
const tableMinimumWidthFeature=0x200;
const preferredColumnWidthFlag=0x02000000;
const resolvedBorderFeature=0x100000;
const responsiveFlowFeature=0x01000000;
const sourceAnchorFeature=0x08000000;
const inlineDestinationFeature=0x10000000;
const headingContentDestinationFeature=0x40000000;
const responsiveCaptionTableFeature=0x02000000;
// Provisional allocations for this private decoder mirror.
const tableCaptionDisclosureFeature=0x80000000;
const tableCaptionDisclosureFlag=0x40;
const atomicInlineBoxFeature=0x04000000;
const wideOnlyFeatures=atomicInlineBoxFeature|resolvedBorderFeature|responsiveFlowFeature|sourceAnchorFeature|inlineDestinationFeature|headingContentDestinationFeature|responsiveCaptionTableFeature|tableCaptionDisclosureFeature;
const supportedExtendedFeatures=features=>(features&~(0x2184|columnLayoutFeature|tableMinimumWidthFeature|imageOccurrenceFeature|containerOwnerFontFeature))===0&&
  (features&(0x2100|columnLayoutFeature|tableMinimumWidthFeature))!==0&&(!(features&containerOwnerFontFeature)||!!(features&0x100));
const supportedWideFeatures=features=>(features&wideOnlyFeatures)!==0&&
  (features&~(0x2184|columnLayoutFeature|tableMinimumWidthFeature|imageOccurrenceFeature|containerOwnerFontFeature|wideOnlyFeatures))===0&&
  (!(features&resolvedBorderFeature)||!!(features&0x100))&&
  (!(features&containerOwnerFontFeature)||!!(features&sourceAnchorFeature)&&!!(features&0x100));
const magicStrings = new Set('23456789ABCDEFGHIJKLMPSVYZabc'.split('').map(version=>'DPR'+version));
const require = (ok, message='Invalid compiled dictionary') => { if (!ok) throw Error(message); };
function presentationHeaderSize(magic) {
  if (magic === 'DPRY') return 5;
  if (magic === 'DPRZ') return 6;
  if (magic === 'DPRa') return 8;
  if (magic === 'DPRc' || magic === 'DPRb') return 9;
  return 4;
}

function presentationFeatures(magic, header) {
  require(header.length >= presentationHeaderSize(magic), 'Truncated presentation header');
  if (magic === 'DPRY') {
    const flags = header[4];
    require(flags !== 0 && (flags & ~(132 | imageOccurrenceFeature)) === 0, 'Unsupported owner geometry features');
    return flags;
  }
  const view = new DataView(header.buffer, header.byteOffset, header.byteLength);
  if (magic === 'DPRZ') {
    const flags = view.getUint16(4, true);
    require(supportedExtendedFeatures(flags), 'Unsupported extended audio features');
    return flags;
  }
  const flags = view.getUint32(4, true);
  if(flags&atomicInlineBoxFeature)require(magic==='DPRa'&&(flags&0x2004)===0x2004,'Invalid atomic inline box header');
  const unsupported = flags&sourceAnchorFeature?'Unsupported wide presentation features':'Unsupported responsive presentation features';
  if(magic==='DPRb')return validateVideoHeader(flags,header[8]);
  if(magic==='DPRc'){
    const census=header[8];
    require(census!==0&&(census&~7)===0,'Invalid authored table feature word');
    require(flags&headingContentDestinationFeature
      ?flags===headingContentDestinationFeature&&census===2
      :(flags&~columnLayoutFeature)===((census&4)?0x2004:0),'Unsupported authored table inherited features');
  }else require(magic === 'DPRa' && supportedWideFeatures(flags), unsupported);
  return flags;
}

function cellPaintPrefix(bytes) {
  return bytes[0] === 0x44 && bytes[1] === 0x50 && bytes[2] === 0x52 && bytes[3] === 0x64;
}
function checkCellPaintHeader(bytes) {
  require(bytes.length >= 9 && bytes[4] === 1, 'Invalid cell paint envelope');
}

// Map compact blocks to the same plain presentation used by published DPR2 files.
function compactEntry(bytes,metadata) {
  let p=4, budget=1000000;
  function field() {
    const end=bytes.indexOf(0,p);
    require(end>=p && end-p<=32*1024*1024);
    const value=utf8.decode(bytes.subarray(p,end));
    p=end+1;
    return value;
  }
  const sections=[];
  while (p<bytes.length) {
    const title=field(), body=[];
    require(title && --budget>=0);
    let number=0;
    while (bytes[p]!==0) {
      const tag=bytes[p++];
      require(tag>=1 && tag<=8 && --budget>=0);
      const type=tag===2||tag===3?tag:0;
      const span={kind:'text',role:'normal',text:field(),target:'',trail:'',language:'',classes:'',direction:'',
        explanation:'',foreground:null,background:null,bold:false,italic:false,code:false,small:false,
        superscript:false,subscript:false,strike:false,underline:false};
      body.push({kind:blocks[type],depth:type?type-1:0,level:0,spans:[span],anchor:'',anchor_fallback:'',
        path:type===2?'#':type===3?'#:':'',number:type===2?String(++number):''});
    }
    p++;
    sections.push({level:3,title,anchor:'',anchor_fallback:'',blocks:body});
  }
  require(sections.length);
  return {...metadata,presentation_version:'DPR2',display_title:[],sections,preamble_spans:[],
    organization:{lexemes:[],other_sections:[]},references:[],media:[]};
}

export function decode(bytes, metadata) {
  if (bytes[0]===75 && bytes[1]===65 && bytes[2]===73 && bytes[3]===49) return compactEntry(bytes,metadata);
  const inputBoxEnvelope = bytes[3] === 0x65 && bytes[0] === 0x44 && bytes[1] === 0x50 && bytes[2] === 0x52;
  let sawCreateControl = false;
  if (inputBoxEnvelope) {
    require(bytes.length >= 9 && bytes[4] === 1, 'Invalid page-creation envelope');
    bytes = bytes.subarray(5);
  }
  const cellPaintEnvelope = cellPaintPrefix(bytes);
  let sawCellPaint = false;
  if (cellPaintEnvelope) {
    checkCellPaintHeader(bytes);
    bytes = bytes.subarray(5);
  }
  let p=0, budget=1000000, explained=false, colored=false, anchored=false, painted=false, nested=false, ordered=false, scaled=false, based=false, referenceItems=false, referenceBlocks=false, imageBorder=false, aligned=false, componentTargets=false, dynamicCatalogue=false, tooltips=false, blockGeometry=false, rich=false, inlineTableStyles=false, containers=false, containerFonts=false, contentDepth=0, rubyDepth=0, rubyCount=0, rubyEnabled=false, actionGroupsEnabled=false, actionGroupCount=0, actionGroupDepth=0, inlineBoxGroups=false, boxCount=0, boxDepth=0, boxActionDepth=0, atomicBoxDepth=0, mapStringBudget=32*1024*1024;
  const view=new DataView(bytes.buffer,bytes.byteOffset,bytes.byteLength);
  function advance(length) {
    require(length >= 0 && length <= bytes.length - p);
    const start = p;
    p += length;
    return start;
  }
  function text(length) {
    if (length === 0) return '';
    const start = advance(length);
    return utf8.decode(bytes.subarray(start, p));
  }
  const byte = () => bytes[advance(1)];
  const u16 = () => view.getUint16(advance(2), true);
  const u32 = () => view.getUint32(advance(4), true);
  const f32 = () => view.getFloat32(advance(4), true);
  const f64 = () => view.getFloat64(advance(8), true);
  const string = () => {
    const length = u32();
    require(length <= 32 * 1024 * 1024);
    return text(length);
  };
  function controlString(max) {
    const length = u32();
    require(length <= max, 'Page-creation string exceeds limit');
    return text(length);
  }
  const charge=()=>{require(budget>0);budget--;};
  const content=fn=>{require(contentDepth<16,'Content depth exceeds limit');contentDepth++;try{return fn();}finally{contentDepth--;}};
  const blockMinimum=()=>(rich?29:blockGeometry?27:aligned?26:anchored?25:17)+(inlineDestinationsEnabled?4:0)+(columnLayoutEnabled?1:0);
  const mapString=()=>{const n=u32();require(n<=32*1024*1024&&n<=mapStringBudget);mapStringBudget-=n;return text(n);};
  const mapAction=()=>{const kind=tag(['internal','external']),target=mapString(),target_fragment=presence()?mapString():null,label=mapString();require(kind==='internal'?(target.length>0||target_fragment!==null):(target.length>0&&target_fragment===null));return {kind,target,target_fragment,label};};
  const imageMap=()=>{
    const description=tag(['none','top_right','bottom_right','bottom_left','top_left']);
    const regions=list(39,()=>{const shape=tag(['rectangle','circle','polygon']),n=count(8);require(shape==='rectangle'?n===4:shape==='circle'?n===3:n>=6&&n%2===0);require(n*8+10<=bytes.length-p);const coordinates=Array.from({length:n},()=>{const n=f64();require(Number.isFinite(n));return n;});return {shape,coordinates,action:mapAction()};});
    const default_action=presence()?(charge(),mapAction()):null;return {description,regions,default_action};
  };
  const count=min=>{const n=u32();require(n<=budget && n<=(bytes.length-p)/min);budget-=n;return n;};
  const list=(min,fn)=>Array.from({length:count(min)},fn);
  const tag=values=>{const n=byte();require(n<values.length);return values[n];};
  const presence=()=>{const n=byte();require(n<2);return n===1;};
  const index=limit=>{const n=u32();require(n<limit);return n;};
  const optional=limit=>{const n=u32();require(n===0xffffffff||n<limit);return n===0xffffffff?null:n;};
  const indices=limit=>list(4,()=>index(limit));
  const rgbString=()=>{const value=string();require(value.length===7&&/^#[0-9a-f]{6}$/.test(value));return value;};
  const rgb=()=>presence()?rgbString():null;
  const rgb24=()=>(byte()<<16)|(byte()<<8)|byte();
  const audioSpans=[], authoredPhonosChildren=new WeakSet(),atomicAudioChildren=new WeakSet();
  let atomicInlineBoxes=false,inAtomicInlineBox=false,atomicInlineBoxCount=0;
  let phonosBoxEnabled=false,phonosBoxCount=0;
  let videoFiguresEnabled=false,videoFigureCount=0;
  let namedSpanFontsEnabled=false,namedSpanFontCount=0;
  const namedSpanFontFamily=()=>{
    const kind=tag(['sans_serif','stack']);
    if(kind==='sans_serif')return kind;
    const n=count(4);require(n<=16,'Too many named font families');
    const names=Array.from({length:n},()=>{const n=u32();require(n>0&&n<=128,'Invalid named font length');return text(n);});
    const value={stack:{names,fallback:tag(['sans_serif','serif','css_default'])}};
    validateFontFamily(value);return value;
  };
  let clippedEnabled=false,insideClipped=false,clipCount=0;
  let imageOccurrences=false,imageOccurrenceCount=0,responsiveFlowEnabled=false,responsiveFlowCount=0;
  let columnLayoutEnabled=false,columnLayoutFound=false;
  let tableMinimumWidthEnabled=false,tableMinimumWidthFound=false;
  let audioEnabled=false,positionedHeadings=false,positionedBody=false,containerOwnerFonts=false,containerOwnerFontCount=0;
  let sourceAnchorsEnabled=false,sourceAnchorCount=0;
  let inlineDestinationsEnabled=false,headingContentDestinationsEnabled=false;
  let responsiveCaptionTablesEnabled=false,responsiveCaptionTableCount=0;
  let tableCaptionDisclosureEnabled=false,tableCaptionDisclosureCount=0;
  let disclosureButtonsEnabled=false,disclosureButtonCount=0;
  const inlineDestinationOwners=[];
  const declaredSpanFontScales=new WeakSet();
  function audioControl() {
    charge();
    const flags=byte(), control={};
    require((flags&~(atomicInlineBoxes&&inAtomicInlineBox?31:15))===0,'Unknown audio control flag');
    if(flags&16)control.icon_only=true;
    if(flags&1)control.width={unit:tag(['px','em','percent']),value:f32()};
    if(flags&2)control.height=styleLength();
    if(flags&4){
      charge();
      control.focus={mode:tag(['authored_none','ua_auto']),color:presence()?figureColor():null};
    }
    if(flags&8)control.presentation='phonos_button';
    return control;
  }
  const spanValue=()=>{
    const kind=tag(['text','link','external_link','line_break']),role=tag(roles),flags=byte();
    const s={kind,role,text:string(),target:string(),trail:string(),language:string(),classes:string(),direction:string(),explanation:explained?string():'',foreground:colored?rgb():null,background:painted?rgb():null};
    if(actionGroupDepth||boxActionDepth)require(kind==='text'&&s.target==='','An inline action child cannot own an action');
    const fontFields=scaled?(containerFonts?byte():(presence()?1:0)):0;
    const atomicFont=inlineBoxGroups&&(!!(fontFields&0x40)||atomicBoxDepth>0);
    require((fontFields&~(inlineBoxGroups?(atomicFont?0x7b:0x6b|(phonosBoxEnabled?0x80:0)):(positionedHeadings||namedSpanFontsEnabled)?0x1b:(audioEnabled||clippedEnabled||imageOccurrences)?0x0b:1))===0,'Unsupported span font policy');
    if(fontFields&1){declaredSpanFontScales.add(s);const value=f32();require(Number.isFinite(value)&&value>=0,'Invalid semantic font scale');s.font_scale=value;if(based){const basis=tag(containerFonts?['context','normal_body','css_px']:['context','normal_body']);if(basis!=='context')s.font_scale_basis=basis;if(tooltips&&value===1&&basis==='context')delete s.font_scale;}}
    if(fontFields&2)s.font_features=tag(['normal','seven_on']);
    if(fontFields&8)s.inline_style=inlineTextStyle(atomicFont);
    if(fontFields&16){s.font_family=namedSpanFontsEnabled||positionedHeadings?namedSpanFontFamily():tag(['sans_serif']);if(namedSpanFontsEnabled||positionedHeadings)namedSpanFontCount++;}
    if(referenceBlocks&&presence()){
      require(kind!=='line_break'&&s.text===''&&s.trail===''&&(kind==='text'?s.target==='':s.target.length>0));const image={file:string()},flags=byte();require((flags&~(inlineTableStyles?127:rich?63:imageBorder?31:15))===0&&validInlineImageFile(image.file));
      for(const [bit,key] of [[1,'width_px'],[2,'height_px']])if(flags&bit){image[key]=u32();require(image[key]>0);}
      if(flags&4)image.alt=string();if(flags&8)image.tooltip=string();if(imageBorder&&(flags&16))image.border=true;if(flags&32)image.map=imageMap();if(flags&64)image.dark_mode_filter=tag(['invert_hue_rotate_180']);
      if(imageOccurrences&&presence()){
        charge();require(!image.map,'Mapped image cannot use occurrence geometry');
        image.occurrence_layout={x:signedLength(),y:signedLength(),padding_left:styleLength(),padding_right:styleLength()};
        imageOccurrenceCount++;
      }
      s.image=image;
    }
    if(componentTargets&&presence()){require(kind==='link','Invalid target fragment kind');s.target_fragment=string();}
    if(tooltips)s.tooltip=presence()?string():null;
    if(rubyEnabled&&presence()){require(!actionGroupDepth&&!boxActionDepth,'Unsupported rich inline action child');s.ruby=rubyValue();validateRubySpan(s);}
    if(actionGroupsEnabled){
      require(!presence(),'Unsupported inline padding group');
      if(presence()){
        require(!actionGroupDepth,'Invalid nested inline action group');
        require(rubyDepth===0,'Unsupported ruby-nested inline action group');
        actionGroupDepth++;actionGroupCount++;
        try{s.inline_action_group=content(()=>({spans:spans()}));}finally{actionGroupDepth--;}
      }
    }
    if(inlineBoxGroups&&presence()){
      require(rubyDepth===0&&!actionGroupDepth&&!s.ruby&&!s.inline_action_group,'Unsupported inline box context');
      const linked=kind==='link'||kind==='external_link';
      const atomic=!!(fontFields&0x40),shadow=!!(fontFields&0x80);
      const allowPhonos=phonosBoxEnabled&&!linked&&!atomic&&!boxDepth&&!insideClipped;
      require(!shadow||allowPhonos,'Authored shadow requires its ordinary Phonos owner');
      require(!atomic||(!linked&&!boxDepth&&!(fontFields&0x20)), 'Unsupported atomic inline box context');
      const intrinsic=atomicInlineBoxes?presence():false;
      require(!intrinsic||(!atomic&&!shadow&&!linked&&!boxDepth&&!insideClipped&&!boxActionDepth),'Invalid intrinsic inline box context');
      const previousIntrinsic=inAtomicInlineBox;inAtomicInlineBox=intrinsic;
      boxCount++;boxDepth++;if(linked)boxActionDepth++;
      if(atomic)atomicBoxDepth++;
      try{s.inline_box_group=content(()=>inlineBoxGroup(!!(fontFields&0x20),atomic,shadow,allowPhonos,intrinsic));}
      finally{inAtomicInlineBox=previousIntrinsic;boxDepth--;if(linked)boxActionDepth--;if(atomic)atomicBoxDepth--;}
    }else require(!(fontFields&0xe0),'Inline box geometry without box');
    if(audioEnabled&&presence()){
      require(!rubyDepth,'Audio is not a ruby child');
      s.audio_control=audioControl();
      audioSpans.push(s);
    }
    const clippedKind=clippedEnabled?byte():0;
    if(clippedKind){
      require(clippedKind===1||clippedKind===2,'Invalid clipped absolute marker');
      if(clippedKind===2)require(!flags&&!fontFields,'Styled absolute swatch');
      require(!insideClipped&&!rubyDepth&&!boxDepth&&!actionGroupDepth,'Nested clipped absolute occurrence');
      insideClipped=true;
      try{s.clipped_absolute=content(()=>clippedAbsolute(clippedKind));}
      finally{insideClipped=false;}
      clipCount++;
      validateClippedSpan(s);
    }
    if(boxDepth)require(['text','link','external_link'].includes(kind)&&!s.image,'Invalid inline box child');
    ['bold','italic','code','small','superscript','subscript','strike','underline'].forEach((f,i)=>s[f]=!!(flags&(1<<i)));
    if (inputBoxEnvelope && presence()) {
      require(!rubyDepth && !boxDepth && !actionGroupDepth && !insideClipped, 'Nested page-creation control');
      charge();
      const action_url = controlString(2048), button_label = controlString(512), size_chars = u32(), fields = byte();
      require((fields & 0xc0) === 0, 'Invalid page-creation fields');
      const control = {action_url, button_label, size_chars, required: !!(fields & 8)};
      if (fields & 0x30) control.direction = ['ltr', 'rtl', 'auto'][(fields >> 4) - 1];
      if (fields & 1) control.title_label = controlString(512);
      if (fields & 2) control.placeholder = controlString(512);
      if (fields & 4) control.background = controlString(7);
      s.inputbox_create = control;
      validateCreateControl(s);
      sawCreateControl = true;
    }
    if(s.inline_action_group)validateActionGroupSpan(s);if(s.inline_box_group)validateInlineBoxSpan(s,phonosBoxEnabled,atomicInlineBoxes);if(s.inline_style)checkStyledSpan(s);return s;
  };
  const spans=()=>list((inputBoxEnvelope?1:0)+(clippedEnabled?1:0)+(audioEnabled?1:0)+(inlineBoxGroups?41:actionGroupsEnabled?40:rubyEnabled?38:tooltips?37:componentTargets?36:referenceBlocks?35:scaled?34:painted?33:colored?32:explained?31:27),spanValue);
  const styleLength=()=>{const unit=tag(['px','em']),value=f32();require(Number.isFinite(value)&&value>=0,'Invalid style length');return {unit,value};};
  const signedLength=()=>{const unit=tag(['px','em']),value=f32();require(Number.isFinite(value),'Invalid signed length');return {unit,value};};
  const clippedAbsolute=kind=>{
    const flags=byte();
    if(kind===2){
      require(flags===1||flags===2,'Invalid swatch direction');
      const width=styleLength(),height=styleLength();
      const swatch={fill:rgbValue(),border_color:rgbValue(),border_width:styleLength()};
      const margin=Object.fromEntries(['top','right','bottom','left'].map(side=>[side,{length:{unit:'px',value:0}}]));
      return {static_parent_direction:flags===1?'ltr':'rtl',width,height,margin,children:[],swatch};
    }
    require([1,2,5,6].includes(flags),'Invalid clipped static direction or containing block');
    const width=styleLength(),height=styleLength(),margin={};
    for(const side of ['top','right','bottom','left']){
      const unit=tag(['px','em']),value=f32();
      require(Number.isFinite(value),'Invalid clipped margin');
      margin[side]={length:{unit,value}};
    }
    return {static_parent_direction:(flags&3)===1?'ltr':'rtl',width,height,margin,
      ...(flags&4?{containing_block:'article_exterior'}:{}),children:spans()};
  };
  const boxEdges=['top','right','bottom','left'];
  const rgbValue=()=>{const value=string();require(/^#[0-9a-f]{6}$/.test(value));return value;};
  const boxColor=()=>{
    const kind=tag(['current_color','transparent','rgb','light_dark']);
    return kind==='rgb'?{kind,value:rgbValue()}:kind==='light_dark'?{kind,light:rgbValue(),dark:rgbValue()}:{kind};
  };
  const boxBorders=()=>Object.fromEntries(boxEdges.map(side=>{
    const kind=tag(['none','hidden','solid','dotted','dashed']);
    return [side,kind==='solid'||kind==='dotted'||kind==='dashed'?{kind,width:styleLength(),color:boxColor()}:{kind}];
  }));
  const inlineBoxGroup=(radiusPresent,atomicPresent,shadowPresent,allowPhonos,intrinsic)=>{
    require(bytes.length-p>=32+(radiusPresent?5:0)+(atomicPresent?34:0));
    const padding=edges(),border=boxBorders();
    const overlays=list(15,()=>{
      const flags=byte();require((flags&~15)===0&&(flags&5)!==0&&(flags&10)!==0,'Unsupported inline overlay content');
      const insets={};
      for(const [index,side] of boxEdges.entries())if(flags&(1<<index)){
        const unit=tag(['px','em','percent']),value=f32();require(Number.isFinite(value));insets[side]={unit,value};
      }
      return {insets,border:boxBorders()};
    });
    const children=spans();
    let radius=null;
    if(radiusPresent){const unit=tag(['px','em','percent']),value=f32();require(unit!=='em'&&Number.isFinite(value)&&value>=0);radius={unit,value};}
    const group={padding,border,overlays,spans:children,radius};
    if(intrinsic){
      const fields=byte();require((fields&~7)===0,'Unknown atomic inline box fields');
      const atomic={nowrap:!!(fields&4)};
      if(fields&1)atomic.shadow={x_px:f32(),y_px:f32(),blur_px:f32(),spread_px:f32(),alpha:f32(),color:string()};
      if(fields&2)atomic.text_align=tag(['start','left','center','right']);
      group.atomic=atomic;atomicInlineBoxCount++;
      for(const child of children)if(child.audio_control)atomicAudioChildren.add(child);
    }
    if(atomicPresent){
      charge();
      const width=styleLength(),height=styleLength(),margins=edges();
      const box_sizing=tag(['content_box','border_box']);
      const text_align=tag(['start','left','center','right']),wrap=tag(['normal','break_word']);
      const lineType=tag(['normal','computed','font_relative']);
      const line_height=lineType==='normal'?null:lineType==='computed'?{computed:computed()}:
        {font_relative:{factor:f32(),font:rubyFontSnapshot(true)}};
      group.atomic_layout={width,height,margins,box_sizing,text_align,wrap,line_height};
    }
    const phonos=children.filter(child=>child.audio_control!=null);
    if(!intrinsic&&(phonos.length||shadowPresent)){
      require(allowPhonos&&children.length===1&&phonos.length===1&&!overlays.length&&
        phonos[0].audio_control.presentation==='phonos_button'&&phonos[0].text==='',
        'Authored Phonos requires one ordinary audio child');
      authoredPhonosChildren.add(phonos[0]);phonosBoxCount++;
    }
    if(shadowPresent){
      charge();
      group.shadow={offset_x:f32(),offset_y:f32(),blur:f32(),spread:f32(),color:string(),alpha:f32()};
    }
    return group;
  };
  const computed=(signed=false)=>{
    const value=f32(),font_scale_basis=tag(['context','normal_body','css_px']);
    require(Number.isFinite(value)&&(signed||value>=0)&&font_scale_basis!=='context');return {value,font_scale_basis};
  };
  const inlineTextStyle=(atomicFont=false)=>{
    const flags=byte();require(flags&&(flags&~(positionedHeadings?0x7f:0x3f))===0);
    if(namedSpanFontsEnabled)require(!(flags&32),'Unsupported DPRP text flow');
    const decoration=flags&1?{style:tag(['solid','dotted']),color:presence()?rgbValue():null,thickness:presence()?styleLength():null}:null;
    const line_height=flags&2?(tag(['computed','font_relative'])==='computed'?{computed:computed()}:{font_relative:{factor:f32(),font:rubyFontSnapshot(atomicFont)}}):null;
    if(line_height?.font_relative)require(Number.isFinite(line_height.font_relative.factor)&&line_height.font_relative.factor>=0);
    const baseline_shift=flags&4?computed(true):null;
    const cursor=flags&16?tag(['help']):null,wrap=flags&32?tag(['normal','break_word']):null;
    const style={decoration,line_height,baseline_shift,font_normalized:!!(flags&8),cursor,wrap};
    if(flags&64){style.dark_foreground=rgbValue();positionedBody=true;}
    return style;
  };
  const checkStyledSpan=s=>{
    const style=s.inline_style,group=s.inline_box_group??s.inline_action_group??s.ruby;
    validateDarkForeground(s);
    require(!s.image&&s.kind!=='line_break');
    require(s.kind==='text'?s.target===''&&(s.text!==''||group||style.line_height&&style.cursor===null&&style.wrap===null):s.target!==''&&(s.text!==''||group||s.audio_control?.icon_only===true));
    if(style.baseline_shift&&style.line_height?.font_relative){
      const font=style.line_height.font_relative.font;
      require((font.font_scale??1)===(s.font_scale??1)&&(font.font_scale_basis??'context')===(s.font_scale_basis??'context')&&font.font_normalized===style.font_normalized);
      for(const key of ['small','superscript','subscript','bold','italic','code','language','classes','role','font_features'])require((font[key]??null)===(s[key]??null));
      // Snapshot families currently permit only null or the sans_serif tag.
      require((font.font_family??null)===(s.font_family??null),'Inconsistent shifted font family');
    }
  };
  const rubyFontSnapshot=(heading=false)=>{
    const fields=byte();require((fields&~31)===0,'Invalid ruby font flags');
    const value={small:!!(fields&2),superscript:!!(fields&4),subscript:!!(fields&8),font_normalized:!!(fields&16)};
    if(fields&1){const scale=f32(),basis=tag(['context','normal_body','css_px']);require(Number.isFinite(scale)&&scale>=0);if(scale!==1||basis!=='context')value.font_scale=scale;if(basis!=='context')value.font_scale_basis=basis;}
    const face=byte();require((face&~(heading?31:inlineBoxGroups?15:7))===0,'Unsupported ruby owner font policy');
    value.bold=!!(face&1);value.italic=!!(face&2);value.code=!!(face&4);value.language=string();value.classes=string();value.role=tag(roles);value.font_features=face&8?tag(['normal','seven_on']):null;require(!value.font_normalized||(value.font_scale!=null&&value.font_scale_basis!=null));
    if(face&16){require(heading&&byte()===0,'Unsupported heading font family');value.font_family='sans_serif';}
    return value;
  };
  const rubyInlineStyle=()=>{
    const fields=byte();require(fields!==0&&(fields&~10)===0,'Unsupported ruby owner inline style');
    let line_height=null;
    if(fields&2){const kind=tag(['computed','font_relative']);line_height=kind==='computed'?{computed:{value:f32(),font_scale_basis:tag(['context','normal_body','css_px'])}}:{font_relative:{factor:f32(),font:rubyFontSnapshot()}};}
    return {decoration:null,line_height,baseline_shift:null,font_normalized:!!(fields&8),cursor:null};
  };
  const rubyOwner=()=>{
    charge();require(bytes.length-p>=18);const font=rubyFontSnapshot(),direction=string(),inline_style=presence()?rubyInlineStyle():null;
    const value={font,direction,inline_style,foreground:presence()?string():null,background:presence()?string():null};validateRubyOwner(value);return value;
  };
  const rubyValue=()=>{
    require(rubyDepth<16&&contentDepth<16,'Ruby depth exceeds limit');rubyDepth++;contentDepth++;rubyCount++;
    try{
      const segments=list(38,()=>{
        const gap_before=spans();const bases=list(26,()=>({gap_before:spans(),owner:rubyOwner(),spans:spans()}));
        const annotations=list(47,()=>{
          const base_start=u32(),base_count=u32(),level=u32(),owner=rubyOwner(),gap_before=spans(),values=spans(),fallback_before=spans(),fallback_after=spans(),flags=byte();
          require((flags&~1)===0,'Invalid ruby annotation flags');return {base_start,base_count,level,owner,gap_before,spans:values,fallback_before,fallback_after,explicit_fallback:!!(flags&1)};
        });return {gap_before,bases,annotations};
      });const value={segments};validateRuby(value);return value;
    }finally{rubyDepth--;contentDepth--;}
  };
  const edges=(length=styleLength)=>({top:length(),right:length(),bottom:length(),left:length()});
  const containerMarginLength=()=>containerFonts?signedLength():styleLength();
  const containerWidth=(intrinsic=false)=>{
    const kind=tag(intrinsic&&positionedHeadings?['auto','length','fit_content','max_content']:['auto','length','fit_content']);
    if(kind==='max_content')positionedBody=true;
    return {[kind]:kind==='length'?{unit:tag(['px','em','percent']),value:f32()}: {}};
  };
  const containerMaxWidth=()=>presence()?{length:{unit:tag(['px','em','percent']),value:f32()}}:{none:{}};
  const containerColor=()=>{const kind=tag(['transparent','rgb','light_dark']);return {[kind]:kind==='rgb'?string():kind==='light_dark'?{light:string(),dark:string()}: {}};};
  const containerBorderLine=()=>({width:styleLength(),color:containerColor()});
  const containerBorder=()=>{
    const kind=tag(containerFonts?['none','solid','edges']:['none','solid']);
    if(kind==='none')return {none:{}};
    if(kind==='solid')return {solid:containerBorderLine()};
    return {edges:Object.fromEntries(boxEdges.map(side=>{
      const edge=tag(['none','hidden','solid','dotted']);
      return [side,{[edge]:edge==='none'||edge==='hidden'?{}:containerBorderLine()}];
    }))};
  };
  const containerLineHeight=()=>{const kind=tag(['normal','multiplier','length']);return {[kind]:kind==='multiplier'?f32():kind==='length'?styleLength(): {}};};
  const containerMargins=()=>Object.fromEntries(['top','right','bottom','left'].map(side=>[side,presence()?{length:containerMarginLength()}:{auto:{}}]));
  const containerScreen=(following=false)=>{
    const value={max_width_px:u32()},flags=byte();
    const extension=responsiveFlowEnabled?byte():0;
    require(extension===0||extension===1);
    require((flags&127)||extension);require(!following||!(flags&128));
    if(extension){value.layout='flow';responsiveFlowCount++;}
    if(flags&1)value.width=containerWidth();if(flags&2)value.max_width=containerMaxWidth();
    if(flags&4)value.box_sizing=tag(['content_box','border_box']);if(flags&8)value.line_height=containerLineHeight();
    if(flags&16)value.float_side=tag(['none','left','right']);if(flags&32)value.margins=containerMargins();
    if(flags&64)value.clear=tag(['none','left','right','both']);
    if(flags&128){const n=count(6);require(n>0&&n<16);value.following_rules=Array.from({length:n},()=>containerScreen(true));}
    return value;
  };
  const disclosureLabelRun=()=>{
    charge();const start=u32(),end=u32(),paint={};
    for(const name of ['normal','hover','active','hover_active'])paint[name]={foreground:rgbValue(),underline:false};
    const flags=byte();require((flags&~63)===0,'Unknown disclosure label paint');
    ['normal','hover','active','hover_active'].forEach((name,i)=>paint[name].underline=!!(flags&(1<<i)));
    paint.underline_on_focus=!!(flags&16);const run={start,end,paint};
    if(flags&32)run.pointer_on_run=true;return run;
  };
  const resolvedButtonBorder=()=>Object.fromEntries(boxEdges.map(side=>{
    const kind=tag(['none','hidden','solid','dotted','inset','outset']);
    if(kind==='none'||kind==='hidden')return [side,{[kind]:{}}];
    const width=styleLength(),paintKind=byte();require(paintKind===0,'Unbound button current-color border');
    return [side,{[kind]:{width,paint:{rgb:rgbValue()}}}];
  }));
  const disclosureButton=()=>{
    require(disclosureButtonsEnabled,'Unsupported public disclosure button');charge();
    const value={appearance:tag(['native_button','none']),font_family:{name:string()},font_size:styleLength(),font_weight:u16(),font_italic:presence(),line_height:containerLineHeight(),padding:edges()};
    for(const name of ['normal','hover','active','hover_active'])value[name]={background:figureColor(),border:resolvedButtonBorder()};
    const fields=byte();require((fields&~3)===0,'Unknown button optional fields');
    value.focus_visible=null;
    if(fields&1){
      charge();value.focus_visible={mode:tag(['authored_none','ua_auto']),outline:{width:styleLength(),color:figureColor(),radius:styleLength(),offset:containerMarginLength()}};
    }
    if(fields&2){
      charge();value.outline_colors={unfocused:figureColor(),focused:figureColor()};
    }
    validateContainerDisclosureButton(value);disclosureButtonCount++;return value;
  };
  const containerDisclosure=()=>{
    // This new consumer admits complete typed buttons only. Historical generic
    // label-only controls retain their explicit unsupported boundary.
    require(disclosureButtonsEnabled,'Unsupported public container disclosure');charge();
    const value={content_index:u32(),initially_collapsed:presence(),expand_label:string(),collapse_label:string(),focus:null};
    if(presence()){charge();value.focus={mode:tag(['authored_none','ua_auto']),color:presence()?figureColor():null};}
    value.placement=tag(['inline_flow','float_left','float_right']);
    const flags=byte();require((flags&~31)===0,'Unknown disclosure fields');
    value.foreground=flags&1?figureColor():null;value.direction=flags&2?tag(['ltr','rtl']):null;
    value.expand_run=flags&4?disclosureLabelRun():null;value.collapse_run=flags&8?disclosureLabelRun():null;
    require(flags&16,'Unsupported legacy container disclosure');
    value.button=disclosureButton();return value;
  };
  const containerStyle=(description=false,ordinary=false,disclosureOwner=null,figureWrapper=false)=>{
    const flags=containerFonts?u32():u16(),style={};
    const layout=()=>{
      const value=tag(positionedHeadings&&!description?['flow','flex_row',ordinary?'flex_column':null,'ordered_list',ordinary?'clockwise_quarter_turn':null]:['flow','flex_row']);
      require(value!==null,'Unsupported container layout policy');
      if(value==='ordered_list'){style.ordered_marker_weight=tag(['normal','bold']);positionedBody=true;}
      if(value==='flex_column'||value==='clockwise_quarter_turn')positionedBody=true;
      return value;
    };
    const authored=ordinary&&positionedHeadings;
    const fields=[['margins',()=>edges(containerMarginLength)],['padding',edges],['width',()=>containerWidth(ordinary)],['float_side',()=>tag(['left','right'])],['clear',()=>tag(['none','left','right','both'])],['max_width',containerMaxWidth],['box_sizing',()=>tag(['content_box','border_box'])],['layout',layout],['align_items',()=>tag(['stretch','start','center','end'])],['flex_item',()=>tag(['none'])],['background',containerColor],['border',containerBorder],['line_height',containerLineHeight],['text_align',()=>tag(['left','center','right'])],['screen_max_width',containerScreen],['overflow',()=>tag(authored?['visible','auto','hidden']:['visible','auto'])],['owner_font_scale',f32],['height',styleLength],['columns',()=>({count:u16(),gap:styleLength()})]];
    // Relative positioning with automatic offsets is part of the original
    // container-fonts record. It precedes the positioned-container extension.
    const relativeField=ordinary&&containerFonts?0x80000:0;
    const ordinaryFields=relativeField|(authored?(0x300000|(containerOwnerFonts?0x1000000:0)):0);
    const columnFields=columnLayoutEnabled?preferredColumnWidthFlag:0;
    require((flags&~(0x7ffff|(figureWrapper?0x200000:0)|ordinaryFields|columnFields|(description?0x80000:0)))===0,'Unsupported container layout policy');
    fields.forEach(([key,read],bit)=>{if(flags&(1<<bit))style[key]=read();});
    if(flags&0x80000){style.positioning=tag(['relative_auto']);positionedBody=true;}
    if(flags&0x100000)style.min_height=styleLength();
    if(flags&0x200000)style.margin_values=containerMargins();
    if(flags&0x1000000){charge();style.owner_font=rubyFontSnapshot(true);containerOwnerFontCount++;}
    if(positionedHeadings){
      const extension=byte();
      const allowed=(authored?16:0)|((authored&&disclosureOwner&&disclosureButtonsEnabled)?8:0);
      require((extension&~allowed)===0,'Unsupported positioned container extension');
      if(extension&8){disclosureOwner.disclosure=containerDisclosure();positionedBody=true;}
      if(extension&16){
        positionedBody=true;
        const shape=byte();require(shape!==0&&(shape&~7)===0,'Unsupported positioned container shape');
        if(shape&1){
          const placement={};
          for(const axis of ['left','top','translate_x','translate_y'])placement[axis]={px:f32(),percent:f32()};
          const policy=byte();require((policy&~3)===0,'Unsupported translated container policy');
          style.translated_absolute={placement,owns_abbreviation:!!(policy&2),z_index:policy&1?view.getInt32(advance(4),true):null,background_alpha:f32()};
        }
        if(shape&2)style.corner_radius_px=f32();
        if(shape&4)style.inline_atomic=tag(['adjacent','after_space']);
      }
    }
    if(flags&preferredColumnWidthFlag){
      require(style.columns&&byte()===1,'Invalid preferred column width');
      if(style.columns.count===0)style.columns.count=null;
      style.columns.width=styleLength();
      columnLayoutFound=true;
    }
    return style;
  };
  const borderLine = kind => {
    const width = styleLength(), color = string();
    require(/^#[0-9a-f]{6}$/.test(color) && color.length === 7);
    return {[kind]: {width, color}};
  };
  const borderStyle = () => {
    const kind = tag(containerFonts ? ['none','solid','edges'] : ['none','solid']);
    if (kind === 'none') return {none:{}};
    if (kind === 'solid') return borderLine(kind);
    const edges = {};
    for (const side of ['top','right','bottom','left']) {
      const edge = tag(['none','hidden','solid','dotted']);
      edges[side] = edge === 'none' || edge === 'hidden' ? {[edge]:{}} : borderLine(edge);
    }
    return {edges};
  };
  const typedStyle=table=>{
    if(!presence())return null;
    const flags=byte(),extension=table&&inlineTableStyles?byte():0;require((extension&~(tableMinimumWidthEnabled?0x47:7))===0&&(flags!==0||extension!==0)&&(flags&~(table?(rich?255:aligned?31:15):containerFonts?255:7))===0);
    const style={};
    if(table){
      if(flags&1){style.background=string();require(/^#[0-9a-f]{6}$/.test(style.background));}
      if(flags&2)style.border=borderStyle();
      if(flags&4)style.collapse=tag(['separate','collapse']);
      if(flags&8)style.margins=edges();
      if(aligned&&(flags&16))style.float_side=tag(['left','right']);
      if(flags&32){const unit=tag(['px','em','percent']),value=f32();require(Number.isFinite(value)&&value>=0);style.width={unit,value};}
      if(flags&64)style.padding=edges();
      if(flags&128)style.clear=tag(['none','left','right','both']);
      if(extension&1)style.display=tag(['table','inline_block','inline_table']);
      if(extension&2)style.vertical_align=tag(containerFonts?['baseline','middle','top']:['baseline','middle']);
      if(extension&4){const value=f32(),font_scale_basis=tag(['context','normal_body']);require(Number.isFinite(value)&&value>0);style.line_height={value,font_scale_basis};}
      if(extension&0x40){const unit=tag(['px','em','percent']),value=f32();require(Number.isFinite(value)&&value>=0,'Invalid table minimum width');style.min_width={unit,value};tableMinimumWidthFound=true;}
      require(!style.float_side||!['inline_block','inline_table'].includes(style.display),'Contradictory inline table float');
    }else{
      if(flags&1)style.border=borderStyle();
      if(flags&2)style.padding=edges();
      if(flags&4)style.text_align=tag(['left','center','right']);
      if(flags&32)style.width={unit:tag(['px','em','percent']),value:f32()};
      if(flags&64)style.min_width=styleLength();
      if(flags&128)style.vertical_align=tag(['top','middle']);
      if(flags&8){
        const strut=presence()?{font_scale:f32(),font_scale_basis:tag(['invalid','normal_body','css_px'])}:null;
        if(strut)require(strut.font_scale_basis!=='invalid'&&Number.isFinite(strut.font_scale)&&strut.font_scale>=0);
        const kind=tag(['normal','multiplier','length']);
        const height={[kind]:kind==='normal'?{}:kind==='multiplier'?f32():{value:f32(),font_scale_basis:tag(['invalid','normal_body','css_px'])}};
        style.line_height={...(strut?{strut}:{}),height};
      }
      if(flags&16)style.opacity=f32();
      validateCellMetrics(style);
    }
    return style;
  };
  // Gated private tails follow the complete old CellStyle/Table tails.
  let cellBoxHeightsEnabled=false,cellBoxHeightCount=0,principalViewportsEnabled=false,principalViewportCount=0;
  const cellBoxHeight=()=>{
    charge();const value={value:f32(),font_scale_basis:tag(['context','normal_body','css_px']),box_sizing:tag(['content_box','border_box'])};
    validateCellBoxHeight(value);cellBoxHeightCount++;return value;
  };
  const principalBox=()=>({display:tag(['table','block']),width:tag(['auto','fit_content']),
    max_width:tag(['none','containing_100_percent']),overflow_x:tag(['visible','auto']),overflow_y:tag(['visible','auto']),
    box_sizing:tag(['content_box','border_box']),margins:containerMargins()});
  const principalViewport=()=>{
    charge();const max_viewport_width_px=u32(),containing_direction=tag(['ltr','rtl']),length=u32();
    require(length>0&&length<=1024,'Invalid principal language length');
    const language=text(length),narrow=principalBox(),wide=principalBox();
    principalViewportCount++;return {max_viewport_width_px,containing_direction,language,narrow,wide};
  };
  const tableValue=depth=>{
    const flags=byte();
    if(flags===0)return null;
    require(flags===1||(containerFonts&&flags===0x41)||(responsiveCaptionTablesEnabled&&flags===0x81)||
      (tableCaptionDisclosureEnabled&&flags===tableCaptionDisclosureFlag),'Unsupported table flags');
    require(!nested||depth<=16,'Nested table depth exceeds limit');
    if(flags===0x81)charge();
    let geometry;
    if(nested){
      const flags=byte();require((flags&~15)===0);
      if(flags){geometry={border:null,cell_spacing:null,cell_padding:null,width:null};for(const [bit,key] of [[1,'border'],[2,'cell_spacing'],[4,'cell_padding']])if(flags&bit)geometry[key]=u16();
        if(flags&8){const unit=tag(['px','percent']),value=u32();require(unit!=='percent'||value<=100);geometry.width={unit,value};}}
    }
    const result={caption:spans(),rows:list(4,()=>({cells:list((referenceBlocks?13:ordered?12:nested?11:colored?10:9)+(cellBoxHeightsEnabled?1:0),()=>{
      const header=presence(),colspan=u16(),rowspan=u16();require(colspan>=1&&colspan<=100&&rowspan>=1&&rowspan<=100);
      const paintTag = colored ? byte() : 0;
      require(paintTag <= 1 || (cellPaintEnvelope && referenceBlocks && paintTag <= 4), 'Invalid cell background tag');
      const background = paintTag ? rgbString() : null;
      let alternates;
      if (paintTag > 1) {
        const states = paintTag - 1;
        alternates = {};
        if (states & 1) alternates.dark = rgb24();
        if (states & 2) alternates.print = rgb24();
        sawCellPaint = true;
      }
      const values=spans(),cell={header,colspan,rowspan,background,spans:values};
      if(nested){const child=tableValue(depth+1);if(child){require(values.length===0);cell.nested_table=child;}}
      if(ordered&&presence()){require(values.length===0&&!cell.nested_table);cell.blocks=list(blockMinimum(),()=>block(depth));}
      if(referenceBlocks){const style=typedStyle(false);if(style)cell.style=style;}
      if (alternates) (cell.style ??= {}).background_alternates = alternates;
      if(cellBoxHeightsEnabled&&presence())cell.box_height=cellBoxHeight();
      return cell;
    })}))};
    if(referenceBlocks){const style=typedStyle(true);if(style)result.style=style;}
    if(rich&&presence()){require(result.caption.length===0);result.caption_blocks=content(()=>list(blockMinimum(),()=>block(depth)));}
    if(result.style&&['inline_block','inline_table'].includes(result.style.display))require(result.caption.length===0&&result.caption_blocks===undefined&&result.rows.some(row=>row.cells.length>0),'Inline table requires cells and no caption');
    if(flags===tableCaptionDisclosureFlag){
      charge();
      result.caption_disclosure={initially_collapsed:presence(),expand_label:string(),collapse_label:string()};
      validateTableCaptionDisclosure(result);
      tableCaptionDisclosureCount++;
    }
    if(flags===0x41){
      const n=result.rows.length;
      require(n<budget&&bytes.length-p>=21+n,'Truncated table disclosure');
      budget-=1+n;
      const header_row=u32(),header_cell=u32(),initially_collapsed=presence();
      const expand_label=string(),collapse_label=string(),category=string();
      result.disclosure={header_row,header_cell,initially_collapsed,expand_label,collapse_label,category,
        row_modes:Array.from({length:n},()=>tag(['always','collapsed','expanded']))};
      validateTableDisclosure(result);
    }
    if(flags===0x81){
      const max_viewport_width_px=u32(),narrow_box_style=typedStyle(true),narrow_grid_style=typedStyle(true);
      require(narrow_box_style&&narrow_grid_style,'Responsive caption styles are required');
      const max_width={unit:tag(['px','em','percent']),value:f32()},grid_spacing_x=styleLength(),grid_spacing_y=styleLength();
      const margins=edges(),padding=edges();
      // CellLineHeight marker2 already includes its required full font. There
      // is no extra optional-line byte and no second snapshot size authority.
      require(byte()===2,'Responsive caption requires a full owner font strut');
      const font_scale=f32(),font_scale_basis=tag(['context','normal_body','css_px']);
      require(byte()===0,'Caption font has a second size or unsupported script metrics');
      const face=byte();require((face&~0x1b)===0&&(face&0x18)===0x18,'Incomplete caption owner font');
      const font_language=string(),classes=string(),role=tag(roles),font_features=tag(['normal','seven_on']);
      const family_kind=tag(['sans_serif','stack']);
      let font_family='sans_serif';
      if(family_kind==='stack'){
        const n=count(4);require(n<=16,'Too many caption font families');
        font_family={stack:{names:Array.from({length:n},()=>string()),fallback:tag(['sans_serif','serif'])}};
      }
      const owner_font={font_scale,font_scale_basis,small:false,superscript:false,subscript:false,font_normalized:false,
        bold:!!(face&1),italic:!!(face&2),code:false,language:font_language,classes,role,font_features,font_family};
      require(byte()===2,'Caption line must be a computed length');
      const line={strut:{font_scale,font_scale_basis,owner_font},height:{length:{value:f32(),font_scale_basis:tag(['context','normal_body','css_px'])}}};
      const text_align=tag(['left','center','right']),containing_direction=tag(['ltr','rtl']),grid_direction=tag(['ltr','rtl']),language=string();
      const focus_paint=presence()?{mode:tag(['authored_none','ua_auto']),color:presence()?figureColor():null}:null;
      result.caption_viewport={max_viewport_width_px,narrow_box_style,narrow_grid_style,max_width,grid_spacing_x,grid_spacing_y,
        caption_box:{margins,padding,line,text_align},containing_direction,grid_direction,language,focus_paint};
      validateResponsiveCaptionTable(geometry?{...result,geometry}:result);
      responsiveCaptionTableCount++;
    }
    if(geometry)result.geometry=geometry;
    if(principalViewportsEnabled&&presence()){result.principal_viewport=principalViewport();validateTablePrincipalViewport(result);}
    return result;
  };
  const figureColor=()=>{const kind=tag(['native_theme','transparent','rgb']);if(kind!=='rgb')return {kind};const value=string();require(/^#[0-9a-f]{6}$/.test(value));return {kind,value};};
  const figureBorder=()=>{const kind=tag(['none','solid']);return kind==='none'?{kind}:{kind,width:styleLength(),color:figureColor()};};
  const videoControl=()=>{
    charge();
    const videoString=()=>{const n=u32();require(n>0&&n<=4096,'Invalid video string length');return text(n);};
    const control={width_px:u32(),height_px:u32(),requested:{start_ms:u32(),end_ms:u32()},observed:{start_ms:u32(),end_ms:u32()},poster_url:videoString()};
    const n=count(20);require(n>=1&&n<=8,'Invalid video source count');
    control.sources=Array.from({length:n},()=>({url:videoString(),mime:videoString(),transcode_key:videoString(),width_px:u32(),height_px:u32()}));
    return control;
  };
  const figure=tableDepth=>{
    const figureTag=byte();
    if(figureTag===0)return null;
    if(figureTag===10){
      require(videoFiguresEnabled,'Table video requires DPRb');charge();
      const action=spanValue(),value=neutralVideoTableFigure();
      value.caption=spans();
      if(presence()){require(value.caption.length===0);value.caption_blocks=content(()=>list(blockMinimum(),()=>block(tableDepth)));}
      const control=videoControl();
      const layout=readVideoTableLayout({byte,u32,f32,charge,string:maximum=>{const n=u32();require(n<=maximum,'Video table string exceeds bound');return text(n);}});
      value.video_content={action,control,layout};
      validateVideoContent(value.video_content);validateVideoTableFigure(value);videoFigureCount++;return value;
    }
    // The Writer has two missing-media encodings: plain (K and later)
    // and table-caption layout (container fonts). Only tag 6 has a layout tail.
    const missing=(figureTag===2 && inlineTableStyles) || (figureTag===6 && containerFonts);
    require(missing||(figureTag===5&&containerFonts)||figureTag===1||figureTag===8||(figureTag===9&&videoFiguresEnabled),'Unsupported figure discriminator');
    require(bytes.length-p>=(missing?78:123));
    const value={format:tag(['thumbnail','framed']),placement:tag(['none','center','float_left','float_right']),clear:tag(['none','left','right','both']),margins:edges(),image_insets:edges(),caption_padding:edges(),caption_font_scale:f32(),caption_line_height:styleLength(),frame_background:figureColor(),frame_border:figureBorder(),image_background:figureColor(),image_border:figureBorder(),caption_foreground:figureColor(),caption_background:figureColor()};
    require(figureTag!==9||value.format==='thumbnail','Video figure requires thumbnail format');
    require(Number.isFinite(value.caption_font_scale)&&value.caption_font_scale>=0);charge();
    const action=spanValue();
    if(missing){
      value.missing_content={label:action,width:styleLength(),line_height:styleLength()};
      if(presence())value.missing_content.link_paint=tag(['vector_new_link_v1']);
    }else if(figureTag!==9)value.image_span=action;
    value.caption=spans();
    if(presence()){require(value.caption.length===0);value.caption_blocks=content(()=>list(blockMinimum(),()=>block(tableDepth)));}
    if(presence())value.caption_text_align=tag(['left','center','right']);
    if(!missing&&figureTag!==9)value.sizing=tag(['intrinsic','original_width_with_height_bound','requested_fit','requested_fit_cap_original_width']);
    if(presence()){value.frame_min_width=styleLength();require(value.frame_min_width.unit==='px');}
    if(missing){
      if(figureTag===6)value.table_caption_layout=readMissingTableLayout({tag,byte,u32,f32,string,presence,count,styleLength,signedLength,figureColor,
        containerStyle:()=>containerStyle(false,false,null,true)});
      validateMissingFigure(value);
      return value;
    }
    if(figureTag===9){
      const control=videoControl();
      value.video_content={action,control};
      if(presence()){
        charge();value.video_content.screen_max_width={max_width_px:u32(),float_side:tag(['none','left','right']),margins:containerMargins(),clear:tag(['none','left','right','both'])};
      }
      validateVideoContent(value.video_content);videoFigureCount++;
      return value;
    }
    if(figureTag===5)value.table_caption_layout=readMissingTableLayout({tag,byte,u32,f32,string,presence,count,styleLength,signedLength,figureColor,
      containerStyle:()=>containerStyle(false,false,null,true),ready:true});
    if(figureTag===5)validateReadyTableFigure(value);
    if(figureTag===8){
      value.intrinsic_size={width_px:u32(),height_px:u32()};
      validateFigureIntrinsicSize(value);
    }
    const image=value.image_span.image;require(image);
    require(value.sizing==='intrinsic'?value.format==='framed':value.sizing==='original_width_with_height_bound'?value.format==='framed'&&image.height_px!=null:value.format==='thumbnail'&&image.width_px!=null);
    return value;
  };
  const flowParts=tableDepth=>list(5,()=>{const kind=tag(['inline','figure','scope']);if(kind==='inline')return {kind,spans:spans(),figure:null,scope:null};if(kind==='figure'){const value=figure(tableDepth);require(value);return {kind,spans:[],figure:value,scope:null};}return {kind,spans:[],figure:null,scope:content(()=>{const mode=tag(['isolate','isolate_override']),authored_direction=tag([null,'ltr','rtl','auto']),resolved_direction=tag(['ltr','rtl']),language=presence()?string():null;require(authored_direction==='ltr'?resolved_direction==='ltr':authored_direction==='rtl'?resolved_direction==='rtl':!(mode==='isolate_override'));return {mode,authored_direction,resolved_direction,language,parts:flowParts(tableDepth)};})};});
  // Source-authored section wrappers use the positioned Container vocabulary.
  // Decode only the three closed shapes validated by the producer for this wrapper.
  function readWrappedHeadings(sections){
    const n=count(4);
    require(n>0&&n<=sections.length,'Invalid styled heading count');
    let previous=-1;
    for(let i=0;i<n;i++){
      const current=index(sections.length);
      require(current>previous,'Unordered styled heading');
      previous=current;
      // margins, padding, clear, border, line height, owner scale, position, family
      require(u32()===0x491813,'Unsupported wrapped heading box fields');
      const box={margins:edges(),padding:edges(),clear:tag(['none','left','right','both']),border:containerBorder(),
        line_height:containerLineHeight(),owner_font_scale:f32(),positioning:tag(['relative_auto']),font_family:tag(['sans_serif'])};
      require(byte()===0,'Unknown heading box extension');
      const font=rubyFontSnapshot(true),direction=tag(['ltr','rtl']);
      require(byte()===4,'Unsupported heading wrappers');
      // Outer holds source margins, border edges and visible-x/clip-y overflow.
      require(u32()===0x8801,'Unsupported outer heading wrapper');
      const margins=edges();
      require(byte()===2&&byte()===4,'Unsupported heading stroke');
      const stroke={width:styleLength(),color:containerColor()};
      const border={edges:{top:{dashed:stroke}}};
      for(const side of ['right','bottom','left']){
        require(byte()===0,'Unsupported heading edge');
        border.edges[side]={none:{}};
      }
      require(byte()===3&&byte()===0,'Unsupported outer heading overflow');
      require(u32()===2,'Unsupported inner heading wrapper');
      const padding=edges();
      require(byte()===0,'Unsupported inner heading extension');
      sections[current].heading_style={box,font,direction,wrappers:{
        outer:{margins,border,overflow:'visible_x_clip_y'},inner:{padding},title_block_padding_right:styleLength()}};
      validateWrappedHeading(sections[current]);
    }
  }

  const block=(tableDepth=0,parentStyle=null,sectionRoot=false)=>{
    const kind=tag(containers?blocks:blocks.slice(0,-1)),depth=byte(),level=byte();const value={kind,depth,level,spans:spans()};
    if(presence()) value.feature={kind:string(),language:string(),data:string(),tail_kind:string(),tail:string()};
    value.path=string();value.number=string();
    const table=tableValue(tableDepth+1);if(table)value.table=table;
    value.anchor=anchored?string():'';value.anchor_fallback=anchored?string():'';
    if(aligned&&presence())value.text_align=tag(['left','center','right']);
    if(blockGeometry&&presence()){const flags=byte();require(flags!==0&&(flags&~3)===0);value.style={};if(flags&1)value.style.margins=edges();if(flags&2)value.style.padding=edges();require(kind==='paragraph'&&depth===0&&!value.table&&!value.feature&&value.path==='');}
    if(rich){
      const img=figure(tableDepth);if(img){require(value.spans.length===0&&!value.table&&!value.feature&&!value.style&&contentContext(value));value.figure=img;}
      const flowTag=byte();
      if(flowTag===1){require(value.spans.length===0&&!value.table&&!value.feature&&!value.figure&&contentContext(value));value.flow=content(()=>flowParts(tableDepth));}
      else if(flowTag===2){
        require(positionedHeadings&&containerFonts,'Unsupported description body');
        positionedBody=true;
        charge();
        const before={top:styleLength(),bottom:styleLength(),left:styleLength(),width:styleLength(),fill:containerColor()};
        const box=content(()=>({style:containerStyle(true),blocks:list(blockMinimum(),()=>block(tableDepth))}));
        value.description_body={before,box};
        validateDescriptionBody(value);
      }else require(flowTag===0,'Invalid flow tag');
    }
    if(kind==='container'){
      value.container=content(()=>{
        const owner={},style=containerStyle(false,true,owner);
        return {style,blocks:list(blockMinimum(),()=>block(tableDepth,style)),...owner};
      });
      validateContainerBlock(value,{containerFonts,positioned:positionedHeadings,parentStyle,containerDisclosureButtons:disclosureButtonsEnabled});
    }
    if((rubyEnabled||namedSpanFontsEnabled)&&kind==='rule')require(byte()===0,'Unsupported record rule style');
    if(columnLayoutEnabled){
      const policy=tag([null,'auto','avoid']);
      if(policy!==null){
        value.column_break_inside=policy;
        validateColumnBreakInside(value);
        columnLayoutFound=true;
      }
    }
    // Historical blocks can carry inert anchor metadata. The extended writers
    // require an advertised, validated source owner for a nonheading destination.
    if((magic==='DPRY'||magic==='DPRZ'||magic==='DPRa'||magic==='DPRb'||magic==='DPRc')&&kind!=='heading'&&(value.anchor||value.anchor_fallback)){
      require(sourceAnchorsEnabled,'Nonheading anchor without source anchor feature');
      validateSourceAnchor(value,sectionRoot);sourceAnchorCount++;
    }
    if(inlineDestinationsEnabled){
      const values=list(9,()=>{
        const length=u32();require(length>0&&length<=255,'Invalid inline destination ID length');
        return {id:text(length),before_run:u32()};
      });
      if(values.length){
        value.inline_destinations=values;validateInlineDestinationList(value);
        for(const destination of values)require(!declaredSpanFontScales.has(value.spans[destination.before_run]),'Declared following-run font scale');
        inlineDestinationOwners.push(value);
      }
    }
    return value;
  };
  const contentContext=value=>['list_item','definition','example','quotation','term','list_detail','indent'].includes(value.kind)||(value.kind==='paragraph'&&value.depth===0&&value.path==='');
  const magic=text(4);
  namedSpanFontsEnabled=magic==='DPRP';
  videoFiguresEnabled=magic==='DPRb';
  require(magicStrings.has(magic),'Dictionary contains uncompiled records');
  const headerSize = presentationHeaderSize(magic);
  const features = headerSize > 4 ? presentationFeatures(magic, bytes) : 0;
  advance(headerSize - 4);
  tableMinimumWidthEnabled=(magic==='DPRZ'||magic==='DPRa')&&!!(features&tableMinimumWidthFeature);
  atomicInlineBoxes=magic==='DPRa'&&!!(features&atomicInlineBoxFeature);
  if(magic==='DPRc'){cellBoxHeightsEnabled=!!(bytes[8]&1);principalViewportsEnabled=!!(bytes[8]&2);phonosBoxEnabled=!!(bytes[8]&4);}
  tableCaptionDisclosureEnabled=(magic==='DPRa'||magic==='DPRb')&&!!(features&tableCaptionDisclosureFeature);
  if(magic==='DPRY'){
    inlineBoxGroups=!!(features&4);clippedEnabled=!!(features&128);
    imageOccurrences=!!(features&imageOccurrenceFeature);
  }
  if(magic==='DPRZ'||magic==='DPRa'||magic==='DPRb'||magic==='DPRc'){
    responsiveFlowEnabled=!!(features&responsiveFlowFeature);
    sourceAnchorsEnabled=!!(features&sourceAnchorFeature);
    inlineDestinationsEnabled=!!(features&inlineDestinationFeature);
    headingContentDestinationsEnabled=(magic==='DPRa'||magic==='DPRc')&&!!(features&headingContentDestinationFeature);
    responsiveCaptionTablesEnabled=!!(features&responsiveCaptionTableFeature);
    imageOccurrences=!!(features&imageOccurrenceFeature);
    audioEnabled=!!(features&0x2000);
    columnLayoutEnabled=!!(features&columnLayoutFeature);
    clippedEnabled=!!(features&128);
    positionedHeadings=!!(features&0x100);
    disclosureButtonsEnabled=(magic==='DPRa'||magic==='DPRb')&&positionedHeadings&&!!(features&resolvedBorderFeature);
    inlineBoxGroups=!!(features&4);
    containerOwnerFonts=!!(features&containerOwnerFontFeature);
  }
  actionGroupsEnabled=['DPRV','DPRY','DPRZ','DPRa','DPRb','DPRc'].includes(magic);rubyEnabled=magic==='DPRS'||actionGroupsEnabled;containerFonts=magic==='DPRM'||namedSpanFontsEnabled||rubyEnabled;containers=magic==='DPRL'||containerFonts;inlineTableStyles=magic==='DPRK'||containers;rich=magic==='DPRJ'||inlineTableStyles;blockGeometry=magic==='DPRI'||rich;tooltips=magic==='DPRH'||blockGeometry;dynamicCatalogue=magic==='DPRG'||tooltips;componentTargets=magic==='DPRF'||dynamicCatalogue;aligned=magic==='DPRE'||componentTargets;imageBorder=magic==='DPRD'||aligned;referenceBlocks=magic==='DPRC'||imageBorder;based=magic==='DPRB'||referenceBlocks;scaled=magic==='DPRA'||based;referenceItems=magic==='DPR9'||scaled;ordered=magic==='DPR8'||referenceItems;nested=magic==='DPR7'||ordered;if(nested)budget=1<<20;painted=magic==='DPR6'||nested;anchored=magic==='DPR5'||painted;colored=magic==='DPR4'||anchored;explained=magic!=='DPR2';
  const entry={...metadata,presentation_version:magic,display_title:spans(),sections:list((anchored?17:9)+(headingContentDestinationsEnabled?4:0),()=>{
    const section={level:byte(),title:string(),anchor:anchored?string():'',anchor_fallback:anchored?string():''};
    if(headingContentDestinationsEnabled){const id=string();if(id){charge();section.heading_content_destination=id;}}
    section.blocks=list(blockMinimum(),()=>block(0,null,true));return section;
  }),preamble_spans:spans()};
  if(videoFiguresEnabled)entry.presentation_features=features;
  const childPath=(values,root)=>{
    const n=count(4);require(n<=16);let value=values[root];const path=[];
    for(let i=0;i<n;i++){const box=value.description_body?.box??value.container;require(box);const child=index(box.blocks.length);path.push(child);value=box.blocks[child];}
    return path;
  };
  const childPaths=(values,roots)=>{
    const n=count(4);require(n===0||n===roots.length);const paths=[];
    for(let i=0;i<n;i++)paths.push(childPath(values,roots[i]));
    require(n===0||paths.some(path=>path.length>0));return paths;
  };
  // Organization is compiled semantic data, not a renderer-derived index.
  // Retain every wire field after the same owner/index/path validation.
  entry.organization={lexemes:list(containers?37:29,()=>{
    const language=string(),kind=string(),section=index(entry.sections.length),etymology=optional(entry.sections.length);
    const values=entry.sections[section].blocks,n=values.length;
    const definitions=list(containers?34:18,(_,sense)=>{
      const block=index(n),parent=optional(sense),examples=indices(n),quotations=indices(n),notes=indices(n);
      const form=presence()?{relation:string(),target:string(),language:string()}:null;
      const block_path=containers?childPath(values,block):[];
      const example_paths=containers?childPaths(values,examples):[],quotation_paths=containers?childPaths(values,quotations):[],note_paths=containers?childPaths(values,notes):[];
      const value={block,parent,examples,quotations,notes,form};
      // Native writeLexicalFields omits empty optional path arrays.
      for(const [key,path] of Object.entries({block_path,example_paths,quotation_paths,note_paths}))if(path.length)value[key]=path;
      return value;
    });
    const introduction=indices(n),other_blocks=indices(n),related_sections=indices(entry.sections.length);
    const introduction_paths=containers?childPaths(values,introduction):[],other_block_paths=containers?childPaths(values,other_blocks):[];
    const value={language,kind,section,etymology,definitions,introduction,other_blocks,related_sections};
    if(introduction_paths.length)value.introduction_paths=introduction_paths;
    if(other_block_paths.length)value.other_block_paths=other_block_paths;
    return value;
  }),other_sections:indices(entry.sections.length)};
  entry.references=list(referenceBlocks?14:referenceItems?13:20,()=>{
    const kind=referenceItems?tag(['note','fragment']):'note',number=u32();
    require(number>0&&number<0xffffffff);
    let reference;
    if(kind==='fragment')reference={kind,number,group_number:null,name:'',group:string(),spans:spans()};
    else {
      const group_number=u32();require(group_number>0&&group_number<0xffffffff);
      const name=string(),group=string();reference={number,group_number,name,group,spans:spans()};
    }
    if(referenceBlocks){
      if(presence()){require(reference.spans.length===0);reference.blocks=list(blockMinimum(),()=>block());}
    }
    return reference;
  });
  entry.media=list(9,()=>({file:string(),kind:tag(['image','audio']),caption:string()}));
  if(rubyEnabled||namedSpanFontsEnabled){
    const pending=byte();
    // The required caption full font owns both legacy pending debts:
    // cell_owner_fonts(0x80) and extended_font_families(0x04). Count only
    // validated actual owners; do not mask unknown or unrelated pending bits.
    const captionPending=(responsiveCaptionTableCount>0?0x84:0)|(namedSpanFontCount>0?4:0);
    if(namedSpanFontsEnabled){
      require(pending===4&&namedSpanFontCount>0,'Unsupported or missing DPRP font feature');
    }else if(positionedHeadings){
      if(pending===(0x16|captionPending))readWrappedHeadings(entry.sections);
      else require(pending===captionPending&&positionedBody,'Unsupported positioned body or heading fields');
    }else require(pending===captionPending,'Unsupported extended-record body feature');
    if(responsiveFlowEnabled)require(responsiveFlowCount>0,'Missing responsive flow band');
    require(sourceAnchorsEnabled===(sourceAnchorCount>0),'Invalid source anchor feature census');
    if(sourceAnchorsEnabled)validateSourceAnchorDestinations(entry);
    if(headingContentDestinationsEnabled)require(validateHeadingContentDestinations(entry).size>0,'Invalid heading content destination feature census');
    require(inlineDestinationsEnabled===(inlineDestinationOwners.length>0),'Invalid inline destination feature census');
    require(responsiveCaptionTablesEnabled===(responsiveCaptionTableCount>0),'Invalid responsive caption table feature census');
    require(tableCaptionDisclosureEnabled===(tableCaptionDisclosureCount>0),'Invalid table caption disclosure feature census');
    validateInlineDestinationEntry(entry,inlineDestinationOwners);
    require(columnLayoutEnabled===columnLayoutFound,'Invalid column layout feature census');
    require(tableMinimumWidthEnabled===tableMinimumWidthFound,'Invalid table minimum width feature census');
    require(atomicInlineBoxes===(atomicInlineBoxCount>0),'Invalid atomic inline box feature census');
    require(phonosBoxEnabled===(phonosBoxCount>0),'Invalid Phonos box feature census');
    require(cellBoxHeightsEnabled===(cellBoxHeightCount>0),'Invalid cell box height feature census');
    require(principalViewportsEnabled===(principalViewportCount>0),'Invalid principal viewport feature census');
    require(containerOwnerFonts===(containerOwnerFontCount>0),'Invalid container owner font census');
    require(disclosureButtonsEnabled===(disclosureButtonCount>0),'Invalid disclosure button feature census');
    if(imageOccurrences)require(imageOccurrenceCount>0,'Missing inline image occurrence');
    if(audioEnabled){
      require(audioSpans.length>0,'DPRZ audio feature requires an audio control');
      const kinds=new Map();
      for(const item of entry.media)kinds.set(item.file,kinds.has(item.file)?null:item.kind);
      for(const span of audioSpans)validateAudioControl(span,kinds,authoredPhonosChildren.has(span),atomicAudioChildren.has(span));
    }
    if(clippedEnabled)require(clipCount>0,'Missing clipped absolute payload');
    if(inlineBoxGroups)require(boxCount>0,'Missing inline box payload');
    else if(!videoFiguresEnabled&&!namedSpanFontsEnabled&&!clippedEnabled&&!audioEnabled&&!positionedHeadings&&!columnLayoutEnabled&&!tableMinimumWidthEnabled&&!imageOccurrences&&!responsiveFlowEnabled&&!sourceAnchorsEnabled&&!inlineDestinationsEnabled&&!headingContentDestinationsEnabled&&!responsiveCaptionTablesEnabled&&!cellBoxHeightsEnabled&&!principalViewportsEnabled&&!tableCaptionDisclosureEnabled)require(actionGroupsEnabled?actionGroupCount>0:rubyCount>0,actionGroupsEnabled?'DPRV requires inline action payload':'DPRS requires ruby payload');
  }
  const images=[];let inspectedVideo=0;
  const inspect=values=>{for(const span of values||[])if(span.image)images.push(span.image);};
  const inspectTable=value=>{inspect(value.caption);if(value.caption_blocks)inspectBlocks(value.caption_blocks);for(const row of value.rows)for(const cell of row.cells){inspect(cell.spans);if(cell.blocks)inspectBlocks(cell.blocks);if(cell.nested_table)inspectTable(cell.nested_table);}};
  const inspectFigure=value=>{if(value.video_content){inspectedVideo++;inspect([value.video_content.action]);}else inspect([value.missing_content?.label??value.image_span]);inspect(value.caption);if(value.caption_blocks)inspectBlocks(value.caption_blocks);};
  const inspectFlow=parts=>{for(const part of parts){inspect(part.spans);if(part.figure)inspectFigure(part.figure);if(part.scope)inspectFlow(part.scope.parts);}};
  const inspectBlocks=values=>{for(const value of values){inspect(value.spans);if(value.table)inspectTable(value.table);if(value.figure)inspectFigure(value.figure);if(value.flow)inspectFlow(value.flow);const box=value.description_body?.box??value.container;if(box)inspectBlocks(box.blocks);}};
  inspect(entry.display_title);inspect(entry.preamble_spans);for(const section of entry.sections)inspectBlocks(section.blocks);for(const ref of entry.references){inspect(ref.spans);if(ref.blocks)inspectBlocks(ref.blocks);}
  if(images.length){
    if(!dynamicCatalogue)require(entry.media.length<=(aligned?256:128));
    // Build once; values and this local lookup are read-only during validation.
    const catalogue=new Map();
    for(const media of entry.media){const item=catalogue.get(media.file);if(item)item.multiplicity++;else catalogue.set(media.file,{kind:media.kind,multiplicity:1});}
    for(const item of catalogue.values())Object.freeze(item);
    for(const image of images){const item=catalogue.get(image.file);require(item?.multiplicity===1&&item.kind==='image','Invalid inline image catalog identity');}
  }
  require(videoFiguresEnabled===(videoFigureCount>0)&&inspectedVideo===videoFigureCount,'Invalid video figure census');
  if(videoFiguresEnabled)validateVideoEntry(entry);
  if (cellPaintEnvelope) require(sawCellPaint, 'Empty cell paint envelope');
  if (inputBoxEnvelope) require(sawCreateControl, 'Empty page-creation envelope');
  require(p===bytes.length,'Trailing presentation data');return entry;
}

// DAL1 indexes aliases by their source kind and namespace-local key.
export function aliasIndexSourceKind(key) {
  const tag=typeof key==='string' ? key.charCodeAt(0)-48 : 0;
  require(tag>=1 && tag<=7 && key[1]==='\t' && key.length>2,'Invalid compiled alias index key');
  return kinds[tag-1];
}
export function aliasTargetIndexKey(alias) {
  return (kinds.indexOf(alias.target_kind) + 1) + '\t' + alias.target_key;
}

export function decodeAlias(bytes, rawKey) {
  const invalid='Invalid compiled alias';
  require(bytes.length>=15 && utf8.decode(bytes.subarray(0,4))==='DAL1',invalid);
  const view=new DataView(bytes.buffer,bytes.byteOffset,bytes.byteLength);
  const source_namespace=view.getUint32(4,true),sourceKind=bytes[8],hasNamespace=bytes[9],targetNamespace=view.getUint32(10,true),targetKind=bytes[14];
  require(sourceKind>=1&&sourceKind<=7&&hasNamespace<=1&&targetKind<=7,invalid);
  require(hasNamespace===1||targetNamespace===0,invalid);
  require((sourceKind===1)===(source_namespace===0),invalid);
  if(targetKind)require(hasNamespace===1&&(targetKind===1)===(targetNamespace===0),invalid);
  let p=15;
  const field=()=>{
    let n=0,multiplier=1,count=0,b;
    do{require(p<bytes.length&&count++<8,invalid);b=bytes[p++];n+=(b&127)*multiplier;multiplier*=128;}while(b&128);
    require((count===1||b!==0)&&Number.isSafeInteger(n)&&n<=bytes.length-p,invalid);
    const value=bytes.subarray(p,p+n);p+=n;return value;
  };
  const text=()=>utf8.decode(field());
  const source_title=text(),source_key=text(),xml_target=text(),target_title=text(),target_key=text(),fragmentBytes=field(),fragment=utf8.decode(fragmentBytes),presentation=field();
  require(p===bytes.length&&presentation.length>0,invalid);
  for(const value of [source_title,source_key,xml_target,target_title])require(value.length>0&&!value.includes('\0'),invalid);
  require(!target_key.includes('\0')&&!fragment.includes('\0')&&fragmentBytes.length<=255,invalid);
  const key=(kind,title)=>{if(kind===1||kind===7)return title;const colon=title.indexOf(':');require(colon>=0,invalid);return title.slice(colon+1);};
  require(source_key===key(sourceKind,source_title),invalid);
  require(targetKind?target_key.length>0&&target_key===key(targetKind,target_title):target_key.length===0,invalid);
  require(rawKey===sourceKind+'\t'+source_key,invalid);
  const alias={source_namespace,source_kind:kinds[sourceKind-1],source_title,source_key,xml_target,target_title,target_namespace:hasNamespace?targetNamespace:null,target_kind:targetKind?kinds[targetKind-1]:null,target_key,fragment};
  const entry=decode(presentation,{kind:'alias',language:null,language_code:'',title:source_title});
  entry.alias={xml_target,target_title,fragment};
  entry.redirect={source_title,target_title,fragment,followed:false};
  return {alias,entry};
}

export async function buildIndex(source, {publication = false, onAlias} = {}) {
  let p=0, buffer=new Uint8Array(), start=-1;
  async function refill() {
    require(p < source.size, 'Truncated dictionary');
    start = p;
    buffer = await source.read(p, Math.min(256 * 1024, source.size - p));
    require(buffer.length > 0, 'Truncated dictionary');
  }
  async function nul() {
    let prefix;
    while (true) {
      if (p >= start + buffer.length) await refill();
      const at = p - start;
      const remaining = 65536 - (prefix?.length ?? 0);
      const window = buffer.subarray(at, at + remaining + 1);
      const end = window.indexOf(0);
      const part = end < 0 ? window : window.subarray(0, end);
      require(part.length <= remaining);
      p += part.length;
      let raw = part;
      if (prefix) {
        raw = new Uint8Array(prefix.length + part.length);
        raw.set(prefix);
        raw.set(part, prefix.length);
      }
      if (end >= 0) {
        ++p;
        return {text: utf8.decode(raw), raw};
      }
      prefix = raw;
    }
  }
  // The title scan usually brought the record prefix (or the whole alias) into memory.
  const recordBytes = length => {
    const at = p - start;
    if (at >= 0 && at + length <= buffer.length) return buffer.subarray(at, at + length);
    return source.read(p, length);
  };
  const magic=await source.read(0,9);require(utf8.decode(magic.subarray(0,8))==='WIKBLB08','Choose a WIKBLB08 dictionary');
  const kind=kinds[magic[8]-1];require(kind);p=9;
  const metadata={kind,language_code:'',language:null};
  if(kind==='language'){
    metadata.language_code=(await nul()).text;
    metadata.language=(await nul()).text;
    require(metadata.language.length>0);
    // dict-blob-verify admits one unresolved language bucket. Loose Reader
    // files need not be compiler publications; preserve their metadata as-is.
    if(publication && !metadata.language_code)
      require(metadata.language==='Unclassified','Only the Unclassified publication heading may lack a language code');
  }
  const rows=[];let previous=null;
  while(p<source.size){
    const {text:title,raw}=await nul();require(title.length>0);
    if(previous){let i=0;while(i<Math.min(previous.length,raw.length)&&previous[i]===raw[i])i++;require(i<Math.min(previous.length,raw.length)?previous[i]<raw[i]:previous.length<raw.length,'Unsorted dictionary');}previous=raw;
    let length=0,multiplier=1,n=0,b;
    do {
      if (p >= start + buffer.length) await refill();
      b = buffer[p++ - start];
      require(n++ < 8);
      length += (b & 127) * multiplier;
      multiplier *= 128;
    } while (b & 128);
    require(n===1||b!==0);require(Number.isSafeInteger(length)&&length>=4&&length<=128*1024*1024&&length<=source.size-p);
    if(kind==='alias'){
      const {alias}=decodeAlias(await recordBytes(length),title);
      rows.push({title:alias.source_key,raw_key:title,source_kind:alias.source_kind,source_title:alias.source_title,offset:p,length});
      onAlias?.(alias); // Inspect the decoded route without persisting it to the Reader index.
    }else{
      let magic = utf8.decode(await recordBytes(4));
      let header;
      if (magic === 'DPRe' || magic === 'DPRd') {
        // DPRe can wrap DPRd. Two envelopes and a full DPRc header occupy 19 bytes.
        header = await recordBytes(Math.min(length, 19));
        if (magic === 'DPRe') {
          require(header.length >= 9, 'Truncated page-creation envelope');
          require(header[4] === 1, 'Unknown page-creation revision');
          header = header.subarray(5);
        }
        if (cellPaintPrefix(header)) {
          checkCellPaintHeader(header);
          header = header.subarray(5);
        }
        magic = utf8.decode(header.subarray(0, 4));
      }
      require(magic==='KAI1'||magicStrings.has(magic));
      const headerSize = presentationHeaderSize(magic);
      if (headerSize > 4) {
        require((header?.length ?? length) >= headerSize, 'Truncated presentation header');
        presentationFeatures(magic, header ?? await recordBytes(headerSize));
      }
      rows.push({title,offset:p,length});
    }
    require(rows.length<=10000000);p+=length;
  }
  require(kind!=='language'||rows.length>0,'Empty language dictionary');return {metadata,rows};
}
export class RawSource {
  constructor(file){this.file=file;this.size=file.size;}
  async read(offset,length){require(offset>=0&&length>=0&&offset+length<=this.size);return new Uint8Array(await this.file.slice(offset,offset+length).arrayBuffer());}
}
