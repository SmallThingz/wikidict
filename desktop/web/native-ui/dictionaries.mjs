import {loadBindings} from './bindings.mjs';

function bindDictionaries(wasm, host, onRequest) {
  let handle = wasm.mountDictionaries(host);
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
    // A replaced or disabled focused control can synchronously turn the route.
    // Retire immediately, but free only after the retained operation returns.
    try { return fn(handle); }
    finally {
      borrowing = false;
      if (!live) release();
    }
  }
  function click(event) {
    if (!live || borrowing) return;
    let available = true;
    try {
      onRequest(() => {
        if (!available) return;
        available = false;
        const action = use(h => h.actionForClick(event));
        return live ? action : undefined;
      });
    } finally { available = false; }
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
    replaceInstalled: rows => use(h => h.replaceInstalled(rows)),
    setBusy: busy => use(h => h.setBusy(busy)),
    containsFocus: () => use(h => h.containsFocus()),
    focus(index) {
      const target = use(h => h.focusTarget(index));
      if (live && target?.isConnected && host.contains(target)) target.focus();
    },
  };
}
export const __WIKIDICT_DICTIONARIES_API__ = {loadBindings, bindDictionaries};
