import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {chromium} from 'playwright';

// tiwiktionary-20261001 page 1970, revision 8697, published Unclassified frame.
const fixture = new URL('./testdata/ti-saturday.dpr', import.meta.url);
const payload = Array.from(await readFile(fixture));
const browser = await chromium.launch({
  executablePath: process.env.CHROMIUM || '/opt/brave-bin/brave',
  args: ['--no-sandbox'],
});
try {
  const page = await browser.newPage();
  await page.route('**/*', async route => {
    const {origin, pathname} = new URL(route.request().url());
    if (origin !== 'http://reader.test') return route.abort();
    if (pathname === '/') return route.fulfill({contentType: 'text/html', body: '<meta charset="utf-8"><main></main>'});
    if (!/^\/[\w-]+\.js$/.test(pathname)) return route.abort();
    const body = await readFile(new URL('.' + pathname, import.meta.url));
    return route.fulfill({contentType: 'text/javascript', body});
  });
  await page.goto('http://reader.test/');
  const result = await page.evaluate(async bytes => {
    const {decode} = await import('/blob.js');
    const {renderEntry, spans} = await import('/renderer.js');
    const entry = decode(Uint8Array.from(bytes), {title: 'ቀዳም', language: 'Unclassified'});
    const main = document.querySelector('main');
    main.append(renderEntry(entry, () => {}, {collapseOtherSections: false}));
    const paragraph = main.querySelector('.paragraph .body');
    const layout = document.createElement('p');
    const separator = {kind: 'line_break', text: '', trail: ''};
    layout.append(spans([separator, {kind: 'text', text: 'a'}, separator, separator,
      {kind: 'text', text: 'b'}, separator]));
    main.append(layout);
    const authored = {kind: 'line_break', text: '\n', trail: ''};
    const boundary = document.createElement('p');
    boundary.append(spans([authored, {kind: 'text', text: 'edge'}, authored, separator]));
    main.append(boundary);
    return {
      boundaryBreaks: boundary.querySelectorAll('br').length,
      text: paragraph.innerText,
      breaks: paragraph.querySelectorAll('br').length,
      layoutText: layout.innerText,
    };
  }, payload);
  // The dated entry separates the lemma and translation heading with <br> <br>.
  assert.deepEqual(result, {
    text: 'ትግርኛ: ቀዳም\n\nተርጓሚ\nእንግሊዝኛ: Saturday',
    breaks: 3,
    boundaryBreaks: 2,
    layoutText: 'a\nb',
  });
} finally {
  await browser.close();
}
