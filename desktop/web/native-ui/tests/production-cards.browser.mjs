import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {existsSync} from 'node:fs';
import {mkdir, readFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {isAbsolute, join, resolve} from 'node:path';
import {setTimeout as pause} from 'node:timers/promises';
import {chromium} from 'playwright';
import {admitPackages} from './package-inputs.mjs';

// Run the existing packages unchanged, under a real same-origin URL, in one browser.
const packages = Object.fromEntries(['stock', 'native'].map(mode => {
  const env = 'WIKIDICT_CARDS_' + mode.toUpperCase();
  assert.ok(process.env[env], 'Set ' + env + ' to the already-built Web directory');
  return [mode, resolve(process.env[env])];
}));
const report = process.env.WIKIDICT_CARDS_REPORT;
const glue = 'native-article/wikidict_web_native_ui.js', wasm = 'native-article/wikidict_web_native_ui_bg.wasm';
const mime = new Map(Object.entries({
  'index.html': 'text/html', 'app.js': 'text/javascript', 'import-worker.js': 'text/javascript',
  'style.css': 'text/css', 'reader.ttf': 'font/ttf', 'assets/phonos/volumeUp.svg': 'image/svg+xml',
  [glue]: 'text/javascript', [wasm]: 'application/wasm',
}));
const admitted = await admitPackages(packages, mime.keys());
console.log(JSON.stringify({packageInputs: admitted.identity}));
if (report) {
  assert.ok(isAbsolute(report), 'Use a fresh absolute private screenshot report directory');
  await mkdir(report);
}
for (const name of ['import-worker.js', 'reader.ttf'])
  assert.deepEqual(await admitted.read('stock', name), await admitted.read('native', name), name);
assert.deepEqual((await admitted.read('native', wasm)).subarray(0, 8), Buffer.from([0,97,115,109,1,0,0,0]));
for (const name of [glue, wasm]) assert.ok(!existsSync(join(packages.stock, name)), 'Stock contains ' + name);
async function fixture(stem, digest, label, title, clue) {
  const member = stem + '.wikblb.xz';
  const buffer = await readFile(new URL('../../testdata/chr-redirect/' + member, import.meta.url));
  assert.equal(createHash('sha256').update(buffer).digest('hex'), digest);
  return {filename: 'chrwiktionary-20261001-' + member, buffer, label, title, clue};
}
const first = await fixture('a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf',
  '02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171', 'ᎩᎵᏏ',
  'abandon', 'ᏗᏲᎯᏍᏗ (di-yo-hi-s-di)');
// A non-Latin title with separate authored preview text; abandon is the real definition witness.
const second = await fixture('1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6',
  'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a', 'Unclassified',
  'ᎵᏚᏩᏂ', 'ᏁᏫ ᏫᏁᎬ ᎠᎴ ᎾᏍᎩ ᏂᎨᏒᎾ ᎤᎭ ᏭᏪᏙᎢ.');
const fault = 'Cards control: synthetic failure of the selected next read';

let current;
const server = createServer(async (req, res) => {
  const run = current;
  try {
    if (req.url === '/favicon.ico') { res.writeHead(204).end(); return; }
    const [, mode, path] = /^\/nested\/(stock|native)\/([^?]+)$/.exec(req.url) ?? [];
    assert.ok(req.method === 'GET' && run.mode === mode && mime.has(path), req.url);
    run.requests.push(path);
    const bytes = await admitted.read(mode, path);
    res.writeHead(200, {'Content-Type': mime.get(path), 'Cache-Control': 'no-store'}).end(bytes);
  } catch (error) { run.errors.push(String(error)); res.writeHead(404).end(); }
});

const exact = name => ({name, exact: true});
const cardName = (hit, shown) => hit.title + '. ' + (shown ? hit.clue + '. Hide meaning' : 'Reveal meaning');
const identity = hit => [hit.dictionary, hit.context, hit.raw_key, hit.title, hit.source_edition];
const hitKey = hit => JSON.stringify(identity(hit).slice(0, 3));
const bump = (scores, hit, field) => {
  const key = hitKey(hit), old = scores[key] ?? {right: 0, wrong: 0};
  return {...scores, [key]: {...old, [field]: old[field] + 1}};
};
const focused = async control => assert.ok(await control.evaluate(el => document.activeElement === el), 'Focus lost: ' + control);
async function poll(read, predicate, description) {
  let value;
  const deadline = Date.now() + 6000;
  do {
    value = await read();
    if (predicate(value)) return value;
    await pause(25);
  } while (Date.now() < deadline);
  assert.fail(description + ': ' + JSON.stringify(value));
}

function learningSnapshot() {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('wikidict-binary', 1);
    open.onupgradeneeded = () => open.transaction.abort(); // The observer cannot create storage.
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result, tx = db.transaction(['state', 'dictionaries'], 'readonly');
      const row = tx.objectStore('state').get('learning');
      const names = tx.objectStore('dictionaries').getAll();
      tx.onabort = () => { db.close(); reject(tx.error); };
      tx.oncomplete = () => { db.close(); resolve({row: row.result ?? {}, names: names.result.map(d => [d.id, d.name])}); };
    };
  });
}

