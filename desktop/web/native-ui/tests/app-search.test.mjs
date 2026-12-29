import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import test from 'node:test';
import {fileURLToPath} from 'node:url';

const fixtures = new URL('../../../tests/fixtures/', import.meta.url);
const requireWeb = createRequire(new URL('../../package.json', import.meta.url));
const richTitle = 'Legacy format abbreviation control';
const richFile = 'abbreviation-interop/languages/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb';

test('packaged search reports dictionary language and opens the selected article by keyboard', {timeout: 60000}, async t => {
  const url = new URL(process.env.WIKIDICT_WEB_PACKAGE_URL);
  assert.ok(url.protocol === 'http:' && ['localhost', '127.0.0.1', '[::1]'].includes(url.hostname));
  const {chromium} = requireWeb('playwright');
  const browser = await chromium.launch({executablePath: process.env.CHROMIUM || '/usr/bin/chromium'});
  t.after(() => browser.close());
  const page = await browser.newPage();
  page.setDefaultTimeout(8000);
  await page.goto(url.href);
  await page.getByRole('button', {name: 'Import dictionary', exact: true}).waitFor();
  for (const [file, label] of [[richFile, 'English'], ['supplemental.wikblb', 'supplemental']]) {
    await page.locator('#file').setInputFiles(fileURLToPath(new URL(file, fixtures)));
    await page.getByRole('button', {name: 'Remove ' + label, exact: true}).waitFor();
  }

  async function openResult(title, language) {
    await page.getByRole('button', {name: 'Search', exact: true}).click();
    const query = page.getByRole('searchbox', {name: 'Find a word'});
    // Make the initial empty-query results disappear before testing the real query.
    await query.fill('zzzz-no-fixture-match');
    await page.locator('#status').getByText('No matches.', {exact: true}).waitFor();
    await query.fill(title);
    const row = page.locator('#matches button[data-native-ui-action]').filter({hasText: title});
    assert.equal(await row.locator('small').innerText(), language);
    await page.keyboard.press('Tab');
    assert.ok(await row.evaluate(el => el === el.ownerDocument.activeElement));
    await page.keyboard.press('Enter');
    const article = page.locator('#entry:is([data-native-article="native"],[data-native-article="unsupported"])');
    await article.waitFor();
    assert.equal(await article.locator('header h1').textContent(), title);
    return article;
  }

  let article = await openResult(richTitle, 'English');
  if (await article.getAttribute('data-native-article') === 'unsupported') {
    assert.match(await article.getByRole('status').innerText(), /^Native article unsupported:/);
    article = await openResult('Annexe:école', 'supplemental');
  }
  assert.equal(await article.getAttribute('data-native-article'), 'native');
  assert.match(await article.getByRole('status').innerText(), /Rows 1–\d+ of \d+/);
});
