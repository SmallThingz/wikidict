import {emptySelectionNotice,usesArticleFlowRoot} from '../entry-body.js';
import {articleCredit} from '../article-credit.js';
import {appendRedirectNotices} from '../redirect-notices.js';
import {mountDecodedDirect} from './direct-entry.mjs';
import {mountDecodedEntry} from './entry.mjs';
import {loadBindings} from './bindings.mjs';

// A fresh owner per application (or test); only the local bindings load is shared.
export function createArticleRoute(load = loadBindings) {
  let current;
  function dispose() {
    const route = current;
    current = undefined; // Revoke even already-queued callbacks before freeing the handle.
    route?.dispose();
  }

  async function mount({entryView, entry, hit, actions, onInternal, onExternal, onFindWord, fragment, restore}) {
    dispose();
    const doc = entryView.ownerDocument, win = doc.defaultView;
    const node = tag => doc.createElement(tag);
    const root = node('div'), head = node('header'), title = node('h1');
    title.lang = entry.language_code || ''; // Retain the selected dictionary's headword language.
    title.dir = 'auto'; // The lookup title, not the app shell, owns its punctuation.
    title.textContent = entry.title;
    head.className = 'native-article-heading';
    const language = node('p');
    language.className = 'entry-language';
    language.textContent = entry.language || entry.kind;
    head.append(actions, language, title);
    // While bindings are loading, these describe the record already returned
    // by lookup. A failed/refused mount must keep that same lookup identity.
    const notices = entry.redirect ? node('div') : null;
    if (notices) {
      appendRedirectNotices(notices, entry);
      if (notices.firstChild) head.append(notices);
    }
    const host = node('div'), pager = node('nav'), feedback = node('p');
    host.style.cssText = 'position:relative;width:100%;height:65vh;height:65dvh;min-height:48px';
    pager.setAttribute('aria-label', 'Article pages');
    const previous = node('button'), next = node('button');
    previous.type = next.type = 'button';
    previous.textContent = 'Previous page';
    next.textContent = 'Next page';
    pager.append(previous, next);
    pager.hidden = true;
    feedback.setAttribute('role', 'status');
    feedback.setAttribute('aria-atomic', 'true');
    // Linked entries already have a Back action. A direct lookup that fails
    // needs an article-local way out, just like the stock reading route.
    const find = onFindWord ? node('button') : null;
    root.append(head, host, pager, feedback);
    if (find) {
      find.type = 'button';
      find.textContent = 'Find a word';
      find.hidden = true;
      find.onclick = () => { if (ownsRoot() && find.isConnected && !find.hidden) return onFindWord(); };
      root.append(find);
    }
    root.append(articleCredit(doc, entry));

    let article, wasm, recovery, observer, frame, fontDirty = false, publication = 0;
    let width, height, first, end, count, step, directDocument = false;
    let missedSection = Boolean(fragment && restore === undefined);
    const ownsRoot = () => current === route && root.parentNode === entryView;
    const attached = () => ownsRoot() && host.parentNode === root && host.isConnected;
    const live = () => article && attached();
    function report(state, message) {
      ++publication;
      // Keep the live region mounted for later page/refusal errors, without
      // leaving an empty paragraph's margins under a complete page.
      feedback.style.margin = message ? '' : '0';
      entryView.dataset.nativeArticle = state;
      feedback.textContent = message;
    }
    function release() {
      const owned = article;
      article = undefined;
      try {
        if (recovery) win.removeEventListener('resize', recovery);
        recovery = undefined;
        observer?.disconnect();
        observer = undefined;
        if (frame !== undefined) win.cancelAnimationFrame(frame);
        frame = undefined;
        doc.fonts?.removeEventListener('loadingdone', fontsChanged);
        doc.fonts?.removeEventListener('loadingerror', fontsChanged);
        previous.onclick = next.onclick = null;
      } finally { owned?.dispose(); }
    }
    function stop(state, message) {
      if (!ownsRoot()) return;
      // Capture before freeing native children or hiding the pager: either
      // can send the focused element back to the document body.
      const focus = doc.activeElement;
      const returnFocus = article && (host.contains(focus) || pager.contains(focus));
      release();
      if (!ownsRoot()) return;
      if (notices) notices.hidden = false;
      host.hidden = pager.hidden = true;
      title.style.cssText = ''; // No visible native title on this route.
      if (!ownsRoot()) return;
      if (find) find.hidden = false;
      report(state, message);
      if (returnFocus && attached() &&
          (doc.activeElement === focus || !doc.activeElement || doc.activeElement === doc.body))
        entryView.focus({preventScroll:true});
    }
    function failed(error) {
      const unsupported = error instanceof Error && error.name === 'UnsupportedEntry';
      const layout = error instanceof Error && error.name === 'ArticleLayoutError';
      const row = first ?? restore ?? 0;
      stop(unsupported ? 'unsupported' : 'error',
        (unsupported ? 'Native article unsupported: ' : 'Native article error: ') + (error?.message || String(error)));
      if (!layout || !wasm || !attached()) return;
      // A row can overflow a narrow surface but fit the same article after
      // rotation. Keep the failed surface hidden and wait for a different
      // width or viewport height, not a change caused by the error notice.
      const failedWidth = root.clientWidth, failedHeight = win.innerHeight;
      function resizeRecovery() {
        if (recovery !== resizeRecovery || !attached() || !root.clientWidth ||
            (root.clientWidth === failedWidth && win.innerHeight === failedHeight)) return;
        release();
        host.hidden = false;
        width = height = step = undefined;
        try { mountPage(row); } catch (error) { failed(error); }
      }
      recovery = resizeRecovery;
      observer = new win.ResizeObserver(resizeRecovery);
      observer.observe(root);
      win.addEventListener('resize', resizeRecovery);
    }
    function measure() {
      const w = host.clientWidth, h = host.clientHeight;
      // A temporarily collapsed reading pane is a layout failure, not a
      // rejected dictionary record. Reuse the layout recovery and saved row.
      if (host.isConnected && !(w > 0 && h > 0))
        throw Object.assign(Error('The native article needs a visible, nonempty page area.'), {name:'ArticleLayoutError'});
      if (!host.isConnected || win.getComputedStyle(host).visibility !== 'visible' ||
          host.checkVisibility?.({checkOpacity: true, checkVisibilityCSS: true}) === false)
        throw Error('The native article needs a visible, nonempty page area.');
      return [w, h];
    }
    function publish(w, h, requested, formerAction, turn = false) {
      const start = article.firstRow, limit = article.endRow, total = article.rowCount;
      if (start !== requested || !Number.isInteger(limit) || !Number.isInteger(total) ||
          limit <= start || limit > total || total > 0xffffffff)
        throw Error('Invalid native article row window.');
      // Native rows now draw the title. Keep the route heading for accessibility,
      // but do not paint it twice or hide it before a valid first presentation.
      if (width === undefined) {
        title.style.cssText = 'position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);margin:0;padding:0';
        if (notices) notices.hidden = true;
      }
      // A short last page does not establish the page capacity at this size.
      if (w !== width || h !== height) step = undefined;
      if (limit < total || start === 0) step = limit - start;
      width = w; height = h; first = start; end = limit; count = total;
      if (turn) missedSection = false;
      const complete = first === 0 && end === count;
      // Disabling the focused button sends focus to the document. At a page
      // boundary keep the keyboard on the way back; for a disappearing pager
      // return it to the entry. Never move an unrelated field or toolbar.
      const focused = doc.activeElement;
      // A successful resize or font reflow can replace the complete native
      // page, including the focused widget. Never guess its replacement by
      // label or action attribute, or reclaim focus from a live control.
      const lostAction = formerAction && !formerAction.isConnected && (!focused || focused === doc.body);
      const handoff = lostAction || (find && focused === find) ? entryView : pager.hidden ? null
        : complete && pager.contains(focused) ? entryView
        : !complete && first === 0 && focused === previous ? next
        : !complete && end === count && focused === next ? previous : null;
      if (handoff) {
        const owner = article, revision = publication;
        if (handoff !== entryView) handoff.disabled = false;
        handoff.focus({preventScroll:true});
        // Synchronous focus handlers can replace this route or publish another
        // range/error on the same controller, even with the same row bounds.
        if (!live() || article !== owner || publication !== revision) return;
      }
      if (find) find.hidden = true;
      previous.disabled = first === 0;
      next.disabled = end === count;
      pager.hidden = complete;
      const range = complete ? '' : `Rows ${first + 1}–${end} of ${count}.`;
      const notice = missedSection ? 'The requested section could not be opened. Showing the beginning of the entry.' : '';
      report('native', notice && range ? notice + ' ' + range : notice || range);
    }
    let replacing = false;
    function show(w, h, row, turn = false) {
      if (replacing) return false;
      const owner = article, revision = publication, focused = doc.activeElement;
      const formerAction = host.contains(focused) ? focused : null;
      replacing = true;
      try { owner.showPage(w, h, row); }
      catch (error) {
        // The bridge commits a new page only on success. Keep the old one on
        // a failed turn, but never present it as a successful resized layout.
        if (!live() || article !== owner || publication !== revision) return false;
        if (!turn || w !== width || h !== height) throw error;
        report('page-error', `Native page unavailable: ${error.message}. Still showing rows ${first + 1}–${end} of ${count}.`);
        return false;
      } finally { replacing = false; }
      // Removing the old subtree can synchronously run blur handlers.
      if (!live() || article !== owner || publication !== revision) return false;
      publish(w, h, row, formerAction, turn);
      return true;
    }
    function move(forward) {
      if (!live() || (forward ? end === count : first === 0)) return;
      try {
        const [w, h] = measure();
        // Use the boundary the user actually saw, even if a resize is pending.
        // A restored tail establishes only its visible span, not the full
        // stride. Overlap rather than publishing an intermediate probe. If
        // the size changed, even a one-row viewport cannot skip a row.
        const backstep = w === width && h === height ? (step ?? (end - first)) : 1;
        const row = forward ? end : Math.max(0, first - backstep);
        show(w, h, row, true);
      } catch (error) { failed(error); }
    }

    function schedule() {
      if (!live() || frame !== undefined) return;
      frame = win.requestAnimationFrame(() => {
        frame = undefined;
        if (!live()) return;
        try {
          const [w, h] = measure();
          if (fontDirty || width !== w || height !== h) show(w, h, first);
          fontDirty = false;
        } catch (error) { failed(error); }
      });
    }
    function fontsChanged() {
      if (live()) { fontDirty = true; schedule(); }
    }
    function onLink(link) {
      if (!live()) return;
      // The bridge owns hit testing. The app owns exact lookup, same-entry
      // fragment feedback and safeURL(source_edition) before any external open.
      if (link.kind === 'internal') {
        if (directDocument) onInternal(link.target, link.fragment, article.activatingAnchor);
        else onInternal(link.target, link.fragment);
      }
      else if (link.kind === 'external') onExternal(link.target);
    }
    function mountDirect() {
      // The three-argument document binding owns only direct definitions;
      // do not offer a redirect, a restored page cursor, or another ABI.
      if (!hit || restore !== undefined || entry.kind !== 'language' ||
          entry.presentation_version !== 'DPRA' || entry.alias != null || entry.redirect != null ||
          typeof wasm.mountDirectLexical !== 'function' || wasm.mountDirectLexical.length !== 3) return false;
      const owns = () => attached() && head.parentNode === root && actions.parentNode === head;
      if (!owns() || language.parentNode !== head || title.parentNode !== head)
        throw Error('Native document lost its article header.');
      const pageDisplay = head.style.display, pageStyle = host.style.cssText;
      // The retained document supplies its own visible title and eyebrow.
      // Keep the existing actions floating beside them, not in a cleared row.
      head.className = 'native-document-heading';
      head.style.display = 'block';
      host.style.cssText = 'min-height:1px';
      language.remove(); title.remove();
      let mounted, published = false;
      const isCurrent = owner => !!owner && owner === article && owner === mounted && owns();
      try {
        mounted = mountDecodedDirect(wasm, host, entry, {hit, isCurrent, onLink});
        if (!owns()) { if (mounted.status === 'mounted') mounted.dispose(); return true; }
        if (mounted.status === 'outside') {
          if (host.firstChild) throw Error('Unclaimed native document left content in the page.');
          return false;
        }
        if (mounted.status === 'unsupported') {
          // A named lookup previously used the paged receiver. Keep that
          // route if the optional document binding cannot present this body.
          if (fragment && !host.firstChild) return false;
          stop('unsupported', 'Native article unsupported: ' + mounted.reason);
          return true;
        }
        article = mounted;
        // The document binding creates the visible title; its language is
        // the selected headword's, not the surrounding application's.
        const heading = host.querySelector('h1');
        if (!heading || heading.textContent !== entry.title) throw Error('Native document lost its headword.');
        heading.lang = title.lang;
        heading.dir = title.dir;
        directDocument = true;
        published = true;
        report('native', '');
        return true;
      } finally {
        if (!published && owns()) {
          head.className = 'native-article-heading';
          head.style.display = pageDisplay;
          host.style.cssText = pageStyle;
          head.append(language, title);
        }
      }
    }
    function mountPage(row) {
      const [w, h] = measure();
      const mounted = mountDecodedEntry(wasm, host, entry, {width: w, height: h, firstRow: row, onLink});
      if (!attached()) { if (mounted.status === 'mounted') mounted.dispose(); return; }
      if (mounted.status === 'unsupported') {
        const message = emptySelectionNotice(entry);
        if (message) {
          const notice = node('p');
          notice.className = 'entry-empty-notice';
          notice.textContent = message;
          head.append(notice);
        }
        stop('unsupported', 'Native article unsupported: ' + mounted.reason);
        return;
      }
      article = mounted;
      previous.onclick = () => move(false);
      next.onclick = () => move(true);
      observer = new win.ResizeObserver(schedule);
      observer.observe(host);
      doc.fonts?.addEventListener('loadingdone', fontsChanged);
      doc.fonts?.addEventListener('loadingerror', fontsChanged);
      // A named destination and its article are separate outcomes. The
      // existing bindings can still display an accepted article from the top;
      // never infer a row from a label or announce a successful section jump.
      publish(w, h, row, null);
    }
    const route = current = {
      snapshot: () => live() ? first : undefined,
      hasDirectDocument: () => directDocument && !!live(),
      revealFragment(fragment, moveFocus) {
        if (!directDocument || !live() || !fragment) return false;
        // Only the section IDs carried by this decoded record and mounted
        // by its own binding are destinations. Never match heading text.
        const fields = entry.sections;
        const ownsId = (s,id) => s.anchor === id || s.anchor_fallback === id;
        let id = fragment;
        if (!fields.some(s=>ownsId(s,id))) id=id.replaceAll(' ','_');
        const owners=fields.filter(s=>ownsId(s,id));
        if (owners.length!==1) return false;
        const section=owners[0], matches=[...host.querySelectorAll('[id]')].filter(el=>el.id===id);
        if (matches.length!==1) return false;
        const marker=matches[0], details=marker.closest('details');
        if (!details || !host.contains(details) || details.id!==section.anchor) return false;
        const summary=details.firstElementChild;
        if (summary?.localName!=='summary') return false;
        const primary=id===section.anchor;
        if (primary ? marker!==details : marker!==summary &&
            !(marker.parentElement===summary && marker.classList.contains('compiled-fragment-alias'))) return false;
        details.open=true;
        if (moveFocus) {
          // Stock focuses the disclosure for its primary ID, and its keyboard
          // summary for the alternate spelling. Do not focus an empty marker.
          if (primary) details.tabIndex=-1;
          summary.scrollIntoView({block:'center'});
          (primary?details:summary).focus({preventScroll:true});
        }
        return true;
      },
      dispose() {
        delete entryView.dataset.nativeArticle;
        try { release(); } finally { root.remove(); }
      },
    };
    entryView.append(root);
    report('pending', 'Opening native article…');
    try {
      // Stock contains floats before its first paragraph only for these entries.
      if (Array.isArray(entry.sections) && usesArticleFlowRoot(entry)) head.style.display = 'flow-root';
      if (!win?.ResizeObserver) {
        stop('unsupported', 'Native article sizing requires ResizeObserver.');
        return;
      }
      wasm = await load(win.location.origin);
      if (!attached()) return;
      if (!mountDirect()) mountPage(restore ?? 0);
    } catch (error) { failed(error); }
  }

  return {mount, dispose, snapshot: () => current?.snapshot(),
    hasDirectDocument: () => current?.hasDirectDocument() === true,
    revealFragment: (id,moveFocus=true) => current?.revealFragment(id,moveFocus) === true};
}

export const __WIKIDICT_NATIVE_ARTICLE__ = /* @__PURE__ */ createArticleRoute();
