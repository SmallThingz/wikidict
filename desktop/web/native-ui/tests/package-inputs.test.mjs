import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import test from 'node:test';
import {join} from 'node:path';
import {readFile} from 'node:fs/promises';
import {admitPackages} from './package-inputs.mjs';

const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const pin = bytes => ({bytes: bytes.length, sha256: hash(bytes)});
const assets = ['index.html', 'app.js', 'import-worker.js', 'style.css', 'reader.ttf',
  'assets/phonos/volumeUp.svg', 'native-article/wikidict_web_native_ui.js',
  'native-article/wikidict_web_native_ui_bg.wasm'];
const sources = ['app.js', 'import-worker.js', 'media.js'].map(name => new URL('../../' + name, import.meta.url).href);
const bounded = (name, fn) => test(name, {timeout: 1000}, fn);

// Every path and byte below is an in-memory model. No actual package, fixture,
// archive, WASM, browser, filesystem writer, build or provenance is supplied.
function fixture() {
  const roots = {stock: '/modeled/stock', native: '/modeled/native'};
  const files = new Map(), reads = [], returned = [], resolved = [];
  const manifest = '/modeled/packages.json', record = {compiled: 'not-current-Rust-evidence', roles: {}};
  const entrypoints = {}, sourceDependencies = {};
  for (const [i, name] of ['app.js', 'import-worker.js', 'media.js'].entries()) {
    const bytes = Buffer.from('modeled source ' + name);files.set(sources[i], bytes);(name === 'media.js' ? sourceDependencies : entrypoints)[name] = pin(bytes);
  }
  for (const mode of ['stock', 'native']) {
    const members = {};
    for (const name of assets) {
      if (mode === 'stock' && name.startsWith('native-article/')) continue;
      const bytes = Buffer.from('modeled output ' + mode + '/' + name);
      files.set(join(roots[mode], name), bytes);members[name] = pin(bytes);
    }
    record.roles[mode] = {root: roots[mode], entrypoints: structuredClone(entrypoints), sourceDependencies: structuredClone(sourceDependencies), members};
  }
  let options;
  function seal() {
    const bytes = Buffer.from(JSON.stringify(record));files.set(manifest, bytes);
    options = {manifest, digest: hash(bytes),
      async read(path) {
        const name = String(path);reads.push(name);assert.ok(files.has(name), 'Unexpected modeled read: ' + name);
        const bytes = Buffer.from(files.get(name));returned.push(bytes);return bytes;
      },
      async canonical(path) { resolved.push(path);return path; },
    };
  }
  seal();
  return {roots, files, reads, returned, resolved, record, manifest, seal,
    start: (overrides = {}, names = assets) => admitPackages(roots, names, {...options, ...overrides}),
    assetReads: () => reads.filter(name => name.startsWith('/modeled/stock/') || name.startsWith('/modeled/native/')),
  };
}

bounded('package inputs authenticate both roles and recheck the exact bytes returned to the server', async () => {
  const f = fixture(), admitted = await f.start();
  const expected = ['stock', 'native'].flatMap(mode => assets.filter(name =>
    mode === 'native' || !name.startsWith('native-article/')).map(name => join(f.roots[mode], name)));
  assert.deepEqual(f.reads, [f.manifest, ...sources, ...expected]);
  assert.deepEqual(admitted.identity.entrypoints, f.record.roles.native.entrypoints);
  assert.equal(admitted.identity.manifest, hash(f.files.get(f.manifest)));
  for (const mode of ['stock', 'native']) {
    const body = await admitted.read(mode, 'app.js');
    assert.equal(body, f.returned.at(-1), 'Server must receive the very buffer checked');
    assert.deepEqual(body, f.files.get(join(f.roots[mode], 'app.js')));
  }
});

bounded('package inputs require a separately admitted receipt digest before any I/O', async () => {
  for (const overrides of [{manifest: ''}, {digest: ''}, {digest: 'not-a-digest'}]) {
    const f = fixture();await assert.rejects(f.start(overrides), /independently admitted SHA256/);
    assert.deepEqual(f.reads, []);assert.deepEqual(f.resolved, []);
  }
});

