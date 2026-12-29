import {safeURL} from './validate.js';
import {articleDefaults} from './article-defaults.js';
import {legacyDestinations} from './heading-addresses.js';
import {readingDisclosureState,restoreReadingDisclosures,sectionHeadingCompanion} from './renderer.js';
import {linkNameCandidate} from './check-edition-link-name.js';

// Shared mount for bulk inspection and an actual fragment arrival. Leave disclosures
// in their normal Reader state until the caller deliberately expands them.
export function mountAuditEntry(main,entry,edition) {
  main.replaceChildren();
  window.auditActions = [];
  const settings = articleDefaults;
  main.replaceChildren(Product.renderEntry(entry, (...args) => window.auditActions.push(args), settings,
    (m, c) => Product.mediaView(m, settings, edition, c),
    (el, img, occurrence) => Product.loadInlineImage(el, img, settings, edition, occurrence),
    (target, fragment) => Product.inlineImageActionURL(target, edition, fragment)));
  // Match the Reader's post-mount range check before audit-only expansion.
  Product.validateInlineDestinationLayout(main);
}

const visibleText = span => span && typeof span === 'object' && ['text', 'link', 'external_link'].includes(span.kind) &&
  typeof span.text === 'string' && span.font_scale !== 0;

export const normalizeVisibleText = text => text.normalize('NFC').replace(/\s+/gu, ' ').trim();

// A text Range has geometry even inside a fully transparent ancestor. A
// display:contents text parent has no box of its own: use its inherited text
// style, and check ancestor opacity on the nearest actual box.
function textCanPaint(owner, style = getComputedStyle(owner)) {
  if (style.visibility !== 'visible' || parseFloat(style.fontSize) === 0) return false;
  while (style.display === 'contents') {
    owner = owner.parentElement;
    if (!owner) return false;
    style = getComputedStyle(owner);
  }
  return owner.checkVisibility({checkOpacity:true});
}

// Rich titles can contain ruby, images or generated controls with no literal
// text equivalent. Only compare runs whose fields preserve their spelling.
const titleTextFields = new Set(['kind','text','trail','language','direction','role','classes','bold','italic',
  'code','small','superscript','subscript','strike','underline','explanation','tooltip','foreground','background']);
function literalRunText(spans, fields) {
  let result = '';
  for (const span of spans) {
    if (span?.kind !== 'text' || typeof span.text !== 'string' ||
        Object.keys(span).some(k => !fields.has(k) && span[k] != null && span[k] !== false && span[k] !== ''))
      return null;
    result += span.text + (span.trail || '');
  }
  return result.trim() || null; // whitespace-only edge runs can be compacted
}

export function hasRenderedHeading(main, entry, requireSpelling = false) {
  const h = main.querySelector('h1');
  if (!h?.getBoundingClientRect().height || !h.checkVisibility({checkOpacity:true})) return false;
  const authored = !!entry.display_title?.length;
  const expected = authored ? literalRunText(entry.display_title, titleTextFields) : entry.title;
  if (!expected?.trim()) return !requireSpelling;
  const walker = main.ownerDocument.createTreeWalker(h, NodeFilter.SHOW_TEXT);
  const range = main.ownerDocument.createRange();
  let text = '', node;
  while ((node = walker.nextNode())) {
    if (!textCanPaint(node.parentElement)) continue;
    range.selectNodeContents(node);
    if ([...range.getClientRects()].some(r => r.width && r.height)) text += node.data;
  }
  return (authored ? text.trim() : text) === expected;
}

// Range rectangles describe the scrollable text even when clip-path removes
// every painted pixel. Keep accessible messages and authored screen-reader
// text in the document. Skip their ranges only while their CSS clips apply.
export function* articleGeometryText(main) {
  const walker = main.ownerDocument.createTreeWalker(main,NodeFilter.SHOW_TEXT);
  const hasClippedBodies = !!main.querySelector('.compiled-clipped-body');
  let node;
  while ((node = walker.nextNode())) {
    const owner = node.parentElement;
    if (!node.data.trim() || owner.closest('h1,.entry-language,.entry-empty-notice,summary,footer,script,style')) continue;
    const style = getComputedStyle(owner);
    if (!textCanPaint(owner, style) ||
        (style.clipPath === 'inset(50%)' && owner.matches(':is(.inline-audio-control,.phonos-control) > .audio-control-status[role="status"]'))) continue;
    if (hasClippedBodies) {
      // The actual text can be several inline formatting runs below its
      // positioned clipping box. An unclipped occurrence still counts.
      const body = owner.closest('.compiled-clipped-body');
      if (body) {
        const clip = body === owner ? style : getComputedStyle(body);
        if (clip.clipPath === 'inset(50%)' ||
            (clip.position === 'absolute' && clip.clip === 'rect(0px, 0px, 0px, 0px)')) continue;
      }
    }
    yield node;
  }
}

// Measure only ranges already flagged outside the viewport. An authored
// horizontal scroller is not text loss; both rendered edges must be reachable.
export function measureOutsideRange(range,before) {
  const clips=[], scrollers=[];
  for (let el=range.startContainer.parentElement; el && el!==document.body; el=el.parentElement) {
    const overflow=getComputedStyle(el).overflowX;
    if (overflow!=='visible') clips.push(el);
    if ((overflow==='auto' || overflow==='scroll') && el.scrollWidth>el.clientWidth+1) scrollers.push(el);
  }
  const current=(i,edge)=>[...range.getClientRects()].filter(r=>r.width && r.height)[i]?.[edge];
  const visible=x=>Number.isFinite(x) && x>=-.5 && x<=innerWidth+.5 && clips.every(el=>{
    const left=el.getBoundingClientRect().left+el.clientLeft;
    return x>=left-1 && x<=left+el.clientWidth+1;
  });
  const positions=scrollers.map(el=>el.scrollLeft);
  const containers=scrollers.map(el=>el.tagName.toLowerCase()).join('/') || '(none)';
  for (const [i,r] of before.entries()) for (const edge of ['left','right']) {
    if (visible(r[edge])) continue;
    try {
      // An outer clip or the viewport may expose only part of a scrollport.
      // If nested ports start entirely offscreen, align locally first; moving
      // their parent can expose an interval on the second pass.
      let reached=false;
      for (let pass=0; pass<(scrollers.length>1?2:1) && !reached; ++pass) {
        for (const el of scrollers) {
          const left=el.getBoundingClientRect().left+el.clientLeft, right=left+el.clientWidth;
          let lo=Math.max(0,left), hi=Math.min(innerWidth,right);
          for (let j=clips.indexOf(el)+1; j<clips.length; ++j) {
            const parent=clips[j], start=parent.getBoundingClientRect().left+parent.clientLeft;
            lo=Math.max(lo,start);hi=Math.min(hi,start+parent.clientWidth);
          }
          if (hi<=lo) {lo=left;hi=right;}
          const x=current(i,edge), inset=Math.min(1,(hi-lo)/2);
          if (!Number.isFinite(x)) break;
          el.scrollTo({left:el.scrollLeft+x-Math.min(Math.max(x,lo+inset),hi-inset),behavior:'instant'});
        }
        reached=visible(current(i,edge));
      }
      if (!reached) return {reachable:false,containers};
    } finally {
      scrollers.forEach((el,j)=>el.scrollTo({left:positions[j],behavior:'instant'}));
    }
  }
  return {reachable:true,containers};
}

