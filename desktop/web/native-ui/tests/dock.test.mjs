import assert from 'node:assert/strict';
import {setImmediate as settle} from 'node:timers/promises';
import test from 'node:test';
import {startDock} from '../dock.mjs';

function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return {promise, resolve, reject};
}

function harness(load, {width = 390} = {}) {
  const status = {textContent: '', hidden: true};
  const attrs = new Map([['aria-busy', 'true']]);
  const win = new EventTarget();
  win.location = {origin: 'https://reader.example'};
  const observed = new Set();
  let disconnects = 0;
  win.ResizeObserver = class {
    constructor(callback) { this.callback = callback; }
    observe(target) { assert.equal(target, host); observed.add(this); }
    disconnect() { disconnects++; observed.delete(this); }
  };
  class Host extends EventTarget {
    id = 'dock';
    tagName = 'NAV';
    dataset = {nativeDock: 'pending'};
    isConnected = true;
    clientWidth = width;
    inert = true;
    clientHeight = 68;
    children = [];
    get firstChild() { return this.children[0] ?? null; }
    replaceChildren(...children) { this.children = children; }
    setAttribute(name, value) { attrs.set(name, String(value)); }
    getAttribute(name) { return attrs.get(name) ?? null; }
    removeAttribute(name) { attrs.delete(name); }
  }
  win.HTMLElement = Host;
  const host = new Host();
  host.ownerDocument = {defaultView: win, getElementById: id => id === 'dock-status' ? status : null};
  const navigations = [];
  let page = 'search';
  function commit(next) {
    page = next;
    dock.select(page);
  }
  const dock = startDock(host, () => page, next => {
    navigations.push(next);
    commit(next);
  }, load);
  assert.equal(typeof dock.select, 'function');
  assert.equal(typeof dock.dispose, 'function');
  return {
    dock, host, status, navigations, commit, observed, get disconnects() { return disconnects; },
    resize(width) {
      host.clientWidth = width;
      for (const observer of observed) observer.callback([{target: host}]);
    },
  };
}

test('load rejection ends the pending state without adding controls or navigating', async t => {
  const load = deferred();
  const {dock, host, status, navigations, commit} = harness(() => load.promise);
  t.after(() => dock.dispose());
  commit('settings');
  assert.equal(host.dataset.nativeDock, 'pending');
  assert.equal(host.getAttribute('aria-busy'), 'true');
  assert.equal(host.firstChild, null);

  load.reject(new Error('bindings unavailable'));
  await settle();
  assert.equal(host.dataset.nativeDock, 'failed');
  assert.notEqual(host.getAttribute('aria-busy'), 'true');
  assert.match(status.textContent, /\S/);
  assert.equal(status.hidden, false);
  assert.equal(host.firstChild, null);
  commit('history');
  assert.deepEqual(navigations, []);
});

test('disposing while bindings are pending prevents a late mount', async () => {
  const load = deferred();
  const {dock, host, status, navigations, observed, commit} = harness(() => load.promise);
  dock.dispose();
  dock.dispose();
  const state = host.dataset.nativeDock;
  const busy = host.getAttribute('aria-busy');
  const message = status.textContent;
  let mounts = 0;
  load.resolve({mountMainNavigation() { mounts++; throw new Error('mounted after disposal'); }});
  commit('saved');
  await settle();
  assert.equal(mounts, 0);
  assert.equal(observed.size, 0);
  assert.equal(host.dataset.nativeDock, state);
  assert.equal(host.getAttribute('aria-busy'), busy);
  assert.equal(status.textContent, message);
  assert.equal(host.firstChild, null);
  assert.deepEqual(navigations, []);
});

