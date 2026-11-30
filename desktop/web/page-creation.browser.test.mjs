import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {chromium} from 'playwright';
import {createFormPresentation, sourceFormCases} from './page-creation-fixtures.mjs';
import {dictionaryBlob} from './alias-fixtures.mjs';
import {buildIndex, RawSource} from './blob.js';
import {collections, exact, readEntry} from './library.js';

const origin = 'http://reader.test';
const documentHTML = '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><link rel="stylesheet" href="/style.css"><main id="entry"></main>';
const browser = await chromium.launch({
  executablePath: process.env.CHROMIUM || '/opt/brave-bin/brave', headless: true,
  args: ['--no-sandbox', '--disable-dev-shm-usage', '--disable-background-networking'],
});
try {
  const context = await browser.newContext({serviceWorkers: 'block'});
  const navigation = [];
  await context.route('**/*', async route => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.origin === origin) {
      if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: documentHTML});
      const file = url.pathname.slice(1);
      const contentType = file === 'style.css' ? 'text/css' : file === 'reader.ttf' ? 'font/ttf' :
        /^[a-z][a-z-]*\.js$/.test(file) ? 'text/javascript' : null;
      if (!contentType) return route.abort();
      return route.fulfill({contentType, body: await readFile(new URL(file, import.meta.url))});
    }
    if (!request.isNavigationRequest()) return route.abort();
    navigation.push({url: request.url(), method: request.method()});
    await route.fulfill({contentType:'text/html', body:'<!doctype html><title>Editor destination</title>'});
  });
  const page = await context.newPage();
  page.setDefaultTimeout(8000);
  await page.goto(origin);
  await page.evaluate(async () => { window.Reader = await import('/renderer.js'); });
  for (const fixture of sourceFormCases) {
    const {edition, title, control} = fixture;
    const emitted = createFormPresentation(control, {cell: fixture.cell});
    const source = new RawSource(new Blob([dictionaryBlob(7, [[title, emitted]])]));
    const dictionaries = [{
      id: edition,
      name: edition + '-20261001-supplemental.wikblb',
      ...await buildIndex(source),
    }];
    const hit = exact(collections(dictionaries), {title, context: edition});
    const entry = await readEntry(dictionaries, hit, (_, row) => source.read(row.offset, row.length));
    assert.equal(entry.source_edition, edition);
    for (const [width, key] of [[320, true], [1000, false]]) {
      await page.setViewportSize({width,height:700});
      await page.evaluate(entry => {
        const root = document.getElementById('entry');
        root.replaceChildren(Reader.renderEntry(entry, () => { throw Error('Unexpected dictionary navigation'); }));
      }, entry);
      const form = page.locator('form.compiled-page-creation');
      const titleInput = form.getByRole('textbox', {name: control.title_label || control.button_label, exact:true});
      const button = form.getByRole('button', {name:control.button_label,exact:true});
      assert.equal(await form.count(), 1);
      assert.equal(await form.evaluate(el => !!el.closest('td')), fixture.cell === true);
      const fields = await form.evaluate(el => {
        const title = el.elements.namedItem('title');
        return {
          method:el.method, action:el.getAttribute('action'), hiddenAction:el.elements.namedItem('action').value,
          direction:title.getAttribute('dir'), size:title.size, required:title.required,
          placeholder:title.getAttribute('placeholder'), background:el.style.backgroundColor,
          separateLine:el.elements.namedItem('create').getBoundingClientRect().top >= title.getBoundingClientRect().bottom,
          centered:Math.abs((title.getBoundingClientRect().left + title.getBoundingClientRect().right) -
            (el.getBoundingClientRect().left + el.getBoundingClientRect().right)) < 3,
          buttonFitsLabel:el.elements.namedItem('create').getBoundingClientRect().width < el.getBoundingClientRect().width,
          fits:el.scrollWidth<=el.clientWidth+1 && el.getBoundingClientRect().right<=document.documentElement.clientWidth+1,
        };
      });
      assert.equal(fields.method, 'get');
      assert.equal(fields.action, control.action_url);
      assert.equal(fields.hiddenAction, 'edit');
      assert.equal(fields.direction, control.direction ?? null);
      assert.equal(fields.placeholder, control.placeholder ?? null);
      assert.equal(fields.size, control.size_chars);
      assert.equal(fields.required, control.required);
      if (!fields.fits) {
        const bounds = await form.evaluate(el => {
          const boxes = [];
          for (let node = el; node; node = node.parentElement) {
            const {left, right} = node.getBoundingClientRect();
            boxes.push([node.tagName, node.className, left, right, node.clientWidth, node.scrollWidth]);
          }
          return boxes;
        });
        assert.fail(title+' viewport '+width+' layout '+JSON.stringify(bounds));
      }
      assert.ok(fields.buttonFitsLabel, title+' button width');
      assert.ok(fields.separateLine && fields.centered, title+' input and button layout');
      if (control.background) {
        const rgb = [1,3,5].map(i => Number.parseInt(control.background.slice(i,i+2),16));
        assert.equal(fields.background, 'rgb('+rgb.join(', ')+')');
      } else {
        assert.equal(fields.background, '');
      }
      assert.equal(await titleInput.evaluate(input=>input.validity.valueMissing), control.required);
      if (control.required) {
        const submitted = await form.evaluate(el => {
          let invalid = false;
          el.addEventListener('invalid', () => { invalid = true; }, {capture: true, once: true});
          el.requestSubmit(el.elements.namedItem('create'));
          return !invalid;
        });
        assert.equal(submitted, false);
      }
      const value = 'ሐ ހުޅު &title=other#section +%?';
      await titleInput.fill(value);
      const open = context.waitForEvent('page');
      if (key) await titleInput.press('Enter'); else await button.click();
      const destination = await open;
      await destination.waitForLoadState('domcontentloaded');
      const url = new URL(destination.url());
      assert.equal(url.origin+url.pathname, control.action_url);
      assert.deepEqual([...url.searchParams], [['action','edit'], ['title',value], ['create',control.button_label]]);
      assert.equal(url.hash, '');
      assert.equal(await destination.evaluate(()=>window.opener===null),true);
      assert.deepEqual(navigation.at(-1),{method:'GET',url:url.href});
      await destination.close();
      console.log(JSON.stringify({page:fixture.page, revision:fixture.revision, viewport:width, submit:key?'Enter':'click', matched:true}));
    }
  }
  assert.equal(navigation.length, 2*sourceFormCases.length);
  await context.close();
} finally {
  await browser.close();
}
