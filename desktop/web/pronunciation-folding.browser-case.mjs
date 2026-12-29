import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {decode} from './blob.js';

export async function checkPronunciationFolding(page) {
  // The 2026-10-01 Occitan edition uses this heading in its Bulgarian member.
  const frame = await readFile(new URL('../../android/app/src/test/resources/oc-avgust.dpr', import.meta.url));
  const entry = decode(frame, {kind: 'language', language: 'bulgar', language_code: 'bg', title: 'август'});
  assert.equal(entry.sections[2].title, 'Prononciacion');
  await page.evaluate(() => {
    const host = document.createElement('article');
    host.id = 'oc-pronunciation-fold';
    document.body.append(host);
  });
  try {
    const root = page.locator('#oc-pronunciation-fold');
    const pronunciation = root.locator('details#Prononciacion');
    const translations = root.locator('details#Traduccions');
    const body = pronunciation.locator('.block.paragraph');
    for (const collapse of [true, false]) {
      for (const title of ['Prononciacion', 'PRONONCIACION', 'Prononciacion examples', 'Pronunciation 2']) {
        await root.evaluate((host, {entry, title, collapse}) => {
          entry.sections[2].title = title;
          delete host.dataset.actions;
          const actions = [];
          host.replaceChildren(WikidictRendererQA.renderEntry(entry, (...args) => {
            actions.push(args);
            host.dataset.actions = JSON.stringify(actions);
          }, {
            collapsePronunciation: collapse, collapseOtherSections: !collapse
          }));
        }, {entry, title, collapse});
        const open = title === 'Prononciacion examples' ? collapse : !collapse;
        assert.equal(await body.textContent(), "['avgust]");
        assert.equal(await pronunciation.evaluate(el => el.open), open, title);
        assert.equal(await body.isVisible(), open);
        assert.equal(await translations.evaluate(el => el.open), collapse);
        await pronunciation.locator(':scope > summary').press('Enter');
        assert.equal(await pronunciation.evaluate(el => el.open), !open);
        assert.equal(await body.isVisible(), !open);
        assert.equal(await translations.evaluate(el => el.open), collapse);
        if (title === 'Prononciacion') {
          if (!collapse) await translations.locator(':scope > summary').press('Enter');
          await translations.getByRole('link', {name: 'agost', exact: true}).click();
          assert.deepEqual(JSON.parse(await root.getAttribute('data-actions')), [['agost#oc']]);
          assert.equal(await pronunciation.evaluate(el => el.open), !open);
        }
      }
    }
  } finally {
    await page.locator('#oc-pronunciation-fold').evaluate(el => el.remove());
  }
}
