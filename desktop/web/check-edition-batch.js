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
      if (!main.querySelector('h1')?.getBoundingClientRect().height) problems.missingHeading = true;
      if (document.documentElement.scrollWidth > innerWidth + 1) problems.pageOverflow = true;
      const cells = main.querySelectorAll('th,td');
      inspectCells(cells);
      if (overflowing.size) problems.cellOverflowCandidates = overflowing.size;
      const links = visibleLinks(main); // ordinary expanded state used for keyboard sampling
      inspectLinks(links);
      if (unnamed.size) problems.unnamedLinkCandidates = unnamed.size;
      const walker = document.createTreeWalker(main, NodeFilter.SHOW_TEXT);
      let bodyNodes = 0, outside = 0, splitWords = 0, node;
      while ((node = walker.nextNode())) {
        const owner = node.parentElement;
        if (!normalize(node.data) || owner.closest('h1,.entry-language,summary,footer,script,style') || parseFloat(getComputedStyle(owner).fontSize) === 0) continue;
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
        const frame = main.querySelector('figure.compiled-figure');
        const caption = frame?.querySelector('figcaption');
        if (caption) {
          const words = [];
          const iterator = document.createTreeWalker(caption, NodeFilter.SHOW_TEXT);
          let part;
          while ((part = iterator.nextNode())) for (const m of part.data.matchAll(/[\p{L}\p{M}]+/gu)) {
            const r = document.createRange(); r.setStart(part, m.index); r.setEnd(part, m.index + m[0].length);
            words.push({text:m[0],lines:new Set([...r.getClientRects()].map(rect=>rect.top)).size});
          }
          figure = {caption:caption.innerText, imageBoxWidth:frame.querySelector('.compiled-figure-image').getBoundingClientRect().width, words};
        }
      }
      results.push({figure, problems, cells: cells.length, links: links.length, bodyNodes, keyboardLink: links.some(a => a.getAttribute('href')?.startsWith('#') && normalize(a.textContent))});
    } catch (e) { results.push({error: String(e.message || e)}); }
  }
  if (results.length) results[0].batchExecutionMs=performance.now()-batchStarted;
  return results;
}