// A real Worker instance executes every request. Only the next explicitly
// armed read response may be held. The failure control swaps that one response
// after the real successful result; the stale-race control returns it unchanged.
function observeWorker(fault) {
  const tap = window.cardsTap = {posts: [], armed: false, held: null};
  let release;
  tap.arm = () => {
    if (tap.armed || tap.held || release) throw Error('Nested Cards control');
    tap.armed = true;
  };
  tap.finish = fail => {
    if (!release || !tap.held?.ready) throw Error('No completed real response to release');
    release(fail);
  };
  const RealWorker = window.Worker;
  window.Worker = class extends RealWorker {
    constructor(...args) {
      super(...args);
      this.addEventListener('message', event => {
        if (!tap.held || event.data.id !== tap.held.id) return;
        event.stopImmediatePropagation();
        const data = event.data;
        tap.held.ready = true;
        tap.held.realTitle = data.value?.title;
        const timer = setTimeout(() => release(false), 9000);
        release = fail => {
          clearTimeout(timer);
          tap.held = null;
          release = undefined;
          this.dispatchEvent(new MessageEvent('message', {data: fail ? {id: data.id, error: fault} : data}));
        };
      });
    }
    postMessage(message, ...args) {
      const {id, type, args: payload} = message;
      if (['read', 'saveState', 'search', 'exact'].includes(type))
        tap.posts.push({type, ...(type === 'read' ? {hit: structuredClone(payload)} : {})});
      if (type === 'read' && tap.armed) {
        tap.armed = false;
        tap.held = {id, hit: structuredClone(payload), ready: false};
      }
      return super.postMessage(message, ...args);
    }
  };
}