export function expectedTextFragments(...roots) {
  return collectTextFragments(roots, 3);
}

const scriptError = span => typeof span?.text === 'string' && typeof span.classes === 'string' && span.classes.includes('scribunto-error') &&
  ['text','link','external_link'].includes(span.kind) && /(?:^|[ \t\r\n\f])scribunto-error(?:$|[ \t\r\n\f])/u.test(span.classes);

// The same typed input failures can reach either the expansion fallback
// report or a marked Reader span. Neither encoding establishes the operand.
const missingExpansionInputs = new Set(['FileMetadataSnapshotMissing','FileMetadataMediaTypeMissing','FileMetadataCanonicalTitleMissing',
  'InterfaceMessageSnapshotMissing','LanguageNameSnapshotMissing','CommonsDataSnapshotMissing']);
export const isMissingExpansionInput = name => missingExpansionInputs.has(name);

// Read only a complete runtime diagnostic in a marked Reader span. In particular,
// page-link titles are literal source titles, not Wikidata entity or sitelink IDs.
function requestedSnapshot(text) {
  if (!text.startsWith('Lua error in ')) return;
  const match = /: (?:Wikibase (?:(entity|entity-term|entity-text) snapshot missing entity=([QPL][0-9]+(?:-[FS][0-9]+)?)|sitelink snapshot missing entity=(\S+) site=(\S+)|page-link snapshot missing title=(.+))|Site statistics snapshot missing field=(\S+))$/u.exec(text);
  if (!match) {
    const start = text.indexOf(': ', 'Lua error in '.length);
    if (start > 'Lua error in '.length) {
      const error = text.slice(start + 2);
      if (isMissingExpansionInput(error)) return {operation:'expansion',error};
    }
    return;
  }
  const [,operation,entity,siteEntity,site,title,field] = match;
  if (entity) return {operation,entity};
  if (site) return {operation:'sitelink',entity:siteEntity,site};
  if (title) return {operation:'page-link',title};
  if (['pages','articles','files','edits','users','activeUsers','admins'].includes(field) ||
      /^numberof(?:pages|articles|files|edits|users|activeusers|admins)$/i.test(field))
    return {operation:'site-statistics',field};
}

function collectTextFragments(roots, minimumLength, onScriptError, onCitation) {
  const expected = new Set();
  function add(text) {
    if (!text) return;
    const fragment = normalizeVisibleText(text);
    if (fragment.length >= minimumLength) expected.add(fragment);
  }
  function visit(value) {
    if (!value || typeof value !== 'object') return;
    if (!Array.isArray(value)) {
      if (onCitation && value.role === 'reference' && value.kind === 'link') onCitation(value);
      for (const child of Object.values(value)) {
        if (onScriptError && scriptError(child)) onScriptError(child.text, true);
        if (visibleText(child)) add(child.text + (child.trail || ''));
        visit(child);
      }
      return;
    }
    let pending = '', marked = false;
    for (const child of value) {
      // Formatting and link boundaries can split a single error. Report the
      // marked field once, not one failure per span or per disclosure state.
      if (onScriptError && scriptError(child)) { onScriptError(child.text, !marked); marked = true; }
      const text = visibleText(child) ? child.text + (child.trail || '') : '';
      // A combining mark may be stored separately from its base. The browser
      // presents them together, even across a formatting or link boundary.
      if (!/^\p{M}/u.test(text)) {
        add(pending);
        pending = '';
      }
      pending += text;
      visit(child);
    }
    add(pending);
  }
  visit(roots);
  return expected;
}
export function expectedBodyTextFragments(entry) {
  // renderEntry consumes only this exact companion as summary text. Do not
  // discard other headings, nested blocks, references or short definitions.
  const bodies = (entry.sections || []).map(section =>
    sectionHeadingCompanion(section) ? section.blocks.slice(1) : section.blocks);
  return collectTextFragments([bodies, entry.preamble_spans, entry.references], 1);
}

// Leave the article expanded for geometry checks. Capture visible text from
// any rows the reader can reach only by collapsing their own table.
function* alternateRowsForInspection(main) {
  const controls = main.querySelectorAll('button.compiled-container-disclosure, .table-disclosure > button');
  for (const detail of main.querySelectorAll('details')) detail.open = true;
  const tables = new Map();
  for (const button of controls) {
    if (button.getAttribute('aria-expanded') === 'false') button.click();
    if (button.matches('.table-disclosure-header > .table-disclosure > button'))
      tables.set(button.closest('table'), button);
  }

  for (const [table, button] of tables) {
    // Some rows occur only in the collapsed presentation. Reveal their
    // owning tables from the outside in, then restore the expanded layout.
    const onlyCollapsed = Array.from(button.ariaControlsElements ?? table.rows).filter(row => row.hidden);
    if (!onlyCollapsed.length) continue;
    const ancestors = [];
    for (let row = table.closest('tr'); row; row = row.parentElement.closest('tr')) {
      const control = tables.get(row.closest('table'));
      if (row.hidden && control) ancestors.push(control);
    }
    for (let index = ancestors.length - 1; index >= 0; index--) ancestors[index].click();
    button.click();
    try {
      for (const row of onlyCollapsed) {
        if (!row.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) continue;
        yield row;
      }
    } finally {
      button.click();
      for (const control of ancestors) control.click();
    }
  }
}

export function expandArticleForInspection(main, inspectAlternateRow) {
  const alternateText = [];
  for (const row of alternateRowsForInspection(main)) {
    alternateText.push(row.innerText);
    inspectAlternateRow?.(row);
  }
  return alternateText;
}

