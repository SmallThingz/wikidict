import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from "node:url";
import test from 'node:test';

const web = new URL('../../', import.meta.url);
const fixture = new URL('../tests/fixtures/supplemental.wikblb', web);
const title = 'Annexe:école';

test('native search selects the original worker hit on keyboard activation', {timeout: 30000}, async t => {
  const base = new URL(process.env.WIKIDICT_WEB_PACKAGE_URL);
  assert.ok(base.protocol === 'http:' && ['127.0.0.1', 'localhost'].includes(base.hostname));
  const bytes = [...await readFile(fixture)];
  const {chromium} = createRequire(new URL('package.json', web))('playwright');
  const browser = await chromium.launch({executablePath: process.env.CHROMIUM || '/usr/bin/chromium'});
  t.after(() => browser.close());
  const page = await browser.newPage();
  page.setDefaultTimeout(5000);
  const harness = new URL('interaction-test.html', base).href;
  // Only the host document is synthetic. Serve worker, glue and WASM unchanged.
  await page.route(harness, r => r.fulfill({contentType: 'text/html', body: '<!doctype html><link rel="stylesheet" href="./style.css"><main><section id="panel"><input id="other"></section></main>'}));
  for (const name of ['results-adapter.mjs', 'bindings.mjs']) {
    await page.route(new URL(name, base).href, r => r.fulfill({
      contentType: 'text/javascript', path: fileURLToPath(new URL('native-ui/' + name, web)),
    }));
  }
  await page.goto(harness);
  await page.evaluate(async ({bytes, filename}) => {
    const ui = await import('./native-article/wikidict_web_native_ui.js');
    const {bindSearch} = await import('./results-adapter.mjs');
    await ui.default();
    const worker = new Worker('./import-worker.js', {type: 'module'});
    let seq = 0;
    function call(type, args) {
      const id = ++seq;
      return new Promise((resolve, reject) => {
        function receive({data}) {
          if (data.id !== id) return;
          worker.removeEventListener('message', receive);
          data.error ? reject(Error(data.error)) : resolve(data.value);
        }
        worker.addEventListener('message', receive);
        worker.postMessage({id, type, args});
      });
    }
    const file = new File([Uint8Array.from(bytes)], filename);
    const dictionary = await call('import', {file});
    const state = window.probe = {queries: [], reads: [], errors: []};
    let hits;
    const host = document.querySelector('#panel');
    const adapter = bindSearch(ui, host, {
      onQuery(value) {
        state.queries.push(value);
        replace(value).catch(e => state.errors.push(String(e)));
      },
      async onHit(hit) {
        try {
          const original = hits.length === 1 && hit === hits[0];
          const entry = await call('read', hit);
          state.reads.push([original, hit.dictionary === dictionary, hit.context === entry.navigation_context,
            entry.source_title, entry.source_edition]);
        } catch (e) { state.errors.push(String(e)); }
      },
    });
    async function replace(value) {
      const next = await call('search', {query: value});
      adapter.replace(next, next.map(h => h.source_edition
        ? ' · ' + h.source_edition.slice(0,-10).replaceAll('_','-') + '.wiktionary.org' : ''));
      hits = next;
    }
    state.failedRefresh = () => {
      try { adapter.replace(hits, []); } catch { return true; }
      return false;
    };
    state.refresh = () => replace(state.queries.at(-1));
    state.release = () => { adapter.dispose(); worker.terminate(); };
  }, {bytes, filename: fixture.pathname.split('/').at(-1)});

  const input = page.getByRole('searchbox', {name: 'Find a word'});
  const focused = locator => locator.evaluate(el => document.activeElement === el);
  assert.ok(await focused(input));
  await input.fill(title);
  const row = page.getByRole('button', {name: 'Open ' + title, exact: true});
  const detail = row.locator(':scope > small');
  await detail.waitFor();
  assert.equal(await row.getAttribute('aria-description'), 'supplemental');
  assert.deepEqual(await detail.evaluate(el => [el.textContent, getComputedStyle(el).display,
    getComputedStyle(el).marginTop]), ['supplemental', 'block', '3px']);

  // Replace with a fresh worker reply while the caret is inside the query.
  await page.keyboard.press('ArrowLeft');
  const caret = title.length - 1;
  const editor = await input.elementHandle();
  const verifyEditor = async () => assert.deepEqual(await editor.evaluate(el =>
    [document.activeElement === el, el.value, el.selectionStart, el.selectionEnd]), [true, title, caret, caret]);
  await verifyEditor();
  const refresh = async () => {
    const previous = await row.elementHandle();
    try {
      await page.evaluate(() => window.probe.refresh());
      assert.equal(await previous.evaluate(el => el.isConnected), false);
      await row.waitFor();
    } finally { await previous.dispose(); }
  };
  await refresh();
  await verifyEditor();

  const tabToRow = async () => {
    await page.keyboard.press('Tab');
    assert.ok(await focused(row));
    assert.ok(await row.evaluate(el => el.matches(':focus-visible') && getComputedStyle(el).outlineStyle !== 'none'));
  };
  await tabToRow();
  await refresh();
  assert.ok(await focused(input), 'replacing the focused result should return focus to the query');
  await tabToRow();
  const expected = [true, true, true, title, null];
  const checkReads = async n => {
    await page.waitForFunction(n => window.probe.reads.length >= n || window.probe.errors.length, n);
    const {reads, errors} = await page.evaluate(() => ({reads: window.probe.reads, errors: window.probe.errors}));
    assert.deepEqual(errors, []);
    assert.deepEqual(reads, Array(n).fill(expected));
  };
  assert.ok(await page.evaluate(() => window.probe.failedRefresh()));
  assert.ok(await focused(row));
  await page.keyboard.press('Enter');
  await checkReads(1);
  assert.ok(await focused(row));
  await page.keyboard.press('Space');
  await checkReads(2);
  await detail.click();
  await checkReads(3);

  await page.locator('#other').click();
  await page.locator('#other').fill('unrelated');
  assert.deepEqual(await page.evaluate(() => window.probe.queries), [title]);
  await checkReads(3);
  await page.evaluate(() => window.probe.release());
  assert.equal(await page.locator('#query, #matches, #panel h1').count(), 0);
});
