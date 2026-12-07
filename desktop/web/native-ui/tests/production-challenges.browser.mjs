import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {existsSync} from 'node:fs';
import {readFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {join, resolve} from 'node:path';
import {setTimeout as pause} from 'node:timers/promises';
import {chromium} from 'playwright';
import {admitPackages} from './package-inputs.mjs';

// Real packages and one browser. Each mode starts in its own disposable context.
const packages = Object.fromEntries(['stock', 'native'].map(mode => {
  const env = 'WIKIDICT_CHALLENGES_' + mode.toUpperCase();
  assert.ok(process.env[env], 'Set ' + env + ' to the already-built Web directory');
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
async function fixture(path, digest) {
  const buffer = await readFile(new URL(path, import.meta.url));
  assert.equal(createHash('sha256').update(buffer).digest('hex'), digest);
  return buffer;
}
const supplemental = await fixture('../../../tests/fixtures/supplemental.wikblb',
  '65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c');
const odiaBytes = await fixture('../../testdata/or-audio/3667.wikblb',
  'fa5327f158ffb72ba90b48b8233f693600c6351ed571726d6d425fc68b450057');
const title = 'Annexe:école';
const odia = {edition: 'or', title: "'କ' 'ବ' 'ଚ' କରି ପଢ଼ିବା", buffer: odiaBytes,
  member: 'orwiktionary-20261001-1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6.wikblb'};
const odiaReverse = "ବାଢ଼ିପ ରିକ 'ଚ' 'ବ' 'କ'";
// Synthetic edition filenames, unchanged checked-in bytes. A title-only
// key or dispatch cannot distinguish these two genuinely installed hits.
const twin = edition => ({edition, title, buffer: supplemental, member: edition + 'wiktionary-20250101-supplemental.wikblb'});
const en = twin('en'), fr = twin('fr');
const domain = edition => edition + '.wiktionary.org';
const detailFor = hit => 'supplemental · ' + domain(hit.source_edition.slice(0, -10));
const exact = name => ({name, exact: true});
const identity = hit => [hit.dictionary, hit.context, hit.raw_key];
const key = hit => JSON.stringify(identity(hit));
const focus = async locator => assert.ok(await locator.evaluate(el => el === document.activeElement), 'Focus lost: ' + locator);
const scoresToPairs = scores => Object.entries(scores ?? {}).sort(([a], [b]) => a.localeCompare(b));
const increment = (scores, hit, ok) => {
  const id = key(hit), before = scores[id] ?? {right: 0, wrong: 0}, field = ok ? 'right' : 'wrong';
  scores[id] = {...before, [field]: before[field] + 1};
};

let current;
const server = createServer(async (req, res) => {
  const run = current;
  try {
    if (req.url === '/favicon.ico') { res.writeHead(204).end(); return; }
    const [, mode, path] = /^\/nested\/(stock|native)\/([^?]+)$/.exec(req.url) ?? [];
    assert.ok(req.method === 'GET' && run.mode === mode && assets.has(path), req.url);
    run.requests.push(path);
    const bytes = await admitted.read(mode, path);
    res.writeHead(200, {'Content-Type': assets.get(path), 'Cache-Control': 'no-store'}).end(bytes);
  } catch (error) { run.errors.push(String(error)); res.destroy(); }
});

async function poll(read, match, label) {
  let last;
  const deadline = Date.now() + 6500;
  do {
    last = await read();
    if (match(last)) return last;
    await pause(25);
  } while (Date.now() < deadline);
  assert.fail(label + ': ' + JSON.stringify(last));
}
function learningSnapshot() {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('wikidict-binary', 1);
    open.onupgradeneeded = () => open.transaction.abort();
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result, tx = db.transaction(['state', 'dictionaries'], 'readonly');
      const state = tx.objectStore('state').get('learning'), names = tx.objectStore('dictionaries').getAll();
      tx.onabort = () => { db.close(); reject(tx.error); };
      tx.oncomplete = () => { db.close(); resolve({row: state.result ?? {}, names: names.result.map(d => [d.id, d.name])}); };
    };
  });
}
function observeWorker() {
  // Only observe immutable fields; forward every original call and reply.
  const post = Worker.prototype.postMessage;
  window.challengeCalls = [];
  Worker.prototype.postMessage = function(message, ...args) {
    if (message.type === 'read') {
      const {dictionary, context, raw_key, title, source_edition} = message.args;
      window.challengeCalls.push({type: 'read', hit: {dictionary, context, raw_key, title, source_edition}});
    } else if (message.type === 'saveState') window.challengeCalls.push({type: 'saveState'});
    return Reflect.apply(post, this, [message, ...args]);
  };
}
function description(el) {
  return el.getAttribute('aria-description') ?? (el.getAttribute('aria-describedby') ?? '')
    .split(/\s+/).map(id => el.ownerDocument.getElementById(id)?.textContent ?? '').join(' ');
}

async function exercise(page, cdp, origin, run) {
  const native = run.mode === 'native';
  const panel = page.locator('#panel'), practice = panel.locator('.practice');
  const root = panel.locator('[data-native-challenges]');
  const feedback = practice.locator('.challenge-feedback');
  const options = practice.getByRole('group', exact('Answer choices'));
  const next = practice.getByRole('button', exact('Next'));
  const another = practice.getByRole('button', exact('Another round'));
  const editor = practice.getByRole('textbox', exact('Your answer'));
  const check = practice.getByRole('button', exact('Check'));
  const dock = page.getByRole('navigation', exact('Main navigation'));
  const button = name => panel.getByRole('button', exact(name));
  const heading = name => panel.getByRole('heading', {...exact(name), level: 1});
  const seen = () => page.evaluate(() => window.challengeCalls);
  const latestRead = async () => (await seen()).findLast(item => item.type === 'read')?.hit;
  const saves = async () => (await seen()).filter(item => item.type === 'saveState').length;
  const committed = (label, pred) => poll(() => page.evaluate(learningSnapshot), ({row}) => pred(row), label);
  const wanted = {};
  const scores = () => committed('Wrong committed scores', row =>
    JSON.stringify(scoresToPairs(row.scores)) === JSON.stringify(scoresToPairs(wanted)));
  const optionList = () => (native ? options : practice).getByRole('button', exact(title));

  async function show(route) {
    await dock.getByRole('button', exact(route)).click();
    await heading(route === 'Search' ? 'Find a word' : route).waitFor();
  }
  async function mode(name) {
    await button(name).press('Enter');
    if (native) await panel.locator('[data-native-challenges="' + name.toLowerCase() + '"]').waitFor();
    assert.equal(await root.count(), Number(native));
    for (const item of ['Quiz', 'Cards', 'Scramble'])
      assert.equal(await button(item).getAttribute('aria-pressed'), String(item === name));
  }
  async function settings(pool, quizMinimum = false, clear = false) {
    await show('Settings');
    if (quizMinimum) await panel.getByRole('slider', exact('Questions per round')).press('Home');
    const choice = native ? panel.getByRole('radiogroup', exact('Practice pool')).getByRole('radio', exact(pool)) : button(pool);
    await choice.click();
    await committed('Learning settings not persisted', row => row.settings?.randomPool === pool &&
      (!quizMinimum || row.settings.quizLength === 3));
    if (clear) {
      await button('Clear history').click();
      await committed('History not cleared', row => row.history?.length === 0);
    }
  }
  async function install(spec) {
    await show('Settings');
    await button('Dictionaries').click();
    await heading('Dictionaries').waitFor();
    await page.locator('#file').setInputFiles({name: spec.member, mimeType: 'application/octet-stream', buffer: spec.buffer});
    await panel.getByText(new RegExp('· ' + domain(spec.edition).replaceAll('.', '\\.'))).waitFor();
  }
  async function open(spec, bookmark = false) {
    await show('Search');
    await page.getByRole('searchbox', exact('Find a word')).fill(spec.title);
    await button('Open ' + spec.title).filter({hasText: domain(spec.edition)}).click();
    const mark = page.locator('#entry').getByRole('button', exact('Bookmark'));
    await mark.waitFor();
    if (bookmark) await mark.press('Enter');
    const list = bookmark ? 'saved' : 'history';
    const owns = hit => hit?.title === spec.title && hit.source_edition === spec.edition + 'wiktionary';
    const {row, names} = await committed('App did not persist ' + spec.member,
      row => row[list]?.some(owns));
    const hit = row[list].find(owns);
    assert.deepEqual([new Map(names).get(hit.dictionary), hit.context, hit.raw_key],
      [spec.member, hit.dictionary, spec.title]);
    return hit;
  }
  async function question(done, correct) {
    await practice.getByText(correct + ' correct · ' + done + ' of 3', {exact: true}).waitFor();
    assert.equal(await optionList().count(), 2);
    if (native) {
      assert.equal(await feedback.textContent(), '');
      assert.equal(await feedback.getAttribute('role'), 'status');
      assert.equal(await feedback.getAttribute('aria-live'), 'polite');
    }
    return await latestRead();
  }
  async function namedOption(edition) {
    for (const option of await optionList().all()) {
      if ((await option.evaluate(description)).includes(domain(edition))) return option;
    }
    assert.fail('No accessible option from ' + edition);
  }
  async function checkSources(hit) {
    const provenance = practice.locator('.challenge-question-detail');
    assert.ok(await provenance.isVisible());
    assert.equal(await provenance.innerText(), detailFor(hit));
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    assert.deepEqual(nodes.filter(node => !node.ignored && node.role?.value === 'button' && node.name?.value === title)
      .map(node => node.description?.value).sort(), ['supplemental · en.wiktionary.org', 'supplemental · fr.wiktionary.org']);
    assert.deepEqual((await (native ? options : practice).locator('.challenge-option-detail').allTextContents()).sort(),
      ['supplemental · en.wiktionary.org', 'supplemental · fr.wiktionary.org']);
  }
  async function staleOptions(old) {
    assert.equal(await old.evaluate(el => el.isConnected), false, 'Previous answer already belongs to successor');
    const before = (await seen()).length;
    const clone = (await old.evaluateHandle(el => el.cloneNode(true))).asElement();
    const stale = [old, clone];
    await options.evaluate((group, controls) => {
      // Both controls receive trusted events in the live answer group, not
      // merely discarded synthetic events on hidden or detached DOM.
      for (const el of controls) { el.disabled = false; el.removeAttribute('aria-disabled'); }
      group.append(...controls);
    }, stale);
    try {
      for (const el of stale) {
        await el.press('Enter');
        assert.ok(await el.evaluate(node => node === document.activeElement), 'Stale choice transferred focus');
      }
      await pause(145);
      assert.equal((await seen()).length, before, 'Retired option read or scored its successor');
      assert.equal(await feedback.textContent(), '');
      await scores();
    } finally {
      for (const el of stale) { await el.evaluate(node => node.remove()); await el.dispose(); }
    }
  }

  await page.goto(origin + '/nested/' + run.mode + '/index.html');
  await heading('Dictionaries').waitFor();
  await settings('saved', true);
  await install(en);
  await install(fr);
  const twinHits = [await open(en, true), await open(fr, true)];
  assert.notEqual(key(twinHits[0]), key(twinHits[1]));
  await show('Learn');
  await mode('Quiz');
  const quizRoot = native ? await root.elementHandle() : null;

  let correct = 0, retired, previous;
  for (let turn = 0; turn < 3; turn++) {
    const hit = await question(turn, correct);
    assert.ok(twinHits.some(saved => key(saved) === key(hit)), 'Quiz read a hit outside the real saved pool');
    if (previous) assert.notEqual(key(hit), previous, 'Avoid repeating the last exact hit');
    previous = key(hit);
    await checkSources(hit);
    if (native) {
      if (retired) {
        assert.ok(await quizRoot.evaluate(el => el === document.querySelector('[data-native-challenges="quiz"]')));
        await staleOptions(retired);
        retired = undefined;
      }
      if (turn === 0) assert.ok(!await optionList().first().evaluate(el => el === document.activeElement), 'Initial Quiz forced focus');
    }
    const chosenEdition = turn === 0 ? (hit.source_edition === 'enwiktionary' ? 'fr' : 'en') : hit.source_edition.slice(0, -10);
    const choice = await namedOption(chosenEdition);
    if (native && turn === 0) retired = await choice.elementHandle();
    const before = await saves();
    await choice.press(turn === 0 ? 'Space' : 'Enter');
    await next.waitFor();
    const expectedFeedback = turn === 0 ? 'Answer: ' + title + ' (' + detailFor(hit) + ')' : 'Correct.';
    const text = native ? await feedback.textContent() :
      await practice.getByText(expectedFeedback, {exact: true}).textContent();
    const ok = text === 'Correct.';
    assert.equal(text, expectedFeedback);
    assert.equal(ok, turn !== 0, 'Same-title other edition must be a wrong answer');
    if (native) {
      assert.ok(await optionList().first().isDisabled() && await optionList().last().isDisabled());
      await focus(next);
    } else await choice.press('Enter'); // A second stock activation of this answered question is ignored.
    increment(wanted, hit, ok);
    await scores();
    assert.equal(await saves(), before + 1, 'One quiz attempt must commit only once');
    correct += Number(ok);
    await next.press('Enter');
    if (turn < 2) {
      await question(turn + 1, correct);
      if (native) await focus(optionList().first());
    }
  }
  await practice.getByRole('heading', exact(correct + ' / 3')).waitFor();
  if (native) await focus(another);
  await another.press('Space');
  await question(0, 0);
  if (native) await focus(optionList().first());
  await quizRoot?.dispose();
  await scores();

  // Singleton history makes the Unicode oracles deterministic without
  // replacing Math.random, the app, worker, dictionary records, or persistence.
  await settings('history', false, true);
  const normalizedHit = await open(en);
  await show('Learn');
  if (native) {
    await optionList().first().waitFor();
    assert.equal(await optionList().count(), 1);
    assert.equal(await practice.locator('.challenge-question-detail').count(), 0, 'A unique answer needs no provenance hint');
  }
  await mode('Scramble');
  const scrambled = practice.getByRole('heading', exact('elocé:exennA'));
  await scrambled.waitFor();
  assert.deepEqual(identity(await latestRead()), identity(normalizedHit));
  async function submit(hit, answer, ok) {
    await editor.waitFor();
    assert.ok(await editor.evaluate(el => el instanceof HTMLInputElement && el.type === 'text'));
    assert.equal(await editor.inputValue(), '');
    const before = await saves();
    await editor.fill(answer);
    await editor.press('Enter'); // Enter in the editor is not Check.
    assert.equal(await next.count(), 0, 'Typing submitted the answer');
    await page.keyboard.press('Tab');
    await focus(check);
    await page.keyboard.press('Enter');
    await next.waitFor();
    const message = ok ? 'Correct.' : 'Answer: ' + hit.title;
    if (native) {
      assert.equal(await feedback.textContent(), message);
      assert.ok(await editor.isDisabled() && await check.isDisabled());
      await focus(next);
    } else await practice.getByText(message, {exact: true}).waitFor();
    increment(wanted, hit, ok);
    await scores();
    assert.equal(await saves(), before + 1);
  }
  await submit(normalizedHit, ' ＡNNEXE:E\u0301COLE ', false); // Compatibility-only variant must fail.
  await next.press('Enter');
  await next.waitFor({state: 'hidden'});
  await editor.waitFor();
  if (native) await focus(editor);
  await submit(normalizedHit, '  ANNEXE:E\u0301COLE  ', true); // Trim, canonical equivalence and case.
  await install(odia);
  await settings('history', false, true);
  const odiaHit = await open(odia);
  await show('Learn');
  if (native) await panel.locator('[data-native-challenges="scramble"]').waitFor();
  assert.notEqual(odiaReverse, [...odia.title].reverse().join(''), 'Fixture must discriminate code-point reversal');
  await practice.getByRole('heading', exact(odiaReverse)).waitFor();
  assert.deepEqual(identity(await latestRead()), identity(odiaHit));
  await submit(odiaHit, odia.title, true);

  // Synthetic browser-capability negative, not a worker/data replacement.
  await show('Settings');
  await page.evaluate(() => { Intl.Segmenter = undefined; });
  const beforeUnavailable = await saves();
  await show('Learn');
  await practice.getByText('Scramble is unavailable in this browser. Choose Quiz or Cards.', {exact: true}).waitFor();
  assert.equal(await editor.count() + await check.count() + await next.count(), 0);
  assert.equal(await saves(), beforeUnavailable);
  await scores();

  assert.equal(run.requests.filter(path => path === 'import-worker.js').length, 1);
  assert.deepEqual(run.requests.filter(path => /native-article\/|\.wasm$/.test(path)), native ? [glue, wasm] : []);
  run.requests.length = 0;
  await page.reload();
  await heading('Find a word').waitFor();
  await scores();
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
    const context = await browser.newContext({viewport: {width: 760, height: 790},
      locale: 'en-US', colorScheme: 'light', reducedMotion: 'reduce', serviceWorkers: 'block'});
    try {
      await context.route('**/*', route => {
        if (new URL(route.request().url()).origin === origin) return route.continue();
        run.errors.push('Unexpected external request: ' + route.request().url());
        return route.abort();
      });
      await context.addInitScript(observeWorker);
      const page = await context.newPage();
      page.setDefaultTimeout(6500);
      page.on('pageerror', error => run.errors.push(error.stack ?? error.message));
      await exercise(page, await context.newCDPSession(page), origin, run);
      assert.deepEqual(run.errors, []);
      console.log(mode + ' packaged Quiz/Scramble: exact progress, graphemes, scoring and persisted reload passed');
    } finally { await context.close(); }
  }
} finally {
  await browser?.close();
  server.close();
}
