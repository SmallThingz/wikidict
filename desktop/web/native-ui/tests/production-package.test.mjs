import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {appendFile, copyFile, mkdir, mkdtemp, readFile, readdir, rename, rm, symlink, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {test} from 'node:test';
import {fileURLToPath} from 'node:url';
import {promisify} from 'node:util';
import {build as parseModule} from 'esbuild';

const exec = promisify(execFile);
const web = fileURLToPath(new URL('../../', import.meta.url));
const pair = ['wikidict_web_native_ui.js', 'wikidict_web_native_ui_bg.wasm'];

test('production package selects exactly one article route and refuses a reachable legacy call', async t => {
  const root = await mkdtemp(join(tmpdir(), 'wikidict-production-web-'));
  t.after(() => rm(root, {recursive: true, force: true}));
  const src = join(root, 'desktop/web'), out = join(root, 'desktop/build');
  const phonos = 'renderer/assets/phonos';
  await mkdir(join(src, 'native-ui'), {recursive: true});
  await mkdir(join(root, phonos), {recursive: true});
  // Copy, don't symlink, the real entry points: esbuild's module identities and
  // input names must match the deployed tree for the renderer byte gate.
  for (const name of await readdir(web)) {
    if (name.endsWith('.js') || ['build.mjs', 'index.html', 'style.css', 'reader.ttf', 'Newsreader-OFL.txt', 'package.json'].includes(name))
      await copyFile(join(web, name), join(src, name));
  }
  for (const name of ['article-route.mjs', 'direct-entry.mjs', 'entry.mjs', 'dock.mjs', 'bindings.mjs', 'dock.css', 'results-adapter.mjs', 'word-lists.mjs', 'settings.mjs', 'cards.mjs', 'dictionaries.mjs', 'catalogue.mjs'])
    await copyFile(join(web, 'native-ui', name), join(src, 'native-ui', name));
  for (const name of ['volumeUp.svg', 'NOTICE.txt'])
    await copyFile(resolve(web, '../..', phonos, name), join(root, phonos, name));
  await symlink(join(web, 'node_modules'), join(src, 'node_modules'), 'junction');

  // With a release pair, this exercises its real deployed bytes. Without one,
  // ordinary offline CI still exercises the full production app/worker graph.
  const supplied = process.env.WIKIDICT_BINDGEN_WEB_DIR;
  const glue = supplied ? resolve(supplied) : join(root, 'glue');
  if (!supplied) {
    await mkdir(glue);
    await writeFile(join(glue, pair[0]), 'export default function init(){}');
    await writeFile(join(glue, pair[1]), Buffer.from([0, 97, 115, 109, 1, 0, 0, 0]));
  }
  const build = (...args) => exec(process.execPath, ['build.mjs', ...args], {cwd: src});
  const modules = join(src, 'native-ui');
  await rename(modules, modules + '-absent');
  await build(); // Stock packaging must not resolve or load native modules.
  await rename(modules + '-absent', modules);
  await build('--native-article', glue);
  const stock = join(out, 'web'), native = join(out, 'web-native');
  const legacyApp = await readFile(join(stock, 'app.js'), 'utf8');
  const nativeApp = await readFile(join(native, 'app.js'), 'utf8');
  const loader = './native-article/' + pair[0], legacy = 'Unsupported inline destination layout';
  assert.ok(legacyApp.includes(legacy) && !legacyApp.includes(loader));
  assert.ok(nativeApp.includes(loader) && !nativeApp.includes(legacy));
  assert.doesNotMatch(legacyApp, /mountSearchQuery|mountSearchResults|mountWordList|mountSettings|mountCards|mountChallenges|mountDictionaries|mountCatalogue/);
  assert.match(nativeApp, /mountSearchResults/);
  assert.match(nativeApp, /mountWordList/);
  assert.match(nativeApp, /mountSettings/);
  assert.match(nativeApp, /mountCards/);
  assert.match(nativeApp, /mountChallenges/);
  assert.match(nativeApp, /\bmountDictionaries\b/);
  assert.match(nativeApp, /\bmountCatalogue\b/);
  for (const app of [legacyApp, nativeApp])
    assert.doesNotMatch(app, /\b__WIKIDICT_(?:DICTIONARIES|CATALOGUE)_API__\b/);
  assert.doesNotMatch(nativeApp, /Download the individual \.wikblb/);
  assert.doesNotMatch(nativeApp, /Your answer|Scramble is unavailable in this browser/);
  assert.doesNotMatch(nativeApp, /Recall the meaning, then tap to reveal\./);
  assert.doesNotMatch(nativeApp, /Questions per round|Remember words|Start folded/);
  assert.doesNotMatch(nativeApp, /Bookmark a word to keep it here\.|Words you open will appear here\./);
  assert.doesNotMatch(nativeApp, /Search your dictionaries/); // legacy query widget
  const stockHtml=await readFile(join(stock,'index.html'),'utf8');
  assert.equal(stockHtml,await readFile(join(web,'index.html'),'utf8'));
  assert.equal((stockHtml.match(/<button data-page=/g)||[]).length,5);
  const nativeHtml=await readFile(join(native,'index.html'),'utf8');
  assert.doesNotMatch(nativeHtml,/data-page=/);
  assert.match(nativeHtml,/<nav id="dock"[^>]*data-native-dock="pending"><\/nav>/);
  assert.ok(!(await readdir(stock)).includes('native-article'));
  assert.deepEqual(await readFile(join(stock, 'import-worker.js')), await readFile(join(native, 'import-worker.js')));
  assert.deepEqual((await readdir(join(native, 'native-article'))).sort(), pair);
  for (const name of pair)
    assert.deepEqual(await readFile(join(native, 'native-article', name)), await readFile(join(glue, name)));
  if (supplied) {
    // Parse only the exact staged ESM when using genuine glue. The init-only
    // fixture above checks packaging, not the bindgen provider ABI.
    const staged = join(native, 'native-article');
    const {metafile} = await parseModule({absWorkingDir: staged, entryPoints: [pair[0]],
      bundle: false, write: false, format: 'esm', metafile: true});
    const exports = Object.values(metafile.outputs).flatMap(output => output.exports);
    for (const name of ['mountDictionaries','mountCatalogue'])
      assert.ok(exports.includes(name), 'Genuine glue exports '+name);
  }

  // A real live consumer, added to the actual entry in the disposable tree,
  // must trip the unchanged product gate, not merely fail to resolve a module.
  await rename(native, join(out, 'accepted'));
  await appendFile(join(src, 'app.js'), '\naddEventListener("legacy-control", () => revealFragment(document.body, location.hash));\n');
  await assert.rejects(() => build('--native-article', glue), error => {
    assert.equal(error.code, 1);
    assert.match(error.stderr, /Legacy article renderer is reachable in the native app/);
    return true;
  });
  assert.deepEqual((await readdir(out)).sort(), ['accepted', 'web']);
});
