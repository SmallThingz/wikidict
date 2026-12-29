import {loadBindings} from './bindings.mjs';

function bindWordList(wasm, host, heading, which, hits, sources, onAction) {
  let handle = wasm.mountWordList(host, which, hits, sources);
  function click(event) {
    const action = handle?.actionForClick(event);
    if (action) onAction(...action);
  }
  function dispose() {
    if (!handle) return;
    const owned = handle;
    handle = undefined;
    try { host.removeEventListener('click', click); }
    finally { owned.free(); }
  }
  try { host.addEventListener('click', click); }
  catch (error) { dispose(); throw error; }
  return {
    dispose,
    focusAfterRemoval(index) {
      if (!handle || heading.parentElement !== host) return;
      // Focus may synchronously navigate and free the handle. Release the
      // WASM borrow before dispatching any focus events.
      const target = handle.removalFocusTarget(index);
      if (target && host.contains(target)) target.focus();
      else {
        heading.tabIndex = -1;
        heading.focus();
      }
    },
  };
}

export const __WIKIDICT_WORD_LIST_API__ = {loadBindings, bindWordList};
