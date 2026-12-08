import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {chromium} from 'playwright';
import {openPublicationIndex} from './check-edition-publication.mjs';
import {collections, exact, readEntry} from './library.js';

async function readerPage(t) {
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
  return page;
}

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

  const page = await readerPage(t);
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

test('Tagalog table audit includes mutually exclusive rows and preserves genuine diagnostics', async t => {
  const root = new URL('../../android/app/src/androidTest/assets/tl-society/', import.meta.url);
  const name = 'disclosure.wikblb.xz';
  const {source, index} = await openPublicationIndex(fileURLToPath(root), name, {
    size:2832, sha256:'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918'
  });
  const member = {...index, source, name, id:name};
  const hit = exact(collections([member]), {title:'समाज', context:name});
  const entry = await readEntry([member], hit, (owner, row) => owner.source.read(row.offset, row.length));
  const page = await readerPage(t);
  const observed = await page.evaluate(async entry => {
    const {renderEntry} = await import('/renderer.js');
    const {expandArticleForInspection, entryTextProblems} = await import('/check-edition-text.js');
    const main = document.querySelector('main'), actions = [];
    const key = 'wikidict.visibility.' + JSON.stringify(['tlwiktionary','inflection']);
    localStorage.setItem(key, 'false');
    main.append(renderEntry({...entry, source_edition:'tlwiktionary'}, target => actions.push(target)));
    for (const detail of main.querySelectorAll('details')) detail.open = true;
    const buttons = [...main.querySelectorAll('.table-disclosure-header > .table-disclosure > button')];
    const problems = extra => entryTextProblems(entry, main.innerText, main.querySelectorAll('p,td').length, extra);
    const before = problems();
    const alternate = expandArticleForInspection(main);
    return {before, expanded:problems(), combined:problems(alternate), alternate,
      states:buttons.map(b => b.getAttribute('aria-expanded')), actions, preference:localStorage.getItem(key)};
  }, entry);
  assert.ok(observed.before.missingTextExamples.includes('nominative'));
  assert.deepEqual(observed.expanded.missingTextExamples, ['direct']);
  assert.equal(observed.expanded.missingTextCandidates, 1);
  assert.ok(observed.alternate.some(row => row.includes('direct')));
  assert.equal(observed.combined.missingTextCandidates, undefined, JSON.stringify(observed.combined));
  assert.deepEqual(observed.combined.visibleCompilerDiagnosticExamples, ['Lua error in Module:etymology/templates:']);
  assert.equal(observed.combined.visibleCompilerDiagnosticCandidates, 1);
  assert.deepEqual(observed.states, ['true', 'true']);
  assert.deepEqual(observed.actions, []);
  assert.equal(observed.preference, 'false');
});

test('expanded German and Swedish articles preserve signed layout and accessible image labels', async t => {
  const root = fileURLToPath(new URL('testdata/de-tiff/', import.meta.url));
  const page = await readerPage(t);
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Accessibility.enable');
  for (const [file, size, sha256, title, locale, names] of [
    ['p3289.wikblb',25824,'ca4bdbbdbac2c17d96610f0a34b7d75206b38a75306364f34898a8c687b734e0',
      'kakophonisch','de',['Lautsprecherbild: Images are disabled.','Images are disabled.']],
    ['p519864.wikblb',8982,'217f02b706024d06687f47cad03824ddfc474ea2a7f65688a4aac6a11fc013ec',
      'vit som ett lakan','sv',['Images are disabled.']]
  ]) {
    const {source, index} = await openPublicationIndex(root, file, {size, sha256});
    const stem = createHash('sha256').update(index.metadata.language).digest('hex');
    const member = {...index, source, id:file, name:`dewiktionary-20261001-${stem}.wikblb`};
    const hit = exact(collections([member]), {title, context:file});
    const entry = await readEntry([member], hit, (owner,row) => owner.source.read(row.offset,row.length));
    assert.equal(entry.language_code, locale);
    assert.equal(entry.source_edition, 'dewiktionary');
    assert.deepEqual(entry.sections[2].blocks[2].container.style.margins.bottom, {unit:'em',value:-0.5});
    for (const width of [390,900]) {
      await page.setViewportSize({width, height:780});
      const bounds = await page.evaluate(async entry => {
        const {renderEntry} = await import('/renderer.js');
        const {mediaView, loadInlineImage, inlineImageActionURL} = await import('/media.js');
        const {expandArticleForInspection} = await import('/check-edition-text.js');
        const main = document.querySelector('main'), settings = {allowImages:false,allowAudio:false};
        const edition = entry.source_edition;
        main.replaceChildren(renderEntry(entry, () => {}, settings, (m,c) => mediaView(m,settings,edition,c),
          (el,img,occurrence) => loadInlineImage(el,img,settings,edition,occurrence),
          (target,fragment) => inlineImageActionURL(target,edition,fragment)));
        expandArticleForInspection(main);
        await document.fonts.ready;
        return [...main.querySelectorAll('.compiled-container')].filter(el => parseFloat(getComputedStyle(el).marginBottom) < 0)
          .map(el => ({margin:getComputedStyle(el).marginBottom, laidOut:el.getBoundingClientRect().height > 0}));
      }, entry);
      assert.deepEqual(bounds, [{margin:'-9.6px',laidOut:true}], title);
      const {nodes} = await cdp.send('Accessibility.getFullAXTree');
      assert.deepEqual(nodes.filter(node => !node.ignored && node.role?.value === 'image').map(node => node.name.value),
        names, title);
    }
  }
});
