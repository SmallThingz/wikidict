import {loadBindings} from './bindings.mjs';

function bindCards(wasm, host, onRequest) {
  let handle = wasm.mountCards(host);
  let live = true, borrowing = false;
  function release() {
    if (borrowing || !handle) return;
    const owned = handle;
    handle = undefined;
    owned.free();
  }
  function use(fn) {
    if (!live || borrowing) return;
    borrowing = true;
    // Rebinding or replacing a focused surface can synchronously turn the
    // route through a browser focus event. Free only after the borrow ends.
    try { return fn(handle); }
    finally {
      borrowing = false;
      if (!live) release();
    }
  }
  function click(event) {
    if (!live || borrowing) return;
    onRequest(() => use(h => h.actionForClick(event)));
  }
  function dispose() {
    if (!live) return;
    live = false;
    try { host.removeEventListener('click', click); }
    finally { release(); }
  }
  try { host.addEventListener('click', click); }
  catch (error) { dispose(); throw error; }
  return {
    dispose,
    replaceCard: (title, clue) => use(h => h.replaceCard(title, clue)),
    setCardState: (shown, phase) => use(h => h.setCardState(shown, phase)),
    showEmpty: () => use(h => h.showEmpty()),
    showInitialRetry: () => use(h => h.showInitialRetry()),
    focus(action) {
      const target = use(h => h.focusTarget(action));
      if (live && target?.isConnected && host.contains(target)) target.focus();
    },
  };
}

export const __WIKIDICT_CARDS_API__ = {loadBindings, bindCards};
