// Executed inside the real browser. Only compact counts and defect samples cross back.
export async function inspectBatch(payload) {
  const {entries,edition,measureFigure=false}=typeof payload==='string' ? JSON.parse(payload) : payload;
  const normalize = Product.normalizeVisibleText;
  const main = document.querySelector('main');
  const batchStarted=performance.now();
  const results = [];
  for (const entry of entries) {
    try {
      main.replaceChildren();
      window.auditActions = [];
      const settings = {allowImages: false, allowAudio: false};
      main.replaceChildren(Product.renderEntry(entry, (...args) => window.auditActions.push(args), settings,
        (m, c) => Product.mediaView(m, settings, edition, c),
        (el, img, occurrence) => Product.loadInlineImage(el, img, settings, edition, occurrence),
        (target, fragment) => Product.inlineImageActionURL(target, edition, fragment)));
      // Match the Reader's post-mount range check before audit-only expansion.
      Product.validateInlineDestinationLayout(main);
      // A collapsed-only row has no geometry after expansion. Inspect it
      // while reachable, retaining only defects (once per element across states).
      const overflowing = new Set(), unnamed = new Set();
      function inspectCells(cells) {
        for (const cell of cells) if (cell.scrollWidth > cell.clientWidth + 1) overflowing.add(cell);
      }
      function inspectLinks(links) {
        for (const link of links) if (!Product.linkNameCandidate(link)) unnamed.add(link);
      }
      const visibleLinks = root => [...root.querySelectorAll('a')].filter(a => a.getClientRects().length);
      const alternateText = Product.expandArticleForInspection(main, row => {
        inspectCells(row.querySelectorAll('th,td'));
        inspectLinks(visibleLinks(row));
      });
      // Product figure sizing runs in a queued microtask after DOM attachment.
      await Promise.resolve();
      const problems = {};
      const text = normalize(main.innerText); // forces style/layout on this record
      if (!Product.hasRenderedHeading(main,entry)) problems.missingHeading = true;
      if (document.documentElement.scrollWidth > innerWidth + 1) problems.pageOverflow = true;
      const cells = main.querySelectorAll('th,td');
      inspectCells(cells);
      if (overflowing.size) problems.cellOverflowCandidates = overflowing.size;
      const links = visibleLinks(main); // ordinary expanded state used for keyboard sampling
      inspectLinks(links);
      if (unnamed.size) problems.unnamedLinkCandidates = unnamed.size;
      let bodyNodes = 0, outside = 0, splitWords = 0;
      for (const node of Product.articleGeometryText(main)) {
        const range = document.createRange(); range.selectNodeContents(node);
        const rects = [...range.getClientRects()].filter(r => r.width && r.height);
        if (!rects.length) continue;
        ++bodyNodes;
        if (rects.some(r => r.left < -.5 || r.right > innerWidth + .5)) ++outside;
        if (rects.length < 2) continue;
        for (const word of node.data.matchAll(/[\p{Script=Latin}\p{M}]{3,32}/gu)) {
          range.setStart(node, word.index); range.setEnd(node, word.index + word[0].length);
          if (range.getClientRects().length >= Math.ceil(word[0].length / 2)) ++splitWords;
        }
      }
      if (outside) problems.outsideViewportCandidates = outside;
      if (splitWords) problems.fragmentedWordCandidates = splitWords;
      Object.assign(problems, Product.entryTextProblems(entry, text, bodyNodes, alternateText, main));
      let figure = null;
      if (measureFigure) {
        const frame = main.querySelector('figure.compiled-figure, figure.compiled-missing-figure');
        const caption = frame?.querySelector(':scope > figcaption');
        if (caption) {
          // Missing thumbnails size their upload label, not an image wrapper.
          // Never take a box from media embedded in this figure's caption.
          const box = frame.querySelector(':scope > .compiled-figure-image, :scope > .compiled-missing-label, :scope > :not(figcaption) .compiled-missing-label');
          if (box?.closest('figure') !== frame) throw Error('Compiled figure has no measurable media box');
          const words = [];
          const iterator = document.createTreeWalker(caption, NodeFilter.SHOW_TEXT);
          let part;
          while ((part = iterator.nextNode())) for (const m of part.data.matchAll(/[\p{L}\p{M}]+/gu)) {
            const r = document.createRange(); r.setStart(part, m.index); r.setEnd(part, m.index + m[0].length);
            words.push({text:m[0],lines:new Set([...r.getClientRects()].map(rect=>rect.top)).size});
          }
          figure = {caption:caption.innerText, imageBoxWidth:box.getBoundingClientRect().width, words};
        }
      }
      results.push({figure, problems, cells: cells.length, links: links.length, bodyNodes, keyboardLink: links.some(a => a.getAttribute('href')?.startsWith('#') && normalize(a.textContent))});
    } catch (e) { results.push({error: String(e.message || e)}); }
  }
  if (results.length) results[0].batchExecutionMs=performance.now()-batchStarted;
  return results;
}

// Test the leading and trailing edges independently: a long preformatted line
// cannot fit in a single viewport, but a reader should be able to reach both ends.
export function inspectScroll() {
  const result={outsideNodes:0,reachableNodes:0,containers:{},unreachableExamples:[],keyboardTarget:null};
  for (const node of Product.articleGeometryText(document.querySelector('main'))) {
    const owner=node.parentElement;
    const range=document.createRange(); range.selectNodeContents(node);
    const rects=()=>[...range.getClientRects()].filter(r=>r.width && r.height);
    const before=rects();
    if (!before.some(r=>r.left<-.5 || r.right>innerWidth+.5)) continue;
    ++result.outsideNodes;
    const clips=[];
    for (let el=owner;el && el!==document.body;el=el.parentElement) {
      if (getComputedStyle(el).overflowX!=='visible') clips.push(el);
    }
    const scrollers=clips.filter(el=>/^(auto|scroll)$/.test(getComputedStyle(el).overflowX) && el.scrollWidth>el.clientWidth+1);
    const names=scrollers.map(el=>el.tagName.toLowerCase()).join('/') || '(none)';
    result.containers[names]=(result.containers[names]||0)+1;
    const saved=scrollers.map(el=>el.scrollLeft);
    function visible(x) {
      if (x<-.5 || x>innerWidth+.5) return false;
      return clips.every(el=>{const left=el.getBoundingClientRect().left+el.clientLeft;return x>=left-1 && x<=left+el.clientWidth+1;});
    }
    let reachable=true;
    for (const [i,r] of before.entries()) for (const edge of ['left','right']) {
      const target=r[edge]; if (target>=-.5 && target<=innerWidth+.5) continue;
      for (const el of scrollers) {
        const box=el.getBoundingClientRect(),left=box.left+el.clientLeft;
        const x=rects()[i][edge];
        el.scrollLeft+=x-Math.min(Math.max(x,left+1),left+el.clientWidth-1);
      }
      if (!visible(rects()[i][edge])) reachable=false;
      scrollers.forEach((el,j)=>{el.scrollLeft=saved[j];});
    }
    if (reachable) ++result.reachableNodes;
    else if (result.unreachableExamples.length<4) result.unreachableExamples.push({text:node.data.slice(0,100),containers:names});
    const a=owner.closest('a[href^="#"]');
    if (a && !result.keyboardTarget) {const links=[...document.querySelectorAll('main a[href^="#"]')];result.keyboardTarget={index:links.indexOf(a),href:a.getAttribute('href')};}
  }
  return result;
}