// Only the requested detail review retains link indexes. Suspend in the real
// presentation state so the caller can read geometry/AX and exercise focus.
// Closing the iterator restores enclosing disclosure states via finally.
export function* unnamedLinksForInspection(main) {
  const indexes = new Map(Array.from(main.querySelectorAll('a'),(a,i)=>[a,i]));
  function* candidates(root) {
    for (const a of root.querySelectorAll('a')) {
      if (!indexes.has(a) || !a.getClientRects().length || linkNameCandidate(a)) continue;
      const ordinal = indexes.get(a);
      indexes.delete(a); // Some cells remain visible in both states.
      yield ordinal;
    }
  }
  for (const row of alternateRowsForInspection(main)) yield* candidates(row);
  yield* candidates(main);
}

// A matching substring elsewhere in the article is not a rendered numbered
// sense. Check uncomplicated literals within the corresponding expanded fold;
// do not infer text from ruby, media, styled boxes or nested list items.
const literalFields = new Set(['kind','text','target','target_fragment','trail','bold','italic','role']);
function literalSense(block) {
  if (block.kind !== 'definition' || (block.list_path ?? block.path) !== '#' || block.style || block.table ||
      block.description_body || block.container || block.figure || block.flow || !block.spans?.length) return '';
  let text = '';
  for (const span of block.spans) {
    if (!['text','link'].includes(span.kind) || typeof span.text !== 'string' ||
        (span.role && span.role !== 'normal') || (span.kind === 'link' && !span.text) ||
        Object.keys(span).some(key => !literalFields.has(key) && span[key] != null && span[key] !== false && span[key] !== ''))
      return '';
    text += span.text + (span.trail || '');
  }
  return normalizeVisibleText(text);
}

// A plain numbered meaning may show an inflected word but link to its
// lemma or to a particular section of it. Local jumps, special namespaces
// and rich actions have separate contracts.
function ordinarySenseLinks(block) {
  const links = block.spans.filter(span => span.kind === 'link');
  return links.length && links.every(span => typeof span.target === 'string' && span.target &&
    !span.target.startsWith('#') && !span.target.includes(':') && normalizeVisibleText(span.text)) ? links : null;
}

function checkSenseLinks(section, links, body, problems) {
  const anchors = [...body.querySelectorAll('a[href]')].filter(a =>
    a.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) &&
    [...a.getClientRects()].some(r => r.width && r.height));
  for (let i = 0; i < Math.max(anchors.length, links.length); i++) {
    const a = anchors[i], span = links[i], href = a?.getAttribute('href');
    let target = null, fragment = null;
    if (href?.startsWith('#')) {
      // A legacy target encodes the whole address; a split action encodes
      // its title and fragment separately. Do not lose the boundary by
      // decoding the entire href before looking for its delimiter.
      const split = href.indexOf('#',1);
      try {
        if (split >= 0) fragment = decodeURIComponent(href.slice(split+1));
        target = decodeURIComponent(href.slice(1,split < 0 ? undefined : split));
      } catch (error) { if (!(error instanceof URIError)) throw error; }
    }
    // A correctly painted word and href can still be withheld from ordinary
    // keyboard or accessibility navigation. Inspect the mounted link without
    // moving focus during a whole-edition scan.
    const barrier = a?.closest('[inert],[aria-hidden="true" i]');
    const access = barrier ? (barrier.hasAttribute('inert') ? 'inert' : 'aria-hidden') : a?.tabIndex < 0 ? 'tabindex' : null;
    if (!access && span && a && target === span.target && fragment === (span.target_fragment ?? null) && normalizeVisibleText(a.innerText) === normalizeVisibleText(span.text)) continue;
    problems.sectionLinkMismatches = (problems.sectionLinkMismatches ?? 0) + 1;
    if (problems.sectionLinkMismatches <= 4) (problems.sectionLinkExamples ??= []).push({
      section, ordinal:i+1, expectedTarget:span ? (span.target + (span.target_fragment == null ? '' : '#'+span.target_fragment)).slice(0,120) : null, visibleHref:href?.slice(0,160) ?? null, ...(access ? {access} : {})
    });
    break; // one defect per drawn meaning, not one per shifted anchor
  }
}

function drawnBodyText(body, firstOnly = false, hardBreaks = false, filter = null) {
  const walk = body.ownerDocument.createTreeWalker(body, NodeFilter.SHOW_TEXT | (hardBreaks || filter ? NodeFilter.SHOW_ELEMENT : 0), filter);
  const range = body.ownerDocument.createRange();
  let drawn = '', node, lastInk, pendingSpace = false;
  while ((node = walk.nextNode())) {
    if (node.nodeType === Node.ELEMENT_NODE) {
      if (node.tagName === 'BR' && node.getClientRects().length && textCanPaint(node)) drawn += '\n';
      continue;
    }
    const parent = node.parentElement;
    if (!node.data || !textCanPaint(parent)) continue;
    if (hardBreaks && !node.data.trim()) { drawn += node.data; continue; }
    range.selectNodeContents(node);
    let first, last;
    for (const rect of range.getClientRects()) if (rect.width && rect.height) { first ??= rect; last = rect; }
    if (!first) {
      // CSS can discard the entire space between links at a line wrap.
      // It separates words only if painted runs actually resume on another line.
      if (lastInk && /^[ \t\r\n\f]+$/u.test(node.data)) pendingSpace = true;
      continue;
    }
    if (pendingSpace) {
      const vertical = getComputedStyle(parent).writingMode !== 'horizontal-tb';
      if (vertical ? lastInk.right <= first.left || first.right <= lastInk.left
                   : lastInk.bottom <= first.top || first.bottom <= lastInk.top) drawn += ' ';
      pendingSpace = false;
    }
    drawn += node.data;
    if (firstOnly && node.data.trim()) break;
    lastInk = last;
  }
  return drawn;
}

// Bind the section to the only mounted entry language. Duplicate anchors are ambiguous.
function sourceSection(main, section) {
  const labels=main.querySelectorAll(':scope > .entry-language, :scope > :is(.compiled-table-flow,wikidict-clipped-article) > .entry-language, :scope > wikidict-clipped-article > .compiled-table-flow > .entry-language');
  const label=labels.length===1 ? labels[0] : null, owner=label ? drawnBodyText(label) : null;
  const ids=label ? label.parentElement.querySelectorAll('#'+CSS.escape(section)) : [];
  const details=ids.length===1 && ids[0].tagName==='DETAILS' ? ids[0] : null;
  return {owner,details};
}

