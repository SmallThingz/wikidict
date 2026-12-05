import {loadBindings} from './bindings.mjs';

// Bind initialized wasm exports once per route. Native handles own their DOM.
export function bindSearch(wasm, host, {onQuery, onHit}) {
  const query = wasm.mountSearchQuery(host);
  let results, live = true;
  function input(event) {
    const value = query.valueForInput(event);
    if (value !== undefined) onQuery(value);
  }
  function click(event) {
    const hit = results?.hitForClick(event);
    if (hit !== undefined) onHit(hit);
  }
  function dispose() {
    if (!live) return;
    live = false;
    host.removeEventListener('input', input);
    host.removeEventListener('click', click);
    try { results?.free(); } finally { results = undefined; query.free(); }
  }
  try {
    host.addEventListener('input', input);
    host.addEventListener('click', click);
    query.focus();
  } catch (error) { dispose(); throw error; }
  return {
    replace(hits, sourceLabels) {
      if (!live) return;
      const old = results;
      const restore = old?.containsFocus();
      results = wasm.mountSearchResults(host, hits, sourceLabels);
      old?.free();
      if (restore) query.focus();
    },
    dispose
  };
}

export const __WIKIDICT_SEARCH_API__ = {loadBindings, bindSearch};
