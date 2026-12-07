import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {existsSync} from 'node:fs';
import {readFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {join, resolve} from 'node:path';
import {setTimeout as pause} from 'node:timers/promises';
import {chromium} from 'playwright';
import {admitPackages} from './package-inputs.mjs';

// Actual built packages, one browser, clean context per package. Only exact
// whitelisted synthetic HTTPS requests are fulfilled; none goes to the network.
const packages = Object.fromEntries(['stock', 'native'].map(mode => {
  const env = 'WIKIDICT_CATALOGUE_' + mode.toUpperCase();
  assert.ok(process.env[env], 'Set ' + env + ' to an already-built Web directory');
  return [mode, resolve(process.env[env])];
}));
const glue = 'native-article/wikidict_web_native_ui.js', wasm = 'native-article/wikidict_web_native_ui_bg.wasm';
const assets = new Map(Object.entries({
  'index.html': 'text/html', 'app.js': 'text/javascript', 'import-worker.js': 'text/javascript',
  'style.css': 'text/css', 'reader.ttf': 'font/ttf', 'assets/phonos/volumeUp.svg': 'image/svg+xml',
  [glue]: 'text/javascript', [wasm]: 'application/wasm',
}));
const admitted = await admitPackages(packages, assets.keys());
console.log(JSON.stringify({packageInputs: admitted.identity}));
assert.deepEqual(await admitted.read('stock', 'import-worker.js'), await admitted.read('native', 'import-worker.js'));
assert.deepEqual((await admitted.read('native', wasm)).subarray(0, 8), Buffer.from([0,97,115,109,1,0,0,0]));
for (const path of [glue, wasm]) assert.ok(!existsSync(join(packages.stock, path)), 'Stock carries ' + path);
const fixture = await readFile(process.env.WIKIDICT_CATALOGUE_FIXTURE ??
  new URL('../../../tests/fixtures/supplemental.wikblb', import.meta.url));
const digest = '65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c';
assert.equal(createHash('sha256').update(fixture).digest('hex'), digest);
const A = 'https://catalogue-a.invalid/lists/index.tsv', B = 'https://catalogue-b.invalid/dist/current.tsv';
const rawA = 'HTTPS://CATALOGUE-A.INVALID:443/lists/./index.tsv';
const bad = 'https://catalogue-a.invalid/files/frwiktionary-20250101-supplemental.wikblb';
const wrongSize = 'https://catalogue-a.invalid/files/test-short.wikblb';
const good = 'https://catalogue-b.invalid/assets/enwiktionary%2D20250101%2Dsupplemental.wikblb';
const goodName = 'enwiktionary-20250101-supplemental.wikblb', badName = 'frwiktionary-20250101-supplemental.wikblb';
const retired = 'https://catalogue-a.invalid/files/retired.wikblb';
const twin = 'Shared edition label', sizeLabel = 'Size mismatch control', retiredLabel = 'Retired-only offer';
const wrongHash = '0'.repeat(64);
const rowFor = (url, label, length, hash) => [url, label, length, hash].join('\t') + '\n';
const lists = new Map([
  [A, '# Synthetic local route control\n' + rowFor(bad, twin, fixture.length, wrongHash) +
    rowFor(wrongSize, sizeLabel, fixture.length + 1, digest)],
  [B, rowFor(good, twin, fixture.length, digest)],
]);
const allowedAssets = new Set([bad, good, wrongSize, retired]);
const exact = name => ({name, exact: true});
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i;
const active = el => el === document.activeElement;
const focus = async el => assert.ok(await el.evaluate(active), 'Focus lost: ' + el);

let current;
const server = createServer(async (req, res) => {
  const run = current;
  try {
    if (req.url === '/favicon.ico') { res.writeHead(204).end(); return; }
    const [, mode, path] = /^\/nested\/(stock|native)\/([^?]+)$/.exec(req.url) ?? [];
    assert.ok(req.method === 'GET' && run.mode === mode && assets.has(path), req.url);
    const bytes = await admitted.read(mode, path);
    run.local.push(path);
    res.writeHead(200, {'Content-Type': assets.get(path), 'Cache-Control': 'no-store'}).end(bytes);
  } catch (error) { run.errors.push(String(error)); res.writeHead(404).end(); }
});
async function poll(read, matches, label) {
  let value;
  const until = Date.now() + 6500;
  do {
    value = await read();
    if (matches(value)) return value;
    await pause(25);
  } while (Date.now() < until);
  assert.fail(label + ': ' + JSON.stringify(value));
}
const deferred = () => {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return {promise, resolve};
};
function holdRequest(run, url, body, status = 200) {
  assert.ok(!run.pending, 'Only one pending network gate at a time');
  const gate = {url, body, status, release: deferred(), arrived: false, finished: false};
  run.pending = gate;
  run.gates.push(gate);
  return gate;
}
async function serveRoute(route, origin, run) {
  const {url, method} = {url: route.request().url(), method: route.request().method()};
  if (method === 'GET' && new URL(url).origin === origin) return route.continue();
  // A browser may request this independently of the tested anchor action.
  if (method === 'GET' && url === 'https://catalogue-a.invalid/favicon.ico')
    return route.fulfill({status: 204});
  if (method !== 'GET' || (!lists.has(url) && !allowedAssets.has(url))) {
    run.errors.push('Blocked unexpected request: ' + method + ' ' + url);
    return route.abort();
  }
  run.remote.push(url);
  if (url === A && route.request().isNavigationRequest()) {
    return route.fulfill({status: 200, contentType: 'text/html; charset=utf-8',
      body: '<!doctype html><link rel="icon" href="data:,"><title>Synthetic catalogue landing</title>'});
  }
  const gate = run.pending?.url === url ? run.pending : null;
  if (gate) {
    run.pending = null;
    gate.arrived = true;
    await gate.release.promise;
  }
  const text = lists.has(url), body = gate?.body ?? (text ? lists.get(url) : fixture);
  try {
    await route.fulfill({status: gate?.status ?? 200, contentType: text ? 'text/plain; charset=utf-8' : 'application/octet-stream',
      headers: {'Access-Control-Allow-Origin': '*', 'Cache-Control': 'no-store', 'Content-Length': String(Buffer.byteLength(body))}, body});
  } catch (error) {
    // A retired fetch may already have been aborted at the browser boundary.
    if (!gate || !/closed|cancel|abort|interception/i.test(String(error))) run.errors.push(String(error));
  } finally { if (gate) gate.finished = true; }
}

function readStorage() {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('wikidict-binary', 1);
    open.onupgradeneeded = () => open.transaction.abort();
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result, tx = db.transaction(['state', 'dictionaries'], 'readonly');
      const saved = tx.objectStore('state').get('learning');
      const rows = tx.objectStore('dictionaries').getAll();
      tx.onabort = () => { db.close(); reject(tx.error); };
      tx.oncomplete = async () => {
        db.close();
        try {
          const dictionaries = await Promise.all(rows.result.map(async ({id, name, file, rows}) => ({
            id, name, fileName: file.name, bytes: file.size, count: rows.length,
            digest: Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', await file.arrayBuffer())),
              byte => byte.toString(16).padStart(2, '0')).join(''),
          })));
          resolve({sources: saved.result?.sources ?? [], dictionaries});
        } catch (error) { reject(error); }
      };
    };
  });
}
function observeWorker() {
  // Observe original RPC metadata. Only one explicitly selected genuine import
  // reply can be held, and its unchanged data is returned on release.
  const tap = window.catalogueTap = {posts: [], replies: [], arm: null, held: null};
  let release;
  tap.finish = () => { if (!release) throw Error('Real held import reply is not ready'); release(); };
  const WorkerImpl = window.Worker;
  window.Worker = class extends WorkerImpl {
    constructor(...args) {
      super(...args);
      this.addEventListener('message', event => {
        const {id, error, value} = event.data;
        const request = tap.posts.find(item => item.id === id);
        if (!request || tap.replies.some(item => item.id === id)) return;
        const outcome = {id, type: request.type, error, value: request.type === 'import' ? value : undefined};
        tap.replies.push(outcome);
        if (tap.held?.id !== id) return;
        event.stopImmediatePropagation();
        const data = event.data;
        tap.held.ready = outcome;
        const timer = setTimeout(() => release(), 12_000);
        release = () => {
          clearTimeout(timer);
          tap.held = null;
          release = undefined;
          this.dispatchEvent(new MessageEvent('message', {data}));
        };
      });
    }
    postMessage(message, ...args) {
      const {id, type, args: payload} = message;
      if (['saveState', 'import', 'list', 'search'].includes(type)) {
        const item = {id, type};
        if (type === 'import') {
          Object.assign(item, {name: payload.file.name, bytes: payload.file.size, sha256: payload.sha256});
          if (tap.arm === item.name) { tap.arm = null; tap.held = {id}; }
        } else if (type === 'saveState') item.sources = [...payload.sources];
        else if (type === 'search') item.query = payload.query;
        tap.posts.push(item);
      }
      return super.postMessage(message, ...args);
    }
  };
}

