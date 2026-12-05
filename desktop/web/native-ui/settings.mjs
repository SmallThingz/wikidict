import {loadBindings} from './bindings.mjs';

const events = ['click', 'input', 'change', 'keydown', 'keyup', 'focusout'];

function bindSettings(wasm, host, settings, onRequest) {
  let handle = wasm.mountSettings(host, settings);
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
    // Native radio keyboard navigation may synchronously focus, and a focus
    // listener may turn the route. Retire now, free after the borrow returns.
    try { return fn(handle); }
    finally {
      borrowing = false;
      if (!live) release();
    }
  }
  function event(event) {
    if (!live || borrowing) return;
    onRequest(() => {
      const request = use(h => h.requestForEvent(event));
      if (!live || !request) return;
      return request;
    });
  }
  function dispose() {
    if (!live) return;
    live = false;
    try { for (const kind of events) host.removeEventListener(kind, event); }
    finally { release(); }
  }
  try { for (const kind of events) host.addEventListener(kind, event); }
  catch (error) { dispose(); throw error; }
  return {dispose, bind: (field, value) => use(h => h.bind(field, value))};
}

export const __WIKIDICT_SETTINGS_API__ = {loadBindings, bindSettings};
