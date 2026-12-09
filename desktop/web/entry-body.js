import {emptyLanguageOwner,sectionHeadingCompanion,sectionIsRendered,visitBlocks} from './heading-addresses.js';

// Same distinction as the terminal Reader: an authored display title names
// an entry, but does not supply its body. A followed redirect can return a
// bodyless language entry; the DAL1 source record is not itself one.
export function emptyLanguageBody(entry) {
  return entry.kind==='language' && entry.alias==null && entry.sections?.length===0 &&
    !entry.preamble_spans?.length && !entry.references?.length && !entry.media?.length &&
    !entry.organization?.lexemes?.length && !entry.organization?.other_sections?.length;
}

// Stock supplies the visibility it already established while rendering. After
// a native refusal, only explain empty content when even an addressable block
// could not have made a section visible. Never infer this from the refusal.
export function emptySelectionNotice(entry, hasVisibleSection) {
  if (emptyLanguageBody(entry)) return 'No entry content in this dictionary.';
  if (entry.kind!=='language' || entry.alias!=null || !entry.sections?.length ||
      entry.preamble_spans?.length || entry.references?.length || entry.media?.length) return null;
  if (hasVisibleSection===undefined) {
    const owner=emptyLanguageOwner(entry);
    hasVisibleSection=entry.sections.some(s=>s!==owner && sectionIsRendered(s,sectionHeadingCompanion(s),true));
  }
  return hasVisibleSection ? null : 'No visible entry content in this dictionary selection.';
}

// Both reading routes position the app-owned heading relative to this flow root.
export function usesArticleFlowRoot(entry) {
  let hasTableFloat=false;
  const inspectTableFloat=table=>{
    if(table.style?.float_side!=null){if(!['left','right'].includes(table.style.float_side))throw Error('Invalid table float side');hasTableFloat=true;}
    for(const row of table.rows||[])for(const cell of row.cells||[])if(cell.nested_table)inspectTableFloat(cell.nested_table);
  };
  const figureFloats=value=>value?.placement?.startsWith('float_')||!!(value?.video_content?.layout&&[value.video_content.layout.table.wide,value.video_content.layout.table.narrow].some(state=>state.wrapper.float_side!=='none'));
  const flowFloat=parts=>parts.some(part=>figureFloats(part.figure)||(part.scope&&flowFloat(part.scope.parts)));
  const inspectFloat=block=>{if(block.table)inspectTableFloat(block.table);if(block.container||figureFloats(block.figure)||(block.flow&&flowFloat(block.flow)))hasTableFloat=true;};
  for(const section of entry.sections)visitBlocks(section.blocks,inspectFloat);
  for(const ref of entry.references||[])if(Array.isArray(ref.blocks))visitBlocks(ref.blocks,inspectFloat);
  return hasTableFloat;
}
