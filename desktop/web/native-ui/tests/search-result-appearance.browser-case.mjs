// Compare the real retained buttons, not a text-only rendering of the hits.
// Supply the worker replies from an already compiled test member, without an import.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {dirname, resolve} from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';
import {openPublicationIndex} from '../../check-edition-publication.mjs';
import {collections, publicationMemberStem, readEntry, searchPage} from '../../library.js';

const edition = 'arwiktionary', language = 'العربية', titles = ['-هُم', 'آ'];
const fieldName = {name:'Find a word',exact:true};
const imageHash = image => createHash('sha256').update(image).digest('hex');

async function originalMember() {
  const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../../../android/app/src/androidTest/assets');
  const {index,source} = await openPublicationIndex(root,'arabic-visual.wikblb',{
    size:4442,sha256:'e88272c938178f2a74a9c5ab0f96608bb6cb56d3524f27ae98d25c16545a016e',
  });
  assert.equal(index.metadata.language,language);
  assert.deepEqual(index.rows.map(row=>row.title),titles);
  return {...index, source, id:'arabic-excerpt', name:edition+'-20261001-'+publicationMemberStem(index.metadata)+'.wikblb'};
}

async function mountLibrary(page, dict, reads) {
  const views = collections([dict]);
  await page.exposeFunction('readArabicExcerpt', async ({type,args}) => {
    switch (type) {
      case 'state': return {};
      case 'saveState': return true;
      case 'list': return [{id:dict.id,name:dict.name,...dict.metadata,source_edition:edition,bytes:4442,count:2}];
      case 'search': {
        assert.equal(args.cursor,undefined);
        const {hits} = searchPage(views,args.query);
        return {hits,hasDictionaries:true};
      }
      case 'read': {
        const entry = await readEntry([dict],args,(d,r)=>d.source.read(r.offset,r.length),{restoreSelection:true});
        reads.push([args.raw_key,entry.title]);
        return entry;
      }
      default: throw Error('Unexpected request: '+type);
    }
  });
  await page.addInitScript(()=>{window.Worker=class {
    postMessage(message) {
      window.readArabicExcerpt(message).then(value=>this.onmessage({data:{id:message.id,value}}),
        e=>this.onmessage({data:{id:message.id,error:e.message}}));
    }
  };});
}

function indexURL(url) {
  const root = new URL(url);
  assert.ok(['http:','https:'].includes(root.protocol) && ['localhost','127.0.0.1','[::1]'].includes(root.hostname)
    && root.pathname.endsWith('/index.html') && !root.search && !root.hash && !root.username && !root.password);
  return root;
}

export async function compareSearchResultAppearance(browser, stock, native) {
  const dict = await originalMember(), reference = {};
  for (const [mode,root] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const context = await browser.newContext({viewport:{width:390,height:760},deviceScaleFactor:1,
      colorScheme:'light',locale:'en-US',reducedMotion:'reduce',serviceWorkers:'block'});
    try {
      await context.route('**/*',r=>new URL(r.request().url()).origin===root.origin?r.continue():r.abort());
      const page = await context.newPage(), reads = [], errors = [];
      page.setDefaultTimeout(10000); page.on('pageerror',e=>errors.push(e.message));
      await mountLibrary(page,dict,reads);
      await page.goto(root.href);
      await page.locator(mode==='native'?'#dock[data-native-dock=ready]':'#dock:not([data-native-dock])').waitFor();
      const panel = page.locator('#panel'), dock = page.locator('#dock'), field = page.getByRole('searchbox',fieldName);
      const action = title => panel.getByRole('button',{name:'Open '+title,exact:true});
      const search = async title => {
        await field.fill(title);
        const hit = action(title);
        await page.waitForFunction(t=>{
          const buttons = document.querySelectorAll('#matches button.word');
          return buttons.length===1 && buttons[0].getAttribute('aria-label')==='Open '+t;
        },title);
        assert.equal(await hit.getAttribute('aria-description'),language+' · ar.wiktionary.org');
        assert.equal(await hit.getAttribute('data-native-ui-action')!==null,mode==='native');
        return hit;
      };
      const compare = async(key,button) => {
        await page.mouse.move(0,0);
        await page.evaluate(()=>document.fonts.ready.then(()=>undefined));
        const digest = imageHash(await button.screenshot({animations:'disabled',caret:'hide'}));
        if(mode==='stock')reference[key]=digest;else assert.equal(digest,reference[key],key);
      };
      for(const width of [390,900])for(const dir of ['ltr','rtl']){
        const key=width+'/'+dir;
        await page.setViewportSize({width,height:760});
        await page.evaluate(dir=>{document.documentElement.dir=dir;},dir);
        await dock.getByRole('button',{name:'Search',exact:true}).click();
        // Keep the real editor through a Chromium composition and the search
        // reply it triggers. A recreated field can look right but lose the IME.
        await field.fill('abc.1');
        await page.getByText('No matches.',{exact:true}).waitFor();
        await field.focus();
        const editor=await field.elementHandle(), ime=await context.newCDPSession(page);
        try {
          assert.equal(await editor.evaluate(el=>el.dir),'auto');
          assert.equal(await editor.evaluate(el=>getComputedStyle(el).direction),'ltr');
          await compare(key+'/Editor/Latin',field);
          await field.press('ControlOrMeta+a');
          await ime.send('Input.imeSetComposition',{text:titles[0],selectionStart:1,selectionEnd:1});
          await action(titles[0]).waitFor();
          const state=()=>editor.evaluate(el=>[document.activeElement===el,el.value,
            el.selectionStart,el.selectionEnd,getComputedStyle(el).direction]);
          assert.deepEqual(await state(),[true,titles[0],1,1,'rtl']);
          await compare(key+'/Editor/composing',field);
          await ime.send('Input.insertText',{text:titles[0]});
          assert.deepEqual(await state(),[true,titles[0],titles[0].length,titles[0].length,'rtl']);
          await compare(key+'/Editor/committed',field);
        } finally {await ime.detach();await editor.dispose();}
        for (const title of titles) await compare(key+'/Search/'+title, await search(title));
        // Using the actual selected row also checks the stored title, source label
        // and clue, which must keep their own paragraph direction.
        const picked = titles[0], hit = await search(picked);
        const before = reads.length;
        await hit.focus(); await page.keyboard.press('Enter');
        await page.locator('#entry').getByRole('heading',{name:picked,exact:true,level:1}).waitFor();
        assert.deepEqual(reads.slice(before),[[picked,picked]]);
        const bookmark = page.getByRole('button',{name:'Bookmark',exact:true});
        if(await bookmark.getAttribute('aria-pressed')!=='true')await bookmark.click();
        for(const name of ['Saved','History']){
          await dock.getByRole('button',{name,exact:true}).click();
          const word = action(picked);
          await word.waitFor();
          assert.equal(await panel.locator('[data-native-word-list]').count(),mode==='native'?1:0);
          assert.ok((await word.getAttribute('aria-description')).startsWith(language+' · ar.wiktionary.org. '));
          await compare(key+'/'+name, word);
        }
      }
      assert.deepEqual(errors,[]);
    } finally {await context.close();}
  }
  return reference;
}

if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
  assert.equal(process.argv.length,4,'usage: node search-result-appearance.browser-case.mjs STOCK_INDEX_URL NATIVE_INDEX_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try {console.log(await compareSearchResultAppearance(browser,...process.argv.slice(2)));}
  finally {await browser.close();}
}
