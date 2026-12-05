import assert from 'node:assert/strict';
import {getEventListeners} from 'node:events';
import test from 'node:test';
import {__WIKIDICT_DICTIONARIES_API__ as api} from '../dictionaries.mjs';

// Only the bindgen handle is controlled. Trusted DOM clicks and Rust row
// identity must be tested on the actual mount, not inferred from these events.
function bind(host, handle, request) {
  return api.bindDictionaries({mountDictionaries(element) {
    assert.equal(element, host);
    return handle;
  }}, host, request);
}

test('only a live, synchronous, single read publishes the handle’s action', () => {
  const host = new EventTarget(), importClick = new Event('click'), removeClick = new Event('click');
  const foreign = new Event('click'), remove = ['remove', '015d6349-1aa8-4032-a63a-a34e632d201e'];
  const retired = new Event('click'), seen = [], actions = [];
  let expired;
  const view = bind(host, {
    actionForClick(event) {
      seen.push(event);
      if (event === retired) { view.dispose(); return ['import']; }
      if (event === importClick) return ['import'];
      if (event === removeClick) return remove;
    },
    free() {},
  }, read => {
    if (!expired) { expired = read; return; }
    actions.push([read(), read()]);
  });
  host.dispatchEvent(new Event('click'));
  assert.equal(expired(), undefined); // Unused until after dispatch, even though view is still live.
  const clicks = [foreign, importClick, removeClick, retired];
  for (const event of [new Event('change'), ...clicks]) host.dispatchEvent(event);
  assert.equal(seen.length, clicks.length);
  clicks.forEach((event, i) => assert.equal(seen[i], event));
  assert.deepEqual(actions, [[undefined, undefined], [['import'], undefined],
    [remove, undefined], [undefined, undefined]]);
});

test('a replacement mount survives retirement inside a throwing retained call', () => {
  const host = new EventTarget(), reads = [], trace = [];
  const failure = new Error('replace failed');
  let next;
  const old = bind(host, {
    replaceInstalled() {
      trace.push('entered');
      host.dispatchEvent(new Event('click')); // Do not enter the borrowing handle again.
      old.dispose();
      next = bind(host, {
        actionForClick() { trace.push('new action'); return ['import']; },
        free() { trace.push('free new'); },
      }, read => read());
      trace.push('unwinding');
      throw failure;
    },
    actionForClick() { trace.push('stale action'); return ['import']; },
    free() { trace.push('free old'); },
  }, read => reads.push(read));
  host.dispatchEvent(new Event('click')); // The app has not consumed this event's reader yet.
  assert.throws(() => old.replaceInstalled([]), error => error === failure);
  assert.equal(reads.length, 1);
  assert.equal(reads[0](), undefined);
  old.dispose();
  assert.equal(getEventListeners(host, 'click').length, 1);
  host.dispatchEvent(new Event('click'));
  next.dispose();
  assert.equal(getEventListeners(host, 'click').length, 0);
  assert.deepEqual(trace, ['entered', 'unwinding', 'free old', 'new action', 'free new']);
});

test('focus runs outside the borrow and cannot escape a retired or foreign mount', () => {
  const host = new EventTarget(), trace = [];
  const target = {isConnected: true, focus() { view.setBusy(true); trace.push('focus'); }};
  let belongs = true, retire = false;
  host.contains = element => belongs && element === target;
  const view = bind(host, {
    focusTarget(index) { trace.push(index); if (retire) view.dispose(); return target; },
    setBusy(busy) { trace.push(busy); },
    free() { trace.push('free'); },
  }, () => assert.fail('unexpected request'));
  view.focus(-1);
  belongs = false; view.focus(0);
  belongs = true; retire = true; view.focus(1);
  view.focus(-1);
  assert.deepEqual(trace, [-1, true, 'focus', 0, 1, 'free']);
});
