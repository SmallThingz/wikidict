// Shared by in-worker lookup and the reading view. These compatibility IDs
// exist only in old records without a stored heading-address representation.
import {inlineText} from './inline-text.js';

export const poemTokens = span => (span.classes || '').split(/[ \t\r\n\v\f]+/).filter(Boolean);
export const isPoem = span => poemTokens(span).includes('wikidict-poem');

export function visibleBlock(block,sourceAnchors){
  return block.kind!=='blank'&&(((sourceAnchors||block.kind==='heading')&&(block.anchor||block.anchor_fallback))||block.description_body||block.container||block.figure||block.flow!=null||block.style||block.table||block.kind==='rule'||block.spans?.some(s=>s.inputbox_create||s.image||s.ruby!=null||s.audio_control!=null||s.inline_action_group||s.inline_box_group||s.clipped_absolute||s.text?.trim()||s.trail?.trim())||block.spans?.some(isPoem));
}

// With exactly one empty level-two language section, the visible language
// label owns its address instead of an empty disclosure. Lookup and paint
// must agree on the owner even for bodies that predate stored addresses.
export function emptyLanguageOwner(entry) {
  if (entry.kind !== 'language' || !entry.language) return null;
  let owner=null;
  for (const section of entry.sections) {
    if (section.level!==2 || section.title!==entry.language) continue;
    if (owner || section.blocks.length) return null;
    owner=section;
  }
  return owner;
}

export function sectionIsRendered(section,companion,sourceAnchors) {
  return companion || section.anchor || section.anchor_fallback || section.blocks.some(block=>visibleBlock(block,sourceAnchors));
}

export function sectionHeadingCompanion(section){
  const first=section.blocks?.[0];
  if(!section.title||!first||first.kind!=='heading'||first.level!==section.level)return null;
  if(first.text_align!=null)return null;
  if(section.heading_content_destination)return first;
  if(first.inline_destinations?.length)return first; // Already validated exact untrimmed title/run ownership.
  // A companion moves into the disclosure summary. Don't discard a separately
  // addressed heading, and don't paint two targets for the very same heading.
  if((first.anchor && first.anchor!==section.anchor) ||
     (first.anchor_fallback && first.anchor_fallback!==section.anchor_fallback))return null;
  const mirrored=section.anchor && first.anchor===section.anchor &&
    (first.anchor_fallback||'')===(section.anchor_fallback||'') && !first.style &&
    first.spans?.every(span=>span.kind==='text'&&!span.target);
  let navigable=false,explained=false,styledText=false,visual=false,label='';
  for(const span of first.spans||[]){
    if(span.kind==='line_break'&&span.trail)return null;
    visual=visual||span.image!=null||span.inline_box_group!=null;
    explained=explained||!!span.explanation;
    navigable=navigable||(['link','external_link'].includes(span.kind)&&!!(span.target||(span.kind==='link'&&span.target_fragment))&&!!inlineText([span]));
    const styled=['bold','italic','code','small','superscript','subscript','strike','underline'].some(flag=>span[flag])||
      (span.font_scale_basis==='normal_body'||(span.font_scale!=null&&span.font_scale!==1))||span.foreground!=null||span.background!=null||!!span.classes||!!span.language||!!span.direction||(span.role??'normal')!=='normal';
    styledText=styledText||(span.kind==='text'&&!!span.text&&!span.target&&styled);
    label+=inlineText([span],'\n');
  }
  const trimmed=label.replace(/^[ \t\r\n\u00a0]+|[ \t\r\n\u00a0]+$/g,'');
  return (mirrored||navigable||explained||styledText||visual||first.depth>0)&&trimmed===section.title?first:null;
}

export function legacyDestinations(entry) {
  const candidates = [], counts = new Map();
  // Only these older bodies predate stored section addresses. An empty ID
  // on an anchored record (including the separate DPRP font family) is data.
  const version = entry.presentation_version;
  if (version !== undefined && !legacyVersion(version)) return new Map();
  const add = (value, label) => {
    if (value.anchor || value.anchor_fallback) return;
    const id = label.replaceAll(' ','_');
    if (id) { candidates.push([value,id]); counts.set(id,(counts.get(id)||0)+1); }
  };
  for (const section of entry.sections) {
    add(section,section.title);
    const companion = sectionHeadingCompanion(section);
    for (const block of section.blocks.slice(companion?1:0)) if (block.kind === 'heading') {
      const label = inlineText(block.spans||[],'\n').trim();
      add(block,label);
    }
  }
  return new Map(candidates.filter(([,id]) => counts.get(id) === 1));
}

function legacyVersion(version) {
  return version === 'DPR2' || version === 'DPR3' || version === 'DPR4';
}

export function legacyFragmentRank(entry, matches) {
  // Lookup works on decoded wire records. The renderer additionally accepts
  // legacy unversioned presentation objects; they are not a compiled witness.
  if (!legacyVersion(entry.presentation_version)) return 0;
  const ids=legacyDestinations(entry), owner=emptyLanguageOwner(entry);
  let rank=0;
  for(const section of entry.sections){
    if(matches(ids.get(section)) && (section===owner || sectionIsRendered(section,sectionHeadingCompanion(section),false))) return 2;
    if(!rank && section.blocks.some(block=>matches(ids.get(block)))) rank=1;
  }
  return rank;
}
