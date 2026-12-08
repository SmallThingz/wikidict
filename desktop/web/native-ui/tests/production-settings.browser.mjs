import assert from 'node:assert/strict';
import {existsSync} from 'node:fs';
import {readFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {join, resolve} from 'node:path';
import {setTimeout as pause} from 'node:timers/promises';
import {chromium} from 'playwright';
import {admitPackages} from './package-inputs.mjs';
import {searchComposition} from './search-composition.browser-case.mjs';
import {dockAppearance} from './dock-appearance.browser-case.mjs';

// Exercise already-built packages, without substituting app, bindings, or worker.
const packages = Object.fromEntries(['stock', 'native'].map(mode => {
  const env = 'WIKIDICT_SETTINGS_' + mode.toUpperCase();
  assert.ok(process.env[env], 'Set ' + env + ' to the built web directory');
  return [mode, resolve(process.env[env])];
}));
const fixture = new URL('../../../tests/fixtures/supplemental.wikblb', import.meta.url);
const word = 'Annexe:école', other = 'Appendix:école';
const glue = 'native-article/wikidict_web_native_ui.js', wasm = 'native-article/wikidict_web_native_ui_bg.wasm';
const assets = new Map(Object.entries({
  'index.html': 'text/html', 'app.js': 'text/javascript', 'import-worker.js': 'text/javascript',
  'style.css': 'text/css', 'reader.ttf': 'font/ttf', 'assets/phonos/volumeUp.svg': 'image/svg+xml',
  [glue]: 'text/javascript', [wasm]: 'application/wasm',
}));
const admitted = await admitPackages(packages, assets.keys());
console.log(JSON.stringify({packageInputs: admitted.identity}));
assert.deepEqual(await admitted.read('stock', 'import-worker.js'),
  await admitted.read('native', 'import-worker.js'), 'Both packages must use the same real worker');
assert.deepEqual((await admitted.read('native', wasm)).subarray(0, 8),
  Buffer.from([0, 97, 115, 109, 1, 0, 0, 0]), 'Native package must contain real WebAssembly');
for (const asset of [glue, wasm]) assert.ok(!existsSync(join(packages.stock, asset)), 'Stock carries ' + asset);

let run;
const server = createServer(async (req, res) => {
  const current = run;
  try {
    if (req.url === '/favicon.ico') { res.writeHead(204).end(); return; }
    const [, mode, asset] = /^\/nested\/(stock|native)\/([^?]+)$/.exec(req.url) ?? [];
    assert.ok(req.method === 'GET' && current.mode === mode && assets.has(asset), req.url);
    current.requests.push(asset);
    const bytes = await admitted.read(mode, asset);
    res.writeHead(200, {'Content-Type': assets.get(asset), 'Cache-Control': 'no-store'}).end(bytes);
  } catch (error) {
    current?.errors.push(String(error));
    res.writeHead(404).end();
  }
});

const exact = name => ({name, exact: true});
const active = el => document.activeElement === el;
const focused = async control => assert.ok(await control.evaluate(active), 'Lost focus: ' + control);
async function poll(read, matches, label, timeout = 7500) {
  const deadline = Date.now() + timeout;
  let value;
  do {
    value = await read();
    if (matches(value)) return value;
    await pause(25);
  } while (Date.now() < deadline);
  assert.fail(label + ': last value = ' + JSON.stringify(value));
}

function learningSnapshot() {
  // Abort any upgrade; this observer cannot initialize or write the real DB.
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('wikidict-binary', 1);
    open.onupgradeneeded = () => open.transaction.abort();
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result, tx = db.transaction('state', 'readonly');
      const row = tx.objectStore('state').get('learning');
      tx.onabort = () => { db.close(); reject(tx.error); };
      tx.oncomplete = () => { db.close(); resolve(row.result ?? {}); };
    };
  });
}

