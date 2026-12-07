import assert from 'node:assert/strict';
import {existsSync} from 'node:fs';
import {createServer} from 'node:http';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import {chromium} from 'playwright';
import {admitPackages} from './package-inputs.mjs';

// Run directly against an already built web-native directory; never build or
// substitute the app, worker, bindgen glue, WASM, or dictionary implementation.
const directory = process.env.WIKIDICT_DOCK_PACKAGE;
assert.ok(directory, 'Set WIKIDICT_DOCK_PACKAGE to the built native web directory');
const root = resolve(directory);
const fixture = fileURLToPath(new URL('../../../tests/fixtures/supplemental.wikblb', import.meta.url));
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
const admitted = await admitPackages({native: root}, [...types.keys()].map(path => path.slice(1)));
console.log(JSON.stringify({packageInputs: admitted.identity}));
const pair = new Set([glue, wasm]);
assert.deepEqual([...(await admitted.read('native', wasm.slice(1))).subarray(0, 8)], [0, 97, 115, 109, 1, 0, 0, 0],
  'Expected packaged WASM, not a placeholder response');

const names = ['Saved', 'History', 'Search', 'Learn', 'Settings'];
const word = 'Annexe:école';
const deferred = () => {
  let release;
  const promise = new Promise(resolve => { release = resolve; });
  return {promise, release};
};
const gateApp = deferred(), gateWasm = deferred();
let scenario;
const server = createServer(async (req, res) => {
  const run = scenario;
  try {
    const url = new URL(req.url, 'http://127.0.0.1');
    const prefix = '/nested/reader';
    if (!url.pathname.startsWith(prefix + '/') && url.pathname !== '/favicon.ico') {
      run.unexpected.push(url.pathname); res.writeHead(404).end(); return;
    }
    const path = url.pathname.slice(prefix.length) || '/index.html';
    if (url.pathname === '/favicon.ico') { res.writeHead(204).end(); return; }
    if (pair.has(path) || /\.wasm$|wikidict_web_native_ui/.test(path))
      run.requests.push(path + url.search);
    const type = types.get(path);
    if (req.method !== 'GET' || !type) {
      run.unexpected.push(req.method + ' ' + req.url);
      res.writeHead(404).end();
      return;
    }
    if (!run.fail && path === '/app.js') await gateApp.promise;
    if (run.fail === path) { res.writeHead(503, {'Cache-Control': 'no-store'}).end(); return; }
    if (path === wasm) {
      await gateWasm.promise;
    }
    const bytes = await admitted.read('native', path.slice(1));
    res.writeHead(200, {'Content-Type': type, 'Cache-Control': 'no-store'}).end(bytes);
  } catch (error) {
    run.unexpected.push(String(error));
    res.writeHead(500).end();
  }
});

const exact = name => ({name, exact: true});
const frame = page => page.evaluate(() => new Promise(resolve =>
  requestAnimationFrame(() => requestAnimationFrame(resolve))));
const heading = (page, name) => page.locator('#panel').getByRole('heading', {...exact(name), level: 1});
const focused = async control => assert.ok(await control.evaluate(el => el === document.activeElement),
  'Expected keyboard focus on ' + control);
const assertPair = run => assert.deepEqual(run.requests, [glue, wasm],
  'Dock and article must share one same-origin packaged glue/WASM request pair');
