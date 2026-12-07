import assert from 'node:assert/strict';
import {existsSync} from 'node:fs';
import {readFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {resolve} from 'node:path';
import {setTimeout as pause} from 'node:timers/promises';
import {chromium} from 'playwright';
import {admitPackages} from './package-inputs.mjs';

// Run against two already-built packages. Serve their actual app, worker,
// and bindings unchanged under a subpath, not from source or a test harness.
const packages = new Map(['native', 'stock'].map(mode => {
  const variable = 'WIKIDICT_WORD_LISTS_' + mode.toUpperCase();
  assert.ok(process.env[variable], 'Set ' + variable + ' to the built web directory');
  return [mode, resolve(process.env[variable])];
}));
const glue = '/native-article/wikidict_web_native_ui.js';
const wasm = '/native-article/wikidict_web_native_ui_bg.wasm';
const types = new Map([
  ['/index.html', 'text/html; charset=utf-8'],
  ['/app.js', 'text/javascript'],
  ['/import-worker.js', 'text/javascript'],
  ['/style.css', 'text/css'],
  ['/reader.ttf', 'font/ttf'],
  ['/assets/phonos/volumeUp.svg', 'image/svg+xml'],
  [glue, 'text/javascript'],
  [wasm, 'application/wasm'],
]);
const admitted = await admitPackages(Object.fromEntries(packages), [...types.keys()].map(path => path.slice(1)));
console.log(JSON.stringify({packageInputs: admitted.identity}));
assert.deepEqual(
  (await admitted.read('native', wasm.slice(1))).subarray(0, 8),
  Buffer.from([0, 97, 115, 109, 1, 0, 0, 0]),
  'Expected real packaged WASM',
);
assert.deepEqual(
  await admitted.read('native', 'import-worker.js'),
  await admitted.read('stock', 'import-worker.js'),
  'Only the app surface should differ; both packages use the same worker',
);

const supplemental = await readFile(new URL('../../../tests/fixtures/supplemental.wikblb', import.meta.url));
const englishStem = 'a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf';
const cherokeeEnglish = await readFile(new URL('../../testdata/chr-redirect/' + englishStem + '.wikblb.xz', import.meta.url));
const member = (edition, suffix, buffer, language, date = '20250101') => ({
  edition, language, source: edition.slice(0, -10) + '.wiktionary.org',
  name: edition + '-' + date + '-' + suffix, buffer,
});
// The two edition labels on the supplemental fixture are deliberately test
// filenames. They exercise the real import grouping without rewriting bytes.
const en = member('enwiktionary', 'supplemental.wikblb', supplemental, 'supplemental');
const fr = member('frwiktionary', 'supplemental.wikblb', supplemental, 'supplemental');
const chr = member('chrwiktionary', englishStem + '.wikblb.xz', cherokeeEnglish, 'ᎩᎵᏏ', '20261001');
const first = {title: 'Annexe:école', member: en};
const twin = {title: first.title, member: fr};
const other = {title: 'Appendix:école', member: en};
const english = {title: 'abandon', member: chr};
const emptyText = {
  Saved: 'Bookmark a word to keep it here.',
  History: 'Words you open will appear here.',
};

let run;
const server = createServer(async (req, res) => {
  const scenario = run;
  try {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/favicon.ico') { res.writeHead(204).end(); return; }
    const [, mode, path] = /^\/nested\/(native|stock)(\/.*)$/.exec(url.pathname) ?? [];
    if (req.method !== 'GET' || mode !== scenario.mode || !types.has(path) || url.search) {
      scenario.unexpected.push(req.method + ' ' + req.url);
      res.writeHead(404).end();
      return;
    }
    scenario.requests.push(path);
    const bytes = await admitted.read(mode, path.slice(1));
    res.writeHead(200, {'Content-Type': types.get(path), 'Cache-Control': 'no-store'}).end(bytes);
  } catch (error) {
    scenario?.unexpected.push(String(error));
    res.writeHead(500).end();
  }
});

const exact = name => ({name, exact: true});
const label = (action, hit) => action + ' ' + hit.title;
const frames = page => page.evaluate(() => new Promise(resolve =>
  requestAnimationFrame(() => requestAnimationFrame(resolve))));
const focused = async (locator, description) => {
  assert.ok(await locator.evaluate(el => el === document.activeElement), 'Expected focus: ' + description);
};

function learningSnapshot(expected) {
  // Read only. Normal file input, search, bookmark and list actions are the
  // only writers; notably, no pre-seeding of storage, hits or DOM takes place.
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('wikidict-binary', 1);
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result;
      const tx = db.transaction(['state', 'dictionaries'], 'readonly');
      const state = tx.objectStore('state').get('learning');
      const dictionaries = tx.objectStore('dictionaries').getAll();
      tx.onabort = () => { db.close(); reject(tx.error); };
      tx.oncomplete = () => {
        db.close();
        const snapshot = state.result ?? {};
        if (expected && !Object.entries(expected).every(([which, wanted]) =>
          JSON.stringify((snapshot[which] ?? []).map(hit => [hit.title, hit.source_edition])) === JSON.stringify(wanted)))
          return resolve(false);
        resolve({state: snapshot, dictionaries: dictionaries.result.map(({id, name}) => [id, name])});
      };
    };
  });
}

