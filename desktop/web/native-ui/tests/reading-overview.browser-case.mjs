// End-to-end comparison for a real DPR2 record, not a synthetic disclosure.
// Report chrome parity separately: visible text alone is not an operable section.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {findRecord} from '../../library.js';
import {directMembers,serveActions,indexURL} from './direct-reader.browser-fixture.mjs';

const bodyText='ᎡᏭᏍᎦᎸ';
async function png(locator) {
  return createHash('sha256').update(await locator.screenshot({animations:'disabled'})).digest('hex');
}
async function observeOverview(entry) {
  const summary=entry.locator('summary').filter({hasText:/^Overview$/});
  const button=entry.getByRole('button',{name:'Overview',exact:true});
  const control=summary.or(button);
  const body=entry.getByText(bodyText,{exact:true});
  if (!await control.count()) return {control:false,bodyVisible:await body.isVisible()};
  assert.equal(await control.count(),1);
  const open=()=>control.evaluate(el=>el.tagName==='SUMMARY' ? el.closest('details').open :
    ({true:true,false:false})[el.getAttribute('aria-expanded')]);
  const initial=await open();assert.equal(typeof initial,'boolean');
  assert.equal(await body.isVisible(),initial);
  await control.focus();
  for (const key of ['Enter','Space']) {
    await control.press(key);
    assert.equal(await open(),key==='Enter'?!initial:initial);
    assert.equal(await body.isVisible(),await open());
    assert.ok(await control.evaluate(el=>el===document.activeElement));
  }
  return {control:true,initial};
}

export async function compareReadingOverview(browser,stock,native) {
  const members=await directMembers(), result={};
  const dict=members.find(m=>m.id==='unclassified'), record=findRecord(dict.rows,'Basque');
  assert.ok(record);
  for (const width of [390,900]) {

    for (const [role,root] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
      const context=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,
        colorScheme:'light',locale:'en-US',reducedMotion:'reduce',serviceWorkers:'block'});
      try {
        await context.route('**/*',r=>new URL(r.request().url()).origin===root.origin?r.continue():r.abort());
        const page=await context.newPage(),reads=[],errors=[];
        page.on('pageerror',e=>errors.push(e.message));page.setDefaultTimeout(10000);
        await serveActions(page,members,reads);
        await page.goto(root.href);
        await page.getByRole('button',{name:'Open Basque',exact:true}).press('Enter');
        const entry=page.getByRole('article',{name:'Dictionary entry'});
        await entry.getByRole('heading',{name:'Basque',level:1,exact:true}).waitFor();
        if(role==='native')await page.locator('#entry[data-native-article=native]').waitFor();
        const bookmark=entry.getByRole('button',{name:'Bookmark',exact:true});
        const credit=entry.getByRole('link',{name:'Wiktionary contributors',exact:true});
        const license=entry.getByRole('link',{name:'CC BY-SA 4.0',exact:true});
        assert.equal(await credit.getAttribute('href'),'https://chr.wiktionary.org/wiki/Basque');
        assert.equal(await license.getAttribute('href'),'https://creativecommons.org/licenses/by-sa/4.0/');
        const overview=await observeOverview(entry),pixels={};
        if(role==='stock') assert.ok(overview.control);
        await page.evaluate(()=>document.fonts.ready.then(()=>{}));
        for(const theme of ['light','dark']) {
          await credit.focus();
          await page.emulateMedia({colorScheme:theme});
          await page.waitForFunction(t=>document.documentElement.dataset.theme===t,theme);
          assert.ok(await credit.evaluate(el=>el===document.activeElement));
          await credit.press('Tab');assert.ok(await license.evaluate(el=>el===document.activeElement));
          await bookmark.press('Enter');
          await page.waitForFunction(value=>document.querySelector('#entry [aria-label=Bookmark]')?.getAttribute('aria-pressed')===value,theme==='light'?'true':'false');
          assert.ok(await bookmark.evaluate(el=>el===document.activeElement));
          pixels[theme]=await png(entry.locator('.word-actions'));
        }
        assert.deepEqual(reads,[[dict.id,record.offset,record.length]]);
        assert.deepEqual(errors,[]);
        result[width+'/'+role]={overview,pixels};
      } finally {await context.close();}
    }
  }
  return result;
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url) {
  assert.equal(process.argv.length,4,'usage: node reading-overview.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try {
    const observed=await compareReadingOverview(browser,...process.argv.slice(2));
    console.log(JSON.stringify(observed));
    for(const width of [390,900]) assert.deepEqual(observed[width+'/native'],observed[width+'/stock'],
      width+'px: native Overview behavior and focused reader toolbar must match stock');
  } finally {await browser.close();}
}