const emptyDock = async (page, state) => {
  const dock = page.locator('nav#dock[data-native-dock="' + state + '"]');
  await dock.waitFor({state: 'attached'});
  assert.equal(await dock.evaluate(el => el.childElementCount), 0,
    'Native dock must not contain legacy or fallback controls while ' + state);
  assert.equal((await dock.textContent()).trim(), '');
  assert.equal(await page.getByRole('navigation', exact('Main navigation')).getByRole('button').count(), 0);
  assert.ok(await dock.evaluate(el => document.getElementById('dock-status')?.parentElement === el.parentElement),
    'Dock feedback must be a sibling of the empty dock');
  return dock;
};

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
  const start = async fail => {
    const run = scenario = {fail, requests: [], unexpected: [], errors: []};
    const context = await browser.newContext({
      viewport: {width: 390, height: 800}, reducedMotion: 'reduce', serviceWorkers: 'block',
    });
    await context.route('**/*', route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) return route.continue();
      run.unexpected.push(url.href);
      return route.abort();
    });
    const page = await context.newPage();
    page.setDefaultTimeout(12_000);
    page.on('pageerror', error => run.errors.push(String(error)));
    await page.goto(origin + '/nested/reader/index.html', {waitUntil: 'commit', timeout: 12_000});
    return {context, page, run};
  };

  {
    const {context, page, run} = await start(false);
    try {
      let dock = await emptyDock(page, 'pending');
      await frame(page); // app.js is held: the parser's first painted shell cannot flash stock controls.
      assert.equal(await dock.getAttribute('aria-busy'), 'true');
      await emptyDock(page, 'pending');
      assert.deepEqual(run.requests, [], 'The app bundle is still blocked');

      const wasmRequested = page.waitForRequest(origin + '/nested/reader' + wasm);
      gateApp.release();
      await wasmRequested;
      await frame(page); // The real glue is executing, but the real WASM bytes are still held.
      dock = await emptyDock(page, 'pending');
      assert.equal(await dock.getAttribute('aria-busy'), 'true');
      await heading(page, 'Dictionaries').waitFor(); // Committed while bindings are still pending.
      gateWasm.release();

      const nav = page.getByRole('navigation', exact('Main navigation'));
      const tab = name => nav.getByRole('button', exact(name));
      const ready = page.locator('nav#dock[data-native-dock="ready"]');
      await ready.waitFor();
      assert.notEqual(await ready.getAttribute('aria-busy'), 'true');
      assert.equal(await nav.getByRole('button').count(), names.length);
      for (const name of names) assert.ok(await tab(name).isEnabled(), name);
      const current = async name => {
        const active = nav.locator('[aria-current="page"]');
        assert.equal(await active.count(), 1);
        assert.equal(await tab(name).getAttribute('aria-current'), 'page');
      };
      await heading(page, 'Dictionaries').waitFor();
      await current('Settings');
      assertPair(run); // Already loaded, without opening an article.

      await nav.evaluate(el => {
        const saved=el.querySelector('button');
        const clone=saved.cloneNode(true);saved.after(clone);clone.click();clone.remove();
      });
      await heading(page, 'Dictionaries').waitFor();
      await current('Settings');
      await page.locator('#file').setInputFiles(fixture);
      await page.getByText(/supplemental · 2 words/).waitFor();
      await current('Settings');
      await tab('Saved').focus();
      await focused(tab('Saved'));
      for (const name of names.slice(1)) {
        await page.keyboard.press('Tab');
        await focused(tab(name));
      }
      await page.keyboard.press('Shift+Tab');
      await focused(tab('Learn'));
      await page.keyboard.press('Shift+Tab');
      await focused(tab('Search'));
      await page.keyboard.press('Enter');
      await heading(page, 'Find a word').waitFor();
      const query = page.getByRole('searchbox', exact('Find a word'));
      await focused(query);
      await current('Search');

      await query.fill('ANNEXE:É');
      const hit = page.locator('#panel').getByRole('button', exact('Open ' + word));
      await hit.waitFor();
      await page.keyboard.press('Tab');
      await focused(hit);
      await page.keyboard.press('Enter');
      const article = page.locator('#entry');
      await page.locator('#entry[data-native-article="native"]').waitFor();
      await article.getByRole('heading', exact(word)).waitFor({state: 'attached'});
      const pager = article.getByRole('navigation', exact('Article pages'));
      await pager.waitFor();
      // bridge.rs expects three native rows for this indexed supplemental record.
      await article.getByText('Rows 1–3 of 3.', {exact: true}).waitFor();
      const rendered = await pager.evaluate(el => el.previousElementSibling.firstElementChild.innerText);
      assert.ok(rendered.includes(word) && rendered.includes('Supplemental'), rendered);
      await focused(article);
      await current('Search');
      assertPair(run);

      // A real retained article page and the five dock hit targets must resize
      // together. Check actual hit testing, not only the presence of DOM nodes.
      const articlePage = () => pager.evaluate(el => el.previousElementSibling?.firstElementChild?.clientWidth);
      let previousWidth = await articlePage();
      assert.ok(previousWidth > 0);
      await tab('Search').focus();
      const focusedButton = await tab('Search').elementHandle();
      for (const width of [320, 1080]) {
        await page.setViewportSize({width, height: 800});
        await page.waitForFunction(previous => {
          const host = document.querySelector('#entry[data-native-article="native"] nav')?.previousElementSibling;
          const mounted = host?.firstElementChild;
          return mounted?.clientWidth > 0 && mounted.clientWidth !== previous &&
            mounted.clientWidth === host.clientWidth;
        }, previousWidth);
        previousWidth = await articlePage();
        await frame(page);
        assert.ok(await focusedButton.evaluate(el => el.isConnected && document.activeElement === el),
          'Dock resize must preserve the focused button at ' + width);
        await current('Search');
        const layout = await nav.getByRole('button').evaluateAll(buttons => ({
          fits: document.documentElement.scrollWidth <= innerWidth,
          buttons: buttons.map(button => {
            const {left, right, top, bottom, width, height} = button.getBoundingClientRect();
            const target = document.elementFromPoint(left + width / 2, top + height / 2);
            return {left, right, within: width > 0 && height > 0 && left >= -1 && right <= innerWidth + 1 &&
              top >= 0 && bottom <= innerHeight + 1 && button.contains(target)};
          }),
        }));
        assert.ok(layout.fits, 'Horizontal overflow at ' + width);
        assert.equal(layout.buttons.length, 5);
        assert.ok(layout.buttons.every((b, i, all) => b.within && (!i || all[i - 1].right <= b.left + 1)),
          'Expected five nonoverlapping, hittable controls at ' + width + ': ' + JSON.stringify(layout));
      }

      await focusedButton.dispose();

      const bookmark = article.getByRole('button', exact('Bookmark'));
      await bookmark.click();
      await article.locator('[aria-label="Bookmark"][aria-pressed="true"]').waitFor();
      await tab('History').click();
      await heading(page, 'History').waitFor();
      await hit.waitFor();
      await current('History');
      assert.equal(await article.getAttribute('data-native-article'), null);
      await page.keyboard.press('Shift+Tab');
      await focused(tab('Saved'));
      await page.keyboard.press('Space');
      await heading(page, 'Saved').waitFor();
      await hit.waitFor();
      await current('Saved');
      await hit.click();
      await page.locator('#entry[data-native-article="native"]').waitFor();
      await current('Search');

      await tab('Learn').click();
      await heading(page, 'Learn').waitFor();
      await page.locator('#panel').getByRole('button', {name: /^(Annexe|Appendix):école\. Reveal meaning$/}).waitFor();
      await current('Learn');
      await tab('Settings').click();
      await heading(page, 'Settings').waitFor();
      await current('Settings');
      await page.locator('#panel').getByRole('button', exact('Dictionaries')).click();
      await heading(page, 'Dictionaries').waitFor();
      await page.getByText(/supplemental · 2 words/).waitFor();
      await current('Settings');
      await frame(page);
      assertPair(run);
      assert.deepEqual(run.unexpected, []);
      assert.deepEqual(run.errors, []);
    } finally {
      gateApp.release();
      gateWasm.release();
      await context.close();
    }
  }

  for (const failure of [glue, wasm]) {
    const {context, page, run} = await start(failure);
    try {
      const dock = await emptyDock(page, 'failed');
      assert.notEqual(await dock.getAttribute('aria-busy'), 'true');
      const status = page.locator('#dock-status');
      await status.waitFor();
      assert.match((await status.innerText()).trim(), /navigation unavailable/i);
      await heading(page, 'Dictionaries').waitFor();
      await page.locator('#panel').getByRole('button', exact('Import dictionary')).waitFor();
      await frame(page);
      await emptyDock(page, 'failed');
      assert.deepEqual(run.requests,failure === glue ? [glue] : [glue,wasm]);
      assert.deepEqual(run.unexpected, []);
      assert.deepEqual(run.errors, []);
    } finally {
      await context.close();
    }
  }
  console.log('Packaged native dock and article browser integration passed');
} finally {
  gateApp.release();
  gateWasm.release();
  try { await browser?.close(); }
  finally {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  }
}
