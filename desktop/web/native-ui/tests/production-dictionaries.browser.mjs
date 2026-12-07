import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {existsSync} from 'node:fs';
import {readFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {join, resolve} from 'node:path';
import {setTimeout as pause} from 'node:timers/promises';
import {chromium} from 'playwright';
import {admitPackages} from './package-inputs.mjs';

// Serve the actual built app and worker unchanged. Only loopback is allowed.
const packages = Object.fromEntries(['stock', 'native'].map(mode => {
  const env = 'WIKIDICT_DICTIONARIES_' + mode.toUpperCase();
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
const fixture = await readFile(new URL('../../../tests/fixtures/supplemental.wikblb', import.meta.url));
assert.equal(createHash('sha256').update(fixture).digest('hex'), '65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c');
// The edition filenames are test labels. The compiled dictionary bytes never change.
const en = 'enwiktionary-20250101-supplemental.wikblb', fr = 'frwiktionary-20250101-supplemental.wikblb';
const literal = en + '  (copy 1 of 2)'; // Deliberate raw double space; AX collapses it.
const file = (name, buffer = fixture) => ({name, buffer, mimeType: 'application/octet-stream'});
const invalid = file('invalid.wikblb', await readFile(new URL('./supplemental-ecole.json', import.meta.url)));
const source = name => name === en ? 'en.wiktionary.org' : name === fr ? 'fr.wiktionary.org' : null;
const detailFor = name => 'supplemental · 2 words · 0.0 MB' + (source(name) ? ' · ' + source(name) : '');
const note = 'Download the individual .wikblb or .wikblb.xz dictionary files in your browser, keep their filenames, then import them here.';
const exact = name => ({name, exact: true});
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i;
const stockRemove = 'Remove supplemental';
const copyNote = (ordinal, total) => total > 1 ? ' (copy ' + ordinal + ' of ' + total + ')' : '';
const axText = text => text?.replace(/\s+/gu, ' ').trim();
function copyAt(records, index) {
  const {name} = records[index], matches = record => record.name === name;
  return [records.slice(0, index + 1).filter(matches).length, records.filter(matches).length];
}
function nativeRemove(records, index) {
  const prefix = records.length > 1 ? 'Remove dictionary ' + (index + 1) + ': supplemental' : stockRemove;
  return prefix + ': ' + records[index].name + copyNote(...copyAt(records, index));
}

let current;
const server = createServer(async (req, res) => {
  const run = current;
  try {
    if (req.url === '/favicon.ico') { res.writeHead(204).end(); return; }
    const [, mode, path] = /^\/nested\/(stock|native)\/([^?]+)$/.exec(req.url) ?? [];
    assert.ok(req.method === 'GET' && run.mode === mode && assets.has(path), req.url);
    const body = await admitted.read(mode, path);
    run.requests.push(path);
    res.writeHead(200, {'Content-Type': assets.get(path), 'Cache-Control': 'no-store'}).end(body);
  } catch (error) { run.errors.push(String(error)); res.writeHead(404).end(); }
});
async function poll(read, match, label) {
  let last;
  const until = Date.now() + 6500;
  do {
    last = await read();
    if (match(last)) return last;
    await pause(25);
  } while (Date.now() < until);
  assert.fail(label + ': ' + JSON.stringify(last));
}
function readDictionaries() {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('wikidict-binary', 1);
    open.onupgradeneeded = () => open.transaction.abort(); // Observer cannot create or write the database.
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result, tx = db.transaction('dictionaries', 'readonly');
      const rows = tx.objectStore('dictionaries').getAll();
      tx.onabort = () => { db.close(); reject(tx.error); };
      tx.oncomplete = () => {
        db.close();
        resolve(rows.result.map(({id, name, file, rows}) => ({id, name, fileName: file.name, bytes: file.size, count: rows.length})));
      };
    };
  });
}

function observeWorker() {
  // Positive and negative paths use the real worker. A single specified
  // response can be withheld at a time; every request and the held real
  // reply survive unchanged. Each hold releases automatically if abandoned.
  const tap = window.dictionaryTap = {posts: [], replies: [], waiting: {type: 'state', arg: null}, held: null};
  const RealWorker = window.Worker;
  let release;
  tap.arm = (type, arg = null) => {
    if (tap.waiting || tap.held) throw Error('Overlapping Dictionaries hold');
    tap.waiting = {type, arg};
  };
  tap.release = () => { if (!release) throw Error('No completed real reply to release'); release(); };
  window.Worker = class extends RealWorker {
    constructor(...args) {
      super(...args);
      this.addEventListener('message', event => {
        const {id, error, value} = event.data;
        const post = tap.posts.find(item => item.id === id);
        if (!post || tap.replies.some(item => item.id === id)) return;
        const result = {id, type: post.type, error, value: post.type === 'list' ? value?.map(({id, name}) => [id, name]) : value};
        tap.replies.push(result);
        if (tap.held?.id !== id) return;
        event.stopImmediatePropagation();
        const data = event.data;
        tap.held.reply = result;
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
      const {id, type} = message;
      if (['state', 'saveState', 'import', 'remove', 'list', 'search'].includes(type)) {
        const arg = type === 'import' ? message.args.file.name : type === 'remove' ? message.args.id :
          type === 'search' ? message.args.query : null;
        tap.posts.push({id, type, arg});
        if (tap.waiting?.type === type && tap.waiting.arg === arg) {
          tap.waiting = null;
          tap.held = {id, type, arg};
        }
      }
      return super.postMessage(message, ...args);
    }
  };
}

async function exercise(page, cdp, origin, run) {
  const native = run.mode === 'native';
  const panel = page.locator('#panel'), root = panel.locator('[data-native-dictionaries]');
  const status = page.locator('#status'), picker = page.locator('#file');
  const scope = native ? root : panel;
  const add = scope.getByRole('button', exact('Import dictionary'));
  const installedRows = native ? root.getByRole('listitem') :
    panel.locator('.word-row').filter({has: page.getByRole('button', exact(stockRemove))});
  let rendered = [];
  function nativeIndex(name, ordinal) {
    const index = rendered.findIndex((item, i) => item.name === name && copyAt(rendered, i)[0] === ordinal);
    assert.ok(index >= 0, 'Missing live worker-list occurrence for ' + name);
    return index;
  }
  const row = name => native ? installedRows.nth(nativeIndex(name, 1)) : installedRows.filter({hasText: source(name)});
  const remove = (name, ordinal = 1) => {
    if (!native) return row(name).getByRole('button', exact(stockRemove));
    const index = nativeIndex(name, ordinal);
    return installedRows.nth(index).getByRole('button', exact(axText(nativeRemove(rendered, index))));
  };
  const dock = page.getByRole('navigation', exact('Main navigation'));
  const heading = name => panel.getByRole('heading', {...exact(name), level: 1});
  const read = () => page.evaluate(readDictionaries);
  const sameNames = (a, b) => JSON.stringify([...a].sort()) === JSON.stringify([...b].sort());
  const durable = names => poll(read, rows => sameNames(rows.map(item => item.name), names), 'Committed dictionary names');
  const trace = () => page.evaluate(() => window.dictionaryTap.posts);
  const replies = () => page.evaluate(() => window.dictionaryTap.replies);
  const mutations = async () => (await trace()).filter(item => item.type === 'import' || item.type === 'remove');
  const byId = rows => new Map(rows.map(row => [row.id, row]));
  const held = () => poll(() => page.evaluate(() => window.dictionaryTap?.held), item => item?.reply, 'Expected completed real worker reply');
  const arm = (type, arg = null) => page.evaluate(([type, arg]) => window.dictionaryTap.arm(type, arg), [type, arg]);
  const release = () => page.evaluate(() => window.dictionaryTap.release());
  const focused = control => poll(() => control.evaluate(el => el === document.activeElement), Boolean, 'Expected focus: ' + control);

  async function show(route) {
    await dock.getByRole('button', exact(route)).click();
    await heading(route === 'Search' ? 'Find a word' : route).waitFor();
  }
  async function enterDictionaries(holdInitialList = false) {
    await show('Settings');
    if (holdInitialList) await arm('list');
    await panel.getByRole('button', exact('Dictionaries')).press('Enter');
    await heading('Dictionaries').waitFor();
    if (native) await root.waitFor();
  }
  async function display(expected) {
    const stored = byId(await durable(expected));
    const latestList = async () => (await replies()).findLast(item => item.type === 'list' && !item.error)?.value;
    const listed = await poll(latestList, value => value && sameNames(value.map(([, name]) => name), expected),
      'Authoritative worker list membership');
    // IndexedDB orders by UUID; the worker can keep an append-ordered cache.
    // Use IDB for membership and identity; only the real list orders the UI.
    const records = listed.map(([id, name]) => {
      const record = stored.get(id);
      assert.equal(record?.name, name, 'Worker list identity differs from committed storage');
      return record;
    });
    await poll(() => installedRows.count(), n => n === expected.length, 'Visible installed rows');
    await add.waitFor();
    assert.equal(await root.count(), Number(native), 'Only opt-in exposes the native manager');
    assert.equal(await panel.getByRole('heading', {...exact('Dictionaries'), level: 1}).count(), 1);
    assert.ok(await panel.getByText(note, {exact: true}).isVisible());
    assert.ok(await panel.getByRole('heading', exact('Catalogue sources')).isVisible());
    assert.equal(await picker.count(), 1, 'One live location for the real file chooser');
    if (native) assert.equal(await root.getByRole('list', exact('Installed dictionaries')).count(), 1);
    for (const [index, stored] of records.entries()) {
      assert.match(stored.id, uuid);
      assert.deepEqual([stored.fileName, stored.bytes, stored.count], [stored.name, fixture.length, 2]);
      const item = installedRows.nth(index), detail = detailFor(stored.name);
      const [ordinal, total] = copyAt(records, index);
      const label = native ? nativeRemove(records, index) : stockRemove;
      const control = item.getByRole('button', exact(axText(label)));
      assert.ok(await control.isVisible());
      if (native) {
        assert.equal(await control.getAttribute('aria-label'), label);
        assert.equal(await control.getAttribute('aria-description'), detail + '. ' + stored.name);
        const position = item.locator('bdi.dictionary-position[dir="ltr"]');
        if (records.length > 1) {
          assert.ok(await position.isVisible());
          assert.equal(await position.textContent(), String(index + 1) + '.');
          assert.equal(await item.locator('p > bdi[dir="auto"]').textContent(), detail);
        } else {
          assert.equal(await item.locator('.dictionary-position').count(), 0);
          assert.equal(await item.locator('p[dir="auto"]').textContent(), detail);
        }
        assert.equal(await item.locator('span.dictionary-file-name[dir="auto"]').textContent(), stored.name);
        const copy = item.locator('bdi.dictionary-copy-note[dir="ltr"]');
        if (total > 1) {
          assert.ok(await copy.isVisible());
          assert.equal(await copy.textContent(), copyNote(ordinal, total));
        } else assert.equal(await item.locator('.dictionary-copy-note').count(), 0);
      } else assert.ok(await item.getByText(detail, {exact: true}).isVisible());
    }
    rendered = records;
    return records;
  }
  async function nativeAX(records) {
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    const removals = nodes.filter(node => !node.ignored && node.role?.value === 'button' &&
      /^(Remove dictionary \d+: supplemental: |Remove supplemental: )/.test(node.name?.value ?? ''));
    assert.equal(removals.length, records.length);
    assert.equal(new Set(removals.map(node => axText(node.name.value))).size, records.length, 'AX Remove names collide');
    for (const [index, {name}] of records.entries()) {
      const label = axText(nativeRemove(records, index));
      const matches = removals.filter(node => axText(node.name.value) === label);
      assert.equal(matches.length, 1, label);
      assert.equal(axText(matches[0].description?.value), axText(detailFor(name) + '. ' + name),
        label + ' lost filename/source description');
    }
  }
  const isCurrentChooser = chooser => chooser.element().evaluate(el =>
    el.isConnected && el === document.getElementById('file') && el.type === 'file' && el.hidden);
  async function choose(key = 'Enter') {
    const selecting = page.waitForEvent('filechooser');
    await add.press(key);
    const chooser = await selecting;
    assert.equal(chooser.isMultiple(), false);
    assert.ok(await isCurrentChooser(chooser));
    return chooser;
  }
  async function operation(type, from, arg) {
    const records = await poll(trace, posts => posts.slice(from).some(post => post.type === type), 'Real worker ' + type);
    const relevant = records.slice(from).filter(post => post.type === type);
    assert.equal(relevant.length, 1, 'Exactly one ' + type + ' request');
    assert.equal(relevant[0].arg, arg);
    return relevant[0].id;
  }
  async function importFile(name, names, key, chooser) {
    const start = (await trace()).length;
    chooser ??= await choose(key);
    assert.ok(await isCurrentChooser(chooser), 'Positive selection must use the same live chooser input');
    await chooser.setFiles(file(name));
    assert.equal(await chooser.element().evaluate(el => el.files.length), 0, 'Current file input was not cleared');
    const request = await operation('import', start, name);
    const records = await display(names);
    const importedId = (await replies()).find(item => item.id === request)?.value;
    assert.equal(records.find(item => item.id === importedId)?.name, name);
    assert.equal(await status.textContent(), '');
    return records;
  }
  async function deleteFile(record, names, control = remove(record.name), checkAdmission = false) {
    const start = (await trace()).length;
    if(checkAdmission)await arm('remove',record.id);
    await control.press('Enter');
    const request = await operation('remove', start, record.id);
    if(checkAdmission){
      assert.equal(native,false,'This additional control owns the legacy manager');
      const pending=await held();assert.equal(pending.id,request);assert.equal(pending.reply.value,true);
      await durable(names); // The write is real and committed; only its reply is withheld.
      const controls=await scope.getByRole('button',exact(stockRemove)).elementHandles(),chooser=await add.elementHandle(),opened=[];
      const observe=choice=>opened.push(choice);page.on('filechooser',observe);
      try{
        assert.ok(controls.length>1&&chooser);
        for(const button of [...controls,chooser]){
          assert.equal(await button.getAttribute('aria-disabled'),'true');
          await button.press('Space'); // Even an explicit keyboard callback must refuse while busy.
        }
        assert.equal((await mutations()).filter(post=>post.id>=request).length,1,'Busy manager submitted another mutation');
        assert.equal(opened.length,0,'Busy manager reopened the file chooser');
        assert.equal((await trace()).filter(post=>post.id>request&&post.type==='list').length,0,'Held reply was consumed early');
      }finally{
        page.off('filechooser',observe);for(const choice of opened)await choice.setFiles([]);
        for(const button of controls)await button.dispose();if(chooser)await chooser.dispose();
        await page.evaluate(id=>{const tap=window.dictionaryTap;if(tap.held?.id===id&&tap.held.reply)tap.release();},request);
      }
    }
    const records = await display(names);
    assert.equal((await replies()).find(item => item.id === request)?.value, true);
    return records;
  }

  async function deleteLastWhileSearching(record) {
    // Actual committed deletion, with its successful reply held until Search
    // owns focus and feedback. The route's next mount must reflect storage.
    await arm('remove', record.id);
    const start = (await trace()).length;
    await remove(record.name).press('Space');
    await operation('remove', start, record.id);
    assert.equal((await held()).reply.value, true);
    await durable([]);
    await show('Search');
    const query = panel.getByRole('searchbox', exact('Find a word'));
    const search = 'uninstalled-dictionaries-control';
    await query.fill(search);
    const queryId = (await poll(trace, items => items.some(item => item.type === 'search' && item.arg === search),
      'Live Search call')).find(item => item.type === 'search' && item.arg === search).id;
    await poll(replies, items => items.some(item => item.id === queryId), 'Live Search reply');
    const searchStatus = await poll(() => status.textContent(),
      value => value === 'Add a dictionary in Settings.', 'Search reports the committed empty library before release');
    await query.focus();
    const originalQuery = await query.elementHandle();
    const beforeRefresh = (await replies()).filter(item => item.type === 'list').length;
    await release();
    await poll(replies, items => items.filter(item => item.type === 'list').length > beforeRefresh, 'Accepted delete still refreshes library');
    assert.ok(await originalQuery.evaluate(el => el === document.activeElement && el.isConnected));
    assert.equal(await query.inputValue(), search);
    assert.equal(await heading('Find a word').count(), 1);
    assert.equal(await status.textContent(), searchStatus);
    assert.equal(await root.count(), 0, 'Retired manager reclaimed the route');
    await originalQuery.dispose();
    await enterDictionaries();
    await display([]);
  }

  // Module startup awaits the real state reply: do not wait for page load
  // before releasing it. Only delivery is delayed; no reply is fabricated.
  await page.goto(origin + '/nested/' + run.mode + '/index.html', {waitUntil: 'commit'});
  async function blockedStartup(type, message) {
    const pending = await held();
    assert.equal(pending.type, type);
    assert.equal(pending.reply.error, undefined);
    const before = await trace();
    for (const route of ['Search', 'Settings', 'History', 'Saved', 'Learn']) {
      await dock.getByRole('button', exact(route)).click();
      assert.equal(await status.textContent(), message);
      assert.equal(await panel.evaluate(el => el.childElementCount), 0, 'Startup admitted ' + route);
      assert.equal(await page.evaluate(() => window.dictionaryTap.held?.id), pending.id,
        'Startup hold ended before the action was observed');
    }
    assert.deepEqual(await trace(), before, 'Uninitialized navigation posted worker work');
  }
  await blockedStartup('state', 'Loading saved state…');
  // Arm the next read in the same turn, before the resolved state promise
  // can continue initialization. Preserve each accepted reply exactly once.
  await page.evaluate(() => { window.dictionaryTap.release(); window.dictionaryTap.arm('list'); });
  await blockedStartup('list', 'Loading dictionaries…');
  await release();
  await heading('Dictionaries').waitFor();
  await display([]);
  if (native) assert.ok(!await add.evaluate(el => el === document.activeElement), 'Initial mount forced focus');
  await status.evaluate(el => {
    window.dictionaryStatuses = [];
    new MutationObserver(() => window.dictionaryStatuses.push(el.textContent)).observe(el, {childList: true, characterData: true, subtree: true});
  });
  const [firstEn] = await importFile(en, [en], 'Space');
  assert.ok((await page.evaluate(() => window.dictionaryStatuses)).includes('Indexing dictionary…'));

  if (native) {
    // Race control: a real failed import must not blank a pending initial
    // authoritative list, nor may its later publication overwrite the error.
    await show('Search');
    await enterDictionaries(true);
    const initial = await held();
    assert.deepEqual(initial.reply.value, [[firstEn.id, en]]);
    const start = (await trace()).length;
    await (await choose()).setFiles(invalid);
    const request = await operation('import', start, invalid.name);
    const failure = (await poll(replies, items => items.some(item => item.id === request && item.error), 'Real invalid file error'))
      .find(item => item.id === request).error;
    await poll(() => status.textContent(), value => value === failure, 'Worker error displayed verbatim');
    assert.equal(await installedRows.count(), 0, 'Held initial list was not actually withheld');
    await release();
    assert.deepEqual(await display([en]), [firstEn]);
    await poll(() => remove(en).isEnabled(), Boolean, 'Existing row remained disabled');
    assert.ok(await add.isEnabled());
    assert.equal(await status.textContent(), failure);
  }

  let both = await importFile(fr, [en, fr]);
  assert.notEqual(both[0].id, both[1].id);
  if (!native) {
    const before = (await mutations()).length, stalePicker = await choose();
    await show('Search');
    await enterDictionaries();
    both = await display([en, fr]);
    const livePicker = await choose(), liveStatus = await status.textContent();
    assert.equal(await stalePicker.element().evaluate(el => el.isConnected), false);
    await stalePicker.element().evaluate(el => { el.id = 'retired-dictionary-picker'; document.body.append(el); });
    try { await stalePicker.setFiles(file(en)); }
    finally { await stalePicker.element().evaluate(el => el.remove()); }
    assert.equal((await mutations()).length, before, 'Retired legacy chooser submitted into the new visit');
    assert.equal(await status.textContent(), liveStatus);
    assert.ok(await isCurrentChooser(livePicker));
    await livePicker.setFiles([]);
    assert.deepEqual(byId(await read()), byId(both));
    assert.equal(await picker.count(), 1);
    const [retained] = await deleteFile(both.find(item => item.name === en), [fr], remove(en), true);
    assert.equal(retained.id, both.find(item => item.name === fr).id);
    await deleteLastWhileSearching(retained);
  } else {
    await nativeAX(both);

    // Exact old platform element and retained action, then the same IDs on a new mount.
    const before = (await mutations()).length;
    await (await choose()).setFiles([]); // Empty choice is not an import.
    const stalePicker = await choose(), old = await remove(en).elementHandle();
    await show('Search');
    await enterDictionaries();
    both = await display([en, fr]);
    const livePicker = await choose(), liveStatus = await status.textContent();
    assert.equal(await stalePicker.element().evaluate(el => el.isConnected), false);
    assert.equal(await old.evaluate(el => el.isConnected), false);
    await stalePicker.element().evaluate(el => { el.id = 'retired-dictionary-picker'; document.body.append(el); });
    try { await stalePicker.setFiles(file(en)); }
    finally { await stalePicker.element().evaluate(el => el.remove()); }
    assert.equal((await mutations()).length, before, 'Retired chooser A sent a mutation while chooser B was open');
    assert.equal(await status.textContent(), liveStatus, 'Retired chooser A wrote chooser B’s status');
    assert.ok(await isCurrentChooser(livePicker));
    const clone = (await remove(en).evaluateHandle(el => el.cloneNode(true))).asElement();
    await row(en).evaluate((current, buttons) => current.append(...buttons), [old, clone]);
    try {
      for (const button of [old, clone]) {
        await button.press('Enter'); // Trusted even when the obsolete element has the same apparent UUID.
        assert.ok(await button.evaluate(el => el === document.activeElement), 'Stale control stole focus');
      }
      await pause(145);
      assert.equal((await mutations()).length, before, 'Empty/obsolete chooser or retired remove sent a mutation');
      assert.deepEqual(byId(await read()), byId(both));
    } finally {
      for (const button of [old, clone]) { await button.evaluate(el => el.remove()); await button.dispose(); }
    }
    assert.equal(await picker.count(), 1);

    const [first, last] = both; // Real worker list order, independent of IndexedDB's key order.
    assert.deepEqual(await deleteFile(first, [last.name]), [last]);
    await focused(remove(last.name));
    both = await importFile(first.name, [en, fr], undefined, livePicker);
    assert.notEqual(both.find(item => item.name === first.name).id, first.id);
    const [prev, tail] = both;
    assert.deepEqual(await deleteFile(tail, [prev.name]), [prev]);
    await focused(remove(prev.name));

    await deleteLastWhileSearching(prev);
    // Two exact copies plus an independent name that would collide with the
    // first copy in AX without a positional prefix, even with raw double spaces.
    // The isolated context is discarded in finally if this control fails.
    const [only] = await importFile(en, [en]);
    await importFile(en, [en, en]);
    const collisionRows = await importFile(literal, [en, en, literal]);
    const copies = collisionRows.filter(item => item.name === en);
    const literalRow = collisionRows.find(item => item.name === literal);
    assert.notEqual(literal, en + copyNote(1, 2));
    assert.equal(axText(literal), axText(en + copyNote(1, 2)), 'Fixture must collide without a positional prefix');
    assert.notEqual(copies[0].id, copies[1].id);
    assert.ok(copies.some(record => record.id === only.id));
    await nativeAX(collisionRows);
    const survivors = await deleteFile(copies[1], [en, literal], remove(en, 2));
    assert.deepEqual(byId(survivors), byId([copies[0], literalRow]));
    await nativeAX(survivors);
    assert.deepEqual(await deleteFile(literalRow, [en]), [copies[0]]);
    await nativeAX([copies[0]]);
    await focused(remove(en));
    await deleteFile(copies[0], []);
    await focused(add);
  }
  assert.equal(run.requests.filter(path => path === 'import-worker.js').length, 1);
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
    const context = await browser.newContext({viewport: {width: 760, height: 800}, locale: 'en-US',
      colorScheme: 'light', reducedMotion: 'reduce', serviceWorkers: 'block'});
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
      console.log(mode + ' packaged Dictionaries: trusted chooser, real local import/remove and persistence passed');
    } finally { await context.close(); }
  }
} finally {
  await browser?.close();
  server.close();
}