async function durable(page, saved, history) {
  const lists = {saved, history};
  const expected = Object.fromEntries(Object.entries(lists).map(([which, hits]) =>
    [which, hits.map(hit => [hit.title, hit.member.edition])]));
  // A Promise itself is truthy to Playwright's page-side polling; wait on
  // transactions individually and retry only an uncommitted snapshot.
  let snapshot;
  const deadline = Date.now() + 8000;
  while (!(snapshot = await page.evaluate(learningSnapshot, expected))) {
    assert.ok(Date.now() < deadline, 'Worker did not commit ' + JSON.stringify(expected));
    await pause(30);
  }
  const names = new Map(snapshot.dictionaries);
  for (const [which, hits] of Object.entries(lists)) {
    assert.deepEqual((snapshot.state[which] ?? []).map(hit =>
      [hit.title, hit.source_edition, names.get(hit.dictionary), names.get(hit.context), hit.raw_key]),
    hits.map(({title, member}) => [title, member.edition, member.name, member.name, title]),
    'Worker state committed the wrong exact identity or order for ' + which);
  }
}

async function readAXButtons(cdp, selector) {
  const {root} = await cdp.send('DOM.getDocument');
  const {nodeIds} = await cdp.send('DOM.querySelectorAll', {nodeId: root.nodeId, selector});
  return Promise.all(nodeIds.map(async nodeId => {
    const {node} = await cdp.send('DOM.describeNode', {nodeId});
    const {nodes} = await cdp.send('Accessibility.getPartialAXTree', {nodeId, fetchRelatives: false});
    const control = nodes.find(item => item.backendDOMNodeId === node.backendNodeId);
    return [control?.role?.value, control?.name?.value, control?.description?.value];
  }));
}

