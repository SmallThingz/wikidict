import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {chromium} from 'playwright';
import {verifyHeadingContentDestination} from './heading-content-destination-controls.mjs';

const fixture = JSON.parse(await readFile(new URL('./testdata/za-heading-destinations.json', import.meta.url)));
const browser = await chromium.launch({
  executablePath: process.env.CHROMIUM || '/opt/brave-bin/brave',
  headless: true,
  args: ['--no-sandbox'],
});
try {
  const page = await browser.newPage();
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  // Load the same native ES modules and stylesheet as the reader without a network server.
  const origin = 'https://reader.test';
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/') {
      return route.fulfill({contentType: 'text/html', body: '<meta charset="utf-8"><link rel="stylesheet" href="/style.css"><main class="entry"></main>'});
    }
    const file = url.pathname.slice(1);
    if (!/^[\w-]+\.js$/.test(file) && file !== 'style.css' && file !== 'reader.ttf') return route.abort();
    const contentType = file.endsWith('.js') ? 'text/javascript' : file.endsWith('.css') ? 'text/css' : 'font/ttf';
    await route.fulfill({contentType, body: await readFile(new URL(file, import.meta.url))});
  });
  await page.goto(origin);
  for (const width of [390, 1000]) {
    await page.setViewportSize({width, height: 720});
    for (const row of fixture.records) {
      const bytes = Buffer.from(row.payload_b64, 'base64');
      assert.equal(createHash('sha256').update(bytes).digest('hex'), row.sha256);
      await page.evaluate(async row => {
        const bytes = Uint8Array.from(atob(row.payload_b64), character => character.charCodeAt(0));
        const {decode} = await import('/blob.js');
        const {renderEntry, revealFragment} = await import('/renderer.js');
        const entry = decode(bytes, {
          kind: 'language', title: row.title, language: row.language, language_code: row.code,
        });
        document.querySelector('.entry').replaceChildren(renderEntry(entry, () => {}));
        window.revealFragment = revealFragment;
        await document.fonts.ready;
      }, row);
      await verifyHeadingContentDestination(page, {generated: row.heading, expectedAuthor: row.author});
      assert.equal(await page.evaluate(() => document.activeElement.id), row.heading);
      const links = await page.locator('.entry [id="toc"] a').evaluateAll(anchors =>
        anchors.map(a => [a.textContent, a.getAttribute('href')]));
      assert.deepEqual(links, row.links);
    }
  }
  assert.deepEqual(errors, []);
} finally {
  await browser.close();
}
