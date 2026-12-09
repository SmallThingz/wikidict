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
