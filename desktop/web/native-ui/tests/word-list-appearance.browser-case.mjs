// Compare served stock and native builds. Use real lookup text but seed only
// the saved/history metadata in new, disposable profiles: no dictionary import.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {entryClue} from '../../preview.js';

const sha = b => createHash('sha256').update(b).digest('hex');
const fixtures = [
  ['src/encoder/testdata/ur-lexical66', 'urwiktionary', 'a99ee2d1c43f04f545fac689c32efc86b78e1dd1dddc783f152739c4def7cb85'],
  ['src/encoder/testdata/mg-karbord-etymology210', 'mgwiktionary', '0f408c810ad6f1a1fbb1be9dfeff674eead240d2d7d4d65fc461fc11fdfc22da'],
  ['tools/testdata/ps-linked-peer200', 'pswiktionary', 'acf054e418c0954bb0e5409caa66ab1c65fffab6d4706ba4c7bbfbdc353e178a'],
];

async function storedWords() {
  return Promise.all(fixtures.map(async ([dir, edition, pin]) => {
    const bytes = await readFile(new URL('../../../../compiler/'+dir+'/reader.json',import.meta.url));
    assert.equal(sha(bytes),pin);
    const [entry] = JSON.parse(bytes).entries;
    const {title,kind,language} = entry, clue = entryClue(entry);
    assert.ok(title && language && clue);
    return {title,kind,language,clue,source_edition:edition,raw_key:title,dictionary:edition,context:edition};
  }));
}

async function seed(words) {
  const worker = new Worker('./import-worker.js',{type:'module'});
  let id = 0;
  function call(type,args) {
    return new Promise((resolve,reject) => {
      const timeout = setTimeout(()=>reject(Error('Worker timeout: '+type)),10000);
      worker.onmessage = ({data}) => {
        clearTimeout(timeout);
        if (data.id !== id || data.error) reject(Error(data.error || 'Wrong worker reply'));
        else resolve(data.value);
      };
      worker.onerror = event => {clearTimeout(timeout); reject(Error(event.message));};
      worker.postMessage({id:++id,type,args});
    });
  }
  try {
    const existing = await call('state');
    if ((await call('list')).length || existing.saved?.length || existing.history?.length)
      throw Error('Expected an empty disposable library');
    await call('saveState',{...existing,saved:words,history:[...words].reverse()});
  } finally {worker.terminate();}
}

export async function compareWordListAppearance(browser, stock, native) {
  const words = await storedWords(), result = {};
  for (const [width,colorScheme] of [[390,'light'],[1030,'dark']]) {
    const reference = {};
    for (const [isNative,url] of [[false,stock],[true,native]]) {
      const root = new URL(url);
      assert.ok(['http:','https:'].includes(root.protocol) && ['localhost','127.0.0.1','[::1]'].includes(root.hostname)
        && root.pathname.endsWith('/index.html') && !root.search && !root.hash && !root.username && !root.password);
      const context = await browser.newContext({viewport:{width,height:800},colorScheme,deviceScaleFactor:1,
        reducedMotion:'reduce',locale:'en-US',serviceWorkers:'block'});
      try {
        await context.route('**/*', r=>new URL(r.request().url()).origin === root.origin ? r.continue() : r.abort());
        const page = await context.newPage(); page.setDefaultTimeout(10000);
        await page.goto(root.href);
        await page.getByRole('heading',{name:'Dictionaries',exact:true}).waitFor();
        await page.evaluate(seed,words);
        await page.reload();
        await page.getByRole('heading',{name:'Dictionaries',exact:true}).waitFor();
        const dock = page.locator(isNative?'#dock[data-native-dock=ready]':'#dock:not([data-native-dock])');
        await dock.waitFor();
        for (const label of ['Saved','History']) {
          const tab = dock.getByRole('button',{name:label,exact:true});
          await tab.focus(); await page.keyboard.press('Enter');
          const panel = page.locator('#panel'), rows = panel.locator('.word-row');
          const order = label === 'History' ? [...words].reverse() : words;
          await rows.nth(order.length-1).waitFor();
          assert.equal(await rows.count(),order.length);
          assert.equal(await panel.locator('[data-native-word-list]').count(),isNative?1:0);
          for (const [i,hit] of order.entries()) {
            const open = rows.nth(i).getByRole('button',{name:'Open '+hit.title,exact:true});
            assert.equal(await open.getAttribute('aria-description'),hit.language+' · '+
              hit.source_edition.slice(0,-10)+'.wiktionary.org. '+hit.clue);
            assert.ok(await open.getByText(hit.clue,{exact:true}).isVisible());
          }
          const middle = rows.nth(1);
          await middle.getByRole('button',{name:'Open '+words[1].title,exact:true}).focus();
          await page.keyboard.press('Tab');
          assert.ok(await middle.getByRole('button',{name:'Remove '+words[1].title,exact:true}).evaluate(el=>el===document.activeElement));
          await page.mouse.move(0,0);
          await page.evaluate(()=>document.fonts.ready.then(()=>undefined));
          const pixels = sha(await panel.screenshot({animations:'disabled',caret:'hide'}));
          if (!isNative) reference[label] = pixels;
          else assert.equal(pixels,reference[label],label+' differs from stock at '+width);
        }
      } finally {await context.close();}
    }
    result[width] = reference;
  }
  return result;
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  assert.equal(process.argv.length,4,'usage: node word-list-appearance.browser-case.mjs STOCK_INDEX_URL NATIVE_INDEX_URL');
  const {chromium} = await import('playwright');
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try {console.log(await compareWordListAppearance(browser,...process.argv.slice(2)));}
  finally {await browser.close();}
}