async function exercise(page, cdp, origin, scenario) {
  const native = scenario.mode === 'native';
  const panel = page.locator('#panel'), nativeRoot = panel.locator('[data-native-settings]');
  const nav = page.getByRole('navigation', exact('Main navigation'));
  const tab = name => nav.getByRole('button', exact(name));
  const heading = name => panel.getByRole('heading', {...exact(name), level: 1});
  const button = name => panel.getByRole('button', exact(name));
  const toggle = name => panel.getByRole('switch', exact(name));
  const slider = name => panel.getByRole('slider', exact(name));
  const choice = (group, name) => native
    ? panel.getByRole('radiogroup', exact(group)).getByRole('radio', exact(name))
    : button(name);
  const snapshot = () => page.evaluate(learningSnapshot);
  const durable = (label, predicate) => poll(snapshot, predicate, label);
  const saved = settings => durable('Settings not committed: ' + JSON.stringify(settings),
    row => Object.entries(settings).every(([key, value]) => row.settings?.[key] === value));
  const history = titles => durable('Wrong durable history: ' + titles,
    row => JSON.stringify(row.history?.map(hit => hit.title)) === JSON.stringify(titles));
  const saves = () => page.evaluate(() => window.settingsSaves);
  const docTheme = () => page.locator('html').getAttribute('data-theme');
  const cacheName = 'wikidict-media-v1';
  const cacheKeys = name => page.evaluate(name => caches.keys().then(keys => keys.includes(name)), name);
  // Test-only CacheStorage sentinels, never an IndexedDB write or a live media fetch.
  const sentinel = suffix => page.evaluate(async ({origin, cacheName, suffix}) => {
    if (location.origin !== origin) throw Error('Not the isolated fixture origin');
    const cache = await caches.open(cacheName);
    await cache.put(origin + '/__settings_sentinel/' + suffix, new Response('synthetic media sentinel'));
  }, {origin, cacheName, suffix});
  const cached = suffix => page.evaluate(async ({origin, suffix}) =>
    Boolean(await caches.match(origin + '/__settings_sentinel/' + suffix)), {origin, suffix});
  const selected = (group, name) => poll(() => choice(group, name).getAttribute(native ? 'aria-checked' : 'aria-pressed'),
    value => value === 'true', 'Unselected ' + group + ': ' + name);
  const switchState = name => toggle(name).evaluate(el => el.matches('input') ? el.checked : el.getAttribute('aria-checked') === 'true');

  async function show(name) {
    await tab(name).click();
    await heading(name === 'Search' ? 'Find a word' : name).waitFor();
    if (name === 'Settings') {
      if (native) await nativeRoot.waitFor();
      assert.equal(await nativeRoot.count(), Number(native));
      assert.deepEqual(await Promise.all(['Pronunciation', 'Etymology', 'Other sections', 'Load images online',
        'Play online audio', 'Play online video'].map(label => toggle(label).count())), [1, 1, 1, 1, 1, 1]);
      assert.equal(await panel.getByRole('slider').count(), 3, 'No shadow or duplicate settings controls');
    }
  }
  const requestShape = () => {
    for (const path of ['app.js', 'import-worker.js'])
      assert.equal(scenario.requests.filter(x => x === path).length, 1, path);
    assert.deepEqual(scenario.requests.filter(x => /native-article\/|\.wasm$/.test(x)), native ? [glue, wasm] : [],
      'Settings must share the existing pair; stock default must not even request it');
  };
  const size = (name, max) => slider(name).evaluate((el, max) =>
    max ? Math.round(Math.expm1(Number(el.value) / Number(el.max) * Math.log1p(max))) :
      Number(el.value), max);
  const valuetext = name => slider(name).evaluate(el =>
    el.getAttribute('aria-valuetext') ?? el.closest('label')?.querySelector('output')?.textContent);
  const keys = async (control, ...strokes) => {
    await control.focus();
    for (const stroke of strokes) await page.keyboard.press(stroke);
  };
  async function bounds(name, min, max, expectedSetting) {
    if (!native) return;
    const input = slider(name);
    const html = await input.evaluate(el => [Number(el.min), Number(el.max), Number(el.value)]);
    assert.deepEqual(html.slice(0, 2), [min, max]);
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    const matches = nodes.filter(node => !node.ignored && node.role?.value === 'slider' && node.name?.value === name);
    assert.equal(matches.length, 1, 'Wrong Chromium AX slider: ' + name);
    const props = new Map(matches[0].properties?.map(({name, value}) => [name, value.value]));
    assert.deepEqual([props.get('valuemin'), props.get('valuemax'), Number(matches[0].value?.value)],
      html, 'AX SetValue must address the real input range, not a mislabeled logical coordinate');
    if (name === 'Questions per round') {
      assert.equal(html[2], expectedSetting);
    } else {
      // Chromium's native valuetext can still be the carrier. Validate the
      // separate human value on the actual AX node, not a DOM fallback.
      const n = expectedSetting;
      const human = n === 0 ? 'Off' : name !== 'Media cache' ? n.toLocaleString('en-US') :
        n < 1024 ? n + ' MB' : (n / 1024).toFixed(1) + ' GB (' + n + ' MB)';
      assert.equal(matches[0].description?.value, 'Logarithmic position. Current setting: ' + human + '.');
    }
  }
  async function drag(name, fraction, whileDown) {
    const input = slider(name);
    // Intersection alone does not account for the fixed dock. Put the actual
    // range in the middle of the viewport and check both physical hit points.
    await input.evaluate(el => el.scrollIntoView({block: 'center', behavior: 'instant'}));
    const box = await input.boundingBox();
    assert.ok(box && box.width >= 100, 'Missing usable range: ' + name);
    const here = await input.evaluate(el => (Number(el.value) - Number(el.min)) / (Number(el.max) - Number(el.min)));
    const x = f => box.x + box.width * Math.max(0.01, Math.min(0.99, f));
    const y = box.y + box.height / 2;
    const points = [x(here), x(fraction)];
    const hit = await input.evaluate((el, {points, y}) => points.map(x => {
      const target = document.elementFromPoint(x, y);
      return target === el ? 'range' : target?.outerHTML.slice(0, 180);
    }), {points, y});
    assert.deepEqual(hit, ['range', 'range'], name + ' pointer target is occluded');
    const trace = await input.evaluateHandle(el => {
      const events = [];
      // This listener is on the exact input, before the app's delegated
      // (bubbling) request handler. Record native proposals without editing.
      const observe = e => events.push([e.type, e.isTrusted, el.valueAsNumber]);
      for (const kind of ['pointerdown', 'input', 'change'])
        el.addEventListener(kind, observe);
      return {events, stop() {
        for (const kind of ['pointerdown', 'input', 'change'])
          el.removeEventListener(kind, observe);
      }};
    });
    try {
      await page.mouse.move(points[0], y);
      await page.mouse.down();
      try {
        await page.mouse.move(points[1], y, {steps: 5});
        await whileDown();
      } catch (error) {
        console.error(name + ' before release ' + JSON.stringify({
          box, here, points, actual: await input.evaluate(el => el.valueAsNumber),
          events: await trace.evaluate(witness => witness.events),
        }));
        throw error;
      } finally { await page.mouse.up(); }
    } finally {
      await trace.evaluate(witness => witness.stop());
      await trace.dispose();
    }
  }
  async function searchOpen(title) {
    await show('Search');
    await page.getByRole('searchbox', exact('Find a word')).fill(title);
    await button('Open ' + title).click();
    // This is solely a history witness, independent of article pager or disclosure.
    await page.locator('#entry').getByRole('button', exact('Bookmark')).waitFor();
    assert.equal(await page.locator('#status').textContent(), '');
  }
  await page.goto(origin + '/nested/' + scenario.mode + '/index.html');
  await heading('Dictionaries').waitFor();
  scenario.composedSearch = await searchComposition(page, cdp);
  await show('Settings');
  await selected('Atmosphere', 'system');
  await selected('Practice pool', 'all');
  assert.equal(await docTheme(), 'dark', 'System theme must honor dark preference');
  if (native) {
    const count = await saves();
    const oldRoot = await nativeRoot.elementHandle();
    const search = await tab('Search').elementHandle();
    await choice('Atmosphere', 'light').evaluate((el, dock) => {
      window.settingsFocusTurns = 0;
      el.addEventListener('focusin', () => { window.settingsFocusTurns++; dock.click(); }, {once: true});
    }, search);
    await keys(choice('Atmosphere', 'system'), 'ArrowRight');
    await page.getByRole('searchbox', exact('Find a word')).waitFor();
    assert.equal(await page.evaluate(() => window.settingsFocusTurns), 1);
    assert.equal(await oldRoot.evaluate(el => el.isConnected), false);
    assert.equal(await page.locator('#status.error').count(), 0, 'Reentrant turn produced an error');
    await oldRoot.dispose();
    await search.dispose();
    await show('Settings');
    await selected('Atmosphere', 'system');
    await keys(choice('Atmosphere', 'system'), 'ArrowRight');
    await selected('Atmosphere', 'system');
    await focused(choice('Atmosphere', 'light'));
    await pause(145);
    assert.equal(await saves(), count, 'Moving radio focus alone must not commit the theme');
    assert.equal(await docTheme(), 'dark');
    await page.keyboard.press('Space');
    await saved({darkMode: 'light'});
    await selected('Atmosphere', 'light');
    await focused(choice('Atmosphere', 'light'));
    assert.equal(await saves(), count + 1, 'Radio activation must commit once');
  } else await choice('Atmosphere', 'light').press('Enter');
  await saved({darkMode: 'light'});
  assert.equal(await docTheme(), 'light');
  const lightSaves = await saves();
  await page.emulateMedia({colorScheme: 'light'});
  await page.emulateMedia({colorScheme: 'dark'});
  await pause(145);
  assert.equal(await docTheme(), 'light', 'Explicit light must ignore live OS changes');
  assert.equal(await saves(), lightSaves);
  await choice('Atmosphere', 'system').click();
  await selected('Atmosphere', 'system');
  await saved({darkMode: 'system'});
  assert.equal(await docTheme(), 'dark');
  const systemSaves = await saves();
  await page.emulateMedia({colorScheme: 'light'});
  await poll(docTheme, value => value === 'light', 'System follows the changed OS scheme without reselecting it');
  await pause(145);
  assert.equal(await saves(), systemSaves, 'OS appearance must not persist an explicit preference');
  await selected('Atmosphere', 'system');

  {
    // Preserve the actual query, oriented selection and focus, not a replacement
    // with equal text. Keyboard setup is deliberate; no repair after the change.
    await show('Search');
    const query = page.getByRole('searchbox', exact('Find a word'));
    const raw = ' \uFEFFappearance-query \u0301 ', normalized = '\uFEFFappearance-query \u0301';
    await query.fill(raw);
    const request = (await poll(() => page.evaluate(() => window.settingsPosts),
      posts => posts.some(post => post.type === 'search' && post.query === normalized), 'Typed appearance query posted'))
      .findLast(post => post.type === 'search' && post.query === normalized);
    await poll(() => page.evaluate(() => window.settingsReplies), ids => ids.includes(request.id), 'Exact typed query reply delivered');
    await page.evaluate(() => document.fonts.ready);
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    await query.press('Home');await query.press('Shift+ArrowRight');
    const original = await query.elementHandle(), parent = await original.evaluateHandle(el => el.parentElement);
    const querySnapshot = () => original.evaluate(el => {
      const r = el.getBoundingClientRect();
      return {value: el.value, selection: [el.selectionStart, el.selectionEnd, el.selectionDirection],
        rect: [r.x, r.y, r.width, r.height], active: document.activeElement === el, connected: el.isConnected};
    });
    const before = await querySnapshot(), posts = await page.evaluate(() => window.settingsPosts), feedback = await page.locator('#status').textContent();
    assert.equal(before.value, raw);assert.ok(before.active && before.connected);
    assert.notEqual(before.selection[0], before.selection[1], 'Keyboard setup must select a real nonempty range');
    for (const scheme of ['dark', 'light']) {
      await page.emulateMedia({colorScheme: scheme});
      await poll(docTheme, value => value === scheme, 'System theme follows OS while the query owns focus');
      await pause(145); // Bounded no-extra-post check, not indefinite queue quiescence.
      assert.equal(await page.evaluate(() => getComputedStyle(document.documentElement).colorScheme), scheme);
      assert.deepEqual(await querySnapshot(), before);
      assert.ok(await original.evaluate((el, parent) => el.parentElement === parent, parent));
      assert.ok(await query.evaluate((el, original) => el === original, original));
      assert.deepEqual(await page.evaluate(() => window.settingsPosts), posts);
      assert.equal(await page.locator('#status').textContent(), feedback);
    }
    await original.dispose();await parent.dispose();
  }
  await show('Settings');await selected('Atmosphere', 'system');
  await choice('Atmosphere', 'dark').click();
  await selected('Atmosphere', 'dark');
  await saved({darkMode: 'dark'});
  assert.equal(await docTheme(), 'dark', 'Explicit dark must override a light OS scheme');
  const darkSaves = await saves();
  await page.emulateMedia({colorScheme: 'dark'});
  await page.emulateMedia({colorScheme: 'light'});
  await pause(145);
  assert.equal(await docTheme(), 'dark');assert.equal(await saves(), darkSaves);

  const switches = [
    ['Pronunciation', 'collapsePronunciation', false], ['Etymology', 'collapseEtymology', false],
    ['Other sections', 'collapseOtherSections', false], ['Load images online', 'allowImages', true],
    ['Play online audio', 'allowAudio', true], ['Play online video', 'allowVideo', true],
  ];
  if (native) {
    // No business-rule disabled setting exists. Probe trusted input on the real
    // temporarily disabled switch, then restore it for the positive control.
    const disabled = toggle('Etymology');
    const count = await saves();
    await disabled.evaluate(el => { el.disabled = true; });
    try {
      assert.ok(await disabled.isDisabled());
      await keys(toggle('Pronunciation'), 'Tab');
      await focused(toggle('Other sections'));
      const box = await disabled.boundingBox();
      await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
      assert.equal(await switchState('Etymology'), true);
      await pause(150);
      assert.equal(await saves(), count, 'Disabled switch committed');
    } finally { await disabled.evaluate(el => { el.disabled = false; }); }
  }
  for (const [idx, [name,, value]] of switches.entries()) {
    const control = toggle(name);
    assert.equal(await switchState(name), !value);
    if (idx === 0 || idx === 3) await control.focus();
    else await page.keyboard.press('Tab');
    await focused(control);
    const retained = await control.elementHandle();
    await page.keyboard.press('Space');
    assert.equal(await switchState(name), value);
    assert.ok(await retained.evaluate(active), 'Switch update replaced/lost the focused button');
    await retained.dispose();
  }

  const media = 'Media cache', remember = 'Remember words', quiz = 'Questions per round';
  await keys(slider(media), 'End');
  await keys(slider(remember), 'End');
  await keys(slider(quiz), 'End');
  assert.equal(await valuetext(media), '4.0 GB');
  const exactSwitches = Object.fromEntries(switches.map(([, field, value]) => [field, value]));
  await saved({...exactSwitches, mediaCacheMb: 4096, historyLimit: 100000, quizLength: 50});
  await bounds(media, 0, 2 ** 23, 4096);
  await bounds(remember, 0, 2 ** 23, 100000);
  await bounds(quiz, 3, 50, 50);
  const highMedia = native ? 4095 : 4096, highHistory = native ? 99999 : 100000;
  if (native) {
    const sameInput = await slider(media).elementHandle();
    try {
      await keys(slider(media), 'ArrowLeft');
      await keys(slider(remember), 'ArrowLeft');
      await saved({mediaCacheMb: highMedia, historyLimit: highHistory});
      assert.ok(await slider(media).evaluate((input, prior) => input === prior, sameInput));
      await bounds(media, 0, 2 ** 23, 4095);
      await bounds(remember, 0, 2 ** 23, 99999);
    } finally { await sameInput.dispose(); }
  }

  await button('Dictionaries').press('Enter');
  await heading('Dictionaries').waitFor();
  await page.locator('#file').setInputFiles({name: 'enwiktionary-20250101-supplemental.wikblb',
    mimeType: 'application/octet-stream', buffer: await readFile(fixture)});
  await page.getByText(/supplemental · 2 words/).waitFor();
  await searchOpen(word);
  await searchOpen(other);
  await history([other, word]);
  await show('Settings');
  assert.equal(await size(remember, 100000), highHistory);
  assert.equal(await size(media, 4096), highMedia);
  assert.equal(await size(quiz, 0), 50);

  async function preview(name, field, max, fraction, old, accept) {
    let projected;
    const count = await saves();
    await drag(name, fraction, async () => {
      projected = await size(name, max);
      assert.ok(accept(projected), 'Wrong progression for ' + name + ': ' + projected);
      await pause(160); // Longer than the app's 80 ms save debounce.
      assert.equal(await saves(), count, name + ' preview committed while pointer held');
      assert.equal((await snapshot()).settings[field], old);
    });
    await saved({[field]: projected});
    assert.equal(await saves(), count + 1, name + ' must commit exactly once');
    await focused(slider(name));
    return projected;
  }
  if (native) {
    const input = slider(media);
    const sent = await saves();
    const [accepted, restored] = await input.evaluate(el => {
      const prior = el.value;
      el.value = '0';
      el.dispatchEvent(new Event('input', {bubbles: true}));
      return [prior, el.value];
    });
    assert.equal(restored, accepted, 'Untrusted original input moved the retained thumb');

    // The real control is normally enabled. Disable it mid-preview to check
    // the backend gate and rollback, then re-enable and exercise a real edit.
    try {
      await drag(media, 0.5, async () => {
        const preview = await size(media, 4096);
        assert.ok(preview >= 48 && preview <= 85, 'Expected a real log midpoint during preview, received ' + preview);
        await bounds(media, 0, 2 ** 23, preview);
        await input.evaluate(el => { el.disabled = true; });
        await poll(() => size(media, 4096), n => n === highMedia, 'Disabled preview did not roll back');
        await bounds(media, 0, 2 ** 23, highMedia);
      });
      assert.ok(await input.isDisabled());
      await input.evaluate(el => el.dispatchEvent(new Event('input', {bubbles: true})));
      assert.equal(await size(media, 4096), highMedia, 'Parked core restored a rejected preview');
      assert.ok(await input.isDisabled());
      await pause(160);
      assert.equal(await saves(), sent, 'Disabled drag committed');
      assert.equal((await snapshot()).settings.mediaCacheMb, highMedia);
    } finally {
      await input.evaluate(el => { el.disabled = false; });
    }
    await keys(input, 'ArrowRight');
    await saved({mediaCacheMb: 4096});
    await keys(input, 'ArrowLeft');
    await saved({mediaCacheMb: highMedia});
    await focused(input);
  }
  await preview(remember, 'historyLimit', 100000, 0.5, highHistory, n => n >= 240 && n <= 430);
  await preview(media, 'mediaCacheMb', 4096, 0.5, highMedia, n => n >= 48 && n <= 85);
  await sentinel('trim');
  await keys(slider(media), 'Home');
  await saved({mediaCacheMb: 0});
  await poll(() => cached('trim'), value => !value, 'Choosing Off did not trim the non-empty media cache');
  assert.equal(await valuetext(media), 'Off');
  await sentinel('clear');
  await button('Clear cached media').press('Enter');
  await poll(() => cacheKeys(cacheName), value => !value, 'Clear cached media did not remove the cache');
  await focused(button('Clear cached media'));

  await keys(slider(remember), 'Home');
  await saved({historyLimit: 0});
  assert.equal(await valuetext(remember), 'Off');
  await history([other, word]); // Off must not clear previously remembered words.
  await searchOpen(word); // Opening at Off must not insert/reorder a distinct current hit.
  await history([other, word]);
  await show('Settings');
  await preview(remember, 'historyLimit', 100000, 0.075, 0, n => n === 1);
  await history([other]); // Positive capacity trims to the newest existing entry.
  // Physical locations near the low end must survive persistence without being
  // rounded to a dial position, a display-friendly value, or a boolean.
  const h = await preview(remember, 'historyLimit', 100000, 0.19, 1, n => n >= 5 && n <= 13 && n !== 10);
  const m = await preview(media, 'mediaCacheMb', 4096, 0.32, 0, n => n >= 9 && n <= 21 && n % 10 !== 0);
  await keys(slider(quiz), 'Home');
  await saved({quizLength: 3});

  const setPool = async value => {
    await choice('Practice pool', value).press('Space');
    await selected('Practice pool', value);
    await saved({randomPool: value});
    if (native) await focused(choice('Practice pool', value));
  };
  await setPool('saved');
  await show('Learn');
  await panel.getByText('Add a dictionary or open some words first.', {exact: true}).waitFor();
  await show('Settings');
  await setPool('history');
  await show('Learn');
  await button('Quiz').click();
  await panel.getByText('0 correct · 0 of 3', {exact: true}).waitFor();
  await button('Cards').click();
  await panel.getByRole('button', {name: /Reveal meaning/}).click();
  await button('Got it').press('Enter');
  await durable('Practice did not record a score', row => Object.values(row.scores ?? {}).some(score => score.right === 1));
  await show('Settings');
  await button('Reset scores').press('Enter');
  await durable('Reset scores did not persist', row => row.scores && !Object.keys(row.scores).length);
  assert.equal(await page.locator('#status').textContent(), 'Scores reset.');
  if (native) {
    const oldRoot = await nativeRoot.elementHandle();
    const oldAction = await button('Clear history').elementHandle();
    await show('Search');
    await show('Settings');
    const count = await saves();
    await oldRoot.evaluate((root, action) => {
      const panel = document.getElementById('panel');
      const live = panel.querySelector('[data-native-settings]');
      const clone = action.cloneNode(true);
      if (!root.contains(action)) root.append(action);
      panel.append(root);
      live.append(clone);
      try {
        action.click(); // Even a resurrected old control must be inert.
        clone.click(); // A lookalike inside the current root has no authority.
      } finally { clone.remove(); root.remove(); }
    }, oldAction);
    await pause(150);
    assert.equal(await saves(), count, 'Obsolete or cloned settings action committed');
    await history([other]);
    await oldAction.dispose();
    await oldRoot.dispose();
  }
  await button('Clear history').press('Enter');
  await history([]);
  assert.equal(await page.locator('#status').textContent(), 'History cleared.');
  await focused(button('Clear history'));
  requestShape();

  scenario.requests.length = 0;
  await page.reload();
  await show('Settings');
  assert.equal(await docTheme(), 'dark');
  await selected('Atmosphere', 'dark');
  await selected('Practice pool', 'history');
  for (const [name,, value] of switches) assert.equal(await switchState(name), value, name);
  assert.equal(await size(remember, 100000), h);
  assert.equal(await size(media, 4096), m);
  assert.equal(await size(quiz, 0), 3);
  await saved({...exactSwitches, darkMode: 'dark', randomPool: 'history', historyLimit: h, mediaCacheMb: m, quizLength: 3});
  await history([]);
  await durable('Scores resurrected on reload', row => row.scores && !Object.keys(row.scores).length);
  await bounds(remember, 0, 2 ** 23, h);
  await bounds(media, 0, 2 ** 23, m);
  await bounds(quiz, 3, 50, 3);
  requestShape();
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
  const scopedMode = process.env.WIKIDICT_SETTINGS_MODE;
  if (scopedMode) assert.ok(packages[scopedMode], 'Invalid Settings browser mode');
  let stockDock, stockSearch;
  for (const mode of scopedMode ? [scopedMode] : ['stock', 'native']) {
    run = {mode, requests: [], errors: []};
    // New incognito profile per mode; never use or migrate a real user's storage.
    const context = await browser.newContext({locale: 'en-US', colorScheme: 'dark', viewport: {width: 1030, height: 800},
      reducedMotion: 'reduce', serviceWorkers: 'block'});
    try {
      await context.route('**/*', route => {
        if (new URL(route.request().url()).origin === origin) return route.continue();
        run.errors.push('Unexpected external request: ' + route.request().url());
        return route.abort();
      });
      // Observe, but do not inject/modify worker requests or answers. IDB below
      // independently verifies the real worker completed each transaction.
      await context.addInitScript(() => {
        const send = Worker.prototype.postMessage;
        window.settingsSaves = 0;window.settingsPosts = [];window.settingsReplies = [];
        const watched = new WeakSet();
        Worker.prototype.postMessage = function (message, ...args) {
          if (!watched.has(this)) {
            watched.add(this);
            this.addEventListener('message', event => window.settingsReplies.push(event.data?.id));
          }
          if (message?.type === 'saveState') window.settingsSaves++;
          window.settingsPosts.push({id: message?.id, type: message?.type,
            query: message?.type === 'search' ? message.args.query : undefined});
          return Reflect.apply(send, this, [message, ...args]);
        };
      });
      const page = await context.newPage();
      page.setDefaultTimeout(7000);
      page.on('pageerror', error => run.errors.push(error.stack ?? error.message));
      const cdp = await context.newCDPSession(page);
      await exercise(page, cdp, origin, run);
      if (!scopedMode) {
        const appearance = await dockAppearance(page, cdp);
        if (mode === 'stock') {
          stockDock = appearance;
          stockSearch = run.composedSearch;
        } else {
          assert.deepEqual(appearance, stockDock, 'Navigation dock pixels differ from stock');
          assert.equal(run.composedSearch, stockSearch, 'Search after IME commit differs from stock');
        }
      }
      assert.deepEqual(run.errors, []);
      console.log(mode + ' packaged Settings controls, app effects, and durable reload passed');
    } finally { await context.close(); }
  }
} finally {
  await browser?.close();
  server.close();
}