// Native matched_example names a language record and one direct definition,
// not a section ID or sense ordinal. Do not count table cells, examples,
// nested containers, or a copy of the same string in another row.
export function drawsDefinitionExample(main,{visible_definition_witness,owner_heading}) {
  const expected=normalizeVisibleText(visible_definition_witness);
  if (!expected) return false;
  for (const body of main.querySelectorAll('.block.definition > .body')) {
    let p=body.parentElement.parentElement;
    while (p && ['LI','OL','UL'].includes(p.tagName)) p=p.parentElement;
    if (p?.tagName!=='DETAILS') continue;
    const label=p.parentElement.querySelector(':scope > .entry-language');
    if (!label || drawnBodyText(label)!==owner_heading) continue;
    if (normalizeVisibleText(drawnBodyText(body))===expected) return true;
  }
  return false;
}

// Only an actual navigation to the heading (not a link or paragraph further
// down the same section) can witness an authored whole-section destination.
export function observeSourceHeadingFragment(main, section, fragment, reveal) {
  const {owner,details}=sourceSection(main,section);
  const summary=details?.querySelector(':scope > summary');
  if (!summary) return {owner,label:null,reached:false,focused:false,visible:false};
  const doc=main.ownerDocument, win=doc.defaultView, previous=doc.activeElement;
  const x=win.scrollX, y=win.scrollY, open=details.open;
  try {
    const reached=reveal(main,fragment), active=doc.activeElement, box=summary.getBoundingClientRect();
    return {owner,label:drawnBodyText(summary),reached,focused:reached && details.open &&
      (active===details || active===summary),visible:box.width>0 && box.height>0 &&
      box.top>=-1 && box.bottom<=win.innerHeight+1 && box.right>0 && box.left<win.innerWidth};
  } finally {
    details.open=open;
    if(doc.activeElement!==previous){
      if(previous===doc.body)doc.activeElement.blur();
      else previous?.focus({preventScroll:true});
    }
    win.scrollTo({left:x,top:y,behavior:'instant'});
  }
}

// Probe the genuine Reader's navigation, then restore the review surface for
// subsequent checks. The LI owns focus, but only its own definition (not a
// nested example or quotation) can supply the requested visible text.
export function observeSourceBodyFragment(main, section, fragment, kind, reveal) {
  const {owner,details}=sourceSection(main,section);
  const candidates=main.querySelectorAll('#'+CSS.escape(fragment)), target=candidates[0];
  const body=candidates.length!==1 || !details || target.closest('details')!==details ? null :
    kind==='definition' && target.matches('ol > li') ? target.querySelector(':scope > .definition > .body') :
    kind==='paragraph' && target.matches('.block.paragraph') ? target.querySelector(':scope > .body') : null;
  if(!body)return {owner,reached:false,focused:false,visible:false,text:null};
  const doc=main.ownerDocument, win=doc.defaultView, previous=doc.activeElement;
  const x=win.scrollX, y=win.scrollY, closed=[], scrollers=[], hadTab=target.hasAttribute('tabindex');
  for(let el=target.parentElement;el;el=el.parentElement){
    if(el.tagName==='DETAILS' && !el.open)closed.push(el);
    if(el.scrollWidth>el.clientWidth || el.scrollHeight>el.clientHeight)scrollers.push([el,el.scrollLeft,el.scrollTop]);
  }
  try {
    const reached=reveal(main,fragment);
    const visible=body.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) &&
      !body.closest('[inert],[aria-hidden="true" i]') && [...body.getClientRects()].some(r=>
        r.width>0 && r.height>0 && r.right>0 && r.left<win.innerWidth && r.bottom>0 && r.top<win.innerHeight);
    return {owner,reached,focused:doc.activeElement===target,visible,text:drawnBodyText(body)};
  } finally {
    if(doc.activeElement!==previous){
      if(previous===doc.body)doc.activeElement?.blur();
      else previous?.focus({preventScroll:true});
    }
    if(!hadTab)target.removeAttribute('tabindex');
    for(const el of closed)el.open=false;
    for(const [el,left,top] of scrollers)el.scrollTo({left,top,behavior:'instant'});
    win.scrollTo({left:x,top:y,behavior:'instant'});
  }
}

function sectionTableCell(details,[tableNo,rowNo,cellNo]) {
  const tables=Array.from(details.querySelectorAll('table')).filter(t=>
    t.closest('details')===details && !details.contains(t.parentElement?.closest('table')));
  return tables[tableNo-1]?.rows[rowNo-1]?.cells[cellNo-1];
}

// Spans occupy visual slots, not extra authored cells. Nested table contents
// are owned by that table, even if the requested cell wraps the whole thing.
export function observeSourceTableCell(main,section,address) {
  const {owner,details}=sourceSection(main,section), cell=details && sectionTableCell(details,address);
  const missing={owner,cell:null};
  if (!cell) return missing;
  const row=cell.parentElement, table=row.closest('table');
  const buttonSelector='.table-disclosure-header > .table-disclosure > button';
  const control=cell.matches('.table-disclosure-header') ? cell.querySelector(':scope > .table-disclosure > button')?.parentElement : null;
  let saved;
  try {
    if (row.hidden) {
      // Expanded and collapsed case rows are mutually exclusive. Only use the
      // actual row controller; a hidden cell without a reachable control fails.
      const button=Array.from(table.querySelectorAll(buttonSelector)).find(b=>b.closest('table')===table);
      if (!button || button.disabled || !textCanPaint(button) || !button.getClientRects().length ||
          (button.ariaControlsElements && !button.ariaControlsElements.includes(row))) return missing;
      saved=readingDisclosureState(main);
      button.click();
    }
    if (!textCanPaint(cell) || !cell.getClientRects().length) return missing;
    const text=drawnBodyText(cell,false,true,{acceptNode:node=>
      node.nodeName==='TABLE' || node===control ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT});
    return {owner,cell:{text:normalizeVisibleText(text),header:cell.tagName==='TH',rowspan:cell.rowSpan,colspan:cell.colSpan}};
  } finally {
    if (saved) restoreReadingDisclosures(main,saved);
  }
}

