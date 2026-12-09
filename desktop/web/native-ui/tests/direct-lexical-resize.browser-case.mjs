// Live resizing of one genuine direct document, not fresh articles at each width.
import assert from 'node:assert/strict';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {directMembers,indexURL,serveActions} from './direct-reader.browser-fixture.mjs';

export async function compareDirectLexicalResize(browser,stock,native) {
  const books=await directMembers(), english=books.find(book=>book.id==='english');
  const row=english.rows.find(row=>row.title==='abandon');
  assert.ok(row);
  const result={browser:browser.version(),record:[english.id,row.offset,row.length]};
  for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const context=await browser.newContext({viewport:{width:900,height:760},locale:'en-US',
      serviceWorkers:'block',reducedMotion:'reduce',deviceScaleFactor:1,colorScheme:'light'});
    try {
      const blocked=[],errors=[],reads=[],queries=[];
      await context.route('**/*',route=>{
        if(new URL(route.request().url()).origin===url.origin)return route.continue();
        blocked.push(route.request().url());
        return route.abort();
      });
      const page=await context.newPage();page.setDefaultTimeout(6500);
      page.on('pageerror',error=>errors.push(error.message));
      await serveActions(page,books,reads,{onAction(type){if(type==='exact')queries.push(type);}});
      await page.goto(url.href);
      await page.getByRole('searchbox',{name:'Find a word'}).fill(row.title);
      await page.getByRole('button',{name:'Open abandon',exact:true})
        .and(page.locator('[aria-description='+JSON.stringify(english.metadata.language+' · chr.wiktionary.org')+']')).press('Enter');
      const entry=page.getByRole('article',{name:'Dictionary entry'});
      await entry.getByRole('heading',{name:'abandon',exact:true,level:1}).waitFor();
      if(role==='native') await page.locator('#entry[data-native-article=native]').waitFor();
      const sections=entry.locator('details');
      assert.equal(await sections.count(),2);
      const first=sections.nth(0).locator(':scope > summary'), second=sections.nth(1).locator(':scope > summary');
      const headingLink=second.getByRole('link',{name:'ᎩᎵᏏ',exact:true});
      const bodyLink=sections.nth(1).getByRole('link',{name:'ᏗᏲᎯᏍᏗ',exact:true});
      const current=async locator=>assert.ok(await locator.evaluate(el=>el===document.activeElement),
        role+' keyboard focus did not reach '+await locator.innerText());
      await first.press('Space');
      await second.focus();
      await page.keyboard.press('Tab'); await current(headingLink);
      await page.keyboard.press('Tab'); await current(bodyLink);
      const retained=await bodyLink.elementHandle();
      const samples=[];
      for(const [width,height] of [[900,760],[390,600],[320,700],[900,760]]) {
        await page.setViewportSize({width,height});
        await page.evaluate(async()=>{
          await document.fonts.ready;
          await new Promise(done=>requestAnimationFrame(()=>requestAnimationFrame(done)));
        });
        const state=await retained.evaluate(a=>{
          const article=a.closest('article');
          return {width:window.innerWidth,height:window.innerHeight,connected:a.isConnected,
            focus:a===document.activeElement,keyboard:a.matches(':focus-visible'),
            sections:article&&[...article.querySelectorAll('details')].map(d=>d.open),
            focusedText:document.activeElement?.textContent.trim(),nativeState:article?.dataset.nativeArticle??null};
        });
        assert.deepEqual(state,{width,height,connected:true,focus:true,keyboard:true,sections:[false,true],
          focusedText:'ᏗᏲᎯᏍᏗ',nativeState:role==='native'?'native':null},role+' '+width+'×'+height);
        samples.push(state);
      }
      await page.keyboard.press('Shift+Tab'); await current(headingLink);
      await page.keyboard.press('Shift+Tab'); await current(second);
      assert.deepEqual(await sections.evaluateAll(ds=>ds.map(d=>d.open)),[false,true]);
      assert.deepEqual(reads,[result.record]);assert.deepEqual(queries,[]);
      assert.deepEqual(blocked,[]);assert.deepEqual(errors,[]);
      result[role]={samples,reads,queries,blocked,errors,returnedTo:'second summary'};
    } finally {await context.close();}
  }
  return result;
}

if(process.argv[1]&&pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
  assert.equal(process.argv.length,4,'usage: node direct-lexical-resize.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try {console.log(JSON.stringify(await compareDirectLexicalResize(browser,...process.argv.slice(2)),null,2));}
  finally {await browser.close();}
}