test('initial native mount reads the latest committed page after loading', async t => {
  const load = deferred();
  const origins = [], mounts = [], selections = [], widths = [];
  let frees = 0;
  const h = harness(origin => { origins.push(origin); return load.promise; });
  t.after(() => h.dock.dispose());
  const token = {};
  h.commit('history');
  h.commit('reading');
  assert.equal(h.host.dataset.nativeDock, 'pending');
  assert.equal(h.host.getAttribute('aria-busy'), 'true');
  assert.equal(h.host.firstChild, null);

  load.resolve({mountMainNavigation(host, width, page, activate) {
    mounts.push({host, width, page, activate});
    host.replaceChildren(token);
    return {
      select(next) { selections.push(next); },
      resize(width) { widths.push(width); },
      free() { frees++; host.replaceChildren(); },
    };
  }});
  await settle();

  assert.deepEqual(origins, ['https://reader.example']);
  assert.equal(mounts.length, 1);
  const [{host, width, page, activate}] = mounts;
  assert.equal(host, h.host);
  assert.equal(width, 390);
  assert.equal(page, 'reading');
  assert.equal(host.firstChild, token);
  assert.equal(host.dataset.nativeDock, 'ready');
  assert.notEqual(host.getAttribute('aria-busy'), 'true');
  assert.equal(h.status.textContent, '');
  assert.equal(h.status.hidden, true);
  assert.deepEqual(selections, []);
  assert.deepEqual(h.navigations, []);

  activate('saved');
  assert.deepEqual(h.navigations, ['saved']);
  assert.deepEqual(selections, ['saved']);
  h.resize(390);
  assert.deepEqual(widths, []);
  h.resize(640);
  assert.deepEqual(widths, [640]);
  assert.equal(mounts.length, 1);

  h.dock.dispose();
  h.dock.dispose();
  assert.equal(frees, 1);
  assert.equal(h.disconnects, 1);
  assert.equal(host.firstChild, null);
  const committed = selections.slice();
  activate('settings');
  h.commit('settings');
  h.resize(500);
  assert.deepEqual(h.navigations, ['saved']);
  assert.deepEqual(selections, committed);
  assert.deepEqual(widths, [640]);
});

test('native bind failure disconnects observation and ignores a captured activation', async t => {
  let activate, mounts = 0;
  const h = harness(async () => ({
    mountMainNavigation(_host, _width, _page, callback) {
      mounts++;
      activate = callback;
      throw new Error('native bind refused');
    },
  }));
  t.after(() => h.dock.dispose());
  await settle();

  assert.equal(mounts, 1);
  assert.equal(h.host.dataset.nativeDock, 'failed');
  assert.notEqual(h.host.getAttribute('aria-busy'), 'true');
  assert.match(h.status.textContent, /native bind refused/);
  assert.equal(h.host.firstChild, null);
  assert.equal(h.disconnects, 1);
  assert.equal(h.observed.size, 0);

  activate('settings');
  h.commit('settings');
  h.resize(640);
  assert.equal(mounts, 1);
  assert.deepEqual(h.navigations, []);
});

test('a narrow dock recovers at the minimum width and reuses its mounted handle', async t => {
  const mounts = [], selections = [], widths = [];
  const token = {};
  const h = harness(async () => ({
    mountMainNavigation(host, width, page, activate) {
      mounts.push({width, page, activate});
      host.replaceChildren(token);
      return {
        select(page) { selections.push(page); },
        resize(width) { widths.push(width); },
        free() { host.replaceChildren(); },
      };
    },
  }), {width: 239});
  t.after(() => h.dock.dispose());

  await settle();
  assert.equal(h.host.dataset.nativeDock, 'pending');
  assert.equal(h.host.inert, true);
  assert.equal(h.host.getAttribute('aria-busy'), 'true');
  assert.equal(h.status.hidden, false);
  assert.match(h.status.textContent, /240 CSS pixels/);
  assert.equal(h.host.firstChild, null);
  assert.deepEqual(mounts, []);

  h.commit('dictionaries');
  h.resize(240);
  assert.equal(mounts.length, 1);
  const [{width, page, activate}] = mounts;
  assert.equal(width, 240);
  assert.equal(page, 'dictionaries');
  assert.equal(h.host.firstChild, token);
  assert.equal(h.host.dataset.nativeDock, 'ready');
  assert.equal(h.host.inert, false);
  assert.equal(h.host.getAttribute('aria-busy'), null);
  assert.equal(h.status.hidden, true);

  h.resize(239);
  assert.equal(h.host.dataset.nativeDock, 'pending');
  assert.equal(h.host.inert, true);
  activate('saved');
  assert.deepEqual(h.navigations, []);
  h.commit('reading');
  const beforeRecovery = selections.length;
  assert.deepEqual(widths, []);

  h.resize(240);
  assert.equal(mounts.length, 1);
  assert.equal(h.host.firstChild, token);
  assert.equal(h.host.dataset.nativeDock, 'ready');
  assert.equal(h.host.inert, false);
  assert.equal(h.status.hidden, true);
  assert.equal(h.status.textContent, '');
  assert.deepEqual(widths, []);
  assert.deepEqual(selections.slice(beforeRecovery), ['reading']);
  activate('saved');
  assert.deepEqual(h.navigations, ['saved']);
  assert.equal(selections.at(-1), 'saved');
});