bounded('package inputs reject altered receipt bytes before source or artifact reads', async () => {
  const f = fixture();f.files.set(f.manifest, Buffer.concat([f.files.get(f.manifest), Buffer.from(' ')]));
  await assert.rejects(f.start(), /Package receipt digest mismatch/);
  assert.deepEqual(f.reads, [f.manifest]);assert.deepEqual(f.resolved, []);
});

for (const mode of ['stock', 'native']) for (const name of ['app.js', 'import-worker.js']) {
  bounded('package inputs reject stale ' + mode + ' source ' + name + ' without opening artifacts', async () => {
    const f = fixture();f.record.roles[mode].entrypoints[name].sha256 = '0'.repeat(64);f.seal();
    await assert.rejects(f.start(), new RegExp('Stale package source: ' + mode + '/' + name));
    assert.deepEqual(f.assetReads(), []);assert.deepEqual(f.resolved, []);
  });
}

bounded('package inputs refuse historical member-only records instead of inferring source identity', async () => {
  const f = fixture();delete f.record.roles.stock.entrypoints;delete f.record.roles.native.entrypoints;f.seal();
  await assert.rejects(f.start(), /Invalid package pin: stock source app.js/);
  assert.deepEqual(f.assetReads(), []);assert.deepEqual(f.resolved, []);
});

for (const mode of ['stock', 'native']) {
  bounded('package inputs refuse a different ' + mode + ' directory before member reads', async () => {
    const f = fixture();f.record.roles[mode].root = '/modeled/different';f.seal();
    await assert.rejects(f.start(), new RegExp('Wrong package directory: ' + mode));
    assert.deepEqual(f.assetReads(), []);
  });
  bounded('package inputs require every served ' + mode + ' member pin', async () => {
    const f = fixture();delete f.record.roles[mode].members['style.css'];f.seal();
    await assert.rejects(f.start(), new RegExp('Invalid package pin: ' + mode + '/style.css'));
    assert.deepEqual(f.assetReads(), []);assert.deepEqual(f.resolved, []);
  });
}

bounded('package inputs refuse two role names resolving to the same directory', async () => {
  const f = fixture();await assert.rejects(f.start({canonical: async () => '/modeled/same'}), /share one directory/);
  assert.deepEqual(f.assetReads(), []);
});

bounded('package inputs reject malformed pins and unsafe or incomplete serve whitelists', async () => {
  for (const value of [{bytes: -1, sha256: '0'.repeat(64)}, {bytes: 1.5, sha256: '0'.repeat(64)}, {bytes: 1, sha256: 'oops'}]) {
    const f = fixture();f.record.roles.native.members['app.js'] = value;f.seal();
    await assert.rejects(f.start(), /Invalid package pin: native\/app.js/);assert.deepEqual(f.assetReads(), []);
  }
  for (const names of [assets.filter(n => n !== 'import-worker.js'), [...assets, '../other'], [...assets, '..'], [...assets, 'app.js']]) {
    const f = fixture();await assert.rejects(f.start({}, names), {code: 'ERR_ASSERTION'});assert.deepEqual(f.assetReads(), []);
  }
});

for (const kind of ['size', 'digest']) bounded('package inputs reject an incorrect initial member ' + kind, async () => {
  const f = fixture(), path = join(f.roots.native, 'import-worker.js'), bytes = f.files.get(path);
  f.files.set(path, kind === 'size' ? bytes.subarray(1) : Buffer.alloc(bytes.length, 120));
  await assert.rejects(f.start(), new RegExp('Package ' + kind + ' mismatch: native/import-worker.js'));
});

bounded('package inputs reject changed bytes on a later HTTP read instead of serving an admitted path blindly', async () => {
  const f = fixture(), admitted = await f.start(), path = join(f.roots.native, 'app.js');
  f.files.set(path, Buffer.alloc(f.files.get(path).length, 120));
  await assert.rejects(admitted.read('native', 'app.js'), /Package digest mismatch: native\/app.js/);
  // An unrelated, unchanged member is still readable; no global role reload.
  assert.deepEqual(await admitted.read('stock', 'import-worker.js'), f.files.get(join(f.roots.stock, 'import-worker.js')));
});

