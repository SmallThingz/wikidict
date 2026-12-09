const mediaClasses = new Set(['wikidict-media', 'audiotable']);

export function inlineText(values,lineBreak=' '){
  let budget=1048576;
  const chunks=[];
  const items=(values,depth)=>{
    if(depth>16||!Array.isArray(values)||(budget-=values.length)<0)throw Error('Inline text exceeds reader limit');
    return values;
  };
  const text=(values,depth)=>{
    for(const span of items(values,depth)){
      if(span.kind==='line_break'){if(lineBreak)chunks.push(lineBreak);}
      else if(span.inline_action_group||span.inline_box_group)text((span.inline_action_group??span.inline_box_group).spans,depth+1);
      else if(span.ruby){
        // Match the native plain-text projection, not the graphical layout:
        // bases precede annotations in each segment. Never invent a delimiter
        // when the source supplied rp or when an implicit reading is empty.
        for(const segment of items(span.ruby.segments,depth+1)){
          text(segment.gap_before,depth+1);
          for(const base of items(segment.bases,depth+1)){
            text(base.gap_before,depth+1);text(base.spans,depth+1);
          }
          for(const annotation of items(segment.annotations,depth+1)){
            text(annotation.gap_before,depth+1);
            if(annotation.explicit_fallback){
              text(annotation.fallback_before,depth+1);text(annotation.spans,depth+1);text(annotation.fallback_after,depth+1);
            }else{
              const start=chunks.length;
              chunks.push('（');text(annotation.spans,depth+1);
              if(chunks.length===start+1)chunks.pop();else chunks.push('）');
            }
          }
        }
      }else if(span.text)chunks.push(span.text);
      if(span.trail)chunks.push(span.trail);
    }
  };
  text(values,0);
  return chunks.join('');
}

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
  const blocks=entry.sections.flatMap(section=>section.blocks);
  let first='',headword=false;
  for(const block of previewContent(blocks)){
    if(block.kind==='definition'){
      const meaning=previewText(block);
      if(meaning)return appendClue('',meaning);
    }else if(!first&&!block.table){
      first=previewText(block);
      headword=!!first&&first===entry.title;
      if(headword)first=appendClue('',first);
    }else if(headword&&first.length<417&&!block.table&&
             block.kind!=='heading'&&block.kind!=='preformatted'&&block.kind!=='blank'&&block.kind!=='rule'){
      // A literal headword isn't a meaning. Keep the authored explanation
      // after it; never turn a section label or standalone code into one.
      const text=previewText(block);
      if(text){
        const next=appendClue(first,text);
        if(next===first)headword=false;
        first=next;
      }
    }
  }
  if(first)return first;
  // Match the native table-only saved clue: caption, then cells in source order.
  let clue='';
  for(const run of previewContent(blocks,true)){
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

export function refreshSavedClue(saved, hit, clue) {
  const identity = hitKey(hit);
  let changed = false;
  const refreshed = saved.map(item => {
    if (hitKey(item) !== identity || item.clue === clue) return item;
    changed = true;
    return {...item, clue};
  });
  return changed ? refreshed : saved;
}
