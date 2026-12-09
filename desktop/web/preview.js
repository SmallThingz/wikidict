import {inlineText} from './inline-text.js';
import {sectionHeadingCompanion} from './heading-addresses.js';
export {inlineText} from './inline-text.js';

const mediaClasses = new Set(['wikidict-media', 'audiotable']);

function previewText(block) {
  return inlineText((block.spans || [])
    .filter(span => !(span.classes || '').split(/\s+/).some(token => mediaClasses.has(token)))).trim();
}

// The normal walk exposes blocks (including containers inside a table).
// The last-resort walk exposes authored table runs, never their legacy shadows.
function* previewContent(values,tableOnly=false) {
  let budget=2<<20;
  const spend=depth=>{if(depth>64||--budget<0)throw Error('Preview structure exceeds reader limit');};
  function* figure(value,depth){
    if(value.caption_blocks!=null)yield* descend(value.caption_blocks,true,depth+1);
    else if(tableOnly&&value.caption)yield {spans:value.caption};
  }
  function* flow(parts,depth){
    for(const part of parts){
      spend(depth);
      if(part.figure)yield* figure(part.figure,depth);
      else if(part.scope)yield* flow(part.scope.parts,depth+1);
      else if(tableOnly&&part.spans)yield part;
    }
  }
  function* table(value,depth){
    spend(depth);
    if(value.caption_blocks!=null)yield* descend(value.caption_blocks,true,depth+1);
    else if(tableOnly&&value.caption)yield {spans:value.caption};
    for(const row of value.rows||[]){
      spend(depth);
      for(const cell of row.cells||[]){
        spend(depth);
        if(cell.blocks!=null)yield* descend(cell.blocks,true,depth+1);
        else if(cell.nested_table)yield* table(cell.nested_table,depth+1);
        else if(tableOnly)yield cell;
      }
    }
  }
  function* descend(blocks,onlyContainers,depth){
    for(const block of blocks){
      spend(depth);
      const box=block.description_body?.box??block.container;
      if(box){yield* descend(box.blocks,false,depth+1);continue;}
      if(tableOnly ? !block.table&&!block.figure&&block.flow==null&&block.kind!=='rule' : !onlyContainers)yield block;
      if(block.table)yield* table(block.table,depth+1);
      if(block.figure)yield* figure(block.figure,depth+1);
      if(block.flow)yield* flow(block.flow,depth+1);
    }
  }
  if(tableOnly){
    for(const block of values){spend(0);if(block.table)yield* table(block.table,1);}
  }else yield* descend(values,false,0);
}

export const previewBlocks=values=>Array.from(previewContent(values));

// Bound multi-run clues in UTF-16 units, like the native saved card. A new
// separator is emitted only when at least one entire code point fits.
function appendClue(clue,text) {
  if(!text)return clue;
  const separator=clue?' · ':'',room=420-clue.length-separator.length;
  let n=Math.min(room,text.length);
  if(n<text.length&&n>0&&/[\uD800-\uDBFF]/.test(text[n-1])&&/[\uDC00-\uDFFF]/.test(text[n]))n--;
  return n>0?clue+separator+text.slice(0,n):clue;
}

export function entryClue(entry) {
  let first='',collectBody=false;
  function* blocks(omitCompanions){
    for(const section of entry.sections){
      const companion=omitCompanions?sectionHeadingCompanion(section):null;
      for(const block of section.blocks){
        if(block===companion){
          // The displayed section summary is not its authored body. If it
          // would have been our first clue, collect body runs in reading order.
          if(!first)collectBody=true;
        }else yield block;
      }
    }
  }
  for(const block of previewContent(blocks(true))){
    if(block.kind==='definition'){
      const meaning=previewText(block);
      if(meaning)return appendClue('',meaning);
    }else if(!first&&!block.table){
      const text=previewText(block);
      if(text && text===entry.title)collectBody=true;
      first=appendClue('',collectBody?text.replace(/\s+/gu,' '):text);
    }else if(collectBody&&first.length<417&&!block.table&&
             block.kind!=='heading'&&block.kind!=='preformatted'&&block.kind!=='blank'&&block.kind!=='rule'){
      // Keep the authored explanation, not another label or standalone code.
      const text=previewText(block).replace(/\s+/gu,' ');
      if(text){
        const next=appendClue(first,text);
        if(next===first)collectBody=false;
        first=next;
      }
    }
  }
  if(first)return first;
  // Match the native table-only saved clue: caption, then cells in source order.
  let clue='';
  for(const run of previewContent(blocks(false),true)){
    const text=previewText(run).replace(/\s+/gu,' ');
    if(!text)continue;
    const next=appendClue(clue,text);
    if(next===clue)break;
    clue=next;
    if(clue.length>=417)break;
  }
  return clue||entry.title;
}

export const hitKey = hit => JSON.stringify([hit.dictionary, hit.context || hit.dictionary, hit.raw_key ?? hit.title]);

// Keep hitKey stable for persisted scores and legacy rows. Only coalesce
// list entries whose displayed identities do not contradict one another.
const agrees = (stored, selected) => stored==null || stored===selected;
export function sameListedWord(item, hit, identity=hitKey(hit)) {
  // A canonical lookup can refresh an older unlabelled row, not vice versa:
  // a legacy selection cannot vouch for a different explicitly tagged row.
  return item.title===hit.title && agrees(item.source_edition,hit.source_edition) &&
    agrees(item.language,hit.language) && agrees(item.kind,hit.kind) && hitKey(item)===identity;
}

export function refreshSavedClue(saved, hit, clue) {
  const identity = hitKey(hit);
  let changed = false;
  const refreshed = saved.map(item => {
    if (item.clue === clue || !sameListedWord(item, hit, identity)) return item;
    changed = true;
    return {...item, clue};
  });
  return changed ? refreshed : saved;
}
