import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {createHash} from 'node:crypto';
import {copyFile, mkdir, mkdtemp, readdir, readFile, rm, symlink, writeFile} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {tmpdir} from 'node:os';
import {dirname, join} from 'node:path';
import {test} from 'node:test';
import {fileURLToPath} from 'node:url';
import {promisify} from 'node:util';

const exec = promisify(execFile);
const web = fileURLToPath(new URL('../../', import.meta.url));
const esbuild = dirname(createRequire(import.meta.url).resolve('esbuild/package.json'));
const js = 'wikidict_web_native_ui.js', wasm = 'wikidict_web_native_ui_bg.wasm';
const emptyModule = Buffer.from([0, 97, 115, 109, 1, 0, 0, 0]);

// Same build.mjs and injected route, tiny app/worker inputs. The CLI only reads
// and packages the proposed JS/WASM; the test never imports or instantiates it.
async function workspace(t) {
  const root = await mkdtemp(join(tmpdir(), 'wikidict-glue-'));
  t.after(() => rm(root, {recursive: true, force: true}));
  const src = join(root, 'desktop/web'), out = join(root, 'desktop/build');
  const producer = join(out, 'producer/native-article');
  const modules = join(src, 'node_modules'), phonos = join(root, 'renderer/assets/phonos');
  for (const dir of [modules, phonos, producer, join(out, 'common')]) await mkdir(dir, {recursive: true});
  await symlink(esbuild, join(modules, 'esbuild'), 'junction');
  await symlink(join(web, 'native-ui'), join(src, 'native-ui'), 'junction');
  await copyFile(join(web, 'build.mjs'), join(src, 'build.mjs'));
  await copyFile(join(web, 'index.html'), join(src, 'index.html'));
  for (const file of ['style.css', 'reader.ttf', 'Newsreader-OFL.txt']) await writeFile(join(src, file), '');
  for (const file of ['NOTICE.txt', 'volumeUp.svg']) await writeFile(join(phonos, file), '');
  await writeFile(join(src, 'app.js'), 'export const route=__WIKIDICT_NATIVE_ARTICLE__, other=()=>import(globalThis.extraModuleURL);');
  await writeFile(join(src, 'import-worker.js'), 'export {};');
  await writeFile(join(producer, wasm), emptyModule);
  // Both producer and private deploy-stage assets are exactly two levels below
  // out. This is a real JS module visible to both static and populated glob imports.
  await writeFile(join(out, 'common/chunk-en.js'), 'export const value=1;');
  await writeFile(join(producer, 'part-en.js'), 'export const value=2;'); // NOT deployed
  return {out, producer, run: () => exec(process.execPath, ['build.mjs', '--native-article', producer], {cwd: src})};
}

const refusals = [
  ['runtime specifier', 'export const load=path=>import(path);', /argument is not a string literal/],
  ['populated staged glob', 'export const load=k=>import(`../../common/chunk-${k}.js`);',
    /Expected a single wasm-bindgen JS module with no dependencies/],
  ['static edge to real module', 'import {value} from "../../common/chunk-en.js"; export default value;',
    /unexpected dependency: \.\.\/\.\.\/common\/chunk-en\.js/],
  ['source match omitted from stage', 'export const load=k=>import(`./part-${k}.js`);',
    /(?:\[ERROR\]|ERROR:)[^\n]*glob pattern[^\n]*part-[^\n]*did not match any files/],
  ['empty even at source', 'export const load=k=>import(`./absent-${k}.js`);',
    /(?:\[ERROR\]|ERROR:)[^\n]*glob pattern[^\n]*absent-[^\n]*did not match any files/],
];
for (const [label, glue, reason] of refusals) {
  test('native glue package refuses ' + label + ' without publication', async t => {
    const {out, producer, run} = await workspace(t);
    await writeFile(join(producer, js), glue);
    await assert.rejects(run, error => {
      assert.equal(error.code, 1);
      assert.match(error.stderr.replace(/\x1b\[[\d;]*m/g, ''), reason);
      return true;
    });
    assert.deepEqual((await readdir(out)).sort(), ['common', 'producer']);
  });
}

const reference = process.env.WIKIDICT_BINDGEN_WEB_REFERENCE;
test('packages standalone ' + (reference ? 'wasm-bindgen 0.2.106 reference' : 'ES module') +
     ' verbatim without restricting app imports', async t => {
  const {out, producer, run} = await workspace(t);
  // Optional upstream crates/cli/tests/reference/targets-target-web.js, offline
  // and hash-pinned. Never check generated code into the application repository.
  const glue = reference ? await readFile(reference) : Buffer.from(
    'throw Error("packaging must not evaluate glue");export default async function({module_or_path}){return module_or_path;}');
  if (reference) assert.equal(createHash('sha256').update(glue).digest('hex'),
    '60b50a0c89712d637cabe2e7fab85dcc4bbd5811c3eae9c4e775e9ae94fb839a');
  await writeFile(join(producer, js), glue);
  await run();
  const target = join(out, 'web-native'), assets = join(target, 'native-article');
  assert.deepEqual((await readdir(assets)).sort(), [js, wasm]);
  assert.deepEqual(await readFile(join(assets, js)), glue);
  assert.deepEqual(await readFile(join(assets, wasm)), emptyModule);
  const app = await readFile(join(target, 'app.js'), 'utf8');
  assert.ok(app.includes('./native-article/' + js));
  assert.match(app, /\bimport\(globalThis\.extraModuleURL\)/);
});
