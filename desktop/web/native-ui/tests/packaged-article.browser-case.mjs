// Serve a built native Web package, then pass its loopback index URL to this
// script, or call checkPackagedArticle on an existing fresh Playwright page.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';

const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const named = name => ({name, exact:true});
const nativeButtons = 'button:enabled[data-native-ui-action]';
const unclassified = '1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6.wikblb';
const english = 'ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb';
const negative = 'Legacy format abbreviation control';

// Somali Wiktionary: the default fixture copies the header [0,23) and the
// two entire original record frames [1127429,1127724), [2445385,2445502)
// from the decompressed Unclassified member. No DPR is rebuilt. somaliMember
// optionally selects the original, complete XZ file that supplied these bytes.
export async function checkPackagedArticle(page, indexURL, {somaliMember, onScene} = {}) {
  const index = new URL(indexURL);
  assert.ok(/^https?:$/.test(index.protocol) && ['localhost', '127.0.0.1', '[::1]'].includes(index.hostname));
  assert.ok(index.pathname.endsWith('/index.html') && !index.search && !index.hash && !index.username && !index.password);
  const files = [
    [new URL('../../../tests/fixtures/abbreviation-interop/languages/' + english, import.meta.url),
      english, 'aa63a97f00aa71aa1f171c24902dffdea264b98b17b2ba6c50f6ce48e9f43d30'],
    somaliMember ? [somaliMember, unclassified + '.xz', 'a323b321bc1259f31cf520f135650ebad8fcf2fe5fd0367f22efe2809edf45e5']
      : [new URL('./ilmo-cunug.wikblb', import.meta.url), unclassified, '85ad430424d88ddebe65b4abe4a0fea3340e12f0beb5f8e102fe7dd091259be2'],
  ];
  const glue = new URL('native-article/wikidict_web_native_ui.js', index).href;
  const wasm = new URL('native-article/wikidict_web_native_ui_bg.wasm', index).href;
  const loads = [], errors = [];
  const record = r => { if (r.url() === glue || r.url() === wasm) loads.push(r); };
  const error = e => errors.push(e.message);
  const context = page.context();
  assert.equal(context.pages().length, 1, 'use a fresh, isolated single-page context');
  assert.equal(context.pages()[0], page);
  const entry = page.locator('#entry');
  const host = entry.locator(':scope > div > header + div');
  const pager = entry.getByRole('navigation', {name:'Article pages', includeHidden:true});
  const status = entry.getByRole('status');
  const link = host.getByRole('button', named('cunug')).and(host.locator(nativeButtons));
  const open = async title => {
    await page.getByRole('button', named('Search')).click();
    await page.getByRole('searchbox', named('Find a word')).fill(title);
    await page.locator('#matches').getByRole('button', named('Open ' + title)).click();
  };
  const mounted = async (title, state) => {
    await entry.locator('header').getByRole('heading', {...named(title), level:1, includeHidden:true}).waitFor({state:'attached'});
    await page.locator('#entry[data-native-article="' + state + '"]').waitFor();
    assert.equal(await entry.locator('header h1').innerText(), title);
    assert.equal(await entry.locator('.compiled-table-flow, .compiled-entry').count(), 0);
  };
  const unsupported = async (title, reason) => {
    await mounted(title, 'unsupported');
    assert.equal(await status.innerText(), 'Native article unsupported: Unsupported decoded entry: ' + reason);
    assert.equal(await pager.count(), 1);
    assert.equal(await host.count(), 1);
    assert.ok(await pager.isHidden() && await host.isHidden());
    assert.equal(await host.evaluate(el => el.childNodes.length), 0);
    assert.equal(await entry.locator(nativeButtons).count(), 0);
  };
  const source = async () => {
    await mounted('ilmo', 'native');
    // This fixture fits completely at the reference viewport. The live status
    // stays mounted for errors, but there is no second page to announce.
    assert.equal(await status.textContent(), '');
    assert.equal(await pager.count(), 1);
    assert.ok(await pager.isHidden());
    for (const name of ['Previous page', 'Next page'])
      assert.ok(await pager.getByRole('button', {name, exact:true, includeHidden:true}).isDisabled());
    assert.ok(await host.locator(':scope > :only-child').isVisible());
    await host.getByText('Unclassified', {exact:true}).waitFor();
    await link.waitFor();
    const toolbar = await entry.locator('.word-actions').boundingBox();
    const language = await entry.locator('.entry-language').boundingBox();
    assert.ok(toolbar && language && toolbar.y === language.y, 'stock toolbar and language share a top edge');
    assert.equal(await entry.getByRole('button', named('Find a word')).count(), 0);
  };

  context.on('response', record);
  page.on('pageerror', error);
  try {
    await page.goto(index.href);
    await page.getByRole('heading', named('Dictionaries')).waitFor();
    const installed = page.locator('#panel .word-row');
    assert.equal(await installed.count(), 0, 'refuse a nonempty user library');
    for (const [i, [path, name, digest]] of files.entries()) {
      const buffer = await readFile(path);
      assert.equal(sha(buffer), digest, 'fixture drift: ' + name);
      await page.locator('#file').setInputFiles({name, mimeType:'application/octet-stream', buffer});
      await installed.nth(i).waitFor();
    }
    await open(negative);
    await unsupported(negative, 'Organization');
    await onScene?.('unsupported-before');
    const find = entry.getByRole('button', named('Find a word'));
    await find.focus();
    await find.press('Enter');
    const query = page.getByRole('searchbox', named('Find a word'));
    await query.waitFor();
    assert.ok(await query.evaluate(el => el === document.activeElement));


    await open('ilmo');
    await source();
    // Reflow the real three-row article to two 48px rows, then back. The
    // focused native link is not in the retained range after the shrink.
    await link.focus();
    assert.ok(await link.evaluate(el=>el===document.activeElement));
    const viewport = await page.evaluate(() => ({width:innerWidth, height:innerHeight}));
    await page.setViewportSize({...viewport, height:176});
    await entry.getByText('Rows 1–2 of 3.', {exact:true}).waitFor();
    assert.equal(await link.count(),0);
    assert.ok(await entry.evaluate(el=>el===document.activeElement));
    const next = pager.getByRole('button', named('Next page'));
    const previous = pager.getByRole('button', named('Previous page'));
    assert.ok(await pager.isVisible() && await previous.isDisabled() && await next.isEnabled());
    await next.press('Enter');
    await entry.getByText('Rows 3–3 of 3.', {exact:true}).waitFor();
    assert.ok(await previous.isEnabled() && await next.isDisabled());
    assert.ok(await previous.evaluate(el => document.activeElement === el));
    // A second physical key must work without Playwright focusing Previous.
    await page.keyboard.press('Enter');
    await entry.getByText('Rows 1–2 of 3.', {exact:true}).waitFor();
    assert.ok(await next.evaluate(el => document.activeElement === el));
    await page.setViewportSize(viewport);
    await pager.waitFor({state:'hidden'});
    assert.ok(await entry.evaluate(el => document.activeElement === el));
    await source();
    await link.scrollIntoViewIfNeeded();
    await onScene?.('linked-source');
    await link.click();
    await unsupported('cunug', 'Destination');
    await onScene?.('linked-target');
    assert.equal(await entry.getByRole('button', named('Find a word')).count(), 0);
    await entry.getByRole('button', named('Back')).click();
    await source();
    await onScene?.('source-after-back');

    // A real, already-mounted native action loses its widget when the host
    // has no drawable width. The surviving entry (not body) owns the error.
    await link.focus();
    assert.ok(await link.evaluate(el=>el===document.activeElement));
    await host.evaluate(el=>{el.style.width='0px';});
    await mounted('ilmo','error');
    assert.ok(await host.isHidden() && await pager.isHidden());
    assert.match(await status.innerText(),/visible, nonempty page area/);
    assert.ok(await entry.evaluate(el=>el===document.activeElement));

    await open(negative);
    await unsupported(negative, 'Organization');
    await onScene?.('unsupported-after');
    for (const url of [glue, wasm]) assert.ok(loads.some(r => r.url() === url), 'package did not load ' + url);
    for (const r of loads) {
      assert.ok(r.ok() && !r.fromServiceWorker(), 'unexpected response for ' + r.url());
      if (r.url() === wasm) assert.match(r.headers()['content-type'] ?? '', /^application\/wasm\b/i);
    }
    assert.deepEqual(errors, []);
  } finally {
    context.off('response', record);
    page.off('pageerror', error);
  }
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  assert.equal(process.argv.length, 3, 'usage: node packaged-article.browser-case.mjs <served package index.html URL>');
  const {chromium} = await import('playwright');
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM, headless:true});
  try {
    const context = await browser.newContext({viewport:{width:960,height:800}, deviceScaleFactor:1,
      colorScheme:'light', reducedMotion:'reduce', locale:'en-US', serviceWorkers:'block'});
    const origin = new URL(process.argv[2]).origin;
    await context.route('**/*', r => new URL(r.request().url()).origin === origin ? r.continue() : r.abort());
    const page = await context.newPage();
    page.setDefaultTimeout(10000);
    await checkPackagedArticle(page, process.argv[2]);
  } finally { await browser.close(); }
}