export function observeSourceLookup(main, section, target, tableCell, fragment) {
  const {owner,details}=sourceSection(main,section);
  const legacy='#'+encodeURIComponent(fragment===undefined?target:target+'#'+fragment);
  const component=fragment===undefined?null:'#'+encodeURIComponent(target)+'#'+encodeURIComponent(fragment);
  const links=main.querySelectorAll('a');
  const cell=details && tableCell ? sectionTableCell(details,tableCell) : null;
  let targets=0,index=-1,name=null,componentized=false;
  if(details) for(const [i,a] of links.entries()) {
    const href=a.getAttribute('href');
    if(a.closest('details')!==details || (href!==legacy && (component===null || href!==component)) ||
        (tableCell && (!cell || a.closest('td,th')!==cell))) continue;
    ++targets;
    index=i;
    componentized=component!==null && href===component;
    name=drawnBodyText(a);
  }
  return {owner,targets,index,name,componentized};
}

// Only a directly owned top-level definition can satisfy a source sense witness.
export function observeSourceSense(main, section, text, locate = false) {
  const {owner,details}=sourceSection(main,section);
  let matches=0, ordinal=-1, total=0;
  if(details) for(const body of details.querySelectorAll(':scope > .compiled-sense-list > li > .definition > .body')) {
    if(normalizeVisibleText(drawnBodyText(body))===normalizeVisibleText(text)) { ++matches; ordinal=total; }
    ++total;
  }
  return {owner,sectionFound:!!details,matches,...(locate && {ordinal,total})};
}

function checkDefinitionOwners(entry, main, problems) {
  const owners = new Map(), shared = new Set();
  const needed = [];
  for (const section of entry.sections || []) {
    if (!section.anchor) continue;
    const expected = new Map(), order = [], linked = new Map();
    let simple = true, flatCount = 0;
    for (const block of section.blocks) {
      if (block.kind === 'definition' && flatCount !== null)
        flatCount = (block.list_path ?? block.path) === '#' ? flatCount + 1 : null;
      const text = literalSense(block);
      if (!text) {
        if (block.kind === 'definition') simple = false;
        continue;
      }
      order.push(text);
      if (expected.has(text)) linked.delete(text); // same spelling does not identify the owning row
      else {
        const links = ordinarySenseLinks(block);
        if (links) linked.set(text,{links,body:null});
      }
      expected.set(text, (expected.get(text) ?? 0) + 1);
      if (!owners.has(text)) owners.set(text,section.anchor);
      else if (owners.get(text) !== section.anchor) shared.add(text);
    }
    if (expected.size || flatCount) needed.push([section.anchor,expected,simple && order.length > 1 ? order : null,flatCount,linked]);
  }
  for (const [id,expected,order,flatCount,linked] of needed) {
    const fold = main.ownerDocument.getElementById(id), visible = new Map();
    let seenCount = 0, drawnBodies = 0, firstDifference;
    if (main.contains(fold) && fold.tagName === 'DETAILS') for (const body of fold.querySelectorAll(':scope > .compiled-sense-list > li > .definition > .body')) {
      if (body.closest('details') !== fold || !body.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) continue;
      const text = normalizeVisibleText(body.innerText);
      const recognized = expected.has(text);
      if (!text || (!recognized && flatCount === null)) continue;
      // innerText can retain a zero-size run alongside a visible word.
      // Only count a matching body when its text actually occupies space.
      const drawn = drawnBodyText(body,!recognized);
      if (!drawn.trim()) continue;
      ++drawnBodies;
      if (!recognized || normalizeVisibleText(drawn) !== text) continue;
      const candidate = linked.get(text);
      if (candidate) candidate.body = body;
      visible.set(text,(visible.get(text) ?? 0)+1);
      if (order && seenCount < order.length && text !== order[seenCount] && !firstDifference)
        firstDifference = {section:id,ordinal:seenCount+1,expected:order[seenCount].slice(0,120),visible:text.slice(0,120)};
      ++seenCount;
    }
    // A rich row can display the same words as a literal one. Do not
    // attribute its links to the literal based on their shared spelling.
    for (const [text,candidate] of linked)
      if (visible.get(text) === 1) checkSenseLinks(id,candidate.links,candidate.body,problems);
    // Mixed formatting (including a source error) can rule out literal text
    // comparison without licensing more visible meanings than were encoded.
    // Nested list paths have a different parent and are not a flat count oracle.
    if (flatCount !== null && drawnBodies > flatCount) {
      problems.surplusSectionSenses = (problems.surplusSectionSenses ?? 0) + drawnBodies - flatCount;
      const examples = problems.surplusDefinitionExamples ??= [];
      if (examples.length < 4) examples.push({section:id,expected:flatCount,visible:drawnBodies});
    }
    let allPresent = true;
    for (const [text,count] of expected) {
      const seen = visible.get(text) ?? 0;
      if (seen >= count) continue;
      allPresent = false;
      const key = shared.has(text) ? 'missingRepeatedSectionSenses' : 'missingSectionSenses';
      const examples = shared.has(text) ? 'missingRepeatedDefinitionExamples' : 'missingDefinitionExamples';
      problems[key] = (problems[key] ?? 0) + 1;
      if (problems[key] <= 4) (problems[examples] ??= []).push({section:id,text:text.slice(0,120),expected:count,visible:seen});
    }
    // A missing or extra recognized sense is not evidence of a permutation.
    if (allPresent && firstDifference && seenCount === order.length) {
      problems.sectionSenseOrder = (problems.sectionSenseOrder ?? 0) + 1;
      if (problems.sectionSenseOrder <= 4) (problems.sectionSenseOrderExamples ??= []).push(firstDifference);
    }
  }
}

// Ordinary inflection cells often consist of one link. Check its address in
// its own row; a second form elsewhere in the table cannot stand in for it.
// Rich media/actions and special namespaces have different routing rules.
function soleCellHref(cell) {
  if (cell.blocks || cell.nested_table || cell.spans?.length !== 1) return null;
  const [s] = cell.spans;
  if (s.kind !== 'link' || !s.text?.trim() || !s.target || /^#|:/u.test(s.target) ||
      (s.role && s.role !== 'normal') || s.explanation ||
      Object.keys(s).some(k => k !== 'target' && k !== 'target_fragment' && !titleTextFields.has(k) &&
        s[k] != null && s[k] !== false && s[k] !== '')) return null;
  return '#' + encodeURIComponent(s.target) + (s.target_fragment == null ? '' : '#' + encodeURIComponent(s.target_fragment));
}