bounded('package inputs never read an unadmitted role or asset', async () => {
  const f = fixture(), admitted = await f.start(), before = f.reads.length;
  for (const [mode, path] of [['other', 'app.js'], ['native', '../app.js'], ['native', 'extra.js'], ['stock', assets.at(-1)]])
    await assert.rejects(admitted.read(mode, path), /Unadmitted package asset/);
  assert.equal(f.reads.length, before);
});

// Structural caller enrollment, not execution of either browser program.
bounded('original browser acceptance sources admit packages before opening roles and serve only verified bytes', async () => {
  for (const name of ['production-dictionaries.browser.mjs', 'production-catalogue.browser.mjs']) {
    const source = await readFile(new URL(name, import.meta.url), 'utf8');
    const call = 'const admitted = await admitPackages(packages, assets.keys());';
    assert.ok(source.includes("import {admitPackages} from './package-inputs.mjs';"));
    const at = source.indexOf(call);assert.ok(at >= 0 && source.lastIndexOf(call) === at);
    for (const marker of ['const fixture = await readFile', 'const server = createServer', 'browser = await chromium.launch'])
      assert.ok(source.indexOf(marker) > at, name + ' must bind inputs before ' + marker);
    const read = 'await admitted.read(mode, path)';
    assert.ok(source.includes(read) && source.indexOf(read) === source.lastIndexOf(read));
    assert.ok(!source.includes('readFile(join(packages[mode], path))'));
  }
});

