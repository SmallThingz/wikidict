import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {dictionaryBlob, presentation} from './alias-fixtures.mjs';

export async function checkLinkLanguageChoices(browser, origin) {
  const page = await browser.newPage();
  try {
    await page.goto(origin);
    const members = [
      ['Vahcuengh', 'za', 'Bahsih', presentation('Brasil', '', 'Brasil')],
      ['Portuguese', 'pt', 'Brasil', presentation('Portuguese definition')],
      ['Spanish', 'es', 'Brasil', presentation('Spanish definition')]
    ];
    for (const [language, code, title, payload] of members) {
      const key = createHash('sha256').update(language).digest('hex');
      await page.locator('#file').setInputFiles({
        name: 'zawiktionary-20261001-' + key + '.wikblb',
        mimeType: 'application/octet-stream',
        buffer: dictionaryBlob(1, [[title, payload]], {language, code})
      });
      await page.getByRole('button', {name:'Remove ' + language, exact:true}).waitFor();
    }
    await page.getByRole('button', {name:'Search', exact:true}).click();
    await page.getByRole('searchbox').fill('Bahsih');
    await page.getByRole('button', {name:'Open Bahsih', exact:true}).click();
    const link = page.getByRole('link', {name:'Brasil', exact:true});
    const dialog = page.getByRole('dialog', {name:'Choose a language for Brasil'});
    await link.click();
    assert.deepEqual(await dialog.getByRole('button').allTextContents(), ['Portuguese', 'Spanish', 'Cancel']);
    await page.keyboard.press('Escape');
    await dialog.waitFor({state:'detached'});
    assert.ok(await link.evaluate(element => element === document.activeElement));
    for (const language of ['Spanish', 'Portuguese']) {
      await link.press('Enter');
      await dialog.getByRole('button', {name:language, exact:true}).press('Enter');
      await page.getByText(language + ' definition', {exact:true}).waitFor();
      await page.getByRole('button', {name:'Back', exact:true}).click();
      await page.waitForFunction(() => document.activeElement?.getAttribute('href') === '#Brasil');
      await page.getByRole('heading', {name:'Bahsih', exact:true}).waitFor();
    }
  } finally {
    await page.close();
  }
}