// Check logical text ownership independently of CSS casing or whether another
// cell contains the same word. Disclosure headers can add generated controls;
// rich spans, blocks and nested tables have their own projection contracts.
const cellTextFields = new Set(['kind','text','trail','language','direction','role','bold','italic']);
function literalBlockOrCellText(cell) {
  if (!cell.spans?.length || cell.blocks || cell.nested_table ||
      cell.spans.some(s => s.role && s.role !== 'normal')) return null;
  return literalRunText(cell.spans, cellTextFields);
}

// The native organization supplies the owner, independent of the rendered
// list nesting. Restrict positional comparisons to flat, fully enumerated
// senses and an uninterrupted group of literal #* quotations or #: examples.
const senseDetails = [
  ['quotations','quotation','#*',':scope > ul.compiled-list > li > .quotation > .body'],
  ['examples','example','#:',':scope > dl.compiled-sense-details > dd > .example > .body']
];
// One quotation bullet with a direct #*: continuation. Compare hard
// breaks, not soft wraps. Rich continuations and mixed lists need another
// oracle; they cannot be certified just because the same words occur nearby.
function continuationLines(blocks, def, end) {
  const refs = def.quotations;
  if (refs?.length !== 2 || refs[0] !== def.block+1 || refs[1] !== def.block+2 || end !== def.block+3 ||
      def.quotation_paths?.some(p=>p.length)) return null;
  const head=blocks[refs[0]], tail=blocks[refs[1]];
  if (head.kind!=='quotation' || (head.list_path ?? head.path)!=='#*' ||
      tail.kind!=='quotation' || (tail.list_path ?? tail.path)!=='#*:' || tail.style || tail.feature ||
      tail.container || tail.figure || tail.flow || tail.table || tail.description_body ||
      !head.spans?.some(s=>s.text?.trim()) || !tail.spans?.some(s=>s.kind==='line_break')) return null;
  const lines=[];
  let runs=[];
  for (const s of tail.spans) {
    if (s.kind==='line_break') {
      if (s.trail || !['','\n'].includes(s.text)) return null;
      lines.push(literalBlockOrCellText({spans:runs})); runs=[];
    } else {
      if (/[\n\r]/u.test(s.text) || /[\n\r]/u.test(s.trail ?? '')) return null;
      runs.push(s);
    }
  }
  lines.push(literalBlockOrCellText({spans:runs}));
  return lines.every(Boolean) ? lines.map(normalizeVisibleText) : null;
}

function checkSenseDetails(entry, main, problems) {
  lexemes: for (const lexeme of entry.organization?.lexemes ?? []) {
    const defs = lexeme.definitions;
    if (!defs?.some(d => d.quotations?.length || d.examples?.length)) continue;
    const section = entry.sections[lexeme.section];
    if (!section?.anchor) continue;
    const blocks = section.blocks;
    let ordinal = 0;
    if (blocks.some((b,i) => b.kind === 'definition' &&
      ((b.list_path ?? b.path) !== '#' || defs[ordinal++]?.block !== i)) || ordinal !== defs.length) continue;
    let items;
    function hasSenseItems() {
      if (!items) {
        const fold = main.ownerDocument.getElementById(section.anchor);
        items = main.contains(fold) && fold.tagName==='DETAILS' ? fold.querySelectorAll(':scope > ol.compiled-sense-list > li') : [];
      }
      return items.length === defs.length;
    }
    for (const [i,def] of defs.entries()) {
      const end = defs[i+1]?.block ?? blocks.length;
      const lines = continuationLines(blocks,def,end);
      if (lines) {
        if (!hasSenseItems()) continue lexemes;
        const bullets = items[i].querySelectorAll(':scope > ul.compiled-list > li');
        const bodies = bullets.length===1 ? bullets[0].querySelectorAll(':scope > .quotation > .body') : [];
        const visible = bodies.length===2 ? drawnBodyText(bodies[1],false,true).split('\n').map(normalizeVisibleText) : [];
        for (let line=0;line<Math.max(lines.length,visible.length);++line) {
          if (lines[line]===visible[line]) continue;
          problems.senseDetailMismatches = (problems.senseDetailMismatches ?? 0) + 1;
          if (problems.senseDetailMismatches<=4) (problems.senseDetailExamples ??= []).push({
            section:section.anchor,sense:i+1,kind:'quotation-continuation',line:line+1,
            expected:lines[line]?.slice(0,120) ?? null,visible:visible[line]?.slice(0,120) ?? null
          });
          break;
        }
      }
      for (const [field,kind,path,selector] of senseDetails) {
        const refs = def[field];
        if (!refs?.length || refs.length !== end-def.block-1 || refs.some((n,j) =>
          n !== def.block+j+1 || blocks[n].kind !== kind || (blocks[n].list_path ?? blocks[n].path) !== path)) continue;
        const expected = refs.map(n => blocks[n].style || blocks[n].feature || blocks[n].container ||
          blocks[n].figure || blocks[n].flow || blocks[n].table ? null : literalBlockOrCellText(blocks[n]));
        if (expected.some(text => !text)) continue;
        if (!hasSenseItems()) continue lexemes; // cannot identify this sense by ordinal
        const details = items[i].querySelectorAll(selector);
        for (let j=0; j<Math.max(details.length,expected.length); ++j) {
          const text = details[j] ? normalizeVisibleText(drawnBodyText(details[j])) : null;
          if (j < expected.length && text === normalizeVisibleText(expected[j])) continue;
          problems.senseDetailMismatches = (problems.senseDetailMismatches ?? 0) + 1;
          if (problems.senseDetailMismatches <= 4) (problems.senseDetailExamples ??= []).push({
            section:section.anchor,sense:i+1,kind,ordinal:j+1,expected:expected[j]?.slice(0,120) ?? null,visible:text?.slice(0,120) ?? null
          });
          break;
        }
      }
    }
  }
}