for (const [name, call, read, firstFixture] of [
  ['production-cards.browser.mjs', 'admitPackages(packages, mime.keys())', 'admitted.read(mode, path)', 'const first = await fixture'],
  ['production-challenges.browser.mjs', 'admitPackages(packages, assets.keys())', 'admitted.read(mode, path)', 'const supplemental = await fixture'],
  ['production-settings.browser.mjs', 'admitPackages(packages, assets.keys())', 'admitted.read(mode, asset)', null],
  ['production-word-lists.browser.mjs', 'admitPackages(Object.fromEntries(packages), [...types.keys()].map(path => path.slice(1)))',
    'admitted.read(mode, path.slice(1))', 'const supplemental = await readFile'],
]) bounded('remaining paired browser source binds admitted response bytes: ' + name, async () => {
  const source = await readFile(new URL(name, import.meta.url), 'utf8');
  const at = source.indexOf('const admitted = await ' + call + ';');assert.ok(at >= 0);
  assert.ok(source.includes("import {admitPackages} from './package-inputs.mjs';"));
  for (const marker of ['const server = createServer', 'browser = await chromium.launch', firstFixture].filter(Boolean))
    assert.ok(source.indexOf(marker) > at, name + ' opens an input or role before admission');
  if (name === 'production-cards.browser.mjs')assert.ok(source.indexOf('await mkdir(report)') > at);
  assert.ok(source.includes('await ' + read));
  assert.ok(!/readFile\(join\(packages(?:\[|\.get)/.test(source), name + ' bypasses the response byte check');
});

for (const mode of ['native', 'stock']) bounded('selected roles admit only the requested ' + mode + ' package', async () => {
  const f = fixture(), other = mode === 'native' ? 'stock' : 'native';
  delete f.roots[other];delete f.record.roles[other];f.seal();
  const admitted = await f.start();
  assert.deepEqual(admitted.identity.roles, [mode]);
  assert.ok(f.assetReads().every(path => path.startsWith('/modeled/' + mode + '/')));
  assert.deepEqual(f.resolved, ['/modeled/' + mode, '/modeled/' + mode]);
  const body = await admitted.read(mode, 'app.js');assert.equal(body, f.returned.at(-1));
  const before = f.reads.length;await assert.rejects(admitted.read(other, 'app.js'), /Unadmitted package asset/);
  assert.equal(f.reads.length, before);
});
bounded('selected roles retain both declared packages for a paired acceptance', async () => {
  const f = fixture(), admitted = await f.start();assert.deepEqual(admitted.identity.roles, ['stock', 'native']);
  assert.equal(f.assetReads().length, 14);
  for (const mode of ['stock', 'native'])assert.deepEqual(await admitted.read(mode, 'app.js'), f.files.get('/modeled/' + mode + '/app.js'));
});
bounded('selected roles reject an empty or unknown request before reading any input', async () => {
  for (const keys of [[], ['third'], ['native', 'third']]) {
    const f = fixture();delete f.roots.stock;delete f.roots.native;
    for (const key of keys)f.roots[key] = '/modeled/' + key;
    await assert.rejects(f.start(), /Invalid package role selection/);assert.deepEqual(f.reads, []);
  }
});
bounded('selected roles still reject a stale native-only source before acquiring the package', async () => {
  const f = fixture();delete f.roots.stock;delete f.record.roles.stock;
  f.record.roles.native.entrypoints['app.js'].sha256 = '0'.repeat(64);f.seal();
  await assert.rejects(f.start(), /Stale package source: native\/app.js/);
  assert.deepEqual(f.resolved, []);assert.deepEqual(f.assetReads(), []);
});
bounded('selected roles bind the original native-only Dock without a substitute stock role', async () => {
  const source = await readFile(new URL('production-dock.browser.mjs', import.meta.url), 'utf8');
  const call = 'const admitted = await admitPackages({native: root}, [...types.keys()].map(path => path.slice(1)));';
  const at = source.indexOf(call);assert.ok(at >= 0);
  assert.ok(source.includes("import {admitPackages} from './package-inputs.mjs';"));
  assert.ok(source.indexOf('const server = createServer') > at && source.indexOf('browser = await chromium.launch') > at);
  assert.ok(source.includes("await admitted.read('native', path.slice(1))"));
  assert.ok(!source.includes('pair.get(') && !source.includes('readFile(join(root,'));
});


for (const mode of ['stock', 'native']) for (const damage of ['missing', 'size', 'digest']) {
  bounded('package dependency: refuse ' + damage + ' ' + mode + ' media source before opening assets', async () => {
    const f = fixture();
    if (damage === 'missing') delete f.record.roles[mode].sourceDependencies;
    else if (damage === 'size') f.record.roles[mode].sourceDependencies['media.js'].bytes++;
    else f.record.roles[mode].sourceDependencies['media.js'].sha256 = '0'.repeat(64);
    f.seal();
    await assert.rejects(f.start(), new RegExp((damage === 'missing' ? 'Invalid package pin: ' + mode + ' source ' : 'Stale package source: ' + mode + '/') + 'media\\.js'));
    assert.deepEqual(f.resolved, []);assert.deepEqual(f.assetReads(), []);
  });
}
for (const mode of ['stock', 'native']) {
  bounded('package dependency: changed local media cannot hide behind unchanged entrypoints for ' + mode, async () => {
    const f = fixture(), other = mode === 'stock' ? 'native' : 'stock';
    delete f.roots[other];delete f.record.roles[other];
    const before = structuredClone(f.record.roles[mode].entrypoints), path = sources.at(-1);
    f.files.set(path, Buffer.alloc(f.files.get(path).length, 120));f.seal();
    await assert.rejects(f.start(), new RegExp('Stale package source: ' + mode + '/media\\.js'));
    assert.deepEqual(f.record.roles[mode].entrypoints, before);
    assert.deepEqual(f.resolved, []);assert.deepEqual(f.assetReads(), []);
  });
}
bounded('package dependency: bind current media separately from served entrypoints and return verified bundle bytes', async () => {
  const f = fixture(), admitted = await f.start();
  assert.deepEqual(admitted.identity.sourceDependencies, f.record.roles.native.sourceDependencies);
  assert.deepEqual(admitted.identity.entrypoints, f.record.roles.native.entrypoints);
  assert.equal(f.reads.filter(path => path === sources.at(-1)).length, 1);
  assert.equal(assets.includes('media.js'), false, 'media is bundled, not a new served member');
  for (const mode of ['stock', 'native']) {
    const bytes = await admitted.read(mode, 'app.js');assert.equal(bytes, f.returned.at(-1));
    assert.deepEqual(bytes, f.files.get(join(f.roots[mode], 'app.js')));
  }
});
bounded('package dependency: native-only admission does not require or acquire an unrelated stock dependency', async () => {
  const f = fixture();delete f.roots.stock;delete f.record.roles.stock.sourceDependencies;f.seal();
  const admitted = await f.start();assert.deepEqual(admitted.identity.roles, ['native']);
  assert.ok(f.assetReads().every(path => path.startsWith('/modeled/native/')));
  assert.deepEqual(f.resolved, ['/modeled/native', '/modeled/native']);
});
