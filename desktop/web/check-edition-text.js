import {sectionHeadingCompanion} from './renderer.js';

const visibleText = span => span && typeof span === 'object' && ['text', 'link', 'external_link'].includes(span.kind) &&
  typeof span.text === 'string' && span.font_scale !== 0;

export const normalizeVisibleText = text => text.normalize('NFC').replace(/\s+/gu, ' ').trim();

export function expectedTextFragments(...roots) {
  return collectTextFragments(roots, 3);
}

const scriptError = span => typeof span?.text === 'string' && typeof span.classes === 'string' && span.classes.includes('scribunto-error') &&
  ['text','link','external_link'].includes(span.kind) && /(?:^|[ \t\r\n\f])scribunto-error(?:$|[ \t\r\n\f])/u.test(span.classes);

function collectTextFragments(roots, minimumLength, onScriptError) {
  const expected = new Set();
  function add(text) {
    if (!text) return;
    const fragment = normalizeVisibleText(text);
    if (fragment.length >= minimumLength) expected.add(fragment);
  }
  function visit(value) {
    if (!value || typeof value !== 'object') return;
    if (!Array.isArray(value)) {
      for (const child of Object.values(value)) {
        if (onScriptError && scriptError(child)) onScriptError(child.text);
        if (visibleText(child)) add(child.text + (child.trail || ''));
        visit(child);
      }
      return;
    }
    let pending = '', marked = false;
    for (const child of value) {
      // Formatting and link boundaries can split a single error. Report the
      // marked field once, not one failure per span or per disclosure state.
      if (onScriptError && !marked && scriptError(child)) { onScriptError(child.text); marked = true; }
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
export function expandArticleForInspection(main, inspectAlternateRow) {
  const controls = main.querySelectorAll('button.compiled-container-disclosure, .table-disclosure > button');
  for (const detail of main.querySelectorAll('details')) detail.open = true;
  const tables = new Map();
  for (const button of controls) {
    if (button.getAttribute('aria-expanded') === 'false') button.click();
    if (button.matches('.table-disclosure-header > .table-disclosure > button'))
      tables.set(button.closest('table'), button);
  }

  const alternateText = [];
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
        if (!row.getClientRects().length || getComputedStyle(row).visibility !== 'visible') continue;
        alternateText.push(row.innerText);
        inspectAlternateRow?.(row);
      }
    } finally {
      button.click();
      for (const control of ancestors) control.click();
    }
  }
  return alternateText;
}

export function entryTextProblems(entry, renderedText, bodyNodes, alternateText = []) {
  const problems = {}, texts = [renderedText, ...alternateText].map(normalizeVisibleText);
  // A quotation can contain the same spelling. Report each visible occurrence
  // in its own rendered text, without joining phrases from different states.
  for (const text of texts) {
    // HTML entities in a compiler expansion can become separate brace spans.
    // Inspect the displayed spelling, never join separate disclosure states or
    // execute a parser function. Literal quotations are candidates for review.
    if (text.includes('{{')) {
      for (const match of text.matchAll(/\{\{#property:P[1-9][0-9]*\}\}/gi)) {
        problems.visiblePropertyInvocationCandidates = (problems.visiblePropertyInvocationCandidates ?? 0) + 1;
        if (problems.visiblePropertyInvocationCandidates <= 4)
          (problems.visiblePropertyInvocationExamples ??= []).push(match[0].slice(0,160));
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
  // Heading companions remain in the overall text oracle even though they
  // are excluded from the body oracle, just as summary nodes are in the DOM.
  const expected = collectTextFragments([entry.sections, entry.references, entry.display_title, entry.preamble_spans], 3, text => {
    problems.decodedScriptErrorFields = (problems.decodedScriptErrorFields ?? 0) + 1;
    if (problems.decodedScriptErrorFields <= 4) (problems.decodedScriptErrorExamples ??= []).push(text.slice(0,160));
  });
  let missing = 0;
  for (const fragment of expected) if (!texts.some(text => text.includes(fragment))) {
    if (++missing <= 4) (problems.missingTextExamples ??= []).push(fragment.slice(0, 120));
  }
  if (missing) problems.missingTextCandidates = missing;
  if (bodyNodes === 0 && !texts.some((text, index) => index > 0 && text) && expectedBodyTextFragments(entry).size)
    problems.emptyVisibleBody = true;
  return problems;
}