// A translation column can have dozens of ordinary lookup links separated
// by authored breaks in one TD. Compare them per bullet, not as one cell-wide
// inventory: moving a link across a break need not change their overall order.
const bulletFields=new Set([...literalFields,'language','classes','font_scale']);
function bulletColumnMismatch(cell, element) {
  const spans=cell.spans;
  if (cell.header || cell.blocks || cell.nested_table || spans?.[0]?.text!=='• ' ||
      !spans.some(s=>s.kind==='line_break')) return;
  const lines=[{text:'',links:[]}];
  for (const s of spans) {
    const line=lines.at(-1);
    if (s.role && s.role!=='normal' || s.classes && !['mw-selflink selflink','NavFrame NavContent'].includes(s.classes) ||
        s.font_scale===0 || Object.keys(s).some(k=>!bulletFields.has(k) && s[k]!=null && s[k]!==false && s[k]!=='')) return;
    if (!line.text && (s.kind!=='text' || s.text!=='• ')) return;
    if (s.kind==='line_break') {
      if (s.text!=='\n' || s.trail) return;
      lines.push({text:'',links:[]});continue;
    }
    if (s.kind==='link' || s.kind==='external_link') {
      if (!s.target || !s.text || s.trail) return;
      let href;
      if (s.kind==='external_link') {
        // Absolute edition links only. Never resolve a relative URL against the audit page.
        href=safeURL(s.target);
        if (!href || s.target_fragment!=null) return;
      } else {
        if (s.target.startsWith('#') || s.target.split('#',1)[0].includes(':')) return;
        href='#'+encodeURIComponent(s.target)+(s.target_fragment==null?'':'#'+encodeURIComponent(s.target_fragment));
      }
      line.links.push({href,text:s.text,language:s.language});
    } else if (s.kind!=='text') return;
    line.text+=s.text+(s.trail||'');
  }
  if (!lines.at(-1).text || !lines.some(line=>line.links.length)) return;
  let row=0,n=0;
  const fault=reason=>({line:row+1,reason});
  for (const el of element.querySelectorAll('br,a')) {
    if (el.tagName==='BR') {
      if (!textCanPaint(el) || row+1>=lines.length || n!==lines[row].links.length) return fault('bullet-line-links');
      ++row;n=0;continue;
    }
    const link=lines[row].links[n++];
    if (!link || el.getAttribute('href')!==link.href || !textCanPaint(el) || el.tabIndex<0 ||
        el.closest('[inert],[aria-hidden="true" i]') || normalizeVisibleText(drawnBodyText(el))!==normalizeVisibleText(link.text))
      return fault('bullet-line-links');
    if (link.language && el.closest('[lang]')?.lang.toLowerCase()!==link.language.toLowerCase()) return fault('bullet-line-language');
  }
  if (row+1!==lines.length || n!==lines[row].links.length) return fault('bullet-line-links');
  const visible=element.innerText.split('\n');
  for (let i=0;i<lines.length;++i)
    if (normalizeVisibleText(visible[i]??'')!==normalizeVisibleText(lines[i].text)) return {line:i+1,reason:'bullet-line-text'};
  if (visible.length>lines.length) return {line:lines.length+1,reason:'bullet-line-text'};
}

function gridMismatch(value,rows) {
  if (rows.length!==value.rows.length) return {expectedRows:value.rows.length,actualRows:rows.length};
  for (let i=0;i<rows.length;++i) {
    const expected=value.rows[i].cells, actual=rows[i].cells;
    if (actual.length!==expected.length) return {row:i+1,expectedCells:expected.length,actualCells:actual.length};
    for (let j=0;j<actual.length;++j) {
      const a=actual[j],e=expected[j];
      if (a.tagName!==(e.header?'TH':'TD') || a.colSpan!==(e.colspan||1) || a.rowSpan!==(e.rowspan||1))
        return {row:i+1,cell:j+1,reason:'cell-span-or-role'};
      // Only an in-cell disclosure control adds its own label here.
      // A caption button is outside every TH/TD, even when its rows are folded.
      const toggleCell=value.disclosure?.header_row===i && value.disclosure.header_cell===j;
      const label=!toggleCell && literalBlockOrCellText(e);
      if (label && normalizeVisibleText(a.textContent)!==normalizeVisibleText(label))
        return {row:i+1,cell:j+1,reason:'cell-text'};
      const bullet=!value.disclosure && !value.caption_disclosure && bulletColumnMismatch(e,a);
      if (bullet) return {row:i+1,cell:j+1,...bullet};
      const href=soleCellHref(e);
      if (href!==null) {
        const links=a.querySelectorAll('a[href]');
        if (links.length!==1 || links[0].getAttribute('href')!==href)
          return {row:i+1,cell:j+1,reason:'link-destination'};
        if (normalizeVisibleText(links[0].textContent)!==normalizeVisibleText(e.spans[0].text))
          return {row:i+1,cell:j+1,reason:'link-label'};
      }
    }
  }
}

// Direct ordinary table blocks keep their order even when there is prose
// between them. Nested grids, list tables and viewport/feature replacements
// are not interchangeable positional witnesses.
function checkTableGrids(entry, main, problems) {
  let legacy;
  for (const section of entry.sections || []) {
    const blocks=section.blocks.filter(b=>b.table);
    if (!blocks.length || blocks.some(b=>b.kind!=='table' || !b.table.rows?.length || b.feature ||
        b.table.caption_viewport || b.table.principal_viewport)) continue;
    // Only an actual pre-address wire record can supply a compatibility ID.
    // The Reader excludes ambiguous legacy labels and newer empty addresses.
    const id=section.anchor || (entry.presentation_version && (legacy??=legacyDestinations(entry)).get(section));
    if (!id) continue;
    const fold=main.ownerDocument.getElementById(id);
    const tables=main.contains(fold) && fold.tagName==='DETAILS'
      ? fold.querySelectorAll(':scope > .table-scroll > table') : [];
    const report=at=>{
      problems.tableGridMismatches=(problems.tableGridMismatches??0)+1;
      if (problems.tableGridMismatches<=4) (problems.tableGridExamples??=[]).push({section:id,...at});
    };
    if (tables.length!==blocks.length) {
      report({expectedTables:blocks.length,actualTables:tables.length});
      continue; // Don't report shifted rows from a different table.
    }
    for (let i=0;i<blocks.length;++i) {
      const at=gridMismatch(blocks[i].table,tables[i].rows);
      if (at) report(blocks.length===1 ? at : {table:i+1,...at});
    }
  }
}