async function exercise(page, cdp, origin, scenario) {
  const native = scenario.mode === 'native';
  const panel = page.locator('#panel');
  const article = page.locator('#entry');
  const dock = page.getByRole('navigation', exact('Main navigation'));
  const tab = name => dock.getByRole('button', exact(name));
  const h1 = name => panel.getByRole('heading', {...exact(name), level: 1});
  const headingSearch = () => h1('Find a word').waitFor();
  const listSelector = route => native
    ? '.word-list[data-native-word-list="' + route.toLowerCase() + '"]'
    : '.word-list:not([data-native-word-list])';
  const list = route => panel.locator(listSelector(route));
  const rows = route => list(route).locator('.word-row');
  const rowFor = (route, hit) => rows(route)
    .filter({has: page.getByRole('button', exact(label('Open', hit)))})
    .filter({hasText: hit.member.source});
  const control = (route, action, hit) => rowFor(route, hit).getByRole('button', exact(label(action, hit)));

  async function show(route) {
    await tab(route).click();
    if (route === 'Search') await headingSearch();
    else await h1(route).waitFor();
    assert.equal(await tab(route).getAttribute('aria-current'), 'page');
  }

  async function checkList(route, expected, checkAX = false) {
    await h1(route).waitFor();
    await list(route).waitFor({state: 'attached'});
    await page.waitForFunction(({selector, count}) =>
      document.querySelector('#panel ' + selector)?.querySelectorAll('.word-row').length === count,
    {selector: listSelector(route), count: expected.length});
    assert.equal(await h1(route).count(), 1, 'Route heading must not be duplicated');
    const semanticList = panel.getByRole('list');
    const hasListRole = native && expected.length > 0;
    assert.equal(await semanticList.count(), Number(hasListRole));
    if (hasListRole) assert.ok(await semanticList.evaluate((el, selector) => el.matches(selector), listSelector(route)));
    assert.equal(await panel.getByRole('listitem').count(), native ? expected.length : 0);
    assert.equal(await panel.locator('[data-native-word-list]').count(), native ? 1 : 0);
    assert.equal(await list(route).getByRole('button').count(), expected.length * 2);
    for (const [index, hit] of expected.entries()) {
      const row = rows(route).nth(index);
      const open = row.getByRole('button', exact(label('Open', hit)));
      const remove = row.getByRole('button', exact(label('Remove', hit)));
      assert.equal(await open.count(), 1);
      assert.equal(await remove.count(), 1);
      assert.ok(await open.isVisible() && await remove.isVisible());
      assert.ok((await open.innerText()).includes(hit.title));
      const display = await row.innerText();
      assert.ok(display.includes(hit.member.language) && display.includes(hit.member.source), display);
      assert.ok(await row.evaluate(el => !el.closest('[aria-hidden="true"]')), 'List row hidden from accessibility');
    }
    const note = panel.getByText(emptyText[route], {exact: true});
    if (expected.length) assert.equal(await note.count(), 0);
    else await note.waitFor();
    if (native && checkAX) {
      const buttons = await readAXButtons(cdp, '#panel ' + listSelector(route) + ' .word-row button');
      assert.equal(buttons.length, expected.length * 2);
      for (const [i, hit] of expected.entries()) {
        for (const [j, action] of ['Open', 'Remove'].entries()) {
          const [role, name, description] = buttons[2 * i + j];
          assert.deepEqual([role, name], ['button', label(action, hit)]);
          assert.ok(description?.includes(hit.member.language) && description.includes(hit.member.source),
            name + ' should announce its language/kind and source: ' + description);
        }
      }
    }
  }

  async function articleOpened(hit) {
    await article.getByRole('heading', exact(hit.title)).first().waitFor({state: 'attached'});
    const bookmark = article.getByRole('button', exact('Bookmark'));
    await bookmark.waitFor();
    if (native) {
      const terminal = page.locator('#entry[data-native-article]:not([data-native-article="pending"])');
      await terminal.waitFor();
      const state = await terminal.getAttribute('data-native-article');
      const feedback = await article.getByRole('status').textContent();
      const pager = article.getByRole('navigation', {...exact('Article pages'), includeHidden: true});
      // The reference supplemental entries fit in one page. Keep the live
      // region and actual disabled buttons mounted, but expose no pager.
      if (hit !== english) {
        assert.equal(state, 'native', feedback);
        assert.equal(feedback, '');
        assert.equal(await pager.count(), 1);
        assert.ok(await pager.isHidden());
        const buttons = pager.locator('button');
        assert.deepEqual(await buttons.allTextContents(), ['Previous page', 'Next page']);
        for (const button of await buttons.all()) assert.ok(await button.isDisabled());
        assert.equal(await article.getByRole('navigation', exact('Article pages')).count(), 0);
      } else if (state === 'unsupported') {
        assert.match(feedback, /^Native article unsupported: .+/);
      } else {
        assert.equal(state, 'native', feedback);
        const rows = /^Rows (\d+)–(\d+) of (\d+)\.$/.exec(feedback);
        assert.ok(rows, feedback);
        const [first, last, total] = rows.slice(1).map(Number);
        assert.ok(first === 1 && first <= last && last < total, 'Expected a partial first page: ' + feedback);
        assert.ok(await pager.isVisible());
        assert.ok(await pager.getByRole('button', exact('Previous page')).isDisabled());
        assert.ok(await pager.getByRole('button', exact('Next page')).isEnabled());
      }
    } else assert.equal(await article.getAttribute('data-native-article'), null);
    const credit = article.getByRole('link', exact('Wiktionary contributors'));
    assert.equal(await credit.getAttribute('href'),
      'https://' + hit.member.source + '/wiki/' + encodeURIComponent(hit.title),
      'The displayed article must come from the selected dictionary');
    assert.equal(await article.getByRole('button', exact('Back')).count(), 0,
      'A direct list/search open is not an internal-link Back step');
    return bookmark;
  }

  async function searchAndBookmark(hit, query) {
    await show('Search');
    await page.getByRole('searchbox', exact('Find a word')).fill(query);
    await panel.getByRole('button', exact(label('Open', hit)))
      .filter({hasText: hit.member.source}).click();
    const bookmark = await articleOpened(hit);
    assert.equal(await bookmark.getAttribute('aria-pressed'), 'false',
      'Same-title bookmarks must start unselected in the other dictionary');
    await bookmark.click();
    await article.locator('[aria-label="Bookmark"][aria-pressed="true"]').waitFor();
  }

  async function press(target, key) {
    await target.focus();
    await focused(target, key + ' activation target');
    await page.keyboard.press(key);
  }

  async function remove(route, hit, key, expected, nextFocus) {
    await press(control(route, 'Remove', hit), key);
    await checkList(route, expected);
    if (native) await focused(nextFocus ? control(route, 'Remove', nextFocus) : h1(route),
      nextFocus ? label('Remove', nextFocus) + ' (' + nextFocus.member.source + ')' : route + ' H1');
  }

  async function rejectActions(route, oldRow, expected, why) {
    const before = await page.evaluate(learningSnapshot);
    const host = await list(route).elementHandle();
    try {
      for (const action of ['Open', 'Remove']) {
        const unchanged = await host.evaluate((root, {row, action}) => {
          // Use a real detached old row or a DOM clone with copied attributes.
          // Reattach it to the live list so delegated handlers receive clicks.
          if (row.isConnected) throw new Error('Expected detached hostile row');
          const target = Array.from(row.querySelectorAll('button'))
            .find(button => button.getAttribute('aria-label')?.startsWith(action + ' '));
          if (!target) throw new Error('Missing hostile control: ' + action);
          const status = document.getElementById('status');
          const previous = status.textContent;
          root.append(row);
          try {
            target.click();
            return root.isConnected && status.textContent === previous;
          } finally { row.remove(); }
        }, {row: oldRow, action});
        assert.ok(unchanged, why + ' dispatched ' + action);
        await frames(page);
        assert.ok(await host.evaluate(el => el.isConnected), why + ' replaced the live list');
        await checkList(route, expected);
        assert.deepEqual(await page.evaluate(learningSnapshot), before, why + ' changed persisted state');
      }
    } finally { await host.dispose(); }
  }

  async function removeWithReentrantFocus() {
    // The first remaining Remove receives focus just after remount. Put its
    // forged twin ahead of it before focus, and from focusin synchronously
    // turn the route (which frees the native list handle).
    const search = await tab('Search').elementHandle();
    const probe = await page.evaluateHandle(({search, selector, name}) => {
      const panel = document.getElementById('panel');
      const old = panel.querySelector(selector);
      const result = {inserted: false, original: false, turns: 0, disposedInFocus: false};
      let real, clone, mounted;
      const observer = new MutationObserver(() => {
        mounted = panel.querySelector(selector);
        if (!mounted || mounted === old) return;
        real = Array.from(mounted.querySelectorAll('.word-row button'))
          .find(button => button.getAttribute('aria-label') === name);
        if (!real) return;
        clone = real.closest('.word-row').cloneNode(true);
        mounted.prepend(clone);
        result.inserted = true;
        observer.disconnect();
      });
      const focus = ({target}) => {
        if (!mounted || !mounted.contains(target) || target.getAttribute('aria-label') !== name) return;
        document.removeEventListener('focusin', focus);
        result.original = target === real && clone?.isConnected === true;
        result.turns++;
        search.click();
        result.disposedInFocus = !mounted.isConnected;
      };
      document.addEventListener('focusin', focus);
      observer.observe(panel, {childList: true});
      return {result, stop() { observer.disconnect(); document.removeEventListener('focusin', focus); clone?.remove(); }};
    }, {search, selector: listSelector('Saved'), name: label('Remove', first)});
    try {
      await press(control('Saved', 'Remove', english), 'Enter');
      await headingSearch();
      await frames(page);
      assert.deepEqual(await probe.evaluate(({result}) => result),
        {inserted: true, original: true, turns: 1, disposedInFocus: true},
        'Focus must target the retained button, not its clone, and tolerate synchronous native disposal');
      assert.equal(await tab('Search').getAttribute('aria-current'), 'page');
      assert.equal(await panel.locator('[data-native-word-list]').count(), 0);
      assert.equal(await page.locator('#status.error').count(), 0);
      assert.deepEqual(scenario.errors, []);
      await durable(page, [first], remainingHistory);
      await show('Saved');
      await checkList('Saved', [first]);
    } finally {
      await probe.evaluate(value => value.stop());
      await probe.dispose();
      await search.dispose();
    }
  }

  const assertRequests = phase => {
    assert.equal(scenario.requests.filter(path => path === '/app.js').length, 1, phase);
    assert.equal(scenario.requests.filter(path => path === '/import-worker.js').length, 1, phase);
    assert.deepEqual(scenario.requests.filter(path => path === glue || path === wasm),
      native ? [glue, wasm] : [], phase + ': expected a single shared pair per native document and none in stock');
    assert.deepEqual(scenario.unexpected, []);
    assert.deepEqual(scenario.errors, []);
  };

  await page.goto(origin + '/nested/' + scenario.mode + '/index.html');
  await h1('Dictionaries').waitFor();
  for (const route of ['Saved', 'History']) {
    await show(route);
    await checkList(route, []);
  }
  await show('Settings');
  await panel.getByRole('button', exact('Dictionaries')).click();
  await h1('Dictionaries').waitFor();
  for (const source of [en, fr, chr]) {
    await page.locator('#file').setInputFiles({name: source.name, mimeType: 'application/octet-stream', buffer: source.buffer});
    await panel.locator('.word-row').filter({hasText: source.source}).getByRole('button', exact('Remove ' + source.language)).waitFor();
  }
  await searchAndBookmark(other, 'APPENDIX:É');
  await searchAndBookmark(first, 'ANNEXE:É');
  await searchAndBookmark(english, 'ABANDON');
  await searchAndBookmark(twin, 'ANNEXE:É');

  const bookmarked = [twin, english, first, other];
  await durable(page, bookmarked, bookmarked);
  await show('Saved');
  await checkList('Saved', bookmarked, true);

  // Tab order goes Open -> Remove -> the next row's Open.
  if (native) {
    await control('Saved', 'Open', twin).focus();
    await page.keyboard.press('Tab');
    await focused(control('Saved', 'Remove', twin), 'first Remove in Saved');
    await page.keyboard.press('Tab');
    await focused(control('Saved', 'Open', english), 'second Open in Saved');
  }
  await press(control('Saved', 'Open', first), 'Enter');
  assert.equal(await (await articleOpened(first)).getAttribute('aria-pressed'), 'true');
  const reopened = [first, twin, english, other];
  await durable(page, bookmarked, reopened); // Same title, but the selected edition now owns the first history slot.

  await show('Saved');
  await checkList('Saved', bookmarked);
  const oldSavedRow = native ? await rowFor('Saved', twin).elementHandle() : null;
  await show('History');
  await checkList('History', reopened, true);
  if (oldSavedRow) {
    try { await rejectActions('History', oldSavedRow, reopened, 'old Saved route'); }
    finally { await oldSavedRow.dispose(); }
    const clone = await rowFor('History', first).evaluateHandle(row => row.cloneNode(true));
    try { await rejectActions('History', clone, reopened, 'forged History row clone'); }
    finally { await clone.dispose(); }
  }
  await press(control('History', 'Open', other), 'Space');
  assert.equal(await (await articleOpened(other)).getAttribute('aria-pressed'), 'true');
  const afterOpen = [other, first, twin, english];
  await durable(page, bookmarked, afterOpen);

  await show('Saved');
  await checkList('Saved', bookmarked);
  const removedRow = native ? await rowFor('Saved', twin).elementHandle() : null;
  const middleSaved = [english, first, other];
  await remove('Saved', twin, 'Enter', middleSaved, english);
  await durable(page, middleSaved, afterOpen);
  if (removedRow) {
    try { await rejectActions('Saved', removedRow, middleSaved, 'removed Saved row (its former slot is occupied)'); }
    finally { await removedRow.dispose(); }
  }
  const remainingSaved = [english, first];
  await remove('Saved', other, 'Space', remainingSaved, first); // Tail -> previous Remove.
  await show('History');
  await checkList('History', afterOpen);
  const remainingHistory = [other, first, english];
  await remove('History', twin, 'Space', remainingHistory, english); // Remove only this edition, not its same-title sibling.
  await durable(page, remainingSaved, remainingHistory);
  assertRequests('before reload');

  scenario.requests.length = 0;
  await page.reload();
  await headingSearch(); // Reload chose Search because the real worker restored the imported dictionaries.
  await show('History');
  await checkList('History', remainingHistory);
  await show('Saved');
  await checkList('Saved', remainingSaved);
  await durable(page, remainingSaved, remainingHistory);
  if (native) await removeWithReentrantFocus();
  else await remove('Saved', english, 'Enter', [first], first);
  await remove('Saved', first, 'Space', [], null); // No rows -> route H1.
  await durable(page, [], remainingHistory);
  await show('History');
  await checkList('History', remainingHistory);
  await remove('History', other, 'Enter', [first, english], first);
  await remove('History', first, 'Space', [english], english);
  await remove('History', english, 'Enter', [], null);
  await durable(page, [], []);
  assertRequests('after reload');
}

let browser;
try {
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  const origin = 'http://127.0.0.1:' + server.address().port;
  const executablePath = process.env.CHROMIUM ||
    (existsSync('/usr/bin/chromium') ? '/usr/bin/chromium' : undefined);
  browser = await chromium.launch({executablePath, headless: true, args: ['--no-sandbox']});
  for (const mode of packages.keys()) {
    run = {mode, requests: [], unexpected: [], errors: []};
    const context = await browser.newContext({
      viewport: {width: 1080, height: 800}, reducedMotion: 'reduce', serviceWorkers: 'block',
    });
    try {
      await context.route('**/*', route => {
        const url = new URL(route.request().url());
        if (url.origin === origin) return route.continue();
        run.unexpected.push(url.href);
        return route.abort();
      });
      const page = await context.newPage();
      page.setDefaultTimeout(12_000);
      page.setDefaultNavigationTimeout(12_000);
      page.on('pageerror', error => run.errors.push(String(error)));
      await exercise(page, mode === 'native' ? await context.newCDPSession(page) : null, origin, run);
    } finally { await context.close(); }
  }
  console.log('Packaged native and stock Saved/History browser integration passed');
} finally {
  try { await browser?.close(); }
  finally {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  }
}
