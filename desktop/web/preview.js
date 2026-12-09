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

export function previewBlocks(values) {
  // Each table wrapper adds at most one visit per decoded block/cell item.
  let budget=2<<20;
  const spend=depth=>{if(depth>64||--budget<0)throw Error('Preview structure exceeds reader limit');};
  const append=(target,values)=>{for(const value of values)target.push(value);};
  const figure=(value,depth)=>descend(value.caption_blocks||[],true,depth+1);
  const flow=(values,depth)=>values.flatMap(part=>{spend(depth);return part.figure?figure(part.figure,depth):part.scope?flow(part.scope.parts,depth+1):[];});
  const table=(value,depth)=>{
    spend(depth);const result=descend(value.caption_blocks||[],true,depth+1);
    for(const row of value.rows||[]){spend(depth);for(const cell of row.cells||[]){spend(depth);append(result,cell.blocks!=null?descend(cell.blocks,true,depth+1):cell.nested_table?table(cell.nested_table,depth+1):[]);}}
    return result;
  };
  const descend=(values,onlyContainers=false,depth=0)=>values.flatMap(block=>{
    spend(depth);
    const box=block.description_body?.box??block.container;
    if(box)return descend(box.blocks,false,depth+1);
    // Preserve the older opaque-table preview policy, but discover L owners in
    // every supported host rather than losing their newly represented bodies.
    const result=onlyContainers?[]:[block];
    if(block.table)append(result,table(block.table,depth+1));
    if(block.figure)append(result,figure(block.figure,depth+1));
    if(block.flow)append(result,flow(block.flow,depth+1));
    return result;
  });
  return descend(values);
}

export function entryClue(entry) {
  const blocks = previewBlocks(entry.sections.flatMap(section=>section.blocks));
  for (const block of blocks) {
    if (block.kind === 'definition') {
      const text = previewText(block);
      if (text) return text;
    }
  }
  for (const block of blocks) {
    const text = previewText(block);
    if (text) return text;
  }
  return entry.title;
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
