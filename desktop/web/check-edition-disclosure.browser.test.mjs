import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {chromium} from 'playwright';
import {openPublicationIndex} from './check-edition-publication.mjs';
import {collections, exact, readEntry} from './library.js';

test('Italian translations are keyboard reachable and included in the expanded edition scan', async t => {
  const fixture = new URL('../tests/fixtures/it-cediglia-disclosure/', import.meta.url);
  const {files} = JSON.parse(await readFile(new URL('manifest.json', fixture)));
  const authored = await readFile(new URL('authored.json', fixture));
  assert.equal(createHash('sha256').update(authored).digest('hex'), files['authored.json'].sha256);
  const {entry:identity, translations, translation_disclosure:labels} = JSON.parse(authored);
  const [name] = Object.keys(files).filter(key => key.endsWith('.wikblb'));
  const {source, index} = await openPublicationIndex(fileURLToPath(fixture), name, {
    size:files[name].bytes, sha256:files[name].sha256
  });
  const member = {...index, source, name, id:name};
  const hit = exact(collections([member]), {title:identity.title, context:name});
  const entry = await readEntry([member], hit, (owner, row) => owner.source.read(row.offset, row.length));
  assert.equal(entry.language_code, identity.language_code);

  const browser = await chromium.launch({executablePath:process.env.CHROMIUM || '/opt/brave-bin/brave', headless:true});
  t.after(() => browser.close());
  const page = await browser.newPage({viewport:{width:480, height:780}});
  const origin = 'https://reader.test';
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/') return route.fulfill({contentType:'text/html',
      body:'<!doctype html><meta charset=utf-8><link rel=stylesheet href=/style.css><main class="entry"></main>'});
    const file = url.pathname.slice(1);
    if (!/^[\w-]+\.js$/.test(file) && !['style.css','reader.ttf'].includes(file)) return route.abort();
    const contentType = file.endsWith('.js') ? 'text/javascript' : file.endsWith('.css') ? 'text/css' : 'font/ttf';
    return route.fulfill({contentType, body:await readFile(new URL(file, import.meta.url))});
  });
  await page.goto(origin);
  await page.evaluate(async entry => {
    const {renderEntry} = await import('/renderer.js');
    window.actions = [];
    document.querySelector('main').append(renderEntry(entry, target => window.actions.push(target)));
    for (const detail of document.querySelectorAll('details')) detail.open = true;
  }, entry);

  const toggle = page.locator('button.compiled-container-disclosure');
  const translation = page.getByRole('link', {name:translations[0].word_target, exact:true});
  await toggle.focus();
  for (const [key, label, open] of [[null,labels.open_label,false], ['Enter',labels.close_label,true],
                                    ['Space',labels.open_label,false]]) {
    if (key) await page.keyboard.press(key);
    assert.equal(await toggle.getAttribute('aria-expanded'), String(open));
    assert.equal(await toggle.innerText(), label);
    assert.ok(await toggle.evaluate(button => button === document.activeElement));
    assert.equal(await translation.count(), Number(open));
  }
  const result = await page.evaluate(async entry => {
    const {expandArticleForInspection, entryTextProblems} = await import('/check-edition-text.js');
    const main = document.querySelector('main');
    expandArticleForInspection(main);
    return entryTextProblems(entry, main.innerText, main.querySelectorAll('p').length);
  }, entry);
  assert.equal(result.missingTextCandidates, undefined, JSON.stringify(result));
  assert.equal(await translation.count(), 1);
  assert.deepEqual(await page.evaluate(() => window.actions), []);
  await translation.focus();
  await page.keyboard.press('Enter');
  assert.deepEqual(await page.evaluate(() => window.actions), [translations[0].word_target]);
});