// A detached wiki cell can still look like successfully rendered body text.
// Only flag the adjacent, painted sequence table -> attributed cell line ->
// literal table terminator in one section. A code sample is not evidence.
function checkTableTails(main, problems) {
  for(const wrap of main.querySelectorAll('details > .table-scroll')){
    const row=wrap.nextElementSibling,close=row?.nextElementSibling;
    if(!row?.matches('.block.paragraph')||!close?.matches('.block.paragraph'))continue;
    const body=row.querySelector(':scope > .body'),end=close.querySelector(':scope > .body');
    if(!body||!end||end.textContent.trim()!=='|}'||end.querySelector('code,pre')||body.querySelector('code,pre'))continue;
    const text=normalizeVisibleText(drawnBodyText(body));
    if(!/^(?:\|\||!!)\s*(?:bgcolor|style|class|rowspan|colspan|align|valign|width|height|scope)\s*=/iu.test(text)||
       !text.slice(2).includes('|')||drawnBodyText(end).trim()!=='|}')continue;
    const table=wrap.querySelector(':scope > table');
    if(!table?.rows.length||!textCanPaint(table)||!table.getClientRects().length)continue;
    problems.visibleTableTailCandidates=(problems.visibleTableTailCandidates??0)+1;
    if(problems.visibleTableTailCandidates<=4)(problems.visibleTableTailExamples??=[]).push({
      section:wrap.parentElement.id,rows:table.rows.length,lastRowCells:table.rows[table.rows.length-1].cells.length,
      cellMarkup:text.slice(0,160)
    });
  }
}

export function entryTextProblems(entry, renderedText, bodyNodes, alternateText = [], main) {
  const problems = {}, texts = [renderedText, ...alternateText].map(normalizeVisibleText);
  // A quotation can contain the same spelling. Report each visible occurrence
  // in its own rendered text, without joining phrases from different states.
  for (const text of texts) {
    // HTML entities in a compiler expansion can become separate brace spans.
    // Inspect the displayed spelling, never join separate disclosure states or
    // execute a parser function. Literal quotations are candidates for review.
    if (text.includes('{{')) {
      // An omitted positional argument can survive as literal {{{1}}}.
      // Quoted template syntax can look identical: preserve it for review.
      for (const match of text.matchAll(/(?<!\{)\{\{\{[ \t]*[1-9][0-9]*[ \t]*\}\}\}(?!\})/gu)) {
        problems.visiblePositionalParameterCandidates = (problems.visiblePositionalParameterCandidates ?? 0) + 1;
        if (problems.visiblePositionalParameterCandidates <= 4)
          (problems.visiblePositionalParameterExamples ??= []).push(match[0].slice(0,160));
      }
      for (const match of text.matchAll(/\{\{#property:P[1-9][0-9]*\}\}/gi)) {
        problems.visiblePropertyInvocationCandidates = (problems.visiblePropertyInvocationCandidates ?? 0) + 1;
        if (problems.visiblePropertyInvocationCandidates <= 4)
          (problems.visiblePropertyInvocationExamples ??= []).push(match[0].slice(0,160));
      }
    }
    // Reference markup can survive as adjacent decoded spans (e.g. "<"
    // and "/references>"). Report the painted spelling, not the existence
    // of legitimate generated note links or HTML nodes. A quoted literal
    // still needs source review; never remove it from the reading surface.
    if (text.includes('</')) {
      for (const match of text.matchAll(/<\/(?:ref|references)>/gi)) {
        problems.visibleCitationMarkupCandidates = (problems.visibleCitationMarkupCandidates ?? 0) + 1;
        if (problems.visibleCitationMarkupCandidates <= 4)
          (problems.visibleCitationMarkupExamples ??= []).push(match[0]);
      }
    }
    if (!text.includes(' error') && !text.includes('[')) continue;
    const diagnostics = /Lua error in [^ :]+:[^:]{1,160}:|(?:Expression|Time) error: [A-Z][A-Za-z0-9_]*|\[(?:malformed (?:template|link|table)|missing parameter|render (?:nesting limit|output truncated))\]/gu;
    for (const match of text.matchAll(diagnostics)) {
      problems.visibleCompilerDiagnosticCandidates = (problems.visibleCompilerDiagnosticCandidates ?? 0) + 1;
      if (problems.visibleCompilerDiagnosticCandidates <= 4)
        (problems.visibleCompilerDiagnosticExamples ??= []).push(match[0].slice(0, 160));
    }
  }
  let notes;
  function inspectCitation(span) {
    if (span.superscript !== true || typeof span.text !== 'string' || !/^\[(?:[\s\S]* )?[1-9][0-9]*\]$/u.test(span.text)) return;
    const key = span.target_fragment == null ? span.target : span.target === '' ? '#' + span.target_fragment : null;
    if (typeof key !== 'string' || !/^#reference-[1-9][0-9]*$/u.test(key)) return;
    if (!notes) {
      notes = new Map();
      for (const note of entry.references || []) {
        if ((note.kind ?? 'note') !== 'note') continue;
        const id = '#reference-' + note.number;
        notes.set(id, notes.has(id) ? null : '[' + (note.group ? note.group + ' ' : '') + note.group_number + ']');
      }
    }
    if (notes.get(key) !== span.text)
      problems.citationMarkerDestinationCandidates = (problems.citationMarkerDestinationCandidates ?? 0) + 1;
  }
  // Heading companions remain in the overall text oracle even though they
  // are excluded from the body oracle, just as summary nodes are in the DOM.
  let inputs;
  const expected = collectTextFragments([entry.sections, entry.references, entry.display_title, entry.preamble_spans], 3, (text, first) => {
    if (first) {
      problems.decodedScriptErrorFields = (problems.decodedScriptErrorFields ?? 0) + 1;
      if (problems.decodedScriptErrorFields <= 4) (problems.decodedScriptErrorExamples ??= []).push(text.slice(0,160));
    }
    // One styled diagnostic field may contain several distinct requests.
    const need = requestedSnapshot(text);
    if (need) {
      inputs ??= new Map();
      const key = JSON.stringify(need), prior = inputs.get(key);
      if (prior) ++prior.occurrences;
      else inputs.set(key,{...need,occurrences:1});
    }
  }, inspectCitation);
  if (inputs) problems.missingBuildInputs = [...inputs.values()];
  let missing = 0;
  for (const fragment of expected) if (!texts.some(text => text.includes(fragment))) {
    if (++missing <= 4) (problems.missingTextExamples ??= []).push(fragment.slice(0, 120));
  }
  if (missing) problems.missingTextCandidates = missing;
  if (bodyNodes === 0 && !texts.some((text, index) => index > 0 && text) && expectedBodyTextFragments(entry).size)
    problems.emptyVisibleBody = true;
  if (main) {
    checkDefinitionOwners(entry, main, problems);
    checkSenseDetails(entry, main, problems);
    checkTableGrids(entry, main, problems);
    if(texts[0].includes('|}')&&(texts[0].includes('||')||texts[0].includes('!!')))checkTableTails(main,problems);
  }
  return problems;
}