async function exercise(page, origin, run) {
  const native = run.mode === 'native';
  const panel = page.locator('#panel'), entry = page.locator('#entry'), status = page.locator('#status');
  const practice = panel.locator('.practice'), root = panel.locator('[data-native-cards]');
  const heading = name => panel.getByRole('heading', {...exact(name), level: 1});
  const dock = page.getByRole('navigation', exact('Main navigation'));
  const tab = name => dock.getByRole('button', exact(name));
  const button = name => panel.getByRole('button', exact(name));
  const action = name => practice.getByRole('button', exact(name));
  const card = practice.locator('button.flashcard');
  const roleCard = (hit, shown) => practice.getByRole('button', exact(cardName(hit, shown)));
  const live = practice.locator('[aria-live="polite"], [role="status"]');
  const snapshot = () => page.evaluate(learningSnapshot);
  const committed = (label, predicate) => poll(snapshot, ({row}) => predicate(row), label);
  const scan = () => page.evaluate(() => window.cardsTap.posts);
  const saveCount = async () => (await scan()).filter(p => p.type === 'saveState').length;
  const scoresAre = (row, wanted) => JSON.stringify(Object.entries(row.scores ?? {}).sort()) ===
    JSON.stringify(Object.entries(wanted).sort());
  const scores = wanted => committed('Wrong committed scores', row => scoresAre(row, wanted));
  const arm = () => page.evaluate(() => window.cardsTap.arm());
  const finish = fail => page.evaluate(fail => window.cardsTap.finish(fail), fail);
  const held = expected => poll(() => page.evaluate(() => window.cardsTap.held), h => h?.ready, 'Real read did not reach the gate')
    .then(h => {
      assert.equal(h.realTitle, expected.title, 'The intercepted read must genuinely succeed');
      assert.deepEqual(identity(h.hit), identity(expected));
    });
  const bookmarks = () => entry.getByRole('button', exact('Bookmark'));
  const retry = () => action('Retry next card');
  async function show(route) {
    await tab(route).click();
    await heading(route === 'Search' ? 'Find a word' : route).waitFor();
  }
  async function mode(name) {
    await button(name).click();
    assert.equal(await button(name).getAttribute('aria-pressed'), 'true');
    for (const other of ['Quiz', 'Cards', 'Scramble'].filter(x => x !== name))
      assert.equal(await button(other).getAttribute('aria-pressed'), 'false');
  }
  async function article(wanted) {
    await entry.getByRole('heading', exact(wanted.title)).first().waitFor();
    await bookmarks().waitFor();
    // Rich Cherokee may be explicitly unsupported by the separate article
    // renderer; the app must still open the correct titled, credited article.
    if (native) await page.locator('#entry[data-native-article="native"], #entry[data-native-article="unsupported"]').waitFor();
    assert.equal(await entry.getByRole('link', exact('Wiktionary contributors')).getAttribute('href'),
      'https://chr.wiktionary.org/wiki/' + encodeURIComponent(wanted.title));
  }
  async function bookmark(wanted) {
    await show('Search');
    await page.getByRole('searchbox', exact('Find a word')).fill(wanted.title);
    await button('Open ' + wanted.title).click();
    await article(wanted);
    await bookmarks().press('Enter');
    const {row, names} = await committed('Real bookmark not persisted', row => row.saved?.some(x => x.title === wanted.title));
    const hit = row.saved.find(x => x.title === wanted.title);
    assert.deepEqual([hit.context, hit.raw_key, hit.source_edition, new Map(names).get(hit.dictionary)],
      [hit.dictionary, wanted.title, 'chrwiktionary', wanted.filename]);
    return {...hit, clue: wanted.clue};
  }
  async function install(wanted) {
    await show('Settings');
    await button('Dictionaries').click();
    await heading('Dictionaries').waitFor();
    await page.locator('#file').setInputFiles({name: wanted.filename, mimeType: 'application/octet-stream', buffer: wanted.buffer});
    await panel.getByText(new RegExp(wanted.label + ' · .* words')).waitFor();
  }
  async function checkCard(hit, shown) {
    await roleCard(hit, shown).waitFor();
    assert.equal(await card.count(), 1);
    assert.equal(await card.getAttribute('aria-expanded'), String(shown));
    assert.equal(await root.count(), Number(native));
    assert.ok((await practice.ariaSnapshot()).includes(cardName(hit, shown)), 'Card absent in Chromium AX');
    for (const name of ['Again', 'Got it', 'Read'])
      assert.equal(await action(name).count(), Number(shown), 'Unexpected action exposure: ' + name);
    if (native) {
      const exposed = (await live.allTextContents()).filter(text => text.includes(hit.clue));
      assert.equal(exposed.length, Number(shown), 'Native polite clue must appear only when revealed');
      if (shown) {
        const announcement = live.filter({hasText: hit.clue});
        assert.equal(await announcement.getAttribute('aria-live'), 'polite');
        assert.ok(!(await announcement.evaluate(el => el.closest('[hidden],[aria-hidden="true"],[inert]'))),
          'Polite clue is hidden from assistive technology');
      }
    }
  }
  async function reveal(hit) {
    await card.press('Enter');
    await checkCard(hit, true);
  }
  async function exactRead(hit) {
    const start = (await scan()).length;
    await action('Read').press('Enter');
    await article(hit);
    const calls = (await scan()).slice(start).filter(p => p.type !== 'saveState');
    assert.equal(calls.length, 1, 'Read must dispatch the bound hit, not search again');
    assert.equal(calls[0].type, 'read');
    assert.deepEqual(identity(calls[0].hit), identity(hit));
  }

  await page.goto(origin + '/nested/' + run.mode + '/index.html');
  await heading('Dictionaries').waitFor();
  await show('Settings');
  if (native) await panel.getByRole('radiogroup', exact('Practice pool')).getByRole('radio', exact('saved')).click();
  else await button('saved').click();
  await committed('Practice pool not persisted', row => row.settings?.randomPool === 'saved');
  await show('Learn');
  await practice.getByText('Add a dictionary or open some words first.', {exact: true}).waitFor();
  assert.equal(await card.count(), 0);
  await install(first);
  const one = await bookmark(first);
  await show('Learn');
  await checkCard(one, false);
  assert.ok(await button('Cards').getAttribute('aria-pressed') === 'true');
  assert.ok(!await card.evaluate(el => el === document.activeElement), 'Initial Cards must not force focus');
  assert.ok(!(await practice.ariaSnapshot()).includes(one.clue), 'Hidden non-Latin definition leaked to AX');
  await button('Scramble').focus();
  await page.keyboard.press('Tab');
  await focused(card);
  const retained = await card.elementHandle();
  await page.keyboard.press('Enter');
  await checkCard(one, true);
  await focused(card);
  assert.ok(await retained.evaluate(el => el === document.querySelector('.flashcard')));
  await page.keyboard.press('Tab');
  await focused(action('Again'));
  await page.keyboard.press('Shift+Tab');
  await focused(card);
  await page.keyboard.press('Space');
  await checkCard(one, false);
  await page.keyboard.press('Space');
  await checkCard(one, true);
  await page.evaluate(() => document.fonts.ready.then(() => undefined));
  const boxes = await Promise.all([card, ...['Again', 'Got it', 'Read'].map(action)].map(control => control.boundingBox()));
  const {width, height} = page.viewportSize();
  for (const box of boxes) assert.ok(box && box.width > 0 && box.height > 0 && box.x >= -1 &&
    box.y >= -1 && box.x + box.width <= width + 1 && box.y + box.height < height - 50, JSON.stringify(box));
  for (const box of boxes.slice(1)) assert.ok(box.y >= boxes[0].y + boxes[0].height - 1, 'Actions overlap the card');
  assert.equal(await page.locator('html').getAttribute('data-theme'), 'light');
  if (report) await page.screenshot({path: join(report, run.mode + '-revealed.png'), animations: 'disabled'});

  await exactRead(one);
  await retained.dispose();
  await show('Learn');
  await checkCard(one, false);
  let baseline = {};
  if (native) {
    await reveal(one);
    // Same Learn root, same singleton hit, different retained card occurrence.
    const sameRoot = await root.elementHandle(), oldCard = await card.elementHandle();
    const retired = await Promise.all(['Again', 'Got it', 'Read'].map(name => action(name).elementHandle()));
    const beforeSingleton = await saveCount();
    await action('Got it').press('Enter');
    await checkCard(one, false);
    await focused(card);
    assert.equal(await oldCard.evaluate(el => el.isConnected), false);
    assert.ok(await sameRoot.evaluate(el => el === document.querySelector('[data-native-cards]')));
    await oldCard.dispose();
    await sameRoot.dispose();
    baseline = bump(baseline, one, 'right');
    await scores(baseline);
    assert.equal(await saveCount(), beforeSingleton + 1);
    await reveal(one);
    const before = (await scan()).length;
    const clone = (await retired[0].evaluateHandle(el => el.cloneNode(true))).asElement();
    const stale = [...retired, clone];
    await practice.locator('.segments').evaluate((host, old) => {
      // The previous Read may have disabled some buttons. Make the negative
      // control interactive so HTML disabled and !event.isTrusted cannot pass it.
      for (const button of old) { button.disabled = false; button.removeAttribute('aria-disabled'); }
      host.append(...old);
    }, stale);
    try {
      for (const handle of stale) {
        await handle.press('Enter');
        assert.ok(await handle.evaluate(el => el === document.activeElement), 'Stale control moved focus');
      }
      await pause(145); // Beyond the app's save debounce.
      assert.equal((await scan()).length, before, 'Retired/clone action sent a request in the same-hit remount');
    } finally {
      await Promise.all(stale.map(async handle => {
        await handle.evaluate(el => el.remove());
        await handle.dispose();
      }));
    }
    await checkCard(one, true);
    await scores(baseline);
    await exactRead(one); // The actual successor Read stays live.
  }

  await install(second);
  const two = await bookmark(second);
  await show('Learn');
  await mode('Quiz');
  await practice.getByText('0 correct · 0 of 10', {exact: true}).waitFor();
  assert.equal(await root.count(), 0);
  await mode('Scramble');
  await practice.getByRole('textbox', exact('Your answer')).waitFor();
  assert.equal(await root.count(), 0);
  await mode('Cards');
  await card.waitFor();
  const a = await card.getAttribute('aria-label') === cardName(one, false) ? one : two;
  const b = a === one ? two : one;
  await checkCard(a, false);
  await reveal(a);
  const beforeRating = await saveCount();
  await arm();
  await action('Got it').press('Enter');
  await held(b);
  for (const control of [card, action('Again'), action('Got it')]) assert.ok(await control.isDisabled());
  assert.ok(await action('Read').isEnabled(), 'Read must stay available during advance');
  assert.equal(await retry().count(), 0);
  const rated = bump(baseline, a, 'right');
  await scores(rated); // The rating is committed while the worker response is held.
  assert.equal(await saveCount(), beforeRating + 1);
  await finish(true);
  await retry().waitFor();
  await focused(retry());
  assert.equal(await status.textContent(), fault);
  assert.ok(await card.isEnabled() && await action('Again').isDisabled() && await action('Got it').isDisabled());
  const startRetry = (await scan()).length;
  await retry().press('Enter');
  await checkCard(b, false);
  await focused(card);
  assert.equal(await status.textContent(), '');
  const retried = (await scan()).slice(startRetry);
  assert.deepEqual(retried.map(p => p.type), ['read']);
  assert.deepEqual(identity(retried[0].hit), identity(b));
  await scores(rated);

  // Independently delay only the real next response; Read must open the
  // currently bound card, not the queued next hit or a title reconstruction.
  await reveal(b);
  await arm();
  await action('Again').press('Enter');
  await held(a);
  const both = bump(rated, b, 'wrong');
  await scores(both);
  await exactRead(b);
  await entry.focus();
  const afterRead = (await scan()).length;
  await finish(false);
  await pause(145);
  assert.equal((await scan()).length, afterRead, 'An abandoned result wrote or issued another request');
  await focused(entry);
  assert.equal(await status.textContent(), '');
  assert.equal(await card.count() + await root.count(), 0, 'An abandoned result resurrected Cards');
  await scores(both);

  for (const path of ['app.js', 'import-worker.js', 'reader.ttf']) assert.ok(run.requests.includes(path), path);
  assert.deepEqual(run.requests.filter(path => /native-article\/|\.wasm$/.test(path)), native ? [glue, wasm] : []);
  run.requests.length = 0;
  await page.reload();
  await heading('Find a word').waitFor(); // Startup must first load the real persisted library and settings.
  await show('Learn');
  await card.waitFor();
  await scores(both);
  assert.deepEqual(run.requests.filter(path => /native-article\/|\.wasm$/.test(path)), native ? [glue, wasm] : []);
}

