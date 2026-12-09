import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import test from 'node:test';
import {mountDecodedEntry} from '../entry.mjs';
const fixture = JSON.parse(readFileSync(new URL('./supplemental-ecole.json', import.meta.url), 'utf8'));
const unsupported = message => Object.assign(new Error(message), {name: 'UnsupportedEntry'});
function harness({mountError, pageError} = {}) {
  const calls = [];
  class Host {
    ownerDocument = {defaultView: {HTMLElement: Host}};
    isConnected = true;
    firstChild = null;
    addEventListener(type, click) { calls.push(['add', type, click]); this.click = click; }
    removeEventListener(type, click) { calls.push(['remove', type, click]); this.click = null; }
  }
  const host = new Host();
  const handle = {
    firstRow: 0, endRow: 2, rowCount: 6, action: null,
    actionForClick(event) { calls.push(['action', event]); return this.action; },
    showPage(...args) {
      calls.push(['page', ...args]);
      if (pageError) throw pageError;
      [this.firstRow, this.endRow] = [args[2], args[2] + 1];
    },
    free() { calls.push(['free']); },
  };
  const wasm = {mountArticle(...args) {
    assert.strictEqual(this, wasm);
    calls.push(['mount', ...args]);
    if (mountError) throw mountError;
    return handle;
  }};
  const mount = (entry = fixture, options = {}) => mountDecodedEntry(wasm, host, entry, {
    width: 390, height: 720, onLink: link => calls.push(['link', link]), ...options,
  });
  return {calls, host, handle, mount};
}
const range = article => [article.firstRow, article.endRow, article.rowCount];
test('mount and page use the WASM ABI; dispose detaches and frees once', () => {
  const {calls, host, mount} = harness();
  const entry = structuredClone(fixture);
  const article = mount(entry);
  const click = host.click;
  assert.equal(typeof click, 'function');
  assert.deepEqual(calls, [['mount', host, JSON.stringify(fixture), 390, 720, 0], ['add', 'click', click]]);
  assert.deepEqual(entry, fixture);
  assert.equal(article.status, 'mounted');
  assert.deepEqual(range(article), [0, 2, 6]);
  article.showPage(640, 120, 3);
  assert.deepEqual(range(article), [3, 4, 6]);
  article.dispose();
  article.dispose();
  assert.equal(host.click, null);
  assert.throws(() => article.showPage(1, 1, 0), /disposed/i);
  assert.deepEqual(calls.slice(2), [['page', 640, 120, 3], ['remove', 'click', click], ['free']]);
});
test('click dispatches the exact ABI action including its fragment', () => {
  const {calls, host, handle, mount} = harness();
  mount();
  const event = {preventDefault() { calls.push(['prevent']); }};
  host.click(event);
  const action = handle.action = Object.freeze({kind: 'internal', target: 'école', fragment: 'French'});
  host.click(event);
  assert.deepEqual(calls.slice(2), [['action', event], ['action', event], ['prevent'], ['link', action]]);
  assert.strictEqual(calls.at(-1)[1], action);
});
test('only a typed mount error is unsupported; malformed input never reaches the ABI', () => {
  const reason = 'unsupported feature';
  const h = harness({mountError: unsupported(reason)});
  assert.deepEqual(h.mount(), {status: 'unsupported', reason});
  assert.throws(() => h.mount({...fixture, sections: null}), /Invalid dictionary entry/);
  assert.deepEqual(h.calls.map(([op]) => op), ['mount']);
  for (const error of [new Error(reason), {name: 'UnsupportedEntry', message: reason}])
    assert.throws(() => harness({mountError: error}).mount(), thrown => thrown === error);
});
test('page errors propagate and preserve the mounted range', () => {
  const error = unsupported('page failed');
  const {calls, mount} = harness({pageError: error});
  const article = mount();
  assert.throws(() => article.showPage(640, 120, 3), thrown => thrown === error);
  assert.deepEqual(range(article), [0, 2, 6]);
  assert.deepEqual(calls.slice(2), [['page', 640, 120, 3]]);
});
test('mount and page enforce positive i32 dimensions and a u32 row', () => {
  const {calls, mount} = harness();
  const max = [0x7fffffff, 0x7fffffff, 0xffffffff], keys = ['width', 'height', 'firstRow'];
  const options = args => Object.fromEntries(keys.map((key, i) => [key, args[i]]));
  const article = mount(fixture, options(max));
  assert.deepEqual(calls[0].slice(3), max);
  article.showPage(...max);
  for (const [i, limit] of max.entries()) {
    for (const value of [-1, 1.5, '1', NaN, Infinity, limit + 1, ...(i < 2 ? [0] : [null])]) {
      const args = [1, 1, 0].map((valid, j) => i === j ? value : valid);
      assert.throws(() => mount(fixture, options(args)), RangeError);
      assert.throws(() => article.showPage(...args), RangeError);
    }
  }
  article.showPage(1, 1, 0);
  assert.deepEqual(calls.slice(2), [['page', ...max], ['page', 1, 1, 0]]);
});

for (const outcome of ['return','throw']) test('route disposal during a native page borrow: '+outcome, () => {
  const {host, handle, mount} = harness();
  const events = [], article = mount(), click = host.click;
  const failure = new Error('page interrupted');
  handle.free = () => events.push('free');
  handle.showPage = () => {
    events.push('enter');
    article.dispose();
    assert.equal(host.click, null, 'revoke the old listener immediately');
    click({}); // A listener already in dispatch cannot act on a retired article.
    assert.throws(() => article.firstRow, /disposed/i);
    article.dispose();
    events.push('leave');
    if (outcome === 'throw') throw failure;
  };
  if (outcome === 'throw') assert.throws(() => article.showPage(300, 200, 1), e => e === failure);
  else article.showPage(300, 200, 1);
  article.dispose();
  assert.deepEqual(events, ['enter','leave','free']);
});

test('an action whose owner was disposed during hit testing never navigates', () => {
  const {host, handle, calls, mount} = harness(), article = mount();
  handle.actionForClick = () => {
    article.dispose();
    assert.ok(!calls.some(([op]) => op === 'free'));
    return {kind:'internal',target:'école',fragment:''};
  };
  host.click({preventDefault() { assert.fail('obsolete action consumed'); }});
  assert.deepEqual(calls.map(([op])=>op), ['mount','add','remove','free']);
});
