import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {chromium} from 'playwright';
import {verifyHeadingContentDestination} from './heading-content-destination-controls.mjs';

const fixture = JSON.parse(await readFile(new URL('./testdata/za-heading-destinations.json', import.meta.url)));

async function verifyCompleteHeadingRuns(page, row) {
  // Derived capability controls use the retained decoded owner. They do not
  // assert that these whitespace variants occurred on the captured source page.
  const results = await page.evaluate(async row => {
    const {decode} = await import('/blob.js');
    const {renderEntry, spans} = await import('/renderer.js');
    const bytes = Uint8Array.from(atob(row.payload_b64), character => character.charCodeAt(0));
    const retained = decode(bytes, {
      kind:'language', title:row.title, language:row.language, language_code:row.code,
    });
    const retainedBefore = JSON.stringify(retained);
    const original = retained.sections.find(section => section.heading_content_destination);
    if (!original) throw Error('Retained heading-content owner required');
    const leaf = text => ({kind:'text', text, target:'', trail:''});
    const cases = [
      {name:'whitespace-only', title:' \t', runs:[leaf(' \t')]},
      {name:'leading', title:'Owner', runs:[leaf(' \t'), leaf('Owner')]},
      {name:'trailing', title:'Owner', runs:[leaf('Owner'), leaf('\t ')]},
      {name:'both', title:'Owner', runs:[leaf(' \t'), leaf('Owner'), leaf(' \t')]},
      {name:'split', title:'Owner title', runs:[leaf(' '), leaf('Owner'), leaf(' '), leaf('title'), leaf('\t ')]},
      {name:'linked', title:'Owner', runs:[leaf(' '), {...leaf('Owner'), kind:'link', target:'Entry'}, leaf('\t ')]},
    ];
    const results = cases.map(spec => {
      const entry = structuredClone(retained), owner = structuredClone(original);
      owner.title = spec.title;
      owner.blocks = [structuredClone(original.blocks[0])];
      owner.blocks[0].spans = [...spec.runs, structuredClone(original.blocks[0].spans.at(-1))];
      entry.sections = [owner];
      const before = JSON.stringify(entry), actions = [];
      const main = document.querySelector('.entry');
      main.replaceChildren(renderEntry(entry, (...args) => actions.push(args), {collapseOtherSections:false}));
      const element = document.getElementById(owner.heading_content_destination);
      const expected = spec.runs.map(run => run.text + run.trail).join('');
      if (!element) throw Error('Missing authored owner');
      const text = element.textContent;
      const runTexts = [...element.childNodes].map(node => node.textContent).filter(text => text.length > 0);
      const links = [...element.querySelectorAll('a')];
      links.forEach(link => link.click());
      return {name:spec.name, expected, text, runTexts, expectedRuns:spec.runs.map(run => run.text + run.trail),
        structuralBreaks:element.querySelectorAll('br').length,
        ownerCount:[...main.querySelectorAll('[id]')].filter(node => node.id === owner.heading_content_destination).length,
        actions:actions.map(args => args[0]), linkLabels:links.map(link => link.textContent),
        unchanged:JSON.stringify(entry) === before};
    });
    const ordinary = document.createElement('div');
    ordinary.append(spans([leaf(' \t'), leaf('Owner'), leaf('\t ')]));
    return {results, retainedUnchanged:JSON.stringify(retained) === retainedBefore, ordinaryText:ordinary.textContent};
  }, row);
  assert.equal(results.retainedUnchanged, true);
  assert.equal(results.ordinaryText, 'Owner');
  for (const result of results.results) {
    assert.equal(result.text, result.expected, result.name);
    assert.deepEqual(result.runTexts, result.expectedRuns, result.name);
    assert.equal(result.structuralBreaks, 0, result.name);
    assert.equal(result.ownerCount, 1, result.name);
    assert.equal(result.unchanged, true, result.name);
    assert.deepEqual(result.linkLabels, result.name === 'linked' ? ['Owner'] : [], result.name);
    assert.deepEqual(result.actions, result.name === 'linked' ? ['Entry'] : [], result.name);
  }
}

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
  const retainedOwner = fixture.records.find(row => row.author === 'toc');
  assert(retainedOwner, 'Retained full-content heading record required');
  const retainedBytes = Buffer.from(retainedOwner.payload_b64, 'base64');
  assert.equal(createHash('sha256').update(retainedBytes).digest('hex'), retainedOwner.sha256);
  await verifyCompleteHeadingRuns(page, retainedOwner);
  for (const width of [390, 1000]) {
    await page.setViewportSize({width, height: 720});
    const tail = await page.evaluate(async row => {
      const {decode} = await import('/blob.js');
      const {renderEntry} = await import('/renderer.js');
      const bytes = Uint8Array.from(atob(row.payload_b64), c => c.charCodeAt(0));
      const entry = decode(bytes, {kind:'language', title:row.title, language:row.language, language_code:row.code});
      const section = entry.sections.find(s => s.heading_content_destination === 'toc');
      const block = section.blocks[0];
      const file = 'Flag of Karakalpakstan.svg';
      entry.sections = [section];
      entry.media = [{file,kind:'image',caption:''}];
      section.level = block.level = 1;
      section.title = 'Qaraqalpaqsha (kaa)\n =';
      section.blocks = [block];
      block.spans = [
        {kind:'link',text:'',target:'File:'+file,image:{file,width_px:50}},
        {kind:'text',text:'Qaraqalpaqsha (kaa)',bold:true},
        block.spans.at(-1), {kind:'text',text:' ='},
      ];
      document.querySelector('.entry').replaceChildren(renderEntry(entry, () => {}));
      const owner = document.getElementById('toc');
      const suffix = owner.nextSibling;
      const range = document.createRange();
      range.selectNodeContents(suffix);
      return {text:suffix.textContent, outside:!owner.contains(suffix),
        below:range.getBoundingClientRect().top >= owner.getBoundingClientRect().bottom - 1,
        ownerHasTail:owner.textContent.includes('='), images:owner.querySelectorAll('img').length};
    }, retainedOwner);
    assert.deepEqual(tail, {text:' =',outside:true,below:true,ownerHasTail:false,images:1});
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