let browser;
try {
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  const origin = 'http://127.0.0.1:' + server.address().port;
  const executablePath = process.env.CHROMIUM || (existsSync('/usr/bin/chromium') ? '/usr/bin/chromium' : undefined);
  browser = await chromium.launch({executablePath, headless: true, args: ['--no-sandbox']});
  for (const mode of ['stock', 'native']) {
    const run = current = {mode, requests: [], errors: []};
    const context = await browser.newContext({viewport: {width: 610, height: 760}, deviceScaleFactor: 1,
      colorScheme: 'light', locale: 'en-US', reducedMotion: 'reduce', serviceWorkers: 'block'});
    try {
      await context.route('**/*', route => {
        if (new URL(route.request().url()).origin === origin) return route.continue();
        run.errors.push('Unexpected outside request: ' + route.request().url());
        return route.abort();
      });
      await context.addInitScript(observeWorker, fault);
      const page = await context.newPage();
      page.setDefaultTimeout(6500);
      page.on('pageerror', e => run.errors.push(e.stack ?? e.message));
      await exercise(page, origin, run);
      assert.deepEqual(run.errors, []);
      console.log(mode + ' packaged Cards: real Cherokee reveal/Read, once-only rating/Retry, stale response and durable reload passed');
    } finally { await context.close(); }
  }
} finally {
  await browser?.close();
  server.close();
}