async function exercise(page, context, cdp, origin, run) {
  const native = run.mode === 'native', panel = page.locator('#panel');
  const root = panel.locator('[data-native-catalogue]'), scope = native ? root : panel;
  const notice = native ? root.locator('.catalogue-status') : page.locator('#status');
  const dock = page.getByRole('navigation', exact('Main navigation'));
  const heading = name => panel.getByRole('heading', {...exact(name), level: 1});
  const button = name => scope.getByRole('button', exact(name));
  const url = scope.getByRole('textbox', exact('Catalogue URL'));
  const sourceRows = native ? root.locator('.catalogue-source') : panel.locator('.word-row')
    .filter({has: page.getByRole('link', exact('Open downloads in browser'))});
  const sourceRow = name => sourceRows.filter({hasText: name});
  const sourceRemove = name => sourceRow(name).getByRole('button', {name: /^Remove /});
  const link = name => sourceRow(name).getByRole('link',
    native ? {name: /^Open downloads in browser for source \d+$/} : exact('Open downloads in browser'));
  const results = root.locator('button.catalogue-result, .catalogue-result button');
  const offers = [[A, bad, twin], [A, wrongSize, sizeLabel], [B, good, twin]];
  const offer = index => native ? results.nth(index) : button(index === 1 ? 'Download ' + sizeLabel : 'Download ' + twin).nth(index === 2 ? 1 : 0);
  const saved = () => page.evaluate(readStorage);
  const trace = () => page.evaluate(() => window.catalogueTap.posts);
  const replies = () => page.evaluate(() => window.catalogueTap.replies);
  const imports = async () => (await trace()).filter(item => item.type === 'import');
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  const durableSources = wanted => poll(saved, data => same(data.sources, wanted), 'Committed ordered sources');

  async function show(route) {
    await dock.getByRole('button', exact(route)).click();
    await heading(route === 'Search' ? 'Find a word' : route).waitFor();
  }
  async function enterDictionaries() {
    await show('Settings');
    await panel.getByRole('button', exact('Dictionaries')).press('Enter');
    await heading('Dictionaries').waitFor();
    if (native) await root.waitFor();
  }
  async function add(value) {
    await url.fill(value);
    await button('Add list').press('Enter');
  }
  async function sourceState(wanted) {
    await durableSources(wanted);
    await poll(() => sourceRows.count(), count => count === wanted.length, 'Visible sources');
    for (const [index, name] of wanted.entries()) {
      assert.ok((await sourceRows.nth(index).innerText()).includes(name), 'Wrong source order');
      assert.equal(await link(name).getAttribute('href'), name);
      if (native) {
        assert.equal(await sourceRows.nth(index).locator('.catalogue-source-url').textContent(), name);
        assert.equal(await sourceRows.nth(index).locator('bdi.catalogue-position[dir="ltr"]').textContent(), String(index + 1) + '.');
        assert.ok(await sourceRow(name).getByRole('link', exact('Open downloads in browser for source ' + (index + 1))).isVisible());
        assert.equal(await link(name).getAttribute('aria-description'), name);
        assert.equal(await link(name).innerText(), 'Open downloads in browser');
        assert.ok(await sourceRow(name).getByRole('button', exact('Remove source ' + (index + 1) + ': ' + name)).isVisible());
      }
    }
  }
  async function refresh() {
    const start = run.remote.length;
    await button('Refresh lists').press('Enter');
    await offer(2).waitFor();
    if (native) {
      assert.equal(await results.count(), offers.length);
      for (const [index, [source, asset, label]] of offers.entries()) {
        const row = root.locator('.catalogue-result').nth(index), detail = source + ' · ' + asset;
        assert.ok((await offer(index).innerText()).includes(label));
        assert.equal(await offer(index).locator('bdi.catalogue-position[dir="ltr"]').textContent(), String(index + 1) + '.');
        assert.equal(await offer(index).getAttribute('aria-label'), 'Download ' + (index + 1) + ': ' + label);
        assert.equal(await offer(index).getAttribute('aria-description'), detail);
        assert.equal(await row.locator('.catalogue-result-detail').innerText(), detail);
      }
    }
    else assert.equal(await button('Download ' + twin).count(), 2);
    assert.deepEqual(run.remote.slice(start), [A, B], 'Each source fetched once, in stored order');
  }
  async function rejectRepeatedOffers() {
    assert.equal(native,false);
    const before=(await imports()).length,remote=run.remote.length;
    const spy=await page.evaluateHandle(()=>{
      const original=window.fetch,requests=[];
      function fetch(...args){requests.push(String(args[0]));return Reflect.apply(original,this,args);}
      window.fetch=fetch;
      return {requests,restore(){if(window.fetch!==fetch)throw Error('Catalogue observer lost ownership');window.fetch=original;}};
    });
    try{
      for(const index of [2,0,1]){
        assert.equal(await offer(index).getAttribute('aria-disabled'),'true');
        await offer(index).press('Enter');
      }
      assert.deepEqual(await spy.evaluate(o=>o.requests),[],'Busy offers started another fetch');
      assert.equal((await imports()).length,before);assert.equal(run.remote.length,remote);
    }finally{try{await spy.evaluate(o=>o.restore());}finally{await spy.dispose();}}
  }
  async function waitSearch(queryText) {
    await show('Search');
    const input = panel.getByRole('searchbox', exact('Find a word'));
    await input.fill(queryText);
    const query = (await poll(trace, posts => posts.some(item => item.query === queryText), 'Real Search query'))
      .find(item => item.query === queryText);
    await poll(replies, items => items.some(item => item.id === query.id), 'Real Search reply');
    const status = await page.locator('#status').textContent();
    await input.focus();
    return {input, status, queryText, owner: await input.elementHandle()};
  }
  async function importReply(name, sha256, count, error = undefined) {
    const posts = await poll(imports, posts => posts.length >= count, 'Real import request');
    assert.equal(posts.length, count);
    const request = posts.at(-1);
    assert.deepEqual([request.name, request.bytes, request.sha256], [name, fixture.length, sha256]);
    const reply = (await poll(replies, items => items.some(item => item.id === request.id), 'Real import response'))
      .find(item => item.id === request.id);
    assert.equal(reply.error, error);
    return reply;
  }

  async function checkSavedSourceRecovery(expectedDictionary) {
    assert.equal(native,false);
    const invalid=['not a catalogue URL','http://catalogue-a.invalid/lists/index.tsv','https://name:secret@catalogue-a.invalid/lists/index.tsv'];
    let remaining=[...invalid,rawA,rawA];
    // Deliberate state-only fault in THIS isolated test context. Preserve all
    // other stored fields and real dictionary bytes; this is not an importer.
    await page.evaluate(sources=>new Promise((resolve,reject)=>{
      const open=indexedDB.open('wikidict-binary',1);
      open.onupgradeneeded=()=>open.transaction.abort();open.onerror=()=>reject(open.error);
      open.onsuccess=()=>{
        const db=open.result,tx=db.transaction('state','readwrite'),store=tx.objectStore('state'),read=store.get('learning');
        read.onsuccess=()=>{if(!read.result||!Array.isArray(read.result.sources)){tx.abort();return;}store.put({...read.result,sources},'learning');};
        tx.onabort=()=>{db.close();reject(tx.error||Error('Missing original state'));};
        tx.oncomplete=()=>{db.close();resolve();};
      };
    }),remaining);
    await page.reload();await heading('Find a word').waitFor();await enterDictionaries();
    const recovered=panel.locator('.word-row').filter({has:page.getByRole('button',exact('Remove source'))});
    await poll(()=>recovered.count(),count=>count===4,'All raw saved labels remain removable');
    assert.deepEqual(await recovered.locator('small').allTextContents(),[...invalid,rawA]);
    for(let i=0;i<invalid.length;i++)assert.equal(await recovered.nth(i).locator('a').count(),0);
    assert.equal(await recovered.nth(3).locator('a').getAttribute('href'),A);
    assert.equal(await url.isVisible(),true);assert.equal(await notice.textContent(),'');
    assert.deepEqual((await saved()).sources,remaining,'Opening the view rewrote saved data');
    const before=run.remote.length;await button('Refresh lists').press('Enter');
    await button('Download '+twin).waitFor();
    assert.deepEqual(run.remote.slice(before),[A],'Invalid sources or duplicate labels reached fetch');
    assert.equal(await panel.getByText('Invalid saved catalogue source',{exact:true}).count(),invalid.length);
    assert.deepEqual((await saved()).sources,remaining);
    for(const label of [...invalid,rawA]){
      assert.equal(await recovered.first().locator('small').textContent(),label);
      await recovered.first().getByRole('button',exact('Remove source')).press('Enter');
      remaining=remaining.filter(value=>value!==label);await durableSources(remaining);
    }
    assert.equal(await recovered.count(),0);assert.deepEqual((await saved()).dictionaries,[expectedDictionary]);
  }

  await page.goto(origin + '/nested/' + run.mode + '/index.html');
  await heading('Dictionaries').waitFor();
  await url.waitFor();
  assert.equal(await root.count(), Number(native));
  assert.ok(await url.evaluate(el => el instanceof HTMLInputElement && el.type === 'url'));
  if (native) {
    assert.equal(await scope.locator('.catalogue-url').count(), 1);
    assert.equal(await notice.getAttribute('role'), 'status');
    assert.equal(await notice.getAttribute('aria-live'), 'polite');
    assert.ok(await url.evaluate(el => [...el.labels].some(label =>
      label.textContent.trim() === 'Catalogue URL' && label.getClientRects().length)),
    'Catalogue URL needs a visible associated label');
  }
  assert.deepEqual(await saved(), {sources: [], dictionaries: []});
  await add('http://catalogue-a.invalid/lists/index.tsv');
  await poll(() => notice.textContent(), value => value === 'Use an HTTPS URL', 'HTTP must be rejected without fetching');
  async function invalidField(value) {
    await focus(url);
    assert.equal(await url.inputValue(), value);
    assert.equal(await url.getAttribute('aria-invalid'), 'true');
    assert.equal(await url.getAttribute('aria-describedby'), 'native-catalogue-input-status');
    assert.equal(await notice.getAttribute('id'), 'native-catalogue-input-status');
  }
  assert.deepEqual(run.remote, []);
  if (native) {
    await invalidField('http://catalogue-a.invalid/lists/index.tsv');
    await url.press('Control+a');
    await page.keyboard.insertText(rawA);
    await poll(() => url.getAttribute('aria-invalid'), value => value === null, 'Trusted edit cleared field error');
    assert.equal(await url.getAttribute('aria-describedby'), null);
    assert.equal(await notice.textContent(), '');
    await page.keyboard.press('Enter');
  } else await add(rawA);
  await sourceState([A]);
  if (native) {
    assert.equal(await url.inputValue(), '');
    assert.equal(await url.getAttribute('aria-invalid'), null);
    assert.equal(await url.getAttribute('aria-describedby'), null);
  }
  await add(B);
  await sourceState([A, B]);
  const savesBeforeDuplicate = (await trace()).length;
  await add(rawA);
  if (!native) {
    await poll(() => notice.textContent(), value => value === 'Catalogue source is already added.', 'Duplicate source feedback');
    assert.equal(await url.inputValue(),rawA);
  }
  if (native) {
    await poll(() => notice.textContent(), value => value === 'Catalogue source is already added.', 'Duplicate source feedback');
    // The URL input reflects the edited raw string, not the stored canonical one.
    await invalidField(rawA);
  }
  await sourceState([A, B]);
  await pause(125);
  const duplicateSaves=(await trace()).slice(savesBeforeDuplicate).filter(item=>item.type==='saveState');
  if(!native)assert.equal(duplicateSaves.length,0,'Duplicate source queued a save');
  for (const save of duplicateSaves)assert.deepEqual(save.sources, [A, B]);
  assert.deepEqual(run.remote, []);

  const anchor = link(A);
  assert.ok(await anchor.evaluate(el => el instanceof HTMLAnchorElement));
  assert.equal(await anchor.getAttribute('target'), '_blank');
  assert.deepEqual((await anchor.getAttribute('rel')).split(/\s+/).sort(), ['noopener', 'noreferrer']);
  await panel.getByRole('button', exact('Import dictionary')).focus();
  await page.keyboard.press('Tab');
  await focus(anchor);
  const popupWait = context.waitForEvent('page', {timeout: 6500});
  await page.keyboard.press('Enter');
  const popup = await popupWait;
  try {
    await popup.waitForURL(A, {timeout: 6500});
    assert.ok(await popup.evaluate(() => window.opener === null && document.referrer === ''));
  } finally { await popup.close(); }
  assert.deepEqual(run.remote, [A]);

  await refresh();
  if (native) {
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    const matches = nodes.filter(node => !node.ignored && node.role?.value === 'button' && node.name?.value?.includes(twin));
    assert.deepEqual(matches.map(node => [node.name.value, node.description?.value]).sort(), [
      ['Download 1: ' + twin, A + ' · ' + bad], ['Download 3: ' + twin, B + ' · ' + good],
    ], 'Same visible labels need distinct AX names and exact source/asset descriptions');
    const old = await offer(2).elementHandle(), oldLink = await link(A).elementHandle();
    const gate = holdRequest(run, A, rowFor(retired, retiredLabel, fixture.length, digest));
    await button('Refresh lists').press('Enter');
    await poll(() => gate.arrived, Boolean, 'Retiring refresh reached the held source');
    await show('Search');
    await enterDictionaries();
    await refresh();
    await offer(2).focus();
    const stableStatus = await notice.textContent(), before = run.remote.length;
    gate.release.resolve();
    await poll(() => gate.finished, Boolean, 'Retired source reply released');
    await pause(145);
    assert.equal(await panel.getByText(retiredLabel, {exact: true}).count(), 0);
    assert.equal(run.remote.length, before, 'Retired refresh started another request');
    assert.equal(await notice.textContent(), stableStatus);
    await focus(offer(2));
    assert.equal(await old.evaluate(el => el.isConnected), false);
    assert.equal(await oldLink.evaluate(el => el.isConnected), false);
    assert.equal(await oldLink.getAttribute('href'), null, 'Retired original still has a browser default URL');
    const clone = (await offer(2).evaluateHandle(el => el.cloneNode(true))).asElement();
    const cloneLink = (await link(A).evaluateHandle(el => el.cloneNode(true))).asElement();
    const controls = [old, clone, oldLink, cloneLink];
    await offer(2).evaluate((live, stale) => {
      for (const button of stale) { button.disabled = false; button.removeAttribute('aria-disabled'); }
      live.parentElement.append(...stale);
    }, [old, clone]);
    await link(A).evaluate((live, stale) => {
      // Restore the revoked href only for this negative. The marked original
      // and clone can now receive a genuinely trusted default-capable Enter.
      stale[0].setAttribute('href', live.getAttribute('href'));
      live.parentElement.append(...stale);
    }, [oldLink, cloneLink]);
    try {
      for (const control of controls) { await control.press('Enter'); await focus(control); }
      await pause(145);
      assert.equal(run.remote.length, before);
      assert.equal(context.pages().length, 1, 'Retired/clone anchor opened a window');
      assert.deepEqual(await imports(), []);
      assert.equal(await notice.textContent(), stableStatus);
    } finally {
      for (const control of controls) { await control.evaluate(el => el.remove()); await control.dispose(); }
    }
    // A failing source does not erase or block B's usable result; the
    // per-source notice must survive publication of the complete result set.
    const sourceError = holdRequest(run, A, 'Synthetic unavailable catalogue', 503);
    sourceError.release.resolve();
    const started = run.remote.length;
    await button('Refresh lists').press('Enter');
    const bOnly = root.getByRole('button', exact('Download 1: ' + twin));
    await bOnly.waitFor();
    assert.equal(await bOnly.getAttribute('aria-description'), B + ' · ' + good);
    assert.equal(await results.count(), 1);
    assert.ok(await root.locator('.catalogue-errors').getByText(A + ': Catalogue unavailable (503)', {exact: true}).isVisible());
    assert.deepEqual(run.remote.slice(started), [A, B]);
    await refresh();
  }

  let at = run.remote.length;
  await offer(0).press('Enter');
  const failed = await importReply(badName, wrongHash, 1, 'Dictionary checksum mismatch');
  assert.equal(failed.value, undefined);
  await poll(() => notice.textContent(), value => value === 'Dictionary checksum mismatch', 'Real checksum error surfaced');
  assert.deepEqual(run.remote.slice(at), [bad]);
  assert.deepEqual((await saved()).dictionaries, []);
  at = run.remote.length;
  await offer(1).press('Enter');
  await poll(() => notice.textContent(), value => value === 'Size mismatch', 'Length mismatch surfaced');
  assert.deepEqual(run.remote.slice(at), [wrongSize]);
  assert.equal((await imports()).length, 1);
  assert.deepEqual((await saved()).dictionaries, []);

  {
    const gatedAsset = holdRequest(run, good);
    await offer(2).press('Enter');
    await poll(() => gatedAsset.arrived, Boolean, 'Retiring download reached the held asset');
    if(!native)await rejectRepeatedOffers();
    const search = await waitSearch('retired-catalogue-before-import');
    gatedAsset.release.resolve();
    await poll(() => gatedAsset.finished, Boolean, 'Retired asset response released');
    await pause(145);
    assert.equal((await imports()).length, 1, 'Retired asset reached the worker before acceptance');
    assert.equal(await root.count(), 0);
    assert.equal(await page.locator('#status').textContent(), search.status);
    await focus(search.input);
    assert.equal(await search.input.inputValue(), search.queryText);
    assert.ok(await search.owner.evaluate(el => el.isConnected && el === document.activeElement));
    await search.owner.dispose();
    await enterDictionaries();
    await refresh();
    await page.evaluate(name => { window.catalogueTap.arm = name; }, goodName);
  }

  at = run.remote.length;
  await offer(2).press('Enter');
  const accepted = await importReply(goodName, digest, 2);
  assert.match(accepted.value, uuid);
  assert.deepEqual(run.remote.slice(at), [good], 'Correct same-label choice downloaded a different URL');
  const expected = {id: accepted.value, name: goodName, fileName: goodName, bytes: fixture.length, count: 2, digest};
  assert.deepEqual((await poll(saved, data => data.dictionaries.length === 1, 'Accepted import is durable')).dictionaries, [expected]);
  {
    const held = await page.evaluate(() => window.catalogueTap.held?.ready);
    assert.equal(held?.value, accepted.value, 'The real success reply must still be held');
    if(!native)await rejectRepeatedOffers();
    const search = await waitSearch('retired-catalogue-after-import');
    const prior = (await replies()).filter(item => item.type === 'list').length;
    await page.evaluate(() => window.catalogueTap.finish());
    await poll(replies, items => items.filter(item => item.type === 'list').length > prior, 'Accepted import refreshed the library');
    assert.equal(await root.count(), 0);
    assert.equal(await page.locator('#status').textContent(), search.status);
    await focus(search.input);
    assert.equal(await search.input.inputValue(), search.queryText);
    assert.ok(await search.owner.evaluate(el => el.isConnected && el === document.activeElement));
    await search.owner.dispose();
    await enterDictionaries();
    if (native) {
      const installedName = panel.locator('.dictionary-file-name').filter({hasText: goodName});
      await installedName.waitFor();
      assert.equal(await installedName.textContent(), goodName);
    } else await panel.getByText(/supplemental · 2 words.*en\.wiktionary\.org/).waitFor();
  }
  await sourceState([A, B]);

  await sourceRemove(A).press('Enter');
  await sourceState([B]);
  if (native) await focus(sourceRemove(B));
  await sourceRemove(B).press('Enter');
  await sourceState([]);
  if (native) await focus(url);
  assert.deepEqual((await saved()).dictionaries, [expected]);
  assert.equal(run.local.filter(path => path === 'import-worker.js').length, 1);
  assert.deepEqual(run.local.filter(path => /native-article\/|\.wasm$/.test(path)), native ? [glue, wasm] : []);
  if(!native)await checkSavedSourceRecovery(expected);
}

let browser;
try {
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  const origin = 'http://127.0.0.1:' + server.address().port;
  const executablePath = process.env.CHROMIUM || (existsSync('/usr/bin/chromium') ? '/usr/bin/chromium' : undefined);
  browser = await chromium.launch({executablePath, headless: true, args: ['--no-sandbox']});
  for (const mode of ['stock', 'native']) {
    const run = current = {mode, local: [], remote: [], errors: [], gates: []};
    const context = await browser.newContext({viewport: {width: 760, height: 800},
      locale: 'en-US', colorScheme: 'light', reducedMotion: 'reduce', serviceWorkers: 'block'});
    try {
      await context.route('**/*', route => serveRoute(route, origin, run));
      await context.addInitScript(observeWorker);
      const page = await context.newPage();
      page.setDefaultTimeout(6500);
      page.on('pageerror', error => run.errors.push(error.stack ?? error.message));
      await exercise(page, context, await context.newCDPSession(page), origin, run);
      assert.deepEqual(run.errors, []);
      console.log(mode + ' packaged Catalogue: local-only synthetic lists and real worker checksum/import persistence passed');
    } finally {
      for (const gate of run.gates) gate.release.resolve();
      await context.close();
    }
  }
} finally {
  await browser?.close();
  server.close();
}
