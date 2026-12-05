import {loadBindings} from './bindings.mjs';

const MIN_WIDTH = 240;
const LOADING = 'Loading navigation…';
const TOO_NARROW = `Navigation requires at least ${MIN_WIDTH} CSS pixels of width.`;

// The app owns committed pages; the retained WASM dock owns all buttons and
// maps subpages to their parent destinations. The loader override is for units.
export function startDock(host, getPage, navigate, load = loadBindings) {
  const doc = host.ownerDocument, win = doc.defaultView;
  const status = doc.getElementById('dock-status');
  let handle, observer, mount, width;
  let stopped = false, disposed = false;

  function report(state, message) {
    host.dataset.nativeDock = state;
    host.inert = state !== 'ready';
    if (state === 'pending') host.setAttribute('aria-busy', 'true');
    else host.removeAttribute('aria-busy');
    if (status.textContent !== message) status.textContent = message;
    status.hidden = !message;
  }

  function release() {
    const owned = handle;
    handle = mount = undefined;
    observer?.disconnect();
    observer = undefined;
    owned?.free();
  }

  function fail(error) {
    stopped = true;
    try { release(); }
    finally { report('failed', 'Navigation unavailable: ' + (error?.message || String(error))); }
  }

  function activate(route) {
    if (!stopped && handle && host.isConnected && !host.inert) navigate(route);
  }

  function layout() {
    if (stopped || !host.isConnected) return;
    const next = host.clientWidth;
    if (next < MIN_WIDTH) {
      report('pending', TOO_NARROW);
      return;
    }
    if (!mount) {
      report('pending', LOADING);
      return;
    }
    if (next === width && !host.inert) return;
    try {
      if (!handle) handle = mount(host, next, getPage(), activate);
      else {
        if (next !== width) handle.resize(next);
        handle.select(getPage());
      }
      width = next;
      report('ready', '');
    } catch (error) { fail(error); }
  }

  report('pending', LOADING);
  (async () => {
    try {
      if (!win?.ResizeObserver) throw Error('Navigation sizing requires ResizeObserver.');
      observer = new win.ResizeObserver(layout);
      observer.observe(host);
      layout();
      const wasm = await load(win.location.origin);
      if (stopped) return;
      mount = wasm.mountMainNavigation;
      if (typeof mount !== 'function') throw Error('Native navigation bindings are missing.');
    } catch (error) {
      if (!stopped) fail(error);
      return;
    }
    layout();
  })();

  return {
    select(next) {
      if (!stopped && handle && host.isConnected) {
        try { handle.select(next); }
        catch (error) { fail(error); }
      }
    },
    dispose() {
      if (disposed) return;
      disposed = stopped = true;
      try { release(); }
      finally {
        delete host.dataset.nativeDock;
        host.inert = false;
        host.removeAttribute('aria-busy');
        status.textContent = '';
        status.hidden = true;
      }
    },
  };
}

export {startDock as __WIKIDICT_START_DOCK__};
