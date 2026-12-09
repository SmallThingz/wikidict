// Compare the reading controls on real articles with and without a stock flow root.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {resolve} from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
import {openPublicationIndex} from '../../check-edition-publication.mjs';
import {indexURL,serveActions} from './direct-reader.browser-fixture.mjs';

const cases=[
  {title:'kakophonisch',wiki:'de',dir:'../../testdata/de-tiff/',name:'p3289.wikblb',size:25824,
    sha256:'ca4bdbbdbac2c17d96610f0a34b7d75206b38a75306364f34898a8c687b734e0',flow:true},
  {title:'Wiktionary',wiki:'el',dir:'../../../tests/fixtures/',name:'el-wiktionary-p855-dutch.wikblb',size:3371,
    sha256:'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736',flow:false},
];
async function capture(page,locator,padding=0) {
  const rect=await locator.boundingBox();
  assert.ok(rect?.width>1 && rect.height>1);
  const x=Math.floor(rect.x)-padding,y=Math.floor(rect.y)-padding;
  const clip={x,y,width:Math.ceil(rect.x+rect.width)+padding-x,height:Math.ceil(rect.y+rect.height)+padding-y};
  const png=await page.screenshot({clip,animations:'disabled'});
  return {rect,sha256:createHash('sha256').update(png).digest('hex')};
}
export async function compareReadingHeadingLayout(browser,stock,native) {
  const books=[],ranges=[];
  for(const {wiki,dir,name,size,sha256,title} of cases) {
    const root=fileURLToPath(new URL(dir,import.meta.url));
    const {index,source}=await openPublicationIndex(root,name,{size,sha256});
    const matches=index.rows.filter(row=>row.title===title);assert.equal(matches.length,1);
    ranges.push([name,matches[0].offset,matches[0].length]);
    books.push({...index,id:name,name:wiki+'wiktionary-20261001-'+name,file:{id:name,size,source}});
  }
  const results={};
  for(const width of [390,900]) for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const context=await browser.newContext({viewport:{width,height:760},deviceScaleFactor:1,colorScheme:'light',
      reducedMotion:'reduce',locale:'en-US',serviceWorkers:'block'});
    try {
      await context.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
      const reads=[],errors=[],page=await context.newPage();
      page.setDefaultTimeout(10000);page.on('pageerror',e=>errors.push(e.message));
      await serveActions(page,books,reads);await page.goto(url.href);
      const field=page.getByRole('searchbox',{name:'Find a word'});
      for(const {title,flow} of cases) {
        await field.fill(title);
        await page.getByRole('button',{name:'Open '+title,exact:true}).press('Enter');
        const entry=page.getByRole('article',{name:'Dictionary entry'}),heading=entry.locator('h1');
        await heading.waitFor({state:'attached'});assert.equal(await heading.textContent(),title);
        if(role==='native') await page.waitForFunction(()=>['native','unsupported','error'].includes(document.querySelector('#entry').dataset.nativeArticle));
        const state=await entry.getAttribute('data-native-article');
        if(role==='native') assert.ok(state==='native'||state==='unsupported',title+': '+state);
        else assert.equal(await entry.locator(':scope > .compiled-table-flow').count(),Number(flow));
        const button=entry.getByRole('button',{name:'Bookmark',exact:true});
        await page.evaluate(()=>document.fonts.ready.then(()=>{}));
        const actions=entry.locator('.word-actions'),toolbar=await capture(page,actions,6);
        await button.focus();assert.ok(await button.evaluate(el=>el.matches(':focus-visible')&&el===document.activeElement));
        const focused=await capture(page,actions,6);
        assert.deepEqual(focused.rect,toolbar.rect);
        assert.notEqual(focused.sha256,toolbar.sha256,'Bookmark must paint its focus indicator');
        // A mounted native body draws its own title; do not sample its clipped AX heading.
        const titleImage=state==='native'?null:await capture(page,heading);
        const key=width+'/'+title;
        if(role==='stock')results[key]={toolbar,titleImage,stockFocus:focused.sha256};
        else {
          assert.deepEqual(toolbar,results[key].toolbar,key+' resting toolbar');
          if(titleImage)assert.deepEqual(titleImage,results[key].titleImage,key+' visible title');
          // Record the entire focus outline independently of ordinary toolbar paint.
          results[key].nativeFocus=focused.sha256;
          results[key].nativeState=state;
        }
        await page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name:'Search',exact:true}).press('Enter');
        await field.waitFor();
      }
      assert.deepEqual(reads,ranges);assert.deepEqual(errors,[]);
    } finally {await context.close();}
  }
  return results;
}
if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url) {
  assert.equal(process.argv.length,4,'usage: node reading-heading-layout.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try{console.log(JSON.stringify(await compareReadingHeadingLayout(browser,...process.argv.slice(2))));}
  finally{await browser.close();}
}
