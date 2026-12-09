import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {gunzipSync,inflateSync,zstdDecompressSync} from 'node:zlib';
import {chromium} from 'playwright';
import {editionCoverage, openPublicationIndex} from './check-edition-publication.mjs';
import {collections, exact, readingLink, readEntry, search} from './library.js';
import {decode,decodeAlias} from './blob.js';
import {retainedCherokeeMembers} from './cherokee-fixtures.mjs';
import {inspectBatch,inspectScroll} from './check-edition-batch.js';

async function readerPage(t, {app=false, setup}={}) {
  const browser = await chromium.launch({executablePath:process.env.CHROMIUM || '/opt/brave-bin/brave', headless:true});
  t.after(() => browser.close());
  const page = await browser.newPage({viewport:{width:480, height:780}});
  const origin = 'https://reader.test';
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/') return route.fulfill({contentType:'text/html',
      body:app ? await readFile(new URL('./index.html',import.meta.url)) : '<!doctype html><meta charset=utf-8><link rel=stylesheet href=/style.css><main class="entry"></main>'});
    if (url.pathname === '/assets/phonos/volumeUp.svg') return route.fulfill({contentType:'image/svg+xml',
      body:await readFile(new URL('../../renderer/assets/phonos/volumeUp.svg', import.meta.url))});
    const file = url.pathname.slice(1);
    if (!/^[\w-]+\.js$/.test(file) && !['style.css','reader.ttf'].includes(file)) return route.abort();
    const contentType = file.endsWith('.js') ? 'text/javascript' : file.endsWith('.css') ? 'text/css' : 'font/ttf';
    return route.fulfill({contentType, body:await readFile(new URL(file, import.meta.url))});
  });
  if(setup)await setup(page);
  await page.goto(origin);
  return page;
}

async function greekReference(page) {
  const sourceBytes = gunzipSync(await readFile(new URL('../../compiler/tools/testdata/el-wiktionary855/paired-phonos-source.json.gz', import.meta.url)));
  assert.equal(createHash('sha256').update(sourceBytes).digest('hex'), 'd1652f0848fcb9b7303157d4eb5521cab2e890eaaa4f5b8c9f2d8e1042f97538');
  const captured = JSON.parse(sourceBytes);
  const reference = await page.context().browser().newPage({javaScriptEnabled:false});
  const revisionURL = 'https://el.wiktionary.org/w/index.php?title=Wiktionary&oldid=5601861&useskin=vector-2022';
  const styles = new Map(captured.css.map(item => [item.url,item.css]));
  const loaded = new Set();
  await reference.route('**/*', route => {
    const url = route.request().url();
    if (url === revisionURL) return route.fulfill({contentType:'text/html',body:captured.html});
    if (styles.has(url)) {
      loaded.add(url);
      return route.fulfill({contentType:'text/css',body:styles.get(url)});
    }
    return route.abort();
  });
  await reference.goto(revisionURL);
  assert.deepEqual(loaded, new Set(styles.keys()));
  return reference;
}

test('Greek Wiktionary keeps its recording credit reachable and paints the observed control frame', async t => {
  const page = await readerPage(t);
  const reference = await greekReference(page);
  const original = reference.locator('span[style]:has(> .ext-phonos .ext-phonos-attribution a[title="Αρχείο:Nl-Wiktionary.ogg"])');
  assert.equal(await original.count(), 1);
  const originalCredit = original.getByRole('link', {name:'ⓘ',exact:true});
  const destination = await originalCredit.evaluate(a => a.href);
  assert.equal(await original.getByRole('button',{name:'Play audio',exact:true}).count(), 1);

  const root = fileURLToPath(new URL('../tests/fixtures/', import.meta.url));
  const name = 'el-wiktionary-p855-dutch.wikblb';
  const {source,index} = await openPublicationIndex(root, name, {
    size:3371,sha256:'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736'
  });
  const member = {source,...index,id:name,name};
  const hit = exact(collections([member]), {title:'Wiktionary',context:name});
  const entry = await readEntry([member], hit, (owner,row) => owner.source.read(row.offset,row.length));
  assert.equal(entry.language, 'Ολλανδικά');
  await page.evaluate(async entry => {
    const {renderEntry} = await import('/renderer.js');
    const {expandArticleForInspection} = await import('/check-edition-text.js');
    const main = document.querySelector('main');
    main.append(renderEntry(entry, () => {}, {allowAudio:false,allowImages:false}));
    expandArticleForInspection(main);
    await document.fonts.ready;
  }, entry);
  const frame = page.locator('.compiled-inline-box:has(.phonos-control)');
  const play = frame.getByRole('button', {name:'Play audio',exact:true});
  const credit = frame.getByRole('link', {name:'ⓘ',exact:true});
  assert.ok(await play.isDisabled());
  await play.locator('img').evaluate(icon => icon.decode());
  assert.equal(await credit.getAttribute('title'), await originalCredit.getAttribute('title'));
  assert.equal(await credit.getAttribute('href'), destination);
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Accessibility.enable');
  const {nodes} = await cdp.send('Accessibility.getFullAXTree');
  assert.ok(nodes.some(n => !n.ignored && n.role?.value === 'button' && n.name?.value === 'Play audio' &&
    n.properties?.some(p => p.name === 'disabled' && p.value.value === true)));
  assert.ok(nodes.some(n => !n.ignored && n.role?.value === 'link' && n.name?.value === 'ⓘ' &&
    n.properties?.some(p => p.name === 'url' && p.value.value === destination)));

  async function frameSample(box) {
    const metrics = await box.evaluate(el => {
      const style = getComputedStyle(el), link = el.querySelector('a[title="Αρχείο:Nl-Wiktionary.ogg"]');
      const credit = getComputedStyle(link);
      return {superscriptOwnsLink:!!link.closest('sup'), creditLineHeight:parseFloat(credit.lineHeight),
        creditFontSize:parseFloat(credit.fontSize), frameHeight:el.getBoundingClientRect().height,
        frameLineHeight:parseFloat(style.lineHeight), padding:style.padding, radius:style.borderRadius, shadow:style.boxShadow};
    });
    const png = await box.screenshot();
    // Sample the middle of the left padding, clear of glyphs and rounded corners.
    const sample = await page.evaluate(async base64 => {
      const data = Uint8Array.from(atob(base64), c => c.charCodeAt(0));
      const bitmap = await createImageBitmap(new Blob([data],{type:'image/png'}));
      const canvas = document.createElement('canvas');
      canvas.width = bitmap.width;
      canvas.height = bitmap.height;
      const ctx = canvas.getContext('2d');
      ctx.drawImage(bitmap,0,0);
      bitmap.close();
      return {width:canvas.width,height:canvas.height,
        paddingPixel:[...ctx.getImageData(4, Math.floor(canvas.height/2),1,1).data]};
    }, png.toString('base64'));
    return {...sample,...metrics};
  }
  for (const width of [390,900]) {
    for (const surface of [page,reference]) await surface.setViewportSize({width,height:780});
    const ref = await frameSample(original), actual = await frameSample(frame);
    assert.deepEqual(ref.paddingPixel, [232,244,248,255]);
    assert.deepEqual(actual.paddingPixel, ref.paddingPixel);
    for (const metric of ['padding','radius','shadow']) assert.equal(actual[metric],ref[metric]);
    for (const sample of [ref,actual]) {
      assert.ok(sample.superscriptOwnsLink);
      assert.equal(sample.creditLineHeight, sample.creditFontSize);
      // The authored frame adds 4px padding and a 1px border at each edge.
      assert.ok(Math.abs(sample.frameHeight - sample.frameLineHeight - 10) < 0.02);
    }
    t.diagnostic(JSON.stringify({width,reference:ref,reader:actual}));
  }

  const context = page.context();
  const attempts = [];
  await context.route('**/*', route => {
    attempts.push(route.request().url());
    return route.fulfill({contentType:'text/plain',body:''});
  });
  await credit.focus();
  assert.ok(await credit.evaluate(a => a === document.activeElement));
  const opened = page.waitForEvent('popup', {timeout:5000});
  await page.keyboard.press('Enter');
  const popup = await opened;
  await popup.waitForLoadState();
  assert.equal(popup.url(), destination);
  assert.deepEqual(attempts, [destination]);
});

async function greekMembers() {
  const root = fileURLToPath(new URL('../../android/app/src/test/resources/el-p855/', import.meta.url));
  const members = [];
  for (const [stem,size,sha256] of [
    ['2f060365486489c84ad015bb93fa55f98971f746400ae85a6dbbdd54385b7e28',3371,'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736'],
    ['3b81a88bf526758f0074132bdedb756657b23301a626b0dfdf6258a154913ee8',3041,'def554892d541c98b58f51e6c64de548a0da00ff49b70649d7849311e708f266'],
    ['52f8216fe10899751d449506a7789ca765511b2758e293ca699106844a6b786e',2616,'9fb88cc9a50ab5e9ef3de92e861222a8e8cecf24d0108ae5df05e816811e4bb2']
  ]) {
    const {source,index} = await openPublicationIndex(root, stem + '.wikblb', {size,sha256});
    assert.equal(createHash('sha256').update(index.metadata.language).digest('hex'), stem);
    members.push({...index,source,id:stem,name:'elwiktionary-20261001-' + stem + '.wikblb'});
  }
  return members;
}

test('Greek edition lookup keeps all three Wiktionary language sections with their original senses', async t => {
  const page = await readerPage(t);
  const reference = await greekReference(page);
  const topics = await reference.locator('.mw-parser-output section:has(> .mw-heading > h2)').evaluateAll(owners =>
    owners.map(section => ({
      headings:[...section.querySelectorAll('h2,h3,h4')].map(node => node.textContent.trim()),
      senses:[...section.querySelectorAll('li')].map(node => node.innerText.trim()),
      definitions:[...section.querySelectorAll('li a[title="Βικιλεξικό"]')].map(link => decodeURIComponent(new URL(link.href).pathname))
    })));
  assert.equal(topics.length, 3);
  const members = await greekMembers();
  const views = collections(members);
  const hits = search(views,'Wiktionary');
  assert.equal(hits.length, 3);
  const checked = new Set();
  for (const hit of hits) {
    assert.equal(hit.title,'Wiktionary');
    assert.deepEqual(exact(views, {title:hit.title,context:hit.context}), hit);
    const entry = await readEntry(members, hit, (owner,row) => owner.source.read(row.offset,row.length));
    const topic = topics.find(row => row.headings[0] === entry.language + ' (' + entry.language_code + ')');
    assert.ok(topic, entry.language);
    assert.deepEqual(entry.sections.map(section => section.title), topic.headings);
    assert.ok(topic.senses.includes('Βικιλεξικό'));
    assert.deepEqual(topic.definitions, ['/wiki/Βικιλεξικό']);
    checked.add(topic);
    const shown = await page.evaluate(async entry => {
      const {renderEntry} = await import('/renderer.js');
      const {expandArticleForInspection} = await import('/check-edition-text.js');
      const main = document.querySelector('main');
      window.actions = [];
      main.replaceChildren(renderEntry(entry, target => window.actions.push(target)));
      expandArticleForInspection(main);
      return main.innerText;
    }, entry);
    for (const text of [...topic.headings,...topic.senses]) assert.ok(shown.includes(text), entry.language + ' / ' + text);
    for (const other of topics) if (other !== topic) assert.ok(!shown.includes(other.headings[0]));
    const definition = page.getByRole('link', {name:'Βικιλεξικό',exact:true});
    assert.equal(await definition.count(),1);
    await definition.focus();
    assert.deepEqual(await page.evaluate(() => window.actions), []);
    await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(() => window.actions), [topic.definitions[0].slice('/wiki/'.length)]);
    t.diagnostic(JSON.stringify({owner:entry.language, headings:topic.headings.length, sourceListItems:topic.senses.length}));
  }
  assert.equal(checked.size, topics.length);
});

test('a Greek fallback fragment moves focus to the visible sibling disclosure', async t => {
  const page = await readerPage(t), reference = await greekReference(page);
  const canonical = 'Κύριο_όνομα_2';
  const source = reference.locator('h3[id="'+canonical+'"]');
  const name = (await source.innerText()).trim();
  const fragment = await source.locator(':scope > [typeof="mw:FallbackId"]').getAttribute('id');
  assert.equal(name,'Κύριο όνομα');
  assert.equal(fragment,'.CE.9A.CF.8D.CF.81.CE.B9.CE.BF_.CF.8C.CE.BD.CE.BF.CE.BC.CE.B1_2');
  const members = await greekMembers(), views = collections(members);
  const read = hit => readEntry(members,hit,(owner,row)=>owner.source.read(row.offset,row.length));
  // The English record also contains a heading with this name. Its ID
  // lacks the duplicate suffix; the stored fragment belongs to German.
  const en = members.find(m=>m.metadata.language_code==='en'), de = members.find(m=>m.metadata.language_code==='de');
  const hit = await readingLink(views,{title:'Wiktionary',fragment,context:en.id},read);
  assert.equal(hit.dictionary,de.id);
  const entry = await read(hit);
  const cdp = await page.context().newCDPSession(page);
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:780});
    const landing = await page.evaluate(async ({entry,fragment,canonical})=>{
      const {renderEntry,revealFragment} = await import('/renderer.js');
      const main = document.querySelector('main');
      main.replaceChildren(renderEntry(entry,()=>{}));
      const section = document.getElementById(canonical);
      section.open=false;
      const opened = revealFragment(main,fragment);
      const focus = document.activeElement, rect=focus.getBoundingClientRect();
      return {opened,sectionOpen:section.open,focusedId:focus.id,sameSummary:focus===section.firstElementChild,
        tabStop:focus.tabIndex>=0,visible:rect.width>0 && rect.height>0 && rect.bottom>0 && rect.top<innerHeight};
    },{entry,fragment,canonical});
    assert.deepEqual(landing,{opened:true,sectionOpen:true,focusedId:fragment,sameSummary:true,tabStop:true,visible:true});
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    const focused=nodes.filter(n=>!n.ignored && n.role?.value==='DisclosureTriangle' &&
      n.properties?.some(p=>p.name==='focused' && p.value.value===true));
    assert.deepEqual(focused.map(n=>n.name.value),[name]);
    const summary=page.locator('details[id="'+canonical+'"] > summary');
    const painted=await summary.screenshot({animations:'disabled'});
    const previous=await summary.screenshot({animations:'disabled',style:"summary::after{content:'›' !important}"});
    assert.ok(painted.equals(previous),'hiding the decorative glyph from AX must not change the painted summary');
    t.diagnostic(width+'px '+name+' heading: '+createHash('sha256').update(painted).digest('hex'));
    await page.keyboard.press('Enter');
    assert.equal(await page.locator('details[id="'+canonical+'"]').evaluate(d=>d.open),false);
    await page.keyboard.press('Enter');
    assert.equal(await page.locator('details[id="'+canonical+'"]').evaluate(d=>d.open),true);
  }
});

test('fallback fragments on empty language sections focus the visible owner, not the zero-sized marker', async t => {
  const page=await readerPage(t), cdp=await page.context().newCDPSession(page);
  await page.emulateMedia({reducedMotion:'reduce'});
  const fixtures=new URL('../../compiler/src/encoder/testdata/',import.meta.url);
  for(const [file,sha,language,fallback] of [
    ['bn-longingly/reader128.json','26393afa5504e792f5fbc3d7acdfd5af5c924918ec784f1358a218f2b48acdcd','ইংরেজি','.E0.A6.87.E0.A6.82.E0.A6.B0.E0.A7.87.E0.A6.9C.E0.A6.BF'],
    ['cs-organization/owned-reader50.json','ea1b6adc36a5f4caaae6abb43f6c93cb69042474091133a114278ec19b4d3626','čeština','.C4.8De.C5.A1tina'],
    ['ur-lexical66/reader.json','a99ee2d1c43f04f545fac689c32efc86b78e1dd1dddc783f152739c4def7cb85','اردو','.D8.A7.D8.B1.D8.AF.D9.88']
  ]) {
    const raw=await readFile(new URL(file,fixtures));assert.equal(createHash('sha256').update(raw).digest('hex'),sha);
    const {entries:[entry]}=JSON.parse(raw);
    assert.deepEqual(entry.sections.filter(s=>s.level===2 && s.title===language)
      .map(s=>[s.anchor,s.anchor_fallback,s.blocks.length]),[[language,fallback,0]]);
    for(const width of [360,900]) {
      await page.setViewportSize({width,height:620});
      await page.evaluate(async entry=>{
        const {renderEntry}=await import('/renderer.js');
        document.querySelector('main').replaceChildren(renderEntry(entry,()=>{}));
        await document.fonts.load('16px Reader'); await document.fonts.ready;
      },entry);
      const owner=page.locator('.entry-language');
      let canonicalPaint;
      for(const id of [language,fallback]) {
        const actual=await page.evaluate(async ({id,language,fallback})=>{
          const {revealFragment}=await import('/renderer.js'), main=document.querySelector('main');
          const owner=main.querySelector('.entry-language'), marker=document.getElementById(fallback);
          document.activeElement.blur(); scrollTo(0,document.body.scrollHeight);
          const found=revealFragment(main,id), focus=document.activeElement, rect=focus.getBoundingClientRect();
          return {found,focusedOwner:focus===owner && focus.id===language,tabIndex:focus.tabIndex,
            visible:rect.width>0 && rect.height>0 && rect.bottom>0 && rect.top<innerHeight,
            preserved:marker.parentNode===owner && !marker.hasAttribute('tabindex')};
        },{id,language,fallback});
        assert.deepEqual(actual,{found:true,focusedOwner:true,tabIndex:-1,visible:true,preserved:true},language+' '+id);
        const {nodes}=await cdp.send('Accessibility.getFullAXTree');
        const focused=nodes.find(n=>!n.ignored && n.properties?.some(p=>p.name==='focused'&&p.value.value===true) && n.role.value==='paragraph');
        assert.ok(focused,language+' paragraph must have accessibility focus');
        assert.deepEqual(nodes.filter(n=>n.parentId===focused.nodeId && n.role.value==='StaticText').map(n=>n.name.value),
          [language.toUpperCase()],language+' visible paragraph text'); // .entry-language uses text-transform:uppercase
        // Compare the actual glyph crop, not the browser's animated focus-ring
        // corners. The alternate marker has no painted area of its own.
        const clip=await owner.evaluate(n=>{
          const range=document.createRange();range.selectNodeContents(n.lastChild);
          const box=range.getBoundingClientRect();
          return {x:box.x+scrollX,y:box.y+scrollY,width:box.width,height:box.height};
        });
        assert.ok(clip.width>0 && clip.height>0);
        const paint=await page.screenshot({clip,animations:'disabled'});
        if(id===language)canonicalPaint=paint;
        else assert.ok(paint.equals(canonicalPaint),'Paint differs for '+language+' at '+width);
      }
    }
  }
});

test('the genuine Urdu definition paints the authored words that a zero-size copy cannot witness', async t => {
  const base=new URL('../../compiler/src/encoder/testdata/ur-lexical66/',import.meta.url);
  const [raw,response]=await Promise.all(['page.raw.wikitext','reader.json'].map(f=>readFile(new URL(f,base))));
  assert.deepEqual([raw,response].map(bytes=>createHash('sha256').update(bytes).digest('hex')),[
    '95833d1d5018cd4f9e1de02a60134ad99f275788d6b755906eea2f155bf0dd22',
    'a99ee2d1c43f04f545fac689c32efc86b78e1dd1dddc783f152739c4def7cb85']);
  const senses=raw.toString().split('\n').filter(line=>line.startsWith('# ')).map(s=>s.slice(2));
  assert.equal(senses.length,1);
  const [expected]=senses, {entries:[entry]}=JSON.parse(response);
  const page=await readerPage(t);
  for(const width of [360,900]) {
    await page.setViewportSize({width,height:620});
    const seen=await page.evaluate(async ({entry,expected})=>{
      const {renderEntry}=await import('/renderer.js');
      const main=document.querySelector('main');
      const block=entry.sections.flatMap(s=>s.blocks).find(b=>b.kind==='definition');
      if(block.spans.length!==1 || block.spans[0].text!==expected) throw Error('Unexpected Urdu definition');
      function measure(){
        main.replaceChildren(renderEntry(entry,()=>{}));
        const walker=document.createTreeWalker(main,NodeFilter.SHOW_TEXT);
        let node;while((node=walker.nextNode())&&node.data!==expected){}
        if(!node)throw Error('Definition node missing');
        const range=document.createRange();range.selectNodeContents(node);
        return {definition:!!node.parentElement.closest('.definition'),size:parseFloat(getComputedStyle(node.parentElement).fontSize),
          paintedExtent:[...range.getClientRects()].some(r=>r.width>0&&r.height>0)};
      }
      const original=measure();block.spans[0].font_scale=0;
      return [original,measure()];
    },{entry,expected});
    assert.ok(seen[0].definition && seen[0].size>0 && seen[0].paintedExtent);
    assert.deepEqual(seen[1],{definition:true,size:0,paintedExtent:false});
  }
});

test('completed viewport renders do not qualify a dictionary with no visible expected body', async t => {
  const root=fileURLToPath(new URL('../tests/fixtures/',import.meta.url)), name='el-wiktionary-p855-dutch.wikblb';
  const {source,index}=await openPublicationIndex(root,name,{
    size:3371,sha256:'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736'
  });
  const member={source,...index,id:name,name};
  assert.deepEqual(index.rows.map(row=>row.title),['Wiktionary']);
  const hit=exact(collections([member]),{title:'Wiktionary',context:name});
  const entry=await readEntry([member],hit,(owner,row)=>owner.source.read(row.offset,row.length));
  const page=await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([
      import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')
    ]));
  });
  for(const narrowBodyLost of [false,true]) {
    if(narrowBodyLost) await page.addStyleTag({content:
      '@media(max-width:640px){main :not(h1,h1 *){font-size:0!important} main h1{font-size:24px!important}}'
    });
    const views=[],categories={};
    for(const width of [1000,640]) {
      await page.setViewportSize({width,height:780});
      const [seen]=await page.evaluate(inspectBatch,{edition:'elwiktionary',entries:[entry]});
      assert.ifError(seen.error);
      assert.equal(await page.locator('main h1').innerText(),'Wiktionary');
      assert.equal(seen.problems.missingHeading,undefined);
      const blank=narrowBodyLost && width===640;
      assert.equal(seen.bodyNodes===0,blank);
      assert.equal(!!seen.problems.emptyVisibleBody,blank);
      views.push(1);
      for(const reason of Object.keys(seen.problems)) categories[reason]=(categories[reason]??0)+1;
    }
    // The stored record and both actual renders exist in both cases. No
    // native scan or whole Greek publication is supplied by this control.
    const result=editionCoverage({selectedStatus:'built',indexed:index.rows.length,decoded:1,views,
      members:1,completedMembers:1,indexFailures:0,categories},{nativeComparison:'no-reader-row'},[[name,{}]]);
    assert.equal(result.fullLayoutAtBothWidths,true);
    assert.equal(!!result.readerReviewPending,narrowBodyLost);
  }
});

test('the two medisch return links reveal the same authored heading without switching entries', async t => {
  const raw=await readFile(new URL('../../compiler/src/encoder/li-medisch-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'7730d3d6c3394508bb7500d5ffb9ad972393ea63bf7295e2856cc251fbeec7b5');
  const {entries:[entry]}=JSON.parse(raw);
  assert.equal(entry.title,'medisch');
  assert.equal(entry.sections[2].anchor,'Bieveugelik_naamwaord');
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry,revealFragment}=await import('/renderer.js');
    const main=document.querySelector('main');
    window.jumps=[];
    main.replaceChildren(renderEntry(entry,target=>{
      window.jumps.push([target,revealFragment(main,target.slice(1))]);
    }));
    for(const d of main.querySelectorAll('details'))d.open=true;
  },entry);
  const original=await page.locator('main > :first-child').elementHandle();
  const fragment='#Bieveugelik naamwaord', heading=page.locator('details[id="Bieveugelik_naamwaord"]');
  // These are separate link occurrences in the actual stored text, not a
  // synthesized back button. Exercise both even when their destination agrees.
  for(const label of ['[↑',']']) {
    const link=page.getByRole('link',{name:label,exact:true}).filter({visible:true});
    const target=link.and(page.locator('a[href*="Bieveugelik"]'));
    assert.equal(await target.count(),1);
    await target.focus();
    await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.jumps.at(-1)),[fragment,true]);
    assert.equal(await heading.evaluate(d=>d.open && d.contains(document.activeElement)),true);
    assert.ok(await original.evaluate(node=>node.isConnected && node===document.querySelector('main').firstElementChild));
  }
  assert.equal(await page.evaluate(()=>window.jumps.length),2);
});

test('French eso renders all five named Reader results with their own senses and word links', async t => {
  const root = new URL('../../compiler/src/encoder/testdata/fr-eso-organization/', import.meta.url);
  const hash = value => createHash('sha256').update(value).digest('hex');
  const raw = await readFile(new URL('raw.wikitext', root));
  assert.equal(hash(raw),'805e2b6ba01b13442a4c27e7e958a56b8a83cd25daad9ea37729a8f66906c2dd');
  const sections = raw.toString().split(/^== \{\{langue\|([^}]+)\}\} == *$/gm);
  assert.deepEqual(sections.filter((_,i) => i%2), ['conv','es','avk','pln','cs']);
  const page = await readerPage(t);
  for (const [code,owner,pin,needles,actions] of [
    ['conv','Conventions internationales','0652aa2c3bfbb717629a917af141a22b9f8504561ab3d091c8d79638c96c26e2',['Code ISO 639-3 de la langue des signes estonienne.'],['langue des signes estonienne']],
    ['es','espagnol','75cb62b610c3d47bd523b7b4bbeec8e398fb30ddebc4e7a79a45ca3390cf4d54',['Neutre de ése: Ça.'],['ése','ça']],
    ['avk','kotava','9f7f6c52d1c67b0eddb4f1812ebb9665270a44a535dfb21dfa0e0a6012bf3e7a',['Forme du participe actif es'],['es#avk']],
    ['pln','Palenquero','023356d1137ddda215d032b734e3d0a1f1994694a40a4cd92d80e7625a8b6909',['Ça.'],['ça']],
    ['cs','tchèque','891349083be6b2ef9fb6ba67430eb749342cfbd0120438d3d97c6392d287bed1',['As d’un jeu de carte.','Ace.'],['as','ace']]
  ]) {
    const sourceSection = sections[sections.indexOf(code)+1];
    for (const target of actions)
      assert.ok(sourceSection.includes('[[' + target + ']]') || sourceSection.includes('[[' + target + '|'));
    const bytes = await readFile(new URL(code + '.json',root));
    assert.equal(hash(bytes),pin);
    const captured = JSON.parse(bytes);
    assert.deepEqual([captured.schema,captured.query,captured.language,captured.entries.length],
      ['dict.results.v1','eso',owner,1]);
    await page.evaluate(async captured => {
      const {validate} = await import('/validate.js');
      const {renderEntry} = await import('/renderer.js');
      const {expandArticleForInspection} = await import('/check-edition-text.js');
      const main = document.querySelector('main');
      window.actions = [];
      main.replaceChildren(renderEntry(validate(captured).entries[0],target=>window.actions.push(target),
        {allowImages:false,allowAudio:false,collapseOtherSections:false}));
      expandArticleForInspection(main);
    }, captured);
    const senses = page.locator('main .definition > .body');
    assert.equal(await senses.count(),needles.length,owner);
    for (const [i,needle] of needles.entries()) {
      const body = senses.nth(i);
      assert.ok(await body.isVisible() && (await body.innerText()).includes(needle), owner + ' ' + needle);
    }
    const links = page.locator('main .definition > .body a[href^="#"]');
    assert.deepEqual(await links.evaluateAll(nodes => nodes.map(a=>decodeURIComponent(a.hash.slice(1)))), actions);
    for (const link of await links.all()) {
      await link.focus();
      assert.ok(await link.evaluate(a=>a===document.activeElement));
      await page.keyboard.press('Enter');
    }
    assert.deepEqual(await page.evaluate(()=>window.actions),actions);
  }
  // The separate Unclassified banner needs container capabilities from its binary header.
});

test('French eso source heading IDs and visible section headings are not interchangeable in the retained Reader output',async t=>{
  const root=new URL('../../compiler/src/encoder/testdata/fr-eso-organization/',import.meta.url);
  const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
  const expanded=await readFile(new URL('expanded.wikitext',root));
  assert.equal(hash(expanded),'dbaad0135b229f19182b6d7bb2ca5dcec92458e4201d97c238f631071008db4f');
  const source=new Map([...expanded.toString().matchAll(/^=== <span class="titredef" id="([^"]+)">([^<>]+)<\/span>/gm)]
    .map(([,id,title])=>[id,title]));
  assert.equal(source.size,5);
  const page=await readerPage(t), missing=[];
  for(const [code,id,pin] of [
    ['conv','conv-symb-1','0652aa2c3bfbb717629a917af141a22b9f8504561ab3d091c8d79638c96c26e2'],
    ['es','es-flex-pronom-dém-1','75cb62b610c3d47bd523b7b4bbeec8e398fb30ddebc4e7a79a45ca3390cf4d54'],
    ['avk','avk-flex-adj-1','9f7f6c52d1c67b0eddb4f1812ebb9665270a44a535dfb21dfa0e0a6012bf3e7a'],
    ['pln','pln-pronom-dém-1','023356d1137ddda215d032b734e3d0a1f1994694a40a4cd92d80e7625a8b6909'],
    ['cs','cs-nom-1','891349083be6b2ef9fb6ba67430eb749342cfbd0120438d3d97c6392d287bed1']
  ]){
    const bytes=await readFile(new URL(code+'.json',root));assert.equal(hash(bytes),pin);
    const reply=JSON.parse(bytes),title=source.get(id);
    assert.equal(reply.query,'eso');assert.equal(reply.entries[0].language_code,code);assert.ok(title);
    const result=await page.evaluate(async({reply,id,title})=>{
      const {validate}=await import('/validate.js'),{renderEntry,revealFragment}=await import('/renderer.js');
      const [entry]=validate(reply).entries, owner=entry.sections.filter(s=>s.title===title);
      if(owner.length!==1||!owner[0].anchor)throw Error('No unique printed heading for '+title);
      const root=document.querySelector('main');
      root.replaceChildren(renderEntry(entry,()=>{}));
      const authored=revealFragment(root,id);
      const heading=revealFragment(root,owner[0].anchor);
      const focused=document.activeElement;
      return {authored,heading,visible:root.contains(focused)&&focused.getBoundingClientRect().height>0};
    },{reply,id,title});
    assert.deepEqual([result.heading,result.visible],[true,true],code);
    if(!result.authored)missing.push(id);
  }
  // Historical, digest-bound findings, not expected behavior for a new compile.
  assert.deepEqual(missing,[...source.keys()]);
  t.diagnostic('5/5 printed section destinations reached; missing authored fragment IDs: '+missing.join(', '));
});

async function betawiPisanyRecord() {
  const base = new URL('../tests/fixtures/',import.meta.url);
  const contract = JSON.parse(await readFile(new URL('bew-pisany-contract01.json',base)));
  const raw = await readFile(new URL(contract.reference_response.path,base));
  assert.equal(createHash('sha256').update(raw).digest('hex'),contract.reference_response.sha256);
  const lookup = JSON.parse(raw);
  const root = fileURLToPath(new URL('bew-pisany/',base)), name = contract.member_relative;
  const {index,source} = await openPublicationIndex(root,name,{size:contract.member.bytes,sha256:contract.member.sha256});
  const member = {source,...index,id:name,name};
  const hits = search(collections([member]),'pisa');
  assert.equal(hits.length,1);
  const entry = await readEntry([member],hits[0],(owner,row)=>owner.source.read(row.offset,row.length));
  assert.deepEqual([entry.language,entry.title,index.rows.length],[lookup.language,lookup.query,lookup.record_count]);
  return {contract,entry,reference:lookup.entries[0]};
}

test('Betawi Polish headword and sense retain distinct keyboard targets beside pronunciation', async t => {
  const {entry,reference}=await betawiPisanyRecord();
  const section=reference.sections[1], blocks=section.blocks;
  assert.deepEqual([reference.language,reference.language_code,section.title],['Pol','pl','pisany [pl]']);
  assert.deepEqual(blocks.map(b=>b.kind),['heading','indent','term','definition','term','table']);
  assert.deepEqual(reference.organization.lexemes,[]); // Historical output, not the current Writer.
  const label=b=>b.spans.map(s=>s.text+(s.trail??'')).join('').trim();
  assert.deepEqual([label(blocks[1]),label(blocks[2]),label(blocks[3])],[
    'pi‧sa‧ny /piˈsa.nɨ/','Dumanan','ragem dumanan penyipat mandaan lanangan deri pisać']);
  const keys=[blocks[0],blocks[3]].flatMap(b=>b.spans.filter(s=>s.kind==='link').map(s=>[s.text,s.target]));
  assert.deepEqual(keys,[['pl','pl:pisany'],['pisać','pisać#Basa Pol']]);
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    window.actions=[];
    document.querySelector('main').replaceChildren(renderEntry(entry,t=>window.actions.push(t),
      {allowImages:false,collapseOtherSections:true}));
  },entry);
  const group=page.locator('main details.meaning');
  for (const width of [390,900]) {
    await page.setViewportSize({width,height:780});
    await page.evaluate(()=>document.fonts.ready);
    assert.equal(await group.count(),1);
    assert.equal(await group.evaluate(d=>d.open),true);
    assert.equal(await group.getByText('pi‧sa‧ny',{exact:true}).isVisible(),true);
    assert.equal(await group.getByText('/piˈsa.nɨ/',{exact:true}).isVisible(),true);
    assert.ok((await group.innerText()).includes(label(blocks[3])));
    for (const [name,target] of keys) {
      const link=group.getByRole('link',{name,exact:true});
      assert.equal(await link.count(),1);
      assert.equal(await link.isVisible(),true);
      await link.focus();
      assert.equal(await link.evaluate(a=>document.activeElement===a),true);
      await page.keyboard.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.actions.splice(0)),[target]);
      assert.equal(await group.evaluate(d=>d.open),true);
    }
  }
});

test('Betawi pisany exposes all native inflection cells and repeated link actions on keyboard expansion', async t => {
  const {contract,entry,reference:record} = await betawiPisanyRecord();
  const reference = record.sections[1].blocks[5].table;
  const page = await readerPage(t);
  await page.evaluate(async entry => {
    const {renderEntry} = await import('/renderer.js');
    window.actions = [];
    document.querySelector('main').append(renderEntry(entry,target=>window.actions.push(target),{allowImages:false}));
  },entry);
  const table = page.locator('main table').filter({hasText:contract.expected.caption_text});
  assert.equal(await table.count(),1);
  const toggle = table.locator('caption button');
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Accessibility.enable');
  const {root:doc} = await cdp.send('DOM.getDocument');
  const {nodeId} = await cdp.send('DOM.querySelector',{nodeId:doc.nodeId,selector:'.table-caption-disclosure-rows'});
  const {nodeIds} = await cdp.send('DOM.querySelectorAll',{nodeId,selector:'a'});
  const linkIDs = new Set(await Promise.all(nodeIds.map(async nodeId =>
    (await cdp.send('DOM.describeNode',{nodeId})).node.backendNodeId)));
  async function accessibleLinks() {
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    return nodes.filter(n=>linkIDs.has(n.backendDOMNodeId) && !n.ignored && n.role?.value === 'link').map(n=>n.name.value);
  }
  assert.equal(linkIDs.size,4);
  const sourceRows = reference.rows.map(row=>row.cells.map(cell=>({
    tag:cell.header ? 'TH' : 'TD',cols:cell.colspan,rows:cell.rowspan,
    text:cell.spans.map(s=>s.text+s.trail).join(''),
    links:cell.spans.filter(s=>s.kind==='link').map(s=>[s.text,s.target])
  })));
  const links = sourceRows.flat().flatMap(cell=>cell.links);
  const policy = reference.caption_disclosure;
  assert.equal(await toggle.innerText(),policy.expand_label);
  assert.equal(await toggle.getAttribute('aria-expanded'),'false');
  assert.deepEqual(await accessibleLinks(),[]);
  await toggle.focus();
  await page.keyboard.press('Enter');
  assert.equal(await toggle.innerText(),policy.collapse_label);
  assert.equal(await toggle.getAttribute('aria-expanded'),'true');
  assert.deepEqual(await accessibleLinks(),links.map(([text])=>text));
  const observed = await table.evaluate(table=>Array.from(table.tBodies[0].rows,row=>Array.from(row.cells,cell=>({
    tag:cell.tagName,cols:cell.colSpan,rows:cell.rowSpan,text:cell.innerText,
    links:Array.from(cell.querySelectorAll('a'),a=>[a.innerText,decodeURIComponent(a.hash.slice(1))])
  }))));
  assert.deepEqual(observed,sourceRows);
  // Original page 5351/revision 57725: three [[pisany]] self-links
  // and six triple-quoted row labels, not seven navigation targets.
  // Test the ink of the actual text run: inspecting a TD's computed
  // weight misses emphasis applied only to its descendant span.
  const emphasized = await table.evaluate(table=>Array.from(table.tBodies[0].rows,(row,r)=>
    Array.from(row.cells,(cell,c)=>{
      const walker=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT);
      const words=[];
      for(let n=walker.nextNode();n;n=walker.nextNode())
        if(n.data.trim() && Number(getComputedStyle(n.parentElement).fontWeight)>=600)words.push(n.data);
      return words.length?[r,c,words.join(''),cell.querySelector('a,button,[tabindex]')!==null]:null;
    }).filter(Boolean)).slice(2).flat());
  assert.deepEqual(emphasized,[
    [2,0,'pripenamaan',false],[2,1,'pisany',false],[2,2,'pisany',false],
    [3,0,'pripenggablegan',false],[4,0,'pripengasian',false],
    [5,0,'priperoléan',false],[5,2,'pisany',false],
    [6,0,'pripenyerèntaan',false],[7,0,'pripenempatan',false]
  ]);
  for (const width of [360,960]) {
    await page.setViewportSize({width,height:780});
    await page.evaluate(()=>document.fonts.ready);
    const grid = await table.evaluate(table=>Array.from(table.tBodies[0].rows,row=>Array.from(row.cells,cell=>{
      const r = cell.getBoundingClientRect();
      return {left:r.left,right:r.right,height:r.height};
    })));
    const columns = grid[1]; // The native lookup's second row has seven single-column headers.
    assert.deepEqual(sourceRows[1].map(cell=>cell.cols),[1,1,1,1,1,1,1]);
    for (const [r,cells] of sourceRows.entries()) {
      let column = 0;
      for (const [c,cell] of cells.entries()) {
        const box = grid[r][c];
        assert.ok(box.height > 0 && box.right > box.left);
        assert.ok(Math.abs(box.left - columns[column].left) <= 1,`left edge at ${width}, row ${r}, cell ${c}`);
        column += cell.cols;
        assert.ok(Math.abs(box.right - columns[column-1].right) <= 1,`right edge at ${width}, row ${r}, cell ${c}`);
      }
      assert.equal(column,columns.length);
    }
  }
  for (const link of await table.locator('tbody').getByRole('link').all()) {
    await link.focus();
    await page.keyboard.press('Enter');
  }
  assert.deepEqual(await page.evaluate(()=>window.actions),links.map(([,target])=>target));
  await toggle.focus();
  await page.keyboard.press('Space');
  assert.equal(await toggle.getAttribute('aria-expanded'),'false');
  assert.ok(await toggle.evaluate(b=>b === document.activeElement));
  assert.deepEqual(await accessibleLinks(),[]);
});

test('Malagasy ti keeps the selected language’s authored senses, examples and keyboard actions together', async t => {
  const root = new URL('../../compiler/src/encoder/testdata/mg-ti-pos/', import.meta.url);
  const raw = await readFile(new URL('raw.wikitext',root));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'c05eb38e0b67e5dbf2dbdc8cc5ad38ed1c844a70d717b4a1015fd7544db65d97');
  const languages = raw.toString().split(/^==\{\{=([^}]+)=\}\}==[ \t]*$/gm);
  const page = await readerPage(t);
  for (const [code,owner,pin,sections] of [
    ['sq','Albanian','c0c7fcb504b41dd63bad48ec029bae9e11d24d317a23d51509ced8649997e139',[['Mpisolo anarana',1,0]]],
    ['yo','Yoruba','9b84ab246aedbff4d0c30f21f2de0b8480a227df786f7dd5d27d8626deb38023',[['Matoanteny',5,1],['Mpisolo anarana',1,1]]]
  ]) {
    const ownerIndex = languages.indexOf(code);
    assert.ok(ownerIndex > 0);
    const lines = languages[ownerIndex+1].split('\n');
    const definitions = lines.filter(line=>line.startsWith('# ')).map(line=>line.slice(2));
    const examples = lines.filter(line=>line.startsWith('#* ')).map(line=>line.slice(3).replace(/'{2,3}/g,''));
    const bytes = await readFile(new URL('ti-'+code+'.json',root));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),pin);
    const result = JSON.parse(bytes);
    assert.deepEqual([result.query,result.language,result.entries.length],['ti',owner,1]);
    await page.evaluate(async result => {
      const {validate} = await import('/validate.js');
      const {renderEntry} = await import('/renderer.js');
      window.actions = [];
      document.querySelector('main').replaceChildren(renderEntry(validate(result).entries[0],
        target=>window.actions.push(target), {allowImages:false,allowAudio:false,collapseOtherSections:true}));
    },result);
    const groups = page.locator('main details').filter({has:page.locator('.definition')});
    assert.equal(await groups.count(),sections.length);
    let sensesSeen = 0, examplesSeen = 0;
    const targets = [];
    for (const [i,[heading,senses,quotes]] of sections.entries()) {
      const group = groups.nth(i), summary = group.locator(':scope > summary');
      assert.ok((await summary.innerText()).includes(heading));
      const bodies = group.locator('.definition > .body'), quotations = group.locator('.quotation > .body');
      assert.deepEqual(await bodies.allInnerTexts(),definitions.slice(sensesSeen,sensesSeen+senses)
        .map(line=>line.replace(/\[\[([^\]]+)\]\]/g,'$1')));
      assert.deepEqual(await quotations.allInnerTexts(),examples.slice(examplesSeen,examplesSeen+quotes));
      for (const body of await bodies.all()) assert.ok(await body.isVisible());
      for (const quotation of await quotations.all()) assert.ok(await quotation.isVisible());
      await summary.focus();
      await page.keyboard.press('Enter');
      assert.equal(await bodies.first().isVisible(),false);
      if (i+1 < sections.length) assert.ok(await groups.nth(i+1).locator('.definition').first().isVisible());
      await page.keyboard.press('Enter');
      assert.ok(await bodies.first().isVisible());
      const links = bodies.getByRole('link');
      const expected = definitions.slice(sensesSeen,sensesSeen+senses).flatMap(line=>
        [...line.matchAll(/\[\[([^\]]+)\]\]/g)].map(match=>match[1]));
      assert.deepEqual(await links.allInnerTexts(),expected);
      for (const link of await links.all()) {
        await link.focus();
        await page.keyboard.press('Enter');
      }
      targets.push(...expected);
      sensesSeen += senses;
      examplesSeen += quotes;
    }
    assert.equal(sensesSeen,definitions.length);
    assert.equal(examplesSeen,examples.length);
    assert.deepEqual(await page.evaluate(()=>window.actions),targets);
  }
});

test('Chinese Wiktionary paints and separately focuses the reading and base of たびぢ', async t => {
  const root = fileURLToPath(new URL('../../android/app/src/test/resources/', import.meta.url));
  const name = 'zh-tabiji-typed-ruby.wikblb';
  const {source,index} = await openPublicationIndex(root, name, {size:1852,
    sha256:'5a674511ec65701532d90c002e9285d76dcbe806c050a488c463b79a24bfcce4'});
  const member = {id:name,name,source,...index};
  const hit = exact(collections([member]), {title:'たびぢ',context:name});
  const entry = await readEntry([member], hit, (owner,row) => owner.source.read(row.offset,row.length));
  assert.deepEqual([entry.title,entry.language,entry.language_code], ['たびぢ','日語','ja']);
  const page = await readerPage(t);
  await page.evaluate(async entry => {
    const {renderEntry} = await import('/renderer.js');
    window.actions = [];
    document.querySelector('main').append(renderEntry(entry, target => window.actions.push(target),
      {allowAudio:false,allowImages:false,collapseOtherSections:false}));
    await document.fonts.ready;
  }, entry);
  const ruby = page.locator('main ruby');
  assert.equal(await ruby.count(), 1);
  const base = ruby.getByRole('link',{name:'旅路',exact:true});
  const reading = ruby.getByRole('link',{name:'たびじ',exact:true});
  const cell = ruby.locator('xpath=ancestor::td[1]');
  async function inkRows(selector, original) {
    // A line box includes font ascent/descent even where it paints no glyph.
    // Hide only this link while preserving the table and Ruby layout.
    const hidden = await cell.screenshot({style:selector + ' { visibility: hidden !important; }'});
    return page.evaluate(async pngs => {
      const images = await Promise.all(pngs.map(async png => {
        const bytes = Uint8Array.from(atob(png), ch => ch.charCodeAt(0));
        return createImageBitmap(new Blob([bytes], {type:'image/png'}));
      }));
      const canvas = document.createElement('canvas');
      canvas.width = images[0].width; canvas.height = images[0].height;
      const ctx = canvas.getContext('2d',{willReadFrequently:true});
      const pixels = images.map(image => {
        if (image.width !== canvas.width || image.height !== canvas.height) throw Error('Ruby layout changed');
        ctx.drawImage(image,0,0); image.close();
        return ctx.getImageData(0,0,canvas.width,canvas.height).data;
      });
      let top = canvas.height, bottom = -1;
      const [shown,hidden] = pixels;
      for (let p=0;p<shown.length;p+=4) {
        if (Math.max(Math.abs(shown[p]-hidden[p]), Math.abs(shown[p+1]-hidden[p+1]),
                     Math.abs(shown[p+2]-hidden[p+2])) < 24) continue;
        const y = Math.floor(p/(4*canvas.width));
        top = Math.min(y,top); bottom = Math.max(y,bottom);
      }
      return {top,bottom};
    }, [original,hidden].map(png => png.toString('base64')));
  }
  const observations = [];
  // The retained App190 comparison uses these viewport sizes and two distinct link ranges.
  for (const [width,height] of [[900,700],[640,600]]) {
    await page.setViewportSize({width,height});
    await ruby.scrollIntoViewIfNeeded();
    const [baseBox,readingBox] = await Promise.all([base.boundingBox(),reading.boundingBox()]);
    assert.ok(baseBox && readingBox && baseBox.width > 0 && readingBox.width > 0);
    const image = await cell.screenshot();
    const baseInk = await inkRows('ruby .compiled-ruby-base a',image), readingInk = await inkRows('ruby rt a',image);
    assert.ok(readingInk.top <= readingInk.bottom && baseInk.top <= baseInk.bottom);
    assert.ok(readingInk.bottom < baseInk.top, JSON.stringify({width,readingInk,baseInk}));
    assert.ok(readingBox.x < baseBox.x + baseBox.width && baseBox.x < readingBox.x + readingBox.width);
    const [baseSize,readingSize] = await Promise.all([base,reading].map(link =>
      link.evaluate(a => parseFloat(getComputedStyle(a).fontSize))));
    assert.equal(baseSize, 2 * readingSize);
    await base.focus();
    for (const link of [base,reading]) {
      assert.ok(await link.evaluate(a => a === document.activeElement));
      assert.equal(await link.getAttribute('href'), '#' + encodeURIComponent('旅路#日語'));
      await page.keyboard.press('Enter');
      await page.keyboard.press('Tab');
    }
    observations.push({width,height,baseSize,readingSize,baseInk,readingInk});
  }
  assert.deepEqual(await page.evaluate(() => window.actions), Array(4).fill('旅路#日語'));
  t.diagnostic(JSON.stringify({title:entry.title,observations}));
});

test('Serbian green paints the authored palette and retains its word links', async t => {
  const source = zstdDecompressSync(await readFile(new URL('../../compiler/src/encoder/testdata/sr-green-3521/expanded.wikitext.zst',import.meta.url)),
    {maxOutputLength:133304});
  assert.equal(createHash('sha256').update(source).digest('hex'),'11f2d3fafe006167ea8089506ea3dd787cc93d12b49f89887b17ebd8a8acf865');
  const tables = source.toString().split('{|').filter(text => text.split('\n')[1]?.includes('[[Додатак:Боје|Боје]] in Енглески'));
  assert.equal(tables.length,1);
  const cells = [...tables[0].split('\n|}')[0].matchAll(/^\| style="([^"]*)" title="[^"]+" *\| (.*)$/gm)].map(([,style,line]) => ({
    opacity:style === '' ? 1 : Number(style.split(':')[1]),
    colors:[...line.matchAll(/background-color:rgb\((\d+),(\d+),(\d+)\)/g)].map(match => match.slice(1).map(Number)),
    links:[...line.matchAll(/\[\[([^|\]]+)\|([^\]]+)\]\]/g)].map(([,target,label]) => [target,label])
  }));
  assert.equal(cells.length,16);
  assert.equal(cells.flatMap(cell => cell.colors).length,40);
  const links = cells.flatMap(cell => cell.links);
  assert.equal(links.length,22);
  const name = 'original-en.wikblb.xz';
  const root = fileURLToPath(new URL('../../android/app/src/androidTest/assets/green/',import.meta.url));
  const member = await openPublicationIndex(root,name,{size:16532,sha256:'0ee4869def9a2a7305592584e32c86a6eeb0e10693ce22590a3f11295efec9ca'});
  const owner = {...member.index,source:member.source,name,id:name};
  const hit = exact(collections([owner]),{title:'green',context:name});
  assert.equal(hit.language,'Енглески');
  const entry = await readEntry([owner],hit,(view,row) => view.source.read(row.offset,row.length));
  const page = await readerPage(t);
  await page.evaluate(async entry => {
    const {renderEntry} = await import('/renderer.js');
    window.actions = [];
    const main = document.querySelector('main');
    main.replaceChildren(renderEntry(entry,target => window.actions.push(target),{allowImages:false}));
    for (const details of main.querySelectorAll('details')) details.open = true;
    await document.fonts.ready;
  },entry);
  const table = page.locator('table').filter({has:page.getByRole('link',{name:'lime',exact:true})})
    .filter({has:page.getByRole('link',{name:'sky blue',exact:true})});
  assert.equal(await table.count(),1);
  const body = table.locator('td');
  const actual = await body.evaluateAll(cells => cells.map(cell => ({
    opacity:Number(getComputedStyle(cell).opacity),
    colors:[...cell.querySelectorAll('.compiled-inline-box')].map(el => getComputedStyle(el).backgroundColor.match(/\d+/g).map(Number)),
    links:[...cell.querySelectorAll('a')].map(a => [decodeURIComponent(a.hash.slice(1)),a.textContent])
  })));
  assert.deepEqual(actual,cells);

  async function centerPixel(chip) {
    const png = await chip.screenshot();
    return page.evaluate(async base64 => {
      const bytes = Uint8Array.from(atob(base64), c => c.charCodeAt(0));
      const image = await createImageBitmap(new Blob([bytes],{type:'image/png'}));
      const canvas = document.createElement('canvas');
      canvas.width=image.width; canvas.height=image.height;
      const ctx=canvas.getContext('2d');
      ctx.drawImage(image,0,0);
      image.close();
      return [...ctx.getImageData(canvas.width>>1,canvas.height>>1,1,1).data].slice(0,3);
    },png.toString('base64'));
  }
  // Differences between adjacent swatches cancel the page backdrop under the faded cell.
  for (const width of [390,1000]) {
    await page.setViewportSize({width,height:780});
    for (const index of [cells.findIndex(cell => cell.links.some(([target]) => target==='green#Енглески')),
                         cells.findIndex(cell => cell.opacity===.2)]) {
      const {colors,opacity} = cells[index];
      assert.equal(colors.length,3);
      const chips = body.nth(index).locator('.compiled-inline-box');
      const pixels = [];
      for (let i=0;i<3;i++) pixels.push(await centerPixel(chips.nth(i)));
      for (let i=0;i<3;i++) for (let ch=0;ch<3;ch++) {
        const actual = opacity===1 ? pixels[i][ch] : pixels[i][ch]-pixels[0][ch];
        const expected = opacity===1 ? colors[i][ch] : opacity*(colors[i][ch]-colors[0][ch]);
        assert.ok(Math.abs(actual-expected)<=1,`width ${width}, cell ${index}, swatch ${i}, channel ${ch}: ${actual} vs ${expected}`);
      }
    }
  }
  const actions = body.locator('a');
  await actions.first().focus();
  for (const [i,[,label]] of links.entries()) {
    if (i) await page.keyboard.press('Tab');
    assert.ok(await table.getByRole('link',{name:label,exact:true}).evaluate(a => a===document.activeElement));
    await page.keyboard.press('Enter');
  }
  assert.deepEqual(await page.evaluate(() => window.actions), links.map(([target]) => target));
  t.diagnostic(JSON.stringify({title:hit.title,language:hit.language,swatches:40,sampledWidths:[390,1000],keyboardActions:links.length}));
});

test('Tigrinya Sun table image links retain their source names and keyboard destinations offline', async t => {
  const page = await readerPage(t);
  const captured = gunzipSync(await readFile(new URL('../../compiler/tools/testdata/ti-planet-table/sun-observations.json.gz', import.meta.url)));
  const digest = bytes => createHash('sha256').update(bytes).digest('hex');
  assert.equal(digest(captured), 'ca5a59c6baec630ffe79e2382d77c2be6ebb298e87d2c3b1f681f3805b7e6d70');
  const source = JSON.parse(captured);
  const [root] = source.table_roots;
  assert.deepEqual([source.wiki,source.date,root.page_id,root.revision_id,root.title], ['tiwiktionary','20261001',3311,9248,'☉']);
  const [response] = JSON.parse(root.receipt).sources;
  assert.equal(digest(root.response),response.sha256);
  const reference = await page.context().browser().newPage({javaScriptEnabled:false});
  await reference.route('**/*', route => route.request().url() === response.url
    ? route.fulfill({contentType:'text/html',body:root.response}) : route.abort());
  await reference.goto(response.url);
  const heading = 'ፕላነትትን: ትእምርቲትን';
  const original = reference.locator('table').filter({has:reference.getByRole('columnheader',{name:heading,exact:true})});
  const destinations = await original.locator('td a').evaluateAll(links => links.map(link => link.href));
  const targets = destinations.map(href => {
    const url = new URL(href);
    assert.equal(url.origin, new URL(response.url).origin);
    assert.ok(url.pathname.startsWith('/wiki/'));
    return decodeURIComponent(url.pathname.slice('/wiki/'.length));
  });
  assert.equal(new Set(targets).size,29);
  assert.equal(targets.length,29);
  for (const target of targets) assert.equal(await original.getByRole('link',{name:target,exact:true}).count(),1);

  const dpr = await readFile(new URL('./testdata/ti-sun-cell-paint.dpr', import.meta.url));
  assert.equal(digest(dpr), 'f2e3ab18a4d6ee52ed43f6433d6b8ffaf792c465e78fcdcb95d89df980324920');
  const entry = decode(dpr,{title:root.title});
  await page.evaluate(async ({entry,edition}) => {
    const {renderEntry} = await import('/renderer.js');
    const {mediaView,loadInlineImage,inlineImageActionURL} = await import('/media.js');
    const settings = {allowImages:false,collapseOtherSections:false};
    window.actions = [];
    const main = document.querySelector('main');
    main.replaceChildren(renderEntry({...entry,source_edition:edition},target => window.actions.push(target),settings,
      (media,identity) => mediaView(media,settings,edition,identity),
      (el,image,occurrence) => loadInlineImage(el,image,settings,edition,occurrence),
      (target,fragment) => inlineImageActionURL(target,edition,fragment)));
    for (const detail of main.querySelectorAll('details')) detail.open = true;
  }, {entry,edition:source.wiki});
  const table = page.locator('main table').filter({has:page.getByRole('columnheader',{name:heading,exact:true})});
  const links = table.getByRole('link');
  assert.equal(await links.count(),targets.length);
  assert.equal(await table.locator('img[data-media-state="disabled"]').count(), targets.length);
  async function browserLinkNames(surface, ownerTable) {
    const index = await ownerTable.evaluate(el => Array.from(document.querySelectorAll('table')).indexOf(el));
    const session = await surface.context().newCDPSession(surface);
    try {
      const {root} = await session.send('DOM.getDocument');
      const {nodeIds} = await session.send('DOM.querySelectorAll',{nodeId:root.nodeId,selector:'table'});
      const {nodes} = await session.send('Accessibility.queryAXTree',{nodeId:nodeIds[index],role:'link'});
      return nodes.filter(node => !node.ignored).map(node => node.name.value);
    } finally {
      await session.detach();
    }
  }
  assert.deepEqual(await browserLinkNames(reference,original),targets);
  assert.deepEqual(await browserLinkNames(page,table),targets);
  await links.first().focus();
  for (const [i,target] of targets.entries()) {
    if (i) await page.keyboard.press('Tab');
    const named = table.getByRole('link',{name:target,exact:true});
    assert.equal(await named.count(),1, 'accessible link name for ' + target);
    assert.ok(await named.evaluate(link => link === document.activeElement), 'tab order for ' + target);
    await page.keyboard.press('Enter');
  }
  assert.deepEqual(await page.evaluate(() => window.actions), targets);
  t.diagnostic(JSON.stringify({page:root.page_id,revision:root.revision_id,namedLinks:targets.length,keyboardActions:targets.length}));
});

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

test('whole-edition layout inspects the reachable direct-case cells before expanding the Tagalog table again', async t => {
  const name = 'disclosure.wikblb.xz', edition = 'tlwiktionary';
  const root = fileURLToPath(new URL('../../android/app/src/androidTest/assets/tl-society/',import.meta.url));
  const {source,index} = await openPublicationIndex(root,name,{
    size:2832,sha256:'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918'
  });
  const member = {...index,name,id:name}, hit = exact(collections([member]),{title:'समाज',context:name});
  const entry = await readEntry([member],hit,(_,r)=>source.read(r.offset,r.length));
  const page = await readerPage(t);
  await page.evaluate(async () => {
    const product = Object.assign({}, ...await Promise.all([
      import('/renderer.js'), import('/media.js'), import('/check-edition-text.js'), import('/check-edition-link-name.js')
    ]));
    globalThis.Product = {...product,renderEntry(...args) {
      const rendered = product.renderEntry(...args);
      if (!window.fault) return rendered;
      // Deliberate layout/name faults on one real cell, never on the member or in the app.
      const cells = [...rendered.querySelectorAll('th,td')].filter(c=>['directsingular','directplural'].includes(c.textContent.trim()));
      if (cells.length!==2) throw Error('Missing direct-case owners');
      const cell = cells[0];
      cell.classList.add('test-overflow');
      const blank = document.createElement('a'); blank.href='#'; blank.textContent='\u00a0'; cell.append(blank);
      return rendered;
    }};
    const style = document.createElement('style');
    style.textContent='.test-overflow{position:relative;overflow:hidden}.test-overflow::after{content:"x";position:absolute;left:400%}';
    document.head.append(style);
  });
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:780});
    await page.evaluate(()=>{window.fault=false});
    const [baseline] = await page.evaluate(inspectBatch,{edition,entries:[entry]});
    assert.ifError(baseline.error);
    assert.deepEqual(baseline.problems.visibleCompilerDiagnosticExamples,['Lua error in Module:etymology/templates:']);
    await page.evaluate(()=>{window.fault=true});
    const [changed] = await page.evaluate(inspectBatch,{edition,entries:[entry]});
    assert.ifError(changed.error);
    assert.equal(changed.problems.cellOverflowCandidates,(baseline.problems.cellOverflowCandidates??0)+1);
    assert.equal(changed.problems.unnamedLinkCandidates,(baseline.problems.unnamedLinkCandidates??0)+1);
    assert.deepEqual(await page.evaluate(()=>({
      states:[...document.querySelectorAll('.table-disclosure-header > .table-disclosure > button')].map(b=>b.ariaExpanded),
      hidden:!document.querySelector('.test-overflow').getClientRects().length, actions:window.auditActions
    })),{states:['true','true'],hidden:true,actions:[]});
  }
});

test('the edition reviewer reads and focuses an unnamed action in the disclosure state that exposed it',async t=>{
  const name='disclosure.wikblb.xz', edition='tlwiktionary';
  const root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/tl-society/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{
    size:2832,sha256:'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918'
  });
  const member={...index,name,id:name},hit=exact(collections([member]),{title:'समाज',context:name});
  const entry=await readEntry([member],hit,(_,r)=>source.read(r.offset,r.length));
  const page=await readerPage(t);
  await page.evaluate(async ({entry,edition})=>{
    const {renderEntry}=await import('/renderer.js');
    const {unnamedLinksForInspection}=await import('/check-edition-text.js');
    const main=document.querySelector('main');
    main.replaceChildren(renderEntry({...entry,source_edition:edition},()=>{}));
    window.review=()=>unnamedLinksForInspection(main);
  },{entry,edition});
  assert.deepEqual(await page.evaluate(()=>[...window.review()]),[]);
  // Test-only unnamed actions in a real mutually exclusive row pair. The
  // shipped entry is unchanged; a visibility count alone can't exercise this.
  await page.evaluate(()=>{
    for(const [label,id] of [['directsingular','direct'],['nominativeप्रथमा','nominative']]) {
      const cell=[...document.querySelectorAll('td,th')].find(c=>c.textContent.trim()===label);
      if(!cell)throw Error('Missing original table cell: '+label);
      const a=document.createElement('a');a.href='#'+id;a.textContent='\u00a0';
      a.addEventListener('click',e=>{e.preventDefault();window.clicks.push(id)});cell.append(a);
    }
    window.clicks=[];
  });
  const states=()=>page.locator('.table-disclosure-header .table-disclosure > button').evaluateAll(bs=>bs.map(b=>b.ariaExpanded));
  for(const early of [true,false]) {
    const it=await page.evaluateHandle(()=>window.review()), seen=[];
    try {
      for(let index;(index=await it.evaluate(generator=>generator.next().value??null))!==null;) {
        const link=page.locator('main a').nth(index),id=(await link.getAttribute('href')).slice(1);
        assert.ok(await link.isVisible(),id);
        assert.match(await link.ariaSnapshot(),/link/);
        assert.equal(await page.getByRole('link',{name:'',exact:true}).and(link).count(),1);
        await link.focus();assert.ok(await link.evaluate(a=>document.activeElement===a));
        await page.keyboard.press('Enter');seen.push(id);
        if(early)break;
      }
    } finally {await it.evaluate(generator=>{generator.return()});await it.dispose();}
    assert.deepEqual(seen,early?['direct']:['direct','nominative']);
    assert.deepEqual(await states(),['true','true']);
  }
  assert.deepEqual(await page.evaluate(()=>window.clicks),['direct','direct','nominative']);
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


test('the German-edition TIFF caption stays in view while an oversized right-floated image can scroll', async t => {
  const root = fileURLToPath(new URL('testdata/de-tiff/', import.meta.url));
  const name = 'p519864.wikblb';
  const {index, source} = await openPublicationIndex(root, name, {size:8982,
    sha256:'217f02b706024d06687f47cad03824ddfc474ea2a7f65688a4aac6a11fc013ec'});
  const id = `dewiktionary-20261001-${createHash('sha256').update(index.metadata.language).digest('hex')}.wikblb`;
  const member = {...index, source, id, name:id};
  const entry = await readEntry([member], exact(collections([member]), {context:id,title:'vit som ett lakan'}),
    (owner,row) => owner.source.read(row.offset,row.length));
  const page = await readerPage(t);
  await page.setViewportSize({width:390,height:760});
  await page.evaluate(async entry => {
    const {renderEntry} = await import('/renderer.js');
    const {loadInlineImage, inlineImageActionURL} = await import('/media.js');
    const {expandArticleForInspection} = await import('/check-edition-text.js');
    const main = document.querySelector('main'), edition = entry.source_edition;
    function render(load) {
      main.replaceChildren(renderEntry(entry, () => {}, {}, () => null, load,
        (target,fragment) => inlineImageActionURL(target,edition,fragment)));
      expandArticleForInspection(main);
    }
    // First use the production disabled-media path; then show a local 2:1
    // raster-size control at the same declared width, without any acquisition.
    render((el,img,occ) => loadInlineImage(el,img,{allowImages:false},edition,occ));
    window.showLoadedFigure = () => render(img => {
      img.src = 'data:image/svg+xml,'+encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="500" height="250"><rect width="100%" height="100%" fill="steelblue"/></svg>');
      img.addEventListener('load', () => img.dispatchEvent(new Event('wikidict-image-geometry')));
    });
    await document.fonts.ready;
  }, entry);
  const figure = page.locator('main figure');
  const caption = figure.locator('figcaption');
  assert.equal(await caption.innerText(),'[1] några vita lakan med broderi');
  async function measure() {
    return figure.evaluate(el => {
      const css=getComputedStyle(el), box=el.getBoundingClientRect();
      const c=el.querySelector('figcaption'), range=document.createRange();
      range.selectNodeContents(c);
      const image=el.querySelector('img').getBoundingClientRect();
      return {width:box.width,left:box.left,right:box.right,placement:css.cssFloat,
        image:[image.width,image.height], caption:[...range.getClientRects()]
          .filter(r=>r.width>0).map(r=>[r.left,r.right]),
        scrollWidth:document.documentElement.scrollWidth,viewport:document.documentElement.clientWidth};
    });
  }
  for (const width of [390,320,280,390]) {
    await page.setViewportSize({width,height:760});
    const m=await measure();
    assert.equal(m.placement,'right');
    assert.ok(m.scrollWidth<=m.viewport,JSON.stringify(m));
    assert.ok(m.left>=0 && m.right<=m.viewport,JSON.stringify(m));
    assert.ok(m.caption.length && m.caption.every(([l,r])=>l>=m.left && r<=m.right),JSON.stringify(m));
    if(width>=320)assert.equal(m.width,260);
    else assert.ok(m.width<260);
  }
  await page.setViewportSize({width:280,height:760});
  await page.evaluate(()=>window.showLoadedFigure());
  await figure.locator('img').evaluate(img=>img.decode());
  assert.deepEqual((await measure()).image,[250,125]);
  await figure.locator('img').hover();
  const left = await caption.evaluate(el=>el.getBoundingClientRect().left);
  await page.mouse.wheel(500,0);
  await page.waitForFunction(() => {
    const el=document.querySelector('main figure');
    return el.scrollLeft>0 && el.scrollLeft+el.clientWidth>=el.scrollWidth-1;
  });
  assert.equal(await caption.evaluate(el=>el.getBoundingClientRect().left),left);
  await page.setViewportSize({width:390,height:760});
  assert.deepEqual((await measure()).image,[250,125]);
  assert.equal(await figure.evaluate(el=>el.scrollWidth-el.clientWidth),0);
});

test('every Afrikaans redirect in the retained sidecar renders its literal destination and keyboard action', async t => {
  const root = fileURLToPath(new URL('../../android/app/src/androidTest/assets/', import.meta.url));
  const {source,index} = await openPublicationIndex(root,'af-aliases.wikblb.xz', {size:3100,
    sha256:'06f33dd2749511ea03cac4efe3814590cfbb91415ce66aa613007302ce993845'});
  const member = {...index,source,id:'af-aliases',name:'afwiktionary-20261001-aliases.wikblb.xz'};
  const views = collections([member]);
  assert.equal(index.rows.length,88);
  const page = await readerPage(t);
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Accessibility.enable');
  const fragments = [], unclassifiedTargets = [];
  let leadingBOM = 0, additionalLinks = 0;
  for (const row of index.rows) {
    const {alias} = decodeAlias(await source.read(row.offset,row.length),row.raw_key);
    const hit = exact(views,{context:member.id,title:alias.source_title});
    assert.equal(hit.raw_key,row.raw_key);
    const entry = await readEntry([member],hit,(owner,r)=>owner.source.read(r.offset,r.length));
    const target = alias.target_title + (alias.fragment ? '#' + alias.fragment : '');
    assert.deepEqual(entry.redirect,{source_title:alias.source_title,target_title:alias.target_title,
      fragment:alias.fragment,followed:false});
    assert.equal(alias.xml_target,alias.target_title);
    await page.evaluate(async entry => {
      const {renderEntry} = await import('/renderer.js');
      window.actions = [];
      document.querySelector('main').replaceChildren(renderEntry(entry,(...args) => window.actions.push(args)));
    },entry);
    assert.equal(await page.locator('h1').textContent(),alias.source_title);
    assert.equal(await page.locator('.entry-redirect').textContent(),'Redirect to ' + target);
    const bodyLinks = entry.sections.flatMap(section=>section.blocks.flatMap(block=>
      block.spans.filter(span=>span.kind === 'link')));
    const actions = [{text:target,target},...bodyLinks];
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    assert.deepEqual(nodes.filter(n=>!n.ignored && n.role?.value === 'link').map(n=>n.name.value).sort(),
      ['Wiktionary contributors',...actions.map(action=>action.text)].sort());
    for (let i=0; i<actions.length; ++i) {
      const action = actions[i];
      await page.getByRole('link',{name:action.text,exact:true}).focus();
      const prior = actions.slice(0,i).map(a=>[a.target]);
      assert.deepEqual(await page.evaluate(()=>window.actions),prior);
      await page.keyboard.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.actions),[...prior,[action.target]]);
    }
    additionalLinks += bodyLinks.length;
    if (alias.fragment) fragments.push([alias.source_title,alias.target_title,alias.fragment]);
    if (!alias.target_kind) unclassifiedTargets.push(alias.source_title);
    if (alias.source_title.startsWith('\ufeff')) ++leadingBOM;
  }
  assert.deepEqual(fragments,[['män','man','Sweeds']]);
  assert.equal(unclassifiedTargets.length,5);
  assert.equal(leadingBOM,1);
  assert.equal(additionalLinks,17);
  t.diagnostic('88 redirects and 17 additional authored links checked in the Chromium accessibility tree and activated with Enter');
});

test('every stored key in three retained Cherokee members opens and lays out at both widths', async t => {
  const edition = 'chrwiktionary';
  const root = fileURLToPath(new URL('./testdata/chr-redirect/', import.meta.url));
  const page = await readerPage(t);
  await page.evaluate(async () => {
    globalThis.Product = Object.assign({}, ...await Promise.all([
      import('/renderer.js'), import('/media.js'), import('/check-edition-text.js'), import('/check-edition-link-name.js')
    ]));
    if (!(await document.fonts.load('16px Reader')).length) throw Error('Reader font unavailable');
    await document.fonts.ready;
  });
  const problems = [];
  for (const [owner, stem, size, sha256, count] of [
    ['unclassified', '1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6', 8928,
      'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a', 144],
    ['english', 'a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf', 4100,
      '02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171', 69],
    ['aliases', 'aliases', 1088, 'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3', 51]
  ]) {
    const name = stem + '.wikblb.xz';
    const {source,index} = await openPublicationIndex(root, name, {size,sha256});
    const member = {id:owner, name:edition+'-20261001-'+name, source, ...index};
    // Isolated views address the stored body. Following an alias into a
    // language sibling would count the destination twice and miss the alias.
    const views = collections([member]);
    assert.equal(index.rows.length, count);
    for (let start=0; start<count; start+=16) {
      const entries = [];
      for (const row of index.rows.slice(start,start+16)) {
        const hit = exact(views, {context:owner, title:row.title});
        assert.equal(hit?.raw_key, row.raw_key ?? row.title);
        const entry = await readEntry([member],hit,(d,r) => {
          assert.equal(d,member);
          assert.equal(r,row);
          return d.source.read(r.offset,r.length);
        });
        assert.equal(entry.source_edition,edition);
        assert.equal(entry.title,row.title);
        if (owner === 'aliases') assert.equal(entry.redirect.followed,false);
        entries.push(entry);
      }
      for (const width of [360,900]) {
        await page.setViewportSize({width,height:780});
        const rows = await page.evaluate(inspectBatch,{edition,entries});
        assert.equal(rows.length,entries.length);
        for (const [i,result] of rows.entries())
          if (result.error || Object.keys(result.problems).length)
            problems.push({width,owner,title:entries[i].title,issue:result.error ?? result.problems});
      }
    }
    t.diagnostic(owner+': '+count+' complete stored records inspected at both widths');
  }
  assert.deepEqual(problems,[]);
});

async function cherokeeNavigationMembers() {
  const root=fileURLToPath(new URL('./testdata/chr-redirect/',import.meta.url));
  const dictionaries=[];
  for (const [id,stem,size,sha256] of [
    ['english','a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf',4100,'02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171'],
    ['aliases','aliases',1088,'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3']]) {
    const name=stem+'.wikblb.xz';
    const {source,index}=await openPublicationIndex(root,name,{size,sha256});
    dictionaries.push({id,name:'chrwiktionary-20261001-'+name,source,...index});
  }
  return dictionaries;
}

test('the compiled Cherokee article keeps both attribution links operable on the stock and native Web routes',async t=>{
  const dictionaries=await cherokeeNavigationMembers();
  const hit=exact(collections(dictionaries),{title:'Abandon',context:'english'});
  const entry=await readEntry(dictionaries,hit,(d,r)=>d.source.read(r.offset,r.length));
  assert.equal(entry.redirect.target_title,'abandon');
  const page=await readerPage(t);
  for(const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,route=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>route.fulfill({contentType:'text/javascript',body})));
  const license='https://creativecommons.org/licenses/by-sa/4.0/';
  for(const width of [360,900]){
    await page.setViewportSize({width,height:780});
    let reference;
    for(const native of [false,true]){
      await page.reload();
      await page.evaluate(async({entry,native})=>{
        const view=document.querySelector('main');
        if(native){
          const {createArticleRoute}=await import('/native-ui/article-route.mjs');
          // The attribution belongs to the shell, including after a binding load failure.
          const route=createArticleRoute(async()=>{throw Error('Local test: binding not loaded');});
          await route.mount({entryView:view,entry,actions:document.createElement('div')});
          if(view.dataset.nativeArticle!=='error')throw Error('Expected article load failure');
        }else{
          const {renderEntry}=await import('/renderer.js');
          view.append(renderEntry(entry,()=>{}));
        }
        window.followed=[];
        view.querySelector('footer').addEventListener('click',event=>{
          event.preventDefault();window.followed.push(event.target.closest('a')?.href);
        });
        await document.fonts.ready;
      },{entry,native});
      const footer=page.locator('footer'), source=footer.getByRole('link',{name:'Wiktionary contributors',exact:true}),
        terms=footer.getByRole('link',{name:'CC BY-SA 4.0',exact:true});
      assert.equal(await source.getAttribute('href'),'https://chr.wiktionary.org/wiki/abandon');
      assert.equal(await terms.count(),1,'license is an accessible link, not plain text');
      assert.equal(await terms.getAttribute('href'),license);
      await footer.scrollIntoViewIfNeeded();
      // Align the two crops to painted pixels; the preceding articles have different heights.
      const box=await footer.boundingBox(),clip=Object.fromEntries(Object.entries(box).map(([k,v])=>[k,Math.round(v)]));
      const paint=await page.screenshot({clip,animations:'disabled'});
      if(!native)reference=paint;else assert.ok(paint.equals(reference),'attribution pixels differ at '+width+'px');
      await source.focus();await page.keyboard.press('Tab');
      assert.ok(await terms.evaluate(el=>el===document.activeElement));
      await page.keyboard.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.followed),[license]);
    }
  }
});

test('a refused native section retains the exact Cherokee redirect shown by the reference reader',async t=>{
  const dictionaries=await cherokeeNavigationMembers();
  const hit=exact(collections(dictionaries),{title:'Abandon',context:'english'});
  const entry=await readEntry(dictionaries,hit,(d,row)=>d.source.read(row.offset,row.length));
  const anchor='ᎩᎵᏏ_(en)_2', notice='Redirected from Abandon to abandon';
  assert.equal(entry.title,'abandon');
  assert.deepEqual(entry.redirect,{source_title:'Abandon',target_title:'abandon',fragment:'',followed:true});
  assert.ok(entry.sections.some(s=>s.anchor===anchor));
  const page=await readerPage(t);
  for (const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,route=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>route.fulfill({contentType:'text/javascript',body})));
  const cdp=await page.context().newCDPSession(page);
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:780});
    let reference;
    for(const native of [false,true]) {
      await page.reload();
      await page.evaluate(async ({entry,anchor,native})=>{
        const view=document.querySelector('main');
        if(native) {
          const {createArticleRoute}=await import('/native-ui/article-route.mjs');
          await createArticleRoute().mount({entryView:view,entry,actions:document.createElement('div'),fragment:anchor});
          if(view.dataset.nativeArticle!=='unsupported') throw Error('Expected native section refusal');
        } else {
          const {renderEntry,revealFragment}=await import('/renderer.js');
          view.append(renderEntry(entry,()=>{}));
          if(!revealFragment(view,anchor)) throw Error('Stock reader did not open the authored duplicate section');
        }
        await document.fonts.ready;
      },{entry,anchor,native});
      assert.equal(await page.locator('.entry-redirect').count(),1,'the original and effective headwords must remain visible');
      const label=page.locator('.entry-redirect');
      assert.equal(await label.textContent(),notice);
      assert.equal(await label.isVisible(),true);
      assert.equal(await page.locator('.entry-alias').count(),0);
      await label.scrollIntoViewIfNeeded();
      const {nodes}=await cdp.send('Accessibility.getFullAXTree');
      assert.ok(nodes.some(n=>n.role?.value==='StaticText' && n.name?.value===notice && !n.ignored));
      if(native) assert.match(await page.getByRole('status').textContent(),/Section navigation is unsupported/);
      const box=await label.boundingBox();
      const clip=Object.fromEntries(Object.entries(box).map(([k,v])=>[k,Math.round(v)]));
      const pixels=createHash('sha256').update(await page.screenshot({clip,animations:'disabled'})).digest('hex');
      if(!native) reference=pixels; else {
        assert.equal(pixels,reference,'redirect notice pixel mismatch');
        t.diagnostic(width+'px Cherokee redirect notice: '+pixels);
      }
    }
  }

  // A genuine one-hop result can itself be an alias. Exercise the original
  // generated neutral store and the existing no-ResizeObserver refusal, not
  // a fabricated second redirect or a substitute native article provider.
  const neutralRoot=fileURLToPath(new URL('../tests/fixtures/alias-cases/',import.meta.url));
  const {source,index}=await openPublicationIndex(neutralRoot,'aliases.wikblb',{size:916,
    sha256:'6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6'});
  const ds=[{id:'neutral',name:'aliases.wikblb',source,...index}];
  const loop=await readEntry(ds,exact(collections(ds),{title:'Loop A',context:'neutral'}),(d,r)=>d.source.read(r.offset,r.length));
  assert.equal(loop.title,'Loop B');
  assert.deepEqual(loop.alias,{xml_target:'cat',target_title:'cat',fragment:''});
  for(const native of [false,true]) {
    await page.reload();
    await page.evaluate(async ({native,loop})=>{
      const view=document.querySelector('main');
      if(native) {
        Object.defineProperty(window,'ResizeObserver',{value:undefined,configurable:true});
        const {createArticleRoute}=await import('/native-ui/article-route.mjs');
        await createArticleRoute().mount({entryView:view,entry:loop,actions:document.createElement('div')});
      } else view.append((await import('/renderer.js')).renderEntry(loop,()=>{}));
    },{native,loop});
    assert.equal(await page.getByRole('heading',{level:1}).textContent(),'Loop B');
    assert.deepEqual(await page.locator('.entry-redirect,.entry-alias').allTextContents(),
      ['Redirected from Loop A to Loop B','Redirect to cat']);
    assert.equal(await page.locator('.entry-redirect a,.entry-alias a').count(),0);
    if(native) assert.match(await page.getByRole('status').textContent(),/requires ResizeObserver/);
  }
});

test('pending and failed native reads keep only the current Cherokee redirect notice',async t=>{
  const members=await cherokeeNavigationMembers(), views=collections(members);
  const read=title=>readEntry(members,exact(views,{context:'english',title}),(d,row)=>d.source.read(row.offset,row.length));
  const alias=await read('Abandon'), direct=await read('abandon');
  const notice='Redirected from Abandon to abandon';
  assert.equal(alias.title,direct.title);
  assert.equal(alias.redirect.source_title,'Abandon');
  assert.ok(!direct.redirect);
  const page=await readerPage(t);
  for(const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,route=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>route.fulfill({contentType:'text/javascript',body})));
  const cdp=await page.context().newCDPSession(page);
  for(const width of [360,900]){
    await page.setViewportSize({width,height:780});
    await page.reload();
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');
      document.querySelector('main').append(renderEntry(entry,()=>{}));
      await document.fonts.ready;
    },alias);
    const label=page.locator('.entry-redirect');
    assert.equal(await label.textContent(),notice);
    const reference=await label.screenshot({animations:'disabled'});
    await page.evaluate(async ({alias,direct})=>{
      const {createArticleRoute}=await import('/native-ui/article-route.mjs');
      const view=document.querySelector('main'); view.replaceChildren();
      // Controlled loader outcomes only. No bindings request, WASM or build.
      const loads=[], route=createArticleRoute(()=>new Promise((_,reject)=>loads.push(reject)));
      const show=entry=>route.mount({entryView:view,entry,actions:document.createElement('div')});
      const a=show(alias), b=show(direct);
      loads.shift()(Error('retired load')); await a;
      if(view.dataset.nativeArticle!=='pending'||view.querySelector('.entry-redirect')) throw Error('Retired load painted');
      loads.shift()(Error('current direct load')); await b;
      if(view.dataset.nativeArticle!=='error'||view.querySelector('.entry-redirect')) throw Error('Direct lookup inherited redirect');
      const fresh=show(alias), original=view.querySelector('.entry-redirect');
      window.failCurrentRead=async()=>{
        const active=document.activeElement;
        loads.shift()(Error('current alias load')); await fresh;
        return original===view.querySelector('.entry-redirect') && active===document.activeElement;
      };
    },{alias,direct});
    assert.equal(await page.locator('main').getAttribute('data-native-article'),'pending');
    assert.deepEqual(await label.allTextContents(),[notice]);
    const pending=await label.screenshot({animations:'disabled'});
    assert.ok(pending.equals(reference),'pending redirect notice differs from the stock Reader');
    const pendingAX=(await cdp.send('Accessibility.getFullAXTree')).nodes;
    assert.equal(pendingAX.filter(n=>!n.ignored && n.role?.value==='StaticText' && n.name?.value===notice).length,1);
    // The notice describes the lookup; it must not become an extra link stop.
    await page.keyboard.press('Tab');
    assert.ok(await page.getByRole('link',{name:'Wiktionary contributors'}).evaluate(el=>el===document.activeElement));
    assert.ok(await page.evaluate(()=>window.failCurrentRead()),'failure replaced the notice or stole focus');
    assert.equal(await page.getByRole('heading',{level:1}).textContent(),'abandon');
    assert.match(await page.getByRole('status').textContent(),/current alias load/);
    assert.deepEqual(await label.allTextContents(),[notice]);
    assert.equal(await label.locator('a').count(),0);
    const {nodes}=await cdp.send('Accessibility.getFullAXTree');
    assert.equal(nodes.filter(n=>!n.ignored && n.role?.value==='StaticText' && n.name?.value===notice).length,1);
    const pixels=await label.screenshot({animations:'disabled'});
    assert.ok(pixels.equals(reference),'error notice differs from the stock reader');
    t.diagnostic(width+'px current redirect notice: '+createHash('sha256').update(pixels).digest('hex'));
  }
});

test('Manx source credit stays readable and focusable after a controlled native binding refusal', async t => {
  const page = await readerPage(t);
  // The article and attribution are genuine. Control only the binding's
  // rejection: a named fragment no longer short-circuits the article load.
  for (const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs']) {
    await page.route('https://reader.test/native-ui/'+file, async route=>route.fulfill({contentType:'text/javascript',
      body:await readFile(new URL('./native-ui/'+file,import.meta.url))}));
  }
  const root = fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const {source,index} = await openPublicationIndex(root,'vietnamese.wikblb',
    {size:3114,sha256:'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'});
  const stem = createHash('sha256').update(index.metadata.language).digest('hex');
  const dict = {id:'vi',name:'gvwiktionary-20261001-'+stem+'.wikblb',...index};
  const title = 'mặt trời', hits = search(collections([dict]),title);
  assert.equal(hits.length,1);
  const entry = await readEntry([dict],hits[0],(_,row)=>source.read(row.offset,row.length));
  const anchor = entry.sections.find(s=>s.title==='Bun-Ocklaght').anchor;
  assert.equal(anchor,'Bun-Ocklaght');
  const cdp = await page.context().newCDPSession(page);
  for (const width of [320,900]) {
    await page.setViewportSize({width,height:780});
    let reference;
    for (const native of [false,true]) {
      await page.reload();
      const state = await page.evaluate(async ({entry,anchor,native})=>{
        const view=document.querySelector('main');
        if (native) {
          const {createArticleRoute}=await import('/native-ui/article-route.mjs');
          const route=createArticleRoute(async()=>({mountArticle(){
            throw Object.assign(Error('controlled Manx layout refusal'),{name:'UnsupportedEntry'});
          }}));
          await route.mount({entryView:view,entry,actions:document.createElement('div'),fragment:anchor});
        } else {
          const {renderEntry,revealFragment}=await import('/renderer.js');
          view.append(renderEntry(entry,()=>{}));
          if (!revealFragment(view,anchor)) throw Error('Reference did not open the authored section');
        }
        await document.fonts.ready;
        return view.dataset.nativeArticle ?? 'stock';
      },{entry,anchor,native});
      assert.equal(state,native?'unsupported':'stock');
      if(native)assert.match(await page.getByRole('status').innerText(),/controlled Manx layout refusal/);
      const link = page.getByRole('link',{name:'Wiktionary contributors',exact:true});
      assert.equal(await link.getAttribute('href'),'https://gv.wiktionary.org/wiki/'+encodeURIComponent(title));
      assert.equal(await link.getAttribute('target'),'_blank');
      assert.ok((await link.getAttribute('rel')).split(' ').includes('noopener'));
      const footer = page.locator('main footer');
      await page.mouse.move(0,0);
      await footer.scrollIntoViewIfNeeded();
      // The two articles have different heights. Round to the nearest device
      // pixel; an outward-rounded element screenshot adds a spurious blank row.
      const box=await footer.boundingBox();
      const clip=Object.fromEntries(Object.entries(box).map(([k,v])=>[k,Math.round(v)]));
      const png=await page.screenshot({clip,animations:'disabled'});
      const pixels=createHash('sha256').update(png).digest('hex');
      if (!native) {
        const hasInk=await page.evaluate(async data=>{
          const bytes=Uint8Array.from(atob(data),c=>c.charCodeAt(0));
          const im=await createImageBitmap(new Blob([bytes],{type:'image/png'}));
          const ctx=new OffscreenCanvas(im.width,im.height).getContext('2d');
          ctx.drawImage(im,0,0); im.close();
          const {width,data:rgba}=ctx.getImageData(0,0,ctx.canvas.width,ctx.canvas.height);
          const ink=[0,0];
          for(let p=0;p<rgba.length;p+=4)
            if(rgba[p]!==rgba[0]||rgba[p+1]!==rgba[1]||rgba[p+2]!==rgba[2]) ++ink[(p/4)%width < width/2 ? 0 : 1];
          return ink.every(n=>n>30);
        },png.toString('base64'));
        assert.ok(hasInk,'Expected both credit and license text in the reference crop');
      }
      // Walk the actual document tab order; don't focus the expected anchor.
      const stops=await page.locator('main a,main button,main summary,[tabindex]').count();
      let reached=false;
      for(let i=0;i<stops+3;++i) {
        await page.keyboard.press('Tab');
        if(await link.evaluate(el=>document.activeElement===el)){reached=true;break;}
      }
      assert.ok(reached,'Source credit not reachable by Tab');
      const ax=(await cdp.send('Accessibility.getFullAXTree')).nodes;
      assert.equal(ax.filter(n=>n.role?.value==='link' && n.name?.value==='Wiktionary contributors').length,1);
      assert.ok(ax.some(n=>n.role?.value==='StaticText' && n.name?.value==='CC BY-SA 4.0'));
      if(!native) reference=pixels;
      else {
        assert.equal(pixels,reference,'Native source attribution differs at width '+width);
        t.diagnostic(width+'px source attribution: '+pixels);
      }
    }
  }
});

test('retained Manx language members expose source definitions and the Vietnamese etymology setting', async t => {
  const root = fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const data = new URL('../../compiler/tools/testdata/',import.meta.url);
  const sha = bytes => createHash('sha256').update(bytes).digest('hex');
  async function sourceCases(folder, digest) {
    const bytes = await readFile(new URL(folder + '/cases.json',data));
    assert.equal(sha(bytes),digest);
    return JSON.parse(bytes);
  }
  const welsh = await sourceCases('gv-welsh-linked-nouns','6e45a657108c101c1f48e276bc4917ca9a68b48b781ef570a15e5ffe6865f83a');
  // These multilingual source cases carry separate golden payload hashes for each heading.
  const regional = [
    ...await sourceCases('gv-regional-plurals','9b66f30cdd0496be3b30097ae32976e9ae9928d3554513ef53b3fcc56cbbdb27'),
    ...await sourceCases('gv-regional-proper-nouns','9bf3922b07e09ecc6460eb7fc858ba15c389cefc44c453dd1b25ef3af2d90b2e'),
    ...await sourceCases('gv-terminal-verbs','493320eb756c760b28f2456193e21187b352f5b0c3835662f8288bd53b25d4b7'),
  ];
  for (const record of regional) {
    const owner = record.records.find(r=>r.key === 'Welsh');
    if (!owner) continue;
    const sections = record.raw.split(/(?=^\{\{=[^=}]+?=\}\}$)/mu);
    const selected = sections.filter(section=>section.startsWith('{{=cy=}}\n'));
    assert.equal(selected.length,1,record.title);
    welsh.push({title:record.title,raw:selected[0],baseline:owner.baseline});
  }
  const vietnamese = await sourceCases('gv-vietnamese-nouns','4180a4d9dbb0b257c2cd8717c6cf8efcdb3d56df9c6c2a520fd7a92772245e45');
  const etymologies = await sourceCases('gv-vietnamese-etymology','860a28ea82f07a3fa32b0cce47cd638fa7eb61f00965c49fd343e552dd976a9d');
  const sun = etymologies.find(row=>row.title === 'mặt trời');
  const dated = await readFile(new URL('gv-regional-proper-nouns/dated-page-index.tsv',data));
  assert.equal(sha(dated),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540');
  const lexicalPages = new Map(dated.toString('utf8').trimEnd().split('\n').map(line=>line.split('\t'))
    .filter(row=>row[9] === '0' && row[10] === '1' && !row[3]).map(row=>[row[2],[+row[4],+row[5]]]));
  const reviews = JSON.parse(await readFile(new URL('../reviewed_source_page_counts.json',data)));
  const welshCohort = reviews.e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0.source_marker_cohort;
  assert.equal(welshCohort.xml_sha1,'f624470195b8747f3bd499deed8eb619bafc277c');
  // From that XML, not from the blobs: one JSON line per title in UTF-8 order:
  // [page, revision, title, [[source POS heading, rendered sense, [[label,target],...]],...]].
  // Select # lines under -noun-, -verb-, -propn- in the matching =cy=/=vi= section.
  // The literal heading providers are revisions 6670, 6661 and 6666, respectively.
  const sensePins = {
    Welsh:[66,'cb58bb913ffd06d914267bc2a09d071e28d6c10c43b1b09448c10571f32261ec'],
    Vietnamese:[11,'a0fc2638f0e2c6049a0cf5c07d53fd686d581b20d6f550e15cdf35c86c72da53'],
  };
  const page = await readerPage(t);
  async function mount(entry, settings = {}) {
    await page.evaluate(async ({entry,settings})=>{
      const {renderEntry} = await import('/renderer.js');
      document.querySelector('main').replaceChildren(renderEntry(entry,()=>{},settings));
    },{entry,settings});
  }
  for (const [heading,file,size,hash,count,cases] of [
    ['Welsh','welsh.wikblb.xz',2984,'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae',64,welsh],
    ['Vietnamese','vietnamese.wikblb',3114,'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446',10,[...vietnamese,sun]],
  ]) {
    const {source,index} = await openPublicationIndex(root,file,{size,sha256:hash});
    assert.equal(index.metadata.language,heading);
    assert.equal(index.rows.length,count);
    const member = {...index,source,id:heading,name:'gvwiktionary-20261001-'+sha(heading)+'.wikblb'};
    const views = collections([member]);
    const sources = new Map(cases.map(row=>[row.title,row]));
    const pending = new Set(heading === 'Welsh' ? welshCohort.page_ids : []);
    const senses = createHash('sha256');
    let checked = 0, senseCount = 0;
    for (const row of index.rows) {
      const ids = lexicalPages.get(row.title);
      assert.ok(ids,row.title);
      if (heading === 'Welsh') assert.ok(pending.delete(ids[0]),row.title);
      const ref = sources.get(row.title);
      const hit = exact(views,{context:heading,title:row.title});
      const entry = await readEntry([member],hit,async(owner,r)=>{
        const bytes = await owner.source.read(r.offset,r.length);
        if (ref?.baseline) assert.equal(sha(bytes),ref.baseline,row.title);
        else if (ref) assert.deepEqual(Buffer.from(bytes),Buffer.from(ref.frame ?? ref.original_hex ?? ref.withheld_hex,'hex'),row.title);
        return bytes;
      });
      await mount(entry);
      assert.equal(await page.locator('h1').textContent(),row.title);
      const definitions = page.locator('.definition > .body');
      await page.locator('main details').evaluateAll(items=>items.forEach(d=>{d.open=true;}));
      const observed = await definitions.evaluateAll(items=>items.map(el=>{
        if (!el.getBoundingClientRect().height) throw Error('Definition is not displayed');
        return [el.closest('details')?.querySelector(':scope > summary')?.innerText,el.innerText,
          [...el.querySelectorAll('a')].map(a=>[a.innerText,decodeURIComponent(a.hash.slice(1))])];
      }));
      assert.ok(observed.length,row.title);
      senses.update(JSON.stringify([...ids,row.title,observed])+'\n');
      senseCount += observed.length;
      if (!ref) continue;
      const authored = ref.raw.split('\n').filter(line=>line.startsWith('# ')).map(line=>line.slice(2));
      assert.ok(authored.length,row.title);
      assert.deepEqual(await definitions.allTextContents(),
        authored.map(line=>line.replace(/\[\[([^\]|]+)\]\]/gu,'$1').replaceAll("''",'')),row.title);
      for (let i=0; i<authored.length; ++i) {
        const targets = Array.from(authored[i].matchAll(/\[\[([^\]|]+)\]\]/gu), match=>match[1]);
        assert.deepEqual(await definitions.nth(i).locator('a').evaluateAll(links=>links.map(a=>decodeURIComponent(a.hash.slice(1)))),targets);
      }
      ++checked;
      if (ref !== sun) continue;
      // The retained member predates the compiler's organization fix. Both
      // wires preserve the same sections; only the later one identifies the etymology.
      const expected = decode(Buffer.from(sun.expected_hex,'hex'),{...index.metadata,title:row.title});
      assert.deepEqual(expected.sections,entry.sections);
      assert.deepEqual(entry.organization.lexemes,[]);
      assert.deepEqual(expected.organization.lexemes.map(x=>[x.section,x.etymology]),[[2,1]]);
      for (const [article,open] of [[entry,true],[expected,false]]) {
        await mount(article,{collapseEtymology:true,collapseOtherSections:false});
        const summary = page.locator('summary').filter({hasText:'Bun-Ocklaght'});
        assert.equal(await summary.count(),1);
        assert.equal(await summary.evaluate(s=>s.parentElement.open),open);
        assert.ok(await page.getByRole('link',{name:'grian',exact:true}).isVisible());
        if (!open) {
          await summary.focus();
          await page.keyboard.press('Enter');
        }
        for (const name of ['mặt','trời']) assert.ok(await page.getByRole('link',{name,exact:true}).isVisible());
      }
    }
    const missing = cases.filter(ref=>!exact(views,{context:heading,title:ref.title})).map(ref=>ref.title).sort();
    // The hash-pinned historical Welsh member covers only part of the compiler's
    // recorded Welsh cases. Preserve that gap when reporting source coverage.
    assert.deepEqual(missing,heading === 'Welsh' ? ['blodyn','ceffyl','dŵr','llwynog','llaeth','teisen'].sort() : []);
    assert.ok(missing.every(title=>lexicalPages.has(title)));
    assert.equal(checked + missing.length,cases.length);
    assert.deepEqual([senseCount,senses.digest('hex')],sensePins[heading],heading+' rendered source meanings');
    if (heading === 'Welsh') {
      const absent = [...lexicalPages].filter(([,ids])=>pending.has(ids[0])).map(([title])=>title).sort();
      assert.equal(absent.length,pending.size);
      assert.deepEqual(absent,[...missing,'bitw','barf','pili-pala'].sort());
      t.diagnostic('Of 73 Welsh source titles, nine are absent from this historical member: '+absent.join(', '));
    }
    t.diagnostic(heading+': '+count+' titles, '+senseCount+' rendered source meanings; '+checked+' payloads also compared with prior compiler cases');
  }
});

test('both Manx karr articles render the sense links of their own source section', async t => {
  const fixture = new URL('../../compiler/tools/testdata/gv-karr-noun/',import.meta.url);
  const raw = await readFile(new URL('karr.wikitext',fixture));
  const sha = bytes => createHash('sha256').update(bytes).digest('hex');
  assert.equal(sha(raw),'4e1cb8a8297f1024ce09e9b5fb958b5ad9adee5bddec72c2a69a89ae82bc94f8');
  const source = new Map();
  for (const part of raw.toString('utf8').split(/(?=^\{\{=[a-z]+=\}\}$)/m)) {
    const [header,...lines] = part.split('\n');
    const code = /^\{\{=([a-z]+)=\}\}$/.exec(header)[1];
    const senses = lines.filter(line=>line.startsWith('# ')).map(line=>/^# \[\[([^\]]+)\]\]$/.exec(line)[1]);
    source.set(code,senses);
  }
  const page = await readerPage(t);
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Accessibility.enable');
  for (const [code,language,digest] of [
    ['br','Breton','324f2e2f557df1104355f78af839db1b43a14ab3377343c59783c1b87e1e4816'],
    ['kw','Cornish','e98b58edcc0bfd8da2a320a9e057e21d3a6120fd71ef092abb7d93aa92284ca5'],
  ]) {
    // The native detailed-reader controls supply the heading and code for these
    // bare DPR frames. The two independent sets of links come from the wikitext.
    const frame = await readFile(new URL('../../renderer/src/frontend/testdata/manx-karr-'+code+'.dpr',import.meta.url));
    assert.equal(sha(frame),digest);
    const entry = decode(frame,{title:'karr',kind:'language',language,language_code:code});
    const expected = source.get(code);
    assert.equal(expected.length,2);
    await page.evaluate(async entry=>{
      const {renderEntry} = await import('/renderer.js');
      window.followed = [];
      document.querySelector('main').replaceChildren(renderEntry(entry,target=>window.followed.push(target),
        {collapseOtherSections:true}));
    },entry);
    assert.equal(await page.getByRole('heading',{level:1}).textContent(),'karr');
    assert.equal(await page.locator('.entry-language').textContent(),language);
    const meaning = page.locator('details.meaning');
    assert.equal(await meaning.locator('summary').innerText(),'Ennymockle');
    assert.deepEqual(await meaning.locator('.definition > .body').allInnerTexts(),expected);
    const links = meaning.locator('.definition a');
    assert.deepEqual(await links.evaluateAll(items=>items.map(a=>decodeURIComponent(a.hash.slice(1)))),expected);
    const {nodes} = await cdp.send('Accessibility.getFullAXTree');
    const names = nodes.filter(n=>!n.ignored && n.role?.value === 'link').map(n=>n.name.value);
    assert.deepEqual(names.filter(name=>['cairt','gleashtan','ciart'].includes(name)),expected);
    for (const link of await links.all()) {
      await link.focus();
      await page.keyboard.press('Enter');
    }
    assert.deepEqual(await page.evaluate(()=>window.followed),expected);
  }
});

test('Vietnamese barracuda preserves the numbered senses and link destinations of three retained Reader selections', async t => {
  const root = new URL('../../compiler/tools/testdata/vi-context347/01/',import.meta.url);
  const sha = bytes => createHash('sha256').update(bytes).digest('hex');
  const raw = await readFile(new URL('raw.wikitext',root));
  const expanded = await readFile(new URL('expanded.wikitext',root));
  assert.equal(sha(raw),'4f24804b31426e2c1dfc1d5d4d5e3b215e1b2c3d8cdbb3c1f160042bf71127d1');
  assert.equal(sha(expanded),'bc564dd2e885235ae21108420b20526fb2380834065b7809e907c0ca02dd6ac0');
  const source = raw.toString('utf8').split(/^==\{\{langname\|([^}]+)\}\}==$/gm);
  assert.deepEqual(source.filter((_,i)=>i%2),['en','pt','ca','nl','fr','es','it']);
  const sections = expanded.toString('utf8').split(/^==([^=\n]+)==$/gm);
  const page = await readerPage(t);
  for (const [code,heading,pin] of [
    ['en','Tiếng Anh','4b175cf8211c007c7ca94356afbc74838946aa9182ded3c4af674227c8175cf3'],
    ['pt','Tiếng Bồ Đào Nha','a58963dda8a22d4930aefed03b4f618630421e56b52a2114f0abd55511634c88'],
    ['es','Tiếng Tây Ban Nha','bb443bf2c091ca3f40e1eace775f565ce4d476d4a26199a97f00d9f21a581608'],
  ]) {
    assert.ok(sections.includes(heading));
    const lines = sections[sections.indexOf(heading)+1].split('\n').filter(line=>line.startsWith('# '));
    assert.equal(lines.length,source[source.indexOf(code)+1].split('\n').filter(line=>line.startsWith('# ')).length);
    assert.ok(lines.length);
    const bytes = await readFile(new URL('../tests/fixtures/vi-barracuda-'+code+'-installed-decoder.json',import.meta.url));
    assert.equal(sha(bytes),pin);
    const reply = JSON.parse(bytes);
    assert.deepEqual([reply.query,reply.match_mode,reply.language,reply.entries.length,reply.entries[0].language_code],
      ['barracuda','exact-utf8',heading,1,code]);
    await page.evaluate(async reply=>{
      const {validate} = await import('/validate.js');
      const {renderEntry} = await import('/renderer.js');
      window.followed = [];
      document.querySelector('main').replaceChildren(renderEntry(validate(reply).entries[0],(...args)=>window.followed.push(args),
        {allowImages:false,allowAudio:false,collapseOtherSections:true}));
    },reply);
    assert.equal(await page.locator('.entry-language').textContent(),heading);
    assert.equal(await page.getByRole('heading',{level:1}).textContent(),'barracuda');
    const definitions = page.locator('.definition > .body');
    assert.equal(await definitions.count(),lines.length);
    const actions = [];
    for (const [i,line] of lines.entries()) {
      // The retained expansion spells out the labels and their actions. Its
      // category membership is metadata, outside the visible numbered sense.
      const marked = line.slice(2).replace(/<[^>]+>/gu,'').replace(/\[\[Category:[^\]]+\]\]/gu,'');
      const links = [];
      const expected = marked.replace(/\[\[([^|\]]+)(?:\|([^\]]+))?\]\]/gu,(_,target,label)=>{
        links.push([target,label ?? target]);
        return label ?? target;
      });
      const sense = definitions.nth(i);
      assert.ok(await sense.isVisible());
      assert.deepEqual(await sense.evaluate(el=>{
        const item=el.closest('li');
        return [item.parentElement.tagName,item.value,getComputedStyle(item).listStyleType];
      }),['OL',i+1,'decimal']);
      assert.equal(await sense.innerText(),expected);
      assert.equal(await sense.locator('a').count(),links.length);
      for (const [target,label] of links) {
        const link = sense.getByRole('link',{name:label,exact:true});
        assert.equal(await link.evaluate(a=>decodeURIComponent(a.hash.slice(1))),target);
        await link.focus();
        await page.keyboard.press('Enter');
        actions.push([target]);
      }
    }
    assert.deepEqual(await page.evaluate(()=>window.followed),actions);
  }
});

test('Russian archaic kana retains both source tables and Japanese fragment links on keyboard navigation', async t => {
  const root = new URL('../../compiler/tools/testdata/ru-current5573/', import.meta.url);
  const [source, result] = await Promise.all(['expanded.wikitext','prior-reader.json'].map(name=>readFile(new URL(name,root))));
  const sha = bytes => createHash('sha256').update(bytes).digest('hex');
  assert.equal(sha(source),'59188f807c4c2b6de829e42c79e8ceabb757562a17dd8a2f3c8ff20068564ecb');
  assert.equal(sha(result),'cf45f50b089a3c9fef5394153601beb52f3f882168cbc2de3785c8b36b16a03c');
  const original = source.toString('utf8');
  const reply = JSON.parse(result);
  assert.deepEqual([reply.query,reply.language,reply.entries[0].language_code],['𛀁','японский','ja']);
  const page = await readerPage(t);
  await page.evaluate(async data=>{
    const {validate,linkTargetParts} = await import('/validate.js');
    const {renderEntry} = await import('/renderer.js');
    window.targets = [];
    const article = renderEntry(validate(data).entries[0],(...args)=>window.targets.push(linkTargetParts(...args)),
      {collapseOtherSections:true,allowImages:false,allowAudio:false});
    document.querySelector('main').replaceChildren(article);
  },reply);
  const tableIn = async title=>{
    const section = page.locator('details').filter({has:page.getByText(title,{exact:true})});
    const summary = section.locator(':scope > summary');
    assert.equal(await summary.innerText(),title);
    assert.equal(await section.evaluate(el=>el.open),false);
    await summary.focus();
    await page.keyboard.press('Enter');
    assert.ok(await section.evaluate(el=>el.open));
    return section.getByRole('table');
  };
  const usage = await tableIn('Использование');
  const tableLinks = original.match(/:\s*\{\| class="wikitable"[\s\S]*?\|\}/u)[0];
  const links = [...tableLinks.matchAll(/\[\[([^|\]]+)\|([^\]]+)\]\]/gu)].map(([,target,label])=>[target,label]);
  assert.equal(links.length,8);
  assert.deepEqual(await usage.locator('tr').evaluateAll(rows=>rows.map(row=>[...row.cells].map(cell=>cell.innerText))),
    [['','/e/','/je/'],['хирагана','яп.\u00a0え','яп.\u00a0𛀁'],['катакана','яп.\u00a0𛀀','яп.\u00a0エ']]);
  const usageLinks = usage.getByRole('link');
  assert.equal(await usageLinks.count(),links.length);
  for (const [i,[target,label]] of links.entries()) {
    const link = usageLinks.nth(i);
    assert.equal(await link.innerText(),label);
    assert.equal(await link.evaluate(el=>decodeURIComponent(el.hash.slice(1))),target);
    if (target.includes('#')) assert.equal(await link.locator('[lang=ja]').innerText(),label);
    await link.focus();
    await page.keyboard.press('Enter');
  }
  assert.deepEqual(await page.evaluate(()=>window.targets), links.map(([target])=>{
    const [title,fragment] = target.split('#');
    return {title,fragment};
  }));
  const chart = await tableIn('Этимология');
  const sourceRows = original.split('{|class="wikitable"')[1].split('|}')[0].split(/^\|-$/m).slice(1);
  assert.equal(sourceRows.length,8);
  const rows = chart.getByRole('row');
  assert.equal(await rows.count(),8);
  for (const [i,text] of sourceRows.entries()) {
    const expected = text.trim().split(/\n(?=\|style=)/u).map(cell=>[...cell.matchAll(/\[\[([^\]]+)\]\]/gu)].map(m=>m[1]));
    const actual = await rows.nth(i).evaluate(row=>[...row.cells].map(cell=>[...cell.querySelectorAll('a')].map(link=>[
      link.innerText, decodeURIComponent(link.hash.slice(1))])));
    assert.deepEqual(actual,expected.map(cell=>cell.map(kana=>[kana,kana])));
  }
  assert.equal(await chart.getByRole('link').count(),91);
});

test('Thai image exposes the recorded Lua failures in the sections that own them', async t => {
  const url = new URL('../../compiler/src/encoder/testdata/th-image-pos/reader.json',import.meta.url);
  const bytes = await readFile(url);
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'a0159bf47e6af6d973323db1eecefca4595383ffa78eadd99d8056dcefda0afa');
  const result = JSON.parse(bytes);
  assert.deepEqual([result.query,result.language,result.entries[0].language_code],['image','อังกฤษ','en']);
  const page = await readerPage(t);
  // This earlier Reader export contains the failures. Seeing them remains a
  // diagnostic result even when the browser presents every definition.
  for (const width of [1000,640]) {
    await page.setViewportSize({width,height:780});
    const seen = await page.evaluate(async reply=>{
      const {validate} = await import('/validate.js');
      const {renderEntry} = await import('/renderer.js');
      const {entryTextProblems,expandArticleForInspection} = await import('/check-edition-text.js');
      const entry = validate(reply).entries[0];
      const article = renderEntry(entry,()=>{}, {collapseOtherSections:true,allowImages:false,allowAudio:false});
      const main = document.querySelector('main');
      main.replaceChildren(article);
      const alternate = expandArticleForInspection(main);
      const problems = entryTextProblems(entry,main.innerText,main.querySelectorAll('p,td').length,alternate);
      const sections = [...main.querySelectorAll('details')].map(section=>{
        const text = section.innerText;
        return {heading:section.querySelector('summary').innerText,definitions:section.querySelectorAll('.definition').length,
          errors:(text.match(/Lua error in /gu) ?? []).length,
          entities:[...text.matchAll(/Wikibase entity snapshot missing entity=(Q\d+)/gu)].map(match=>match[1]),
          parameters:[...text.matchAll(/Parameter "([^"]+)" is not used by this template\./gu)].map(match=>match[1])};
      });
      return {count:problems.visibleCompilerDiagnosticCandidates,affected:sections.filter(section=>section.errors)};
    },result);
    assert.equal(seen.count,10);
    assert.deepEqual(seen.affected,[
      {heading:'รากศัพท์',definitions:0,errors:4,entities:['Q36395','Q35222','Q397','Q37178'],parameters:[]},
      {heading:'คำนาม',definitions:9,errors:1,entities:[],parameters:['format']},
      {heading:'คำกริยา',definitions:4,errors:5,entities:[],parameters:Array(5).fill('url')}
    ]);
  }
});

test('French ♃ keeps the international symbol senses distinct from the character entry', async t => {
  const base = new URL('../../compiler/src/encoder/testdata/fr-jupiter-organization/', import.meta.url);
  const [raw, bytes] = await Promise.all(['raw.wikitext','reader.json'].map(name => readFile(new URL(name,base))));
  const digest = b => createHash('sha256').update(b).digest('hex');
  assert.equal(digest(raw),'6655ded4f3edf35c386e80f122fd3849e621fefdc27325efa4564af87bbf55cb');
  assert.equal(digest(bytes),'0cd3cdf3839a4a788e647a4cc32d456c3ffb699721958e6a9fbd4f4978ae0b65');
  const [character, conventions] = raw.toString().split('== {{langue|conv}} ==');
  assert.match(character, /\[\[Unicode\]\] : U\+2643/);
  const senses = conventions.split('\n').filter(line => line.startsWith('# '));
  assert.equal(senses.length,3);
  const expected = senses.map(line => line.slice(2)
    .replace(/\{\{lexique\|([^|]+)\|conv\}\}/gu, (_, field) => '(' + field[0].toUpperCase() + field.slice(1) + ')')
    .replace(/\[\[([^\]]+)\]\]/gu, '$1'));
  const targets = senses.flatMap(line => [...line.matchAll(/\[\[([^\]]+)\]\]/gu)].map(m=>m[1]));
  const response = JSON.parse(bytes);
  assert.deepEqual([response.query,response.language,response.entries.length],['♃','Conventions internationales',1]);
  // The saved Reader has no lexeme metadata. Render its actual sections;
  // neither repair the fixture nor count the historical writer as verified.
  assert.equal(response.entries[0].organization.lexemes.length,0);
  const page = await readerPage(t);
  await page.evaluate(async reply => {
    const {validate} = await import('/validate.js'), {renderEntry} = await import('/renderer.js');
    window.followed = [];
    document.querySelector('main').replaceChildren(renderEntry(validate(reply).entries[0],
      target => window.followed.push(target), {collapseOtherSections:true,allowImages:false,allowAudio:false}));
  }, response);
  const group = page.locator('details').filter({has:page.locator(':scope > summary', {hasText:/^Symbole$/u})});
  const body = group.locator('.definition > .body');
  assert.deepEqual(await body.allInnerTexts(),expected);
  assert.equal(await page.locator('main').getByText('U+2643',{exact:false}).count(),0);
  const summary = group.locator(':scope > summary');
  await summary.focus();
  await page.keyboard.press('Enter');
  assert.equal(await body.first().isVisible(),false);
  await page.keyboard.press('Enter');
  for (const sense of await body.all()) assert.ok(await sense.isVisible());
  const links = body.getByRole('link');
  assert.deepEqual(await links.allInnerTexts(),targets);
  for (const link of await links.all()) {
    await link.focus();
    await page.keyboard.press('Enter');
  }
  assert.deepEqual(await page.evaluate(()=>window.followed),targets);
});

test('Malagasy lunsj audit identifies localized module errors alongside English errors', async t => {
  const root = new URL('../../compiler/src/encoder/testdata/mg-affix-form-organization/',import.meta.url);
  const [raw, bytes] = await Promise.all(['lunsj.raw.wikitext','lunsj-nb.json'].map(name=>readFile(new URL(name,root))));
  const sha = data => createHash('sha256').update(data).digest('hex');
  assert.equal(sha(raw),'4f45e9a84934b589d9d29bcaa966f2901078df7606f9ff6d0bd8fe90e02e88f4');
  assert.equal(sha(bytes),'79272c904168e80f07d9e4b4e7f6937bde65d0d4b18517da7c968849ebf367ee');
  assert.equal(raw.toString().split('{{Tsiahy:nb:NAOB|lunsj}}').length-1,2);
  const page = await readerPage(t);
  const found = await page.evaluate(async reply=>{
    const {validate} = await import('/validate.js'), {renderEntry} = await import('/renderer.js');
    const {expandArticleForInspection,entryTextProblems} = await import('/check-edition-text.js');
    const [entry] = validate(reply).entries;
    const main = document.querySelector('main');
    main.replaceChildren(renderEntry(entry,()=>{}, {allowImages:false,allowAudio:false,collapseOtherSections:true}));
    const extra = expandArticleForInspection(main);
    const report = entryTextProblems(entry,main.innerText,main.querySelectorAll('p,td').length,extra);
    return {count:report.decodedScriptErrorFields,examples:report.decodedScriptErrorExamples,
      englishCandidates:report.visibleCompilerDiagnosticCandidates,
      references:[...main.querySelectorAll('details')].filter(g=>g.querySelector('summary')?.innerText.trim()==='Tsiahy')
        .map(g=>g.innerText)};
  },JSON.parse(bytes));
  const localized='Erreur de script : le module « R:nb:NAOB » n’existe pas.';
  assert.equal(found.references.length,2);
  for (const text of found.references) assert.ok(text.includes(localized));
  assert.equal(found.englishCandidates,2);
  assert.equal(found.count,4);
  assert.equal(found.examples.filter(text=>text===localized).length,2);
});

async function openSerbianJapaneseDay() {
  const root = fileURLToPath(new URL('../../android/app/src/androidTest/assets/sr-empty/',import.meta.url));
  const name = 'original-ja.wikblb.xz';
  const {index,source} = await openPublicationIndex(root,name,{size:9988,
    sha256:'87f98c982729ab8d8b58e563ec2dd1895984119bacb740eca721e4084865a617'});
  const member = {source,...index,id:name,name};
  const hits = search(collections([member]),'日');
  assert.deepEqual(hits.map(h=>[h.title,h.language]),[['日','Јапански']]);
  return readEntry([member],hits[0],async (owner,row)=>{
    assert.deepEqual([row.offset,row.length],[36,275945]);
    const bytes = await owner.source.read(row.offset,row.length);
    assert.equal(createHash('sha256').update(bytes).digest('hex'),'b0523e821b9a6fb1410fc5f1971b288ef98e4d03738abbab62dd12a07f0cd721');
    return bytes;
  });
}

test('Serbian 日 renders the empty Japanese pitch edge between the kana and its two separate actions', async t => {
  const entry=await openSerbianJapaneseDay();
  const expansion = await readFile(new URL('../../compiler/src/encoder/testdata/sr-ji-affix210/page.expanded.wikitext',import.meta.url));
  assert.equal(createHash('sha256').update(expansion).digest('hex'),'c042ac0556b81424befbc42f554eee90b2b549dfc59db9bf4116563b0a83bea0');
  assert.match(expansion.toString(),/ひ<span style="border-top:1px solid"><\/span><\/span> <span class="Latn"><samp>\[hì\]<\/samp><\/span> \(\[\[平板型\|Heiban\]\] – \[0\]\)<ref name="DJR">/u);
  assert.deepEqual([entry.sections[19].title,entry.sections[19].anchor,entry.references[0].name],
    ['Pronunciation','Pronunciation_6','DJR']);
  const page = await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry} = await import('/renderer.js');
    window.followed = [];
    document.querySelector('main').replaceChildren(renderEntry(entry,target=>window.followed.push(target),
      {collapsePronunciation:true,collapseOtherSections:true,allowAudio:false,allowImages:false}));
  },entry);
  const group = page.locator('details#Pronunciation_6');
  const summary = group.locator(':scope > summary');
  await summary.focus();
  await page.keyboard.press('Enter');
  const word = group.getByRole('link',{name:'Heiban',exact:true}), note = group.getByRole('link',{name:'[1]',exact:true}).first();
  const line = word.locator('xpath=ancestor::*[contains(concat(" ",normalize-space(@class)," ")," body ")][1]');
  assert.match(await line.innerText(),/ひ \[hì\] \(Heiban – \[0\]\)\[1\]/u);
  assert.deepEqual(await line.getByRole('link').allInnerTexts(),['Heiban','[1]']);
  const edge = line.locator('.compiled-inline-box');
  assert.equal(await edge.count(),1);
  for (const width of [1000,640]) {
    await page.setViewportSize({width,height:780});
    const mark = await edge.evaluate(el=>{
      const r=el.getBoundingClientRect(),s=getComputedStyle(el);
      return [el.textContent,r.width,r.height>0,s.borderTopStyle,s.borderTopWidth,s.borderTopColor===s.color,
        !!el.closest('a,button,[tabindex]')];
    });
    assert.deepEqual(mark,['',0,true,'solid','1px',true,false]);
  }
  await word.focus();
  await page.keyboard.press('Enter');
  assert.deepEqual(await page.evaluate(()=>window.followed),['平板型']);
  await page.keyboard.press('Tab');
  assert.ok(await note.evaluate(el=>el===document.activeElement));
  await page.keyboard.press('Enter');
  assert.deepEqual(await page.evaluate(()=>[document.activeElement.id,document.activeElement.closest('details')?.open,
    window.followed]),['reference-1',true,['平板型']]);
});

test('Hungarian klavulánsav audit finds three unresolved property calls in their original infobox rows', async t=>{
  const root = fileURLToPath(new URL('../../android/app/src/androidTest/assets/hu-klavulansav/',import.meta.url));
  const name='article-exterior.wikblb.xz', title='klavulánsav';
  const {source,index} = await openPublicationIndex(root,name,{size:6664,
    sha256:'9430388199d6cc1c9ea8a48fba5123aaf5021fc1a3c4482416357b6aa87ac67c'});
  const member={source,...index,name,id:name}, hits=search(collections([member]),title);
  assert.deepEqual(hits.map(h=>[h.title,h.language]),[[title,'Unclassified']]);
  const entry=await readEntry([member],hits[0],async (owner,row)=>{
    assert.deepEqual([row.offset,row.length],[39,28150]);
    const bytes=await owner.source.read(row.offset,row.length);
    assert.equal(createHash('sha256').update(bytes).digest('hex'),'0224b0ff05d849a36883499aceb2286745f6670d4cf1e9094dcd8fa4460f5aed');
    return bytes;
  });
  const expansion=await readFile(new URL('../../compiler/tools/testdata/hu-klavulansav158/expanded.wikitext',import.meta.url));
  assert.equal(createHash('sha256').update(expansion).digest('hex'),'50a9f702730d1c36a72a4736383c782c55dd2cfd71a953b28055cdeaa800a824');
  const missing='Lua error in Modul:0EditAtWikidata: Wikibase page-link snapshot missing title='+title;
  const italic='Lua error in Modul:0Italic title: NotCallable';
  const pairs=[['E number','P628',false],['CompTox Dashboard','P3117',true],['ECHA InfoCard','P2566',true]];
  const affected=expansion.toString().split('<tr>').map(s=>s.split('</tr>')[0]).filter(row=>row.includes('&#123;&#123;#property:'));
  assert.equal(affected.length,3);
  for(const [i,[label,id,hasError]] of pairs.entries()){
    assert.ok(affected[i].includes(label) && affected[i].includes('&#123;&#123;#property:'+id+'&#125;&#125;'));
    assert.equal(affected[i].includes(missing),hasError);
  }
  const page=await readerPage(t);
  const shown=await page.evaluate(async ({entry,pairs,missing})=>{
    const {renderEntry}=await import('/renderer.js');
    const {expandArticleForInspection,entryTextProblems}=await import('/check-edition-text.js');
    const main=document.querySelector('main');
    main.replaceChildren(renderEntry(entry,()=>{},{allowAudio:false,allowImages:false,collapseOtherSections:true}));
    const other=expandArticleForInspection(main);
    const rows=pairs.map(([label,id])=>{
      const link=[...main.querySelectorAll('th a')].find(a=>a.textContent===label);
      const cell=link.closest('tr').cells[1], token='{{#property:'+id+'}}';
      return [link.innerText,cell.innerText.includes(token),cell.innerText.includes(missing),cell.getClientRects().length>0];
    });
    const audit=entryTextProblems(entry,main.innerText,main.querySelectorAll('p,td').length,other);
    return {rows,errors:audit.decodedScriptErrorExamples,properties:audit.visiblePropertyInvocationExamples,
      count:audit.visiblePropertyInvocationCandidates};
  },{entry,pairs,missing});
  assert.deepEqual(shown.rows,pairs.map(([label,,hasError])=>[label,true,hasError,true]));
  assert.deepEqual(shown.errors,[italic,missing,missing]);
  assert.equal(shown.count,3);
  assert.deepEqual(shown.properties,pairs.map(([,id])=>'{{#property:'+id+'}}'));
});

test('Manx Zaza: all seven sealed records expose the old Dimli owner but preserve their authored noun links',async t=>{
  const root=new URL('../../compiler/tools/testdata/gv-zaza/',import.meta.url);
  const raw=await readFile(new URL('articles.json',root));
  const sha=bytes=>createHash('sha256').update(bytes).digest('hex');
  assert.equal(sha(raw),'20a73046283658309268c44a3b110990640ea6997e91ae6ff12f7df49542f92b');
  const cases=JSON.parse(raw);
  const name='sealed-dimli.wikblb';
  const {source,index}=await openPublicationIndex(fileURLToPath(root),name,{
    size:2611,sha256:'8781638f1d2e187ab3067a1da617661348696f30d02b4b2665386839b4b7b344'});
  assert.deepEqual([index.metadata.kind,index.metadata.language,index.metadata.language_code],['language','Dimli','diq']);
  assert.equal(cases.length,7);
  assert.deepEqual(index.rows.map(r=>r.title).sort(),cases.map(c=>c.title).sort());
  // Even with every title present, the old member must fail the current
  // source-owner check; a correct rendered link does not repair that result.
  const {reviewedLanguageRecords,reviewedMember,reviewedRecordCoverage}=await import('./check-edition-record-owners.mjs');
  const reviewed=await reviewedLanguageRecords('gvwiktionary','e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0');
  const expected=reviewed.filter(r=>r.heading==='Zaza');
  assert.deepEqual(expected.map(r=>r.title).sort(),cases.map(c=>c.title).sort());
  const check=reviewedMember(expected,index);
  const coverage=reviewedRecordCoverage(expected,check?[check]:[],true);
  assert.deepEqual([coverage.matched,coverage.status],[0,'missing']);
  assert.ok(coverage.missing.every(r=>r.reason==='missing-heading' && r.code==='zza'));
  const member={...index,source,name,id:name}, views=collections([member]);
  const page=await readerPage(t);
  for(const c of cases){
    assert.equal(c.raw.split('\n')[0],'{{=zza=}}');
    const target=c.raw.match(/^# \[\[([^\]|]+)\]\]$/mu)[1];
    assert.ok(c.expanded.includes('\n==Zazaki==\n'));
    const hit=exact(views,{context:name,title:c.title});
    const entry=await readEntry([member],hit,async(owner,row)=>{
      const bytes=await owner.source.read(row.offset,row.length);
      assert.equal(sha(bytes),c.prior_sha256,c.title);
      return bytes;
    });
    assert.deepEqual([entry.title,entry.language,entry.language_code],[c.title,'Dimli','diq']);
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');
      window.followed=[];
      document.querySelector('main').replaceChildren(renderEntry(entry,t=>window.followed.push(t),{collapseOtherSections:true}));
    },entry);
    assert.equal(await page.locator('h1').innerText(),c.title);
    assert.equal(await page.locator('.entry-language').innerText(),'DIMLI');
    const noun=page.locator('details.meaning');
    assert.equal(await noun.locator('summary').innerText(),'Ennymockle');
    const sense=noun.locator('.definition').getByRole('link',{name:target,exact:true});
    assert.equal(await sense.isVisible(),true,c.title);
    await sense.focus();await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.followed),[target]);
  }
});

test('Chinese Korean display paints the retained Hanja border without giving the border its child link',async t=>{
  const root=fileURLToPath(new URL('../../android/app/src/test/resources/',import.meta.url));
  const name='zh-geoyigsimjo-c06.wikblb';
  const {source,index}=await openPublicationIndex(root,name,{size:935,
    sha256:'d52e17c8ce2d72029d3eedd6f77ac0d09f665f4906bcd8a2405ecdb6d85f5291'});
  const packed=await readFile(new URL('../tests/fixtures/zh-geoyigsimjo-reader.qz',import.meta.url));
  const raw=inflateSync(packed.subarray(4),{maxOutputLength:11926});
  assert.equal(raw.length,packed.readUInt32BE());
  assert.equal(createHash('sha256').update(raw).digest('hex'),'3632474a63b5c0969e3f8ea2535d68c73666a06f9aa7b9f03927790d8f64f577');
  // Use the stock Qt Reader export only as the oracle. The Web entry is read
  // from the binary member, not rendered from a translated JSON fixture.
  const native=JSON.parse(raw).entries[0], spans=native.sections[1].blocks[0].spans;
  const group=spans.find(span=>span.inline_box_group).inline_box_group;
  const actions=[...spans.filter(s=>s.kind==='link'),...group.spans].map(s=>s.target);
  assert.deepEqual(actions,['거','익','심','조','去益深造']);
  assert.deepEqual(group.border.top.solid,{width:{unit:'px',value:1},color:{rgb:'#cedff2'}});
  const member={source,...index,id:name,name},hit=exact(collections([member]),{context:name,title:native.title});
  const entry=await readEntry([member],hit,(owner,row)=>owner.source.read(row.offset,row.length));
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    window.followed=[];
    document.querySelector('main').replaceChildren(renderEntry(entry,key=>window.followed.push(key),{collapseOtherSections:true}));
    await document.fonts.ready;
  },entry);
  const section=page.locator('details[id="汉字词"]'),toggle=section.locator(':scope > summary');
  await toggle.focus();await page.keyboard.press('Enter');
  assert.equal(await section.evaluate(el=>el.open),true);
  const body=section.locator('.paragraph'),box=body.locator('.compiled-inline-box'),inner=box.getByRole('link');
  assert.equal(await body.innerText(),'汉字或谚汉混合表记：거익심조〈去益深造〉');
  assert.deepEqual(await body.getByRole('link').allTextContents(),actions);
  assert.equal(await inner.getAttribute('title'),group.spans[0].tooltip);
  for(const width of [900,320]){
    await page.setViewportSize({width,height:700});
    const tree=await body.ariaSnapshot();
    assert.deepEqual(Array.from(tree.matchAll(/^\s*- link "([^"]+)"/gm),m=>m[1]),actions);
    const png=await box.screenshot();
    const ink=await page.evaluate(async png=>{
      const image=await createImageBitmap(new Blob([Uint8Array.from(atob(png),c=>c.charCodeAt(0))],{type:'image/png'}));
      const canvas=document.createElement('canvas');
      canvas.width=image.width;canvas.height=image.height;
      const ctx=canvas.getContext('2d');ctx.drawImage(image,0,0);image.close();
      const rgba=ctx.getImageData(0,0,canvas.width,canvas.height).data;
      let edge=0,fill=0;
      for(let i=0;i<rgba.length;i+=4){
        const rgb=(rgba[i]<<16)|(rgba[i+1]<<8)|rgba[i+2];
        if(rgb===0xcedff2)edge++;
        if(rgb===0xf5faff)fill++;
      }
      return {edge,fill};
    },png.toString('base64'));
    assert.ok(ink.edge>0 && ink.fill>0,JSON.stringify({width,...ink}));
    // Sample the CSS-pixel grid, not a fractional inline edge: Chromium
    // hit-tests a pixel, and line wrapping can produce multiple fragments.
    const point=await box.evaluate(el=>{
      for(const r of el.getClientRects()){
        for(let y=Math.ceil(r.top);y<r.bottom;y++) for(let x=Math.ceil(r.left);x<r.right;x++){
          if(x-r.left>=1 && r.right-x>=1 && y-r.top>=1 && r.bottom-y>=1) continue;
          if(document.elementFromPoint(x,y)===el) return {x,y};
        }
      }
      return null;
    });
    assert.ok(point,'box owns a hit-testable border pixel');
    await page.mouse.click(point.x,point.y);
    assert.deepEqual(await page.evaluate(()=>window.followed),[]);
  }
  await toggle.focus();
  for(const target of actions){
    await page.keyboard.press('Tab');
    assert.equal(await page.locator(':focus').innerText(),target);
    await page.keyboard.press('Enter');
  }
  assert.deepEqual(await page.evaluate(()=>window.followed),actions);
});

test('Chinese Minnan Writer table uses its containing width and preserves both references to the same fragment',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/testdata/zh-cheng207/expanded.wikitext',import.meta.url));
  const sha=value=>createHash('sha256').update(value).digest('hex');
  assert.equal(sha(raw),'3906c6f1fda2ffbef248b70866aac3ebea22edc40321470a7655a5b67f90e14f');
  assert.match(raw.toString(),/border:1px solid #797979;margin-left:1px;text-align:left;min-width:70%/);
  assert.match(raw.toString(),/padding-left:0\.5em/);
  const root=fileURLToPath(new URL('../../android/app/src/test/resources/',import.meta.url));
  const name='zh-cheng-khi-minimum229.wikblb';
  const {source,index}=await openPublicationIndex(root,name,{size:880,
    sha256:'8ace2c6c99c42a29e1fd49e78616873a9f107c58bd3782a58c2adea42dcea8e6'});
  const member={source,...index,id:name,name}, views=collections([member]);
  const hit=exact(views,{context:name,title:'chèng-khì'});
  const entry=await readEntry([member],hit,(owner,row)=>owner.source.read(row.offset,row.length));
  assert.deepEqual([entry.title,entry.language,entry.language_code],['chèng-khì','泉漳話','nan-hbl']);
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js'),{linkTargetParts}=await import('/validate.js');
    window.followed=[];
    document.querySelector('main').replaceChildren(renderEntry(entry,(name,part)=>{
      const {title,fragment}=linkTargetParts(name,part);
      window.followed.push([title,fragment??null]);
    },{collapseOtherSections:false}));
    await document.fonts.ready;
  },entry);
  const cell=page.locator('main td'),table=page.locator('main table');
  assert.equal(await cell.innerText(),'關於「chèng-khì」的發音和釋義，請見「正氣」。\n（此詞是「正氣」的白話字。）');
  const measurements=[];
  for(const width of [900,320,900]){
    await page.setViewportSize({width,height:700});
    const m=await table.evaluate(el=>{
      const containing=el.parentElement.clientWidth, actual=el.getBoundingClientRect().width;
      const s=getComputedStyle(el), border=[s.borderLeftWidth,s.borderLeftStyle,s.borderLeftColor];
      // Measure intrinsic sizing without changing wrapping, cell content or
      // the containing block. Restore the authored minimum before interaction.
      const minimum=el.style.minWidth;
      let intrinsic;
      try{el.style.minWidth='0';intrinsic=el.getBoundingClientRect().width;}
      finally{el.style.minWidth=minimum;}
      // Resolve one normal-body em independently of the cell's own font.
      const unit=document.createElement('span');
      unit.style.fontSize='var(--wikidict-normal-body-size)';el.parentElement.append(unit);
      const bodyFont=parseFloat(getComputedStyle(unit).fontSize);unit.remove();
      return {containing,actual,intrinsic,minimum,border,margin:s.marginLeft,bodyFont,
        padding:parseFloat(getComputedStyle(el.rows[0].cells[0]).paddingLeft)};
    });
    assert.deepEqual([m.minimum,m.border,m.margin],['70%',['1px','solid','rgb(121, 121, 121)'],'1px']);
    assert.ok(Math.abs(m.actual-Math.max(m.intrinsic,.7*m.containing))<=1,JSON.stringify(m));
    assert.ok(Math.abs(m.padding-m.bodyFont/2)<.02,JSON.stringify(m));
    if(measurements.length<2){
      const png=await table.screenshot();
      const edge=await page.evaluate(async encoded=>{
        const bytes=Uint8Array.from(atob(encoded),c=>c.charCodeAt(0));
        const bitmap=await createImageBitmap(new Blob([bytes],{type:'image/png'}));
        const canvas=document.createElement('canvas');canvas.width=bitmap.width;canvas.height=3;
        const ctx=canvas.getContext('2d');ctx.drawImage(bitmap,0,0);bitmap.close();
        const pixels=ctx.getImageData(0,0,canvas.width,3).data;
        let best=0;
        for(let y=0;y<3;y++){
          let n=0;
          for(let x=0;x<canvas.width;x++){
            const p=(canvas.width*y+x)*4;
            if(pixels[p]===121 && pixels[p+1]===121 && pixels[p+2]===121) n++;
          }
          best=Math.max(best,n);
        }
        return best/canvas.width;
      },png.toString('base64'));
      assert.ok(edge>.95,'the source solid #797979 border spans the painted table');
    }
    measurements.push(m);
    assert.equal(await cell.getByRole('link').count(),3);
  }
  assert.ok(measurements[0].actual>measurements[0].intrinsic+1,'wide layout exercises the percentage floor');
  assert.ok(measurements[1].actual>measurements[1].containing*.7+1,'narrow layout retains the content minimum');
  assert.deepEqual(measurements[2],measurements[0]);
  t.diagnostic(measurements.slice(0,2).map(({containing,actual,intrinsic,padding})=>
    `container ${containing}px, table ${actual}px (without floor ${intrinsic}px), left padding ${padding}px`).join('; '));
  await page.locator('.table-scroll').focus();
  for(const label of ['正氣','正氣','白話字']){
    await page.keyboard.press('Tab');
    assert.equal(await page.locator(':focus').innerText(),label);
    await page.keyboard.press('Enter');
  }
  const followed=await page.evaluate(()=>window.followed);
  assert.deepEqual(followed,[['正氣','漢語'],['正氣','漢語'],['白話字',null]]);
  for(const [title] of followed) assert.equal(exact(views,{context:name,title}),null);
});

test('a sibling-owned Serbian definition opens its authored body and receives browser focus', async t => {
  const {americaFixture,indexMember,oracle} = await import('./source-anchor-fixtures.mjs');
  const file = await americaFixture('candidate');
  const owner = {...await indexMember(file.bytes), id:'en', name:file.filename};
  const fragment = 'Енглески:_Q30', source = oracle.owners[fragment];
  assert.deepEqual([owner.metadata.language_code,owner.rows[0].title,source.kind],['en','America','definition']);
  // The competing same-title index is controlled. Only the target is
  // an original compiled record; no second Serbian edition is fabricated.
  const language = 'Controlled origin';
  const origin = {id:'origin',metadata:{kind:'language',language},rows:[{title:'America'}],
    name:'srwiktionary-20261001-'+createHash('sha256').update(language).digest('hex')+'.wikblb'};
  const members = [origin,owner], views = collections(members);
  const read = hit => hit.dictionary === origin.id ? {sections:[]} :
    readEntry(members,hit,(member,row) => {
      assert.equal(member,owner);
      return file.bytes.subarray(row.offset,row.offset+row.length);
    });
  const hit = await readingLink(views,{context:origin.id,title:'America',fragment},read);
  assert.deepEqual([hit.dictionary,hit.context,hit.source_edition],[owner.id,owner.id,'srwiktionary']);
  const page = await readerPage(t);
  const result = await page.evaluate(async ({entry,fragment}) => {
    const {renderEntry,revealFragment} = await import('/renderer.js');
    const main = document.querySelector('main');
    main.replaceChildren(renderEntry(entry,target => { window.outgoing = target; }));
    const sense = document.getElementById(fragment), fold = sense.closest('details');
    fold.open = false;
    const revealed = revealFragment(main,fragment);
    const bounds = sense.getBoundingClientRect();
    return {revealed,opened:fold.open,focused:sense===document.activeElement,
      visible:bounds.width>0 && bounds.height>0 && bounds.bottom>0 && bounds.top<innerHeight,
      text:sense.querySelector(':scope > .definition > .body').innerText.trim()};
  },{entry:await read(hit),fragment});
  assert.deepEqual(result,{revealed:true,opened:true,focused:true,visible:true,text:source.visible});
  const link = page.locator('[id="'+fragment+'"] > .definition').getByRole('link',{name:source.outgoing,exact:true});
  await link.focus();
  await page.keyboard.press('Enter');
  assert.equal(await page.evaluate(() => window.outgoing),source.outgoing);
});

test('one Malagasy Persian sense cannot witness its identical translation in another noun section', async t => {
  const base = new URL('../../compiler/src/encoder/testdata/mg-karbord-etymology210/', import.meta.url);
  const [raw, exported] = await Promise.all(['page.raw.wikitext','reader.json'].map(n => readFile(new URL(n,base))));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'a9fb9b05188db8235f0d1b9060bcac3d19e70239b460364be992a926c5e324e3');
  assert.equal(createHash('sha256').update(exported).digest('hex'),'0f408c810ad6f1a1fbb1be9dfeff674eead240d2d7d4d65fc461fc11fdfc22da');
  assert.equal(raw.toString().split('\n').filter(line => line==='# [[fampiasana]], [[fampiharana]]').length,2);
  const [entry]=JSON.parse(exported).entries;
  const ids=['Anarana_iombonana','Anarana_iombonana_2'], wording='fampiasana, fampiharana';
  assert.deepEqual(entry.sections.filter(s=>s.title==='Anarana iombonana').map(s=>s.anchor),ids);
  const page=await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([
      import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')
    ]));
  });
  for (const rule of ['', '.definition{display:none}', '.definition a:last-child{font-size:0!important}']) {
    const lost=!!rule;
    const override=lost && await page.addStyleTag({content:'@media(max-width:640px){#Anarana_iombonana_2 '+rule+'}'});
    const categories={}, views=[];
    for(const width of [1000,640]) {
      await page.setViewportSize({width,height:780});
      const [seen]=await page.evaluate(inspectBatch,{entries:[entry],edition:'mgwiktionary'});
      assert.ifError(seen.error);
      const missing=lost && width===640;
      for (const [i,id] of ids.entries()) {
        const link=page.locator('[id="'+id+'"] .definition').getByRole('link',{name:'fampiasana',exact:true});
        assert.equal(await link.isVisible(),!missing || i===0 || rule.includes('last-child'));
      }
      assert.ok((await page.locator('main').innerText()).includes(wording));
      assert.ok(seen.bodyNodes>0);
      assert.equal(seen.problems.emptyVisibleBody,undefined);
      assert.equal(seen.problems.missingRepeatedSectionSenses??0,Number(missing));
      if(missing) assert.deepEqual(seen.problems.missingRepeatedDefinitionExamples,[{section:ids[1],text:wording,expected:1,visible:0}]);
      views.push(1);
      for (const key of Object.keys(seen.problems)) categories[key]=(categories[key]??0)+1;
    }
    const result=editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,
      indexed:1,decoded:1,views,categories},{nativeComparison:'no-reader-row'},[['record']]);
    assert.equal(result.fullLayoutAtBothWidths,true);
    assert.equal(!!result.readerReviewPending,lost);
    if(override) await override.evaluate(el=>el.remove());
  }
});

test('six retained Yonaguni ruby readings stay over their own bases and activate their own word by keyboard', async t => {
  const fixture = new URL('testdata/ruby/',import.meta.url);
  const payload = await readFile(new URL('payload01.bin',fixture));
  const response = await readFile(new URL('native-response01.json',fixture));
  assert.equal(createHash('sha256').update(payload).digest('hex'),'2a96d866d3398b5fd3c9ad3a7e4856eeef73e61b23719d50e0693d98c1fc86dd');
  assert.equal(createHash('sha256').update(response).digest('hex'),'50ca74c6a3662bd94d8fd136b7fb1ce6943156c545e4d1ca6948fa50a85d6605');
  const native = JSON.parse(response).entries[0];
  const expected = [['女','み','みぬんが'],['子','んが','みぬんが'],['女','み','みぬが'],
    ['子','が','みぬが'],['女','み','みぬか゚'],['子','か゚','みぬか゚']];
  const associated = [];
  function collect(obj) {
    if (!obj || typeof obj!=='object') return;
    if (!obj.ruby) { for (const child of Object.values(obj)) collect(child); return; }
    for (const seg of obj.ruby.segments) for (const a of seg.annotations) {
      assert.equal(a.base_count,1);
      associated.push([seg.bases[a.base_start].spans[0].text, a.spans[0].text, a.spans[0].target]);
    }
  }
  collect(native);
  assert.deepEqual(associated,expected.map(([b,r,d])=>[b,r,d+'#Yonaguni']));
  const {title,kind,language,language_code}=native;
  const entry=decode(payload,{title,kind,language,language_code});
  const page=await readerPage(t), cdp=await page.context().newCDPSession(page);
  await cdp.send('Accessibility.enable');
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:780});
    await page.reload();
    await page.evaluate(async entry=>{
      const main=document.querySelector('main');
      const {renderEntry}=await import('/renderer.js');
      const {expandArticleForInspection}=await import('/check-edition-text.js');
      window.rubyCalls=[];
      main.append(renderEntry(entry,(...args)=>window.rubyCalls.push(args),{allowAudio:false,allowImages:false}));
      expandArticleForInspection(main);
      await document.fonts.ready;
    },entry);
    const rubies=page.locator('ruby.compiled-ruby');
    assert.equal(await rubies.count(),expected.length);
    const stops=await page.locator('a, button, summary, [tabindex]').count();
    for(const [i,[base,reading,word]] of expected.entries()){
      const ruby=rubies.nth(i), link=ruby.locator(':scope > rt a');
      assert.equal(await ruby.locator(':scope > .compiled-ruby-base').textContent(),base);
      assert.equal(await link.textContent(),reading);
      assert.equal(await link.getAttribute('href'),'#'+encodeURIComponent(word+'#Yonaguni'));
      const fits=await ruby.evaluate(el=>{
        function textBox(child) {
          const range=document.createRange();range.selectNodeContents(child);
          return range.getBoundingClientRect();
        }
        const b=textBox(el.querySelector('.compiled-ruby-base')),r=textBox(el.querySelector('rt a'));
        return b.width>0 && b.height>0 && r.width>0 && r.height>0 &&
          r.y+r.height/2<b.y+b.height/2 && Math.min(b.right,r.right)>Math.max(b.left,r.left);
      });
      assert.ok(fits,base+' / '+reading+' at '+width+'px');
      let found=false;
      for(let step=0;step<stops+2;step++){
        await page.keyboard.press('Tab');
        if(await link.evaluate(a=>document.activeElement===a)){found=true;break;}
      }
      assert.ok(found,'Missing keyboard stop for '+word);
      const ax=(await cdp.send('Accessibility.getFullAXTree')).nodes;
      assert.ok(ax.some(n=>!n.ignored && n.role?.value==='link' && n.name?.value===reading &&
        n.properties?.some(p=>p.name==='focused' && p.value.value===true)));
      await page.keyboard.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.rubyCalls),expected.slice(0,i+1).map(([, ,w])=>[w+'#Yonaguni']));
    }
  }
});

test('Malagasy Ainu lookup cannot use its second numbered definition to hide loss of its first', async t => {
  const base = new URL('../../compiler/src/encoder/testdata/mg-kampi-noun/', import.meta.url);
  const [raw,wire] = await Promise.all(['page.raw.wikitext','reader.json'].map(name=>readFile(new URL(name,base))));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'69d914df70b58586efcfd2504bb9338fdf8372e0f17aef6b9a2202da1c98bdbe');
  assert.equal(createHash('sha256').update(wire).digest('hex'),'c3f7270e52e9df1f1440badc0fedb3f8961c834a3b5af047f945669f80c79b9f');
  assert.ok(raw.toString().includes('# [[taratasy]]\n# [[taratasy]], tarehin-tsoratra'));
  const {entries:[entry]}=JSON.parse(wire), section='Anarana_iombonana';
  assert.deepEqual([entry.title,entry.language],['カㇺピ','Ainu']);
  const page=await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([
      import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')
    ]));
  });
  const links=page.locator('#'+section+' .definition').getByRole('link',{name:'taratasy',exact:true});
  const inspect=()=>page.evaluate(inspectBatch,{entries:[entry],edition:'mgwiktionary'});
  for (const width of [1000,640]) {
    await page.setViewportSize({width,height:780});
    const [seen]=await inspect();
    assert.ifError(seen.error);
    assert.equal(seen.problems.missingSectionSenses,undefined);
    assert.deepEqual(await page.locator('#'+section+' .definition > .body').allInnerTexts(),
      ['taratasy','taratasy, tarehin-tsoratra']);
    assert.equal(await links.count(),2);
    const [first,second]=await Promise.all([links.first().boundingBox(),links.last().boundingBox()]);
    assert.ok(first?.height>0 && second?.y>=first.y+first.height-1);
    await links.first().focus();
    await page.keyboard.press('Tab');
    assert.ok(await links.last().evaluate(a=>document.activeElement===a));
    await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.auditActions),[['taratasy']]);
  }
  // Independent negative control: only the first authored link loses its ink at narrow width.
  // The second still supplies the exact same linked word, plus the distinguishing suffix.
  await page.addStyleTag({content:'@media(max-width:640px){#Anarana_iombonana .compiled-sense-list>li:first-child .definition a{display:none}}'});
  const [seen]=await inspect();
  assert.ifError(seen.error);
  assert.equal(await links.count(),1);
  assert.match(await page.locator('#'+section).innerText(),/taratasy, tarehin-tsoratra/);
  assert.ok(seen.bodyNodes>0);
  assert.equal(seen.problems.missingTextCandidates??0,0);
  assert.equal(seen.problems.missingSectionSenses,1);
  assert.deepEqual(seen.problems.missingDefinitionExamples,[{section,text:'taratasy',expected:1,visible:0}]);
  const result=editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,
    indexed:1,decoded:1,views:[1,1],categories:seen.problems},{nativeComparison:'no-reader-row'},[['retained lookup']]);
  assert.equal(result.fullLayoutAtBothWidths,true);
  assert.equal(result.readerReviewPending,true);
});

test('whole-edition review checks the visible numbered senses decoded from the real Vietnamese member', async t=>{
  const data=new URL('../../compiler/tools/testdata/',import.meta.url);
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const sha=b=>createHash('sha256').update(b).digest('hex');
  const expected=new Map();
  for(const [dir,pin] of [
    ['gv-vietnamese-nouns','4180a4d9dbb0b257c2cd8717c6cf8efcdb3d56df9c6c2a520fd7a92772245e45'],
    ['gv-vietnamese-etymology','860a28ea82f07a3fa32b0cce47cd638fa7eb61f00965c49fd343e552dd976a9d']]) {
    const bytes=await readFile(new URL(dir+'/cases.json',data));
    assert.equal(sha(bytes),pin);
    for(const {title,raw} of JSON.parse(bytes)) {
      const senses=raw.split('\n').filter(s=>s.startsWith('# ')).map(s=>s.slice(2).replaceAll(/\[\[([^|\]]+)\]\]/g,'$1').replaceAll("''",''));
      assert.ok(senses.length && !senses.some(s=>/[\[\]{}]/.test(s)),title);
      if(expected.has(title)) assert.deepEqual(senses,expected.get(title));
      expected.set(title,senses);
    }
  }
  const member=await openPublicationIndex(root,'vietnamese.wikblb',{size:3114,sha256:'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'});
  const dict={id:'vi',name:'vietnamese.wikblb',...member.index};
  const views=collections([dict]);
  assert.deepEqual(dict.rows.map(r=>r.title),[...expected.keys()].sort());
  assert.equal(expected.size,10);
  const page=await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([
      import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
  });
  const bodies=page.locator('#Ennymockle > .compiled-sense-list > li > .definition > .body');
  for(const width of [1000,640]) {
    await page.setViewportSize({width,height:780});
    for(const [title,senses] of expected) {
      const hit=exact(views,{context:dict.id,title});
      const entry=await readEntry([dict],hit,(_,r)=>member.source.read(r.offset,r.length));
      const definitions=entry.sections.flatMap(s=>s.blocks).filter(b=>b.kind==='definition');
      assert.ok(definitions.every(b=>b.path==='#' && !('list_path' in b)),'actual Web decoder path, not native JSON');
      const [result]=await page.evaluate(inspectBatch,{entries:[entry],edition:'gvwiktionary'});
      assert.ifError(result.error);
      assert.deepEqual(await bodies.allInnerTexts(),senses);
      assert.equal(result.problems.missingSectionSenses,undefined);
      assert.equal(result.problems.sectionSenseOrder,undefined);
      if(title!=='nước') continue;
      const links=bodies.getByRole('link');
      const targets=['ushtey','soo','çheer'];
      assert.deepEqual(await links.allInnerTexts(),targets);
      const boxes=await Promise.all([bodies.first().boundingBox(),bodies.last().boundingBox()]);
      assert.ok(boxes[0]?.height>0 && boxes[1]?.y>=boxes[0].y+boxes[0].height-1);
      await links.first().focus();
      for(const [i,target] of targets.entries()) {
        const link=page.getByRole('link',{name:target,exact:true});
        assert.ok(await link.evaluate(a=>document.activeElement===a));
        await page.keyboard.press('Enter');
        if(i+1<targets.length) await page.keyboard.press('Tab');
      }
      assert.deepEqual(await page.evaluate(()=>window.auditActions),targets.map(t=>[t]));
      if(width!==640) continue;
      assert.deepEqual(senses,['ushtey, soo','çheer (ashoon)']);
      const mutate=op=>page.evaluate(({entry,op})=>{
        const main=document.querySelector('main'), list=main.querySelector('#Ennymockle > ol');
        // Change only the mounted view; keep the authenticated decoder result.
        if(op==='swap') list.prepend(list.lastElementChild);
        else list.lastElementChild.hidden=true;
        return Product.entryTextProblems(entry,main.innerText,1,[],main);
      },{entry,op});
      const swapped=await mutate('swap');
      assert.deepEqual(await bodies.allInnerTexts(),[...senses].reverse());
      assert.equal(swapped.missingSectionSenses,undefined);
      const missing=await mutate('hide');
      assert.equal(missing.missingSectionSenses,1);
      assert.deepEqual(missing.missingDefinitionExamples,[{section:'Ennymockle',text:senses[0],expected:1,visible:0}]);
      assert.equal(swapped.sectionSenseOrder,1);
      assert.deepEqual(swapped.sectionSenseOrderExamples,[{section:'Ennymockle',ordinal:1,expected:senses[0],visible:senses[1]}]);
      const verdict=editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:10,
        decoded:10,views:[10,10],categories:{sectionSenseOrder:1}},{nativeComparison:'no-reader-row'},[['vietnamese.wikblb']]);
      assert.equal(verdict.readerReviewPending,true);
    }
  }
});


test('the Web reader keeps all 22 Manx quotation bullets under their dated parent sense', async t => {
  // Parent sense and child labels transcribed from the gvwiktionary 20261001 XML
  // (SHA1 f624470195b8747f3bd499deed8eb619bafc277c), not from the DPR decoder.
  const cases = [
    ["Corinthianee", 1, "Lioar Yn Vible cre shassoo daa lettyryn:", ["1 Corinthianee: 16 bun-argids;", "2 Corinthianee: 13 bun-argids"]],
    ["Juan", 2, "Lioar Yn Vible cre shassoo tree lettyryn:", ["1 Juan: 5 bun-argids;", "2 Juan: 1 bun-argid covroojid 13 bingysyn. Beg lioar Yn Vible;", "3 Juan: 1 bun-argid covroojid 15 bingysyn. Tullagh beg lioar Yn Vible"]],
    ["Peddyr", 1, "Lioar Yn Vible cre shassoo daa lettyryn:", ["1 Peddyr: 5 bun-argids;", "2 Peddyr: 3 bun-argids"]],
    ["Psalmyn", 1, "Nuy-yeigoo as mooar lioar Yn Vible, covroojid keead jeih as daeed bun-argids, rheynnit stiagh queig lioaryn:", ["Lioar I: 1 aittyn 41;", "Lioar II: 42 aittyn 72;", "Lioar III: 73 aittyn 89;", "Lioar IV: 90 aittyn 106;", "Lioar V: 107 aittyn 150"]],
    ["Recortyssyn", 1, "Lioar Yn Vible cre shassoo daa paarts:", ["1 Recortyssyn: 29 bun-argids;", "2 Recortyssyn: 36 bun-argids"]],
    ["Reeaghyn", 1, "Lioar Yn Vible cre shassoo daa paarts:", ["1 Reeaghyn: 22 bun-argids;", "2 Reeaghyn: 25 bun-argids"]],
    ["Samuel", 1, "Lioar Yn Vible cre shassoo daa paarts:", ["1 Samuel: 31 bun-argids;", "2 Samuel: 24 bun-argids"]],
    ["Thessalonianee", 1, "Lioar Yn Chonaant Noa cre shassoo daa lettyryn:", ["1 Thessalonianee: 5 bun-argids;", "2 Thessalonianee: 3 bun-argids"]],
    ["Timothy", 1, "Lioar Yn Vible cre shassoo daa lettyryn:", ["1 Timothy: 6 bun-argids;", "2 Timothy: 4 bun-argids"]],
  ];
  const page = await readerPage(t);
  const files = new URL('../../renderer/src/frontend/testdata/gv-quotation-list/',import.meta.url);
  for (const [title,ordinal,sense,labels] of cases) {
    const entry = decode(await readFile(new URL(title+'.dpr',files)),{kind:'language',title,language:'Gaelg',language_code:'gv'});
    for (const width of [1000,320]) {
      await page.setViewportSize({width,height:780});
      await page.evaluate(async entry => {
        const {renderEntry}=await import('/renderer.js');
        document.querySelector('main').replaceChildren(renderEntry(entry,()=>{}));
        await document.fonts.ready;
      },entry);
      const section=page.locator('details#Ennymockle'), summary=section.locator(':scope > summary');
      if (!await section.evaluate(el=>el.open)) { await summary.focus(); await page.keyboard.press('Enter'); }
      const item=section.locator(':scope > ol > li').nth(ordinal-1);
      assert.equal((await item.locator(':scope > .definition > .body').innerText()).trim(),sense,title);
      const list=item.locator(':scope > ul'), children=list.getByRole('listitem');
      assert.equal(await section.locator('li > .quotation').count(),labels.length,title);
      assert.deepEqual(await children.locator(':scope > .quotation > .body').allInnerTexts(),labels,title);
      assert.deepEqual(await children.locator('.quotation > .prefix[aria-hidden=true]').allInnerTexts(),labels.map(()=>'•'),title);
      const tree=await list.ariaSnapshot();
      assert.equal((tree.match(/- listitem\b/g)||[]).length,labels.length);
      for (const label of labels) assert.ok(tree.includes(label),label);
      assert.ok(!tree.includes('•'),'Decorative bullet leaked into the accessible list');
      const boxes=await children.evaluateAll(items=>items.map(item=>{
        const r=document.createRange(); r.selectNodeContents(item.querySelector('.body'));
        return [...r.getClientRects()].filter(rect=>rect.width&&rect.height).map(({left,right,top,bottom})=>({left,right,top,bottom}));
      }));
      let last=-Infinity;
      for (const rects of boxes) {
        assert.ok(rects.length && rects.every(b=>b.left>=-1 && b.right<=width+1 && b.top>=last-1),title);
        last=Math.max(...rects.map(b=>b.bottom));
      }
      if (title==='Juan') {
        // Keyboard closes/reopens the actual owner. A hidden copy elsewhere
        // cannot supply its accessible children or its three ordered labels.
        await summary.focus(); await page.keyboard.press('Enter');
        assert.equal(await section.evaluate(el=>el.open),false);
        assert.equal(await children.count(),0);
        await page.keyboard.press('Enter');
        assert.ok(await summary.evaluate(s=>s===document.activeElement));
        assert.deepEqual(await children.locator('.quotation > .body').allInnerTexts(),labels);
      }
    }
  }
});

test('Serbian America review counts rendered senses even alongside two genuine source errors', async t => {
  const {readAmerica,oracle}=await import('./source-anchor-fixtures.mjs');
  const {entry}=await readAmerica('candidate');
  const capture=new URL('../../compiler/tools/testdata/sr-wmf5-america/',import.meta.url);
  const html=await readFile(new URL('get.html',capture)), receipt=JSON.parse(await readFile(new URL('get-receipt.json',capture)));
  assert.equal(receipt.sources[0].final_url,'https://sr.wiktionary.org/w/index.php?title=America&oldid='+oracle.revision_id+'&useskin=vector-2022');
  assert.equal(createHash('sha256').update(html).digest('hex'),receipt.sources[0].sha256);
  const page=await readerPage(t), id='Властита_именица';
  // Inspect only inert, dated reference markup. Quotations under a meaning and
  // MediaWiki's empty list placeholder are not separate nonempty definitions.
  const source=await page.evaluate(({html,id})=>{
    const reference=new DOMParser().parseFromString(html,'text/html');
    const ol=reference.getElementById('Енглески:_Q828').parentElement;
    if(reference.getElementById(id).closest('.mw-heading').nextElementSibling.nextElementSibling!==ol)
      throw Error('Wrong source section');
    return [...ol.children].map(li=>{
      const copy=li.cloneNode(true); for(const child of copy.querySelectorAll('ul,ol,dl'))child.remove();
      return copy.textContent.trim();
    }).filter(Boolean);
  },{html:html.toString('utf8'),id});
  assert.equal(source.length,4);
  assert.deepEqual([source[0],source[3]],['The Americas.','The United States of America.']);
  assert.match(source[1],/Модул:names.*Unrecognized gender: female/u);
  assert.match(source[2],/Модул:place.*attempt to index upvalue 'implication_data'/u);
  await page.evaluate(async()=>{window.Product=Object.assign({},...await Promise.all([
    import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')]));});
  const [seen]=await page.evaluate(inspectBatch,{entries:[entry],edition:'srwiktionary'});
  assert.ifError(seen.error);
  const items=page.locator('#'+id+' > ol > li > .definition > .body');
  const output=(await items.allInnerTexts()).map(s=>s.trim());
  assert.deepEqual(output,[source[0],'Lua error in Модул:names: Unrecognized gender: female.',
    'Lua error in Модул:place: IndexType.',source[3]]);
  assert.equal(seen.problems.decodedScriptErrorFields,2); // never clear those findings
  assert.equal(seen.problems.surplusSectionSenses,undefined);
  const check=mode=>page.evaluate(({entry,id,mode})=>{
    const main=document.querySelector('main'), ol=document.getElementById(id).querySelector(':scope > ol');
    const copy=ol.lastElementChild.cloneNode(false);copy.removeAttribute('id');
    copy.append(ol.lastElementChild.querySelector(':scope > .definition').cloneNode(true));
    if (mode==='unrecognized') copy.querySelector('.body').textContent='Unstored meaning.';
    if (mode==='zero-font') copy.querySelector('.body').style.fontSize='0';
    ol.append(copy); copy.hidden=mode==='hidden';
    try {return Product.entryTextProblems(entry,main.innerText,1,[],main);}
    finally {copy.remove();}
  },{entry,id,mode});
  assert.equal((await check('hidden')).surplusSectionSenses,undefined);
  assert.equal((await check('zero-font')).surplusSectionSenses,undefined);
  assert.equal((await check('unrecognized')).surplusSectionSenses,1);
  const extra=await check('duplicate');
  assert.equal(extra.missingSectionSenses,undefined);
  assert.deepEqual(extra.surplusDefinitionExamples,[{section:id,expected:4,visible:5}]);
  const coverage=editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:1,
    decoded:1,views:[1,1],categories:{surplusSectionSenses:extra.surplusSectionSenses}},{nativeComparison:'no-reader-row'},[['America']]);
  assert.equal(coverage.readerReviewPending,true);
});

async function verifiedGreekMember() {
  const name='25d77ab928cd7341e3cc64455f93db51c365aeffb6b6558975b28dfac2010667.wikblb';
  const root=fileURLToPath(new URL('../../android/app/src/test/resources/el-p866/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{size:136161,sha256:'0eb5dfd7d1f615bf1ff542402d913eb9a463616e999718fae64a24deda3433d9'});
  return {source,...index,id:name,name};
}
async function openGreekMember() {
  const member=await verifiedGreekMember(), views=collections([member]);
  return title=>readEntry([member],exact(views,{title,context:member.id}),(owner,row)=>owner.source.read(row.offset,row.length));
}

test('Greek numbered meaning retains each native lemma destination, not just its inflected text', async t => {
  const title='λέξη', section='Ουσιαστικό', read=await openGreekMember(), entry=await read(title);
  const bytes=await readFile(new URL('../tests/fixtures/el-wiktionary-p866-greek.qz',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'ce2a5a82f4daff5269b48640d9b5d562b9330c25f9bdc7e1182eaaecb7cc9939');
  const raw=inflateSync(bytes.subarray(4)); assert.equal(raw.length,bytes.readUInt32BE(0));
  const ref=JSON.parse(raw);
  assert.deepEqual([ref.schema,ref.operation,ref.query,ref.language,ref.record_count,ref.entries.length],
    ['dict.results.v1','lookup',title,'Ελληνικά',3,1]);
  const meaning=e=>e.sections.find(s=>s.anchor===section).blocks.find(b=>b.kind==='definition');
  const edges=b=>b.spans.filter(s=>s.kind==='link').map(s=>[s.text,s.target]);
  const expected=edges(meaning(ref.entries[0]));
  assert.equal(expected.length,7); assert.deepEqual(expected[0],['γλώσσας','γλώσσα']);
  assert.deepEqual(edges(meaning(entry)),expected);

  const page=await readerPage(t);
  await page.evaluate(async()=>{window.Product=Object.assign({},...await Promise.all([
    import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')]));});
  for (const width of [1000,390]) {
    await page.setViewportSize({width,height:780});
    const [seen]=await page.evaluate(inspectBatch,{edition:'elwiktionary',entries:[entry]});
    assert.ifError(seen.error); assert.equal(seen.problems.sectionLinkMismatches,undefined);
    const body=page.locator('#'+section+' > .compiled-sense-list > li > .definition > .body').first();
    const links=body.getByRole('link'); assert.equal(await links.count(),expected.length);
    await links.first().focus();
    for (const [i,[label,target]] of expected.entries()) {
      const link=links.nth(i);
      if (i) await page.keyboard.press('Tab');
      assert.ok(await link.evaluate(el=>document.activeElement===el));
      assert.equal(await link.innerText(),label);
      assert.equal(decodeURIComponent((await link.getAttribute('href')).slice(1)),target);
      await page.keyboard.press('Enter');
    }
    assert.deepEqual(await page.evaluate(()=>window.auditActions),expected.map(([,target])=>[target]));
  }
  // Keep every drawn glyph, section and number while independently breaking
  // either the displayed URL or the presence of the first anchor.
  for (const mode of ['inflection','unwrap','encoding']) {
    const problems=await page.evaluate(({entry,section,mode})=>{
      const main=document.querySelector('main');
      const a=document.getElementById(section).querySelector('.compiled-sense-list .definition .body a');
      const href=a.getAttribute('href'),parent=a.parentNode,children=[...a.childNodes],after=a.nextSibling;
      if (mode==='unwrap') a.replaceWith(...children);
      else a.setAttribute('href',mode==='encoding'?'#%':'#'+encodeURIComponent(a.innerText));
      try {return Product.entryTextProblems(entry,main.innerText,1,[],main);}
      finally {
        if (mode==='unwrap') {a.append(...children);parent.insertBefore(a,after);}
        else a.setAttribute('href',href);
      }
    },{entry,section,mode});
    assert.equal(problems.missingSectionSenses,undefined);
    assert.equal(problems.sectionLinkMismatches,1,mode);
    assert.equal(problems.sectionLinkExamples[0].section,section);
    assert.equal(problems.sectionLinkExamples[0].expectedTarget,'γλώσσα');
    assert.equal(editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:1,
      decoded:1,views:[1,1],categories:{sectionLinkMismatches:1}},{nativeComparison:'no-reader-row'},[[title]]).readerReviewPending,true);
  }
});

test('Greek audio status stays accessible without being counted as offscreen dictionary prose',async t=>{
  const page=await readerPage(t), read=await openGreekMember(), width=390;
  await page.setViewportSize({width,height:780});
  await page.evaluate(async()=>{window.Product=Object.assign({},...await Promise.all([
    import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')]));});
  const entry=await read('γένος');
  const batch=async e=>{
    const [result]=await page.evaluate(inspectBatch,{edition:'elwiktionary',entries:[e]});
    assert.ifError(result.error); return result;
  };
  const clipped=await batch(entry), status=page.locator('#Προφορά').getByRole('status');
  assert.equal(await status.textContent(),'Enable online audio in Settings.');
  assert.match(await status.ariaSnapshot(),/Enable online audio in Settings/);
  assert.equal(await status.evaluate(el=>getComputedStyle(el).clipPath),'inset(50%)');
  assert.equal(clipped.problems.outsideViewportCandidates,undefined);
  assert.equal((await page.evaluate(inspectScroll)).outsideNodes,0);
  // Losing the actual clip must bring the status back under visual inspection.
  // A class-based exemption would hide a genuine out-of-viewport string.
  const style=await page.addStyleTag({content:'.audio-control-status{clip-path:none;overflow:visible;left:100vw}'});
  const unclipped=await batch(entry);
  assert.ok(unclipped.problems.outsideViewportCandidates>0);
  assert.equal(unclipped.bodyNodes,clipped.bodyNodes+1);
  assert.equal((await page.evaluate(inspectScroll)).outsideNodes,unclipped.problems.outsideViewportCandidates);
  await style.evaluate(el=>el.remove());

  // The other genuine member record really has wide table data: both
  // counters keep it, and both ends of every affected run remain reachable.
  const table=await batch(await read('συντομογραφία')), scroll=await page.evaluate(inspectScroll);
  assert.ok(table.problems.outsideViewportCandidates>0);
  assert.equal(scroll.outsideNodes,table.problems.outsideViewportCandidates);
  assert.equal(scroll.reachableNodes,scroll.outsideNodes);
  assert.deepEqual(scroll.unreachableExamples,[]);
});

test('edition layout applies the mounted Reader destination check before crediting a viewport', async t => {
  const {records} = JSON.parse(await readFile(new URL('./testdata/za-heading-destinations.json',import.meta.url)));
  const row = records.find(r=>r.title==='Audaihleihya');
  const payload = Buffer.from(row.payload_b64,'base64');
  assert.equal(createHash('sha256').update(payload).digest('hex'),'73e3cfe1528bb5f4325bf52554e7d379853dbd2a1861901ac60fe58aef498f16');
  const original = decode(payload,{kind:'language',title:row.title,language:row.language,language_code:row.code});
  // The source has a heading-content destination, not an inline one. Derive
  // a supported run-boundary case from the same heading for the layout fault.
  const derived = structuredClone(original);
  const owner = derived.sections.find(s=>s.heading_content_destination==='toc');
  assert.equal(owner.title,'Vahcuengh (za)');
  delete owner.heading_content_destination;
  const heading = owner.blocks[0];
  heading.spans = [{kind:'text',text:'Vahcuengh '},{kind:'text',text:'(za)'}];
  heading.inline_destinations = [{id:'inside-heading',before_run:1}];

  const page = await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([
      import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')
    ]));
  });
  // Width-dependent layout, not malformed JSON: the very same valid run
  // still has a rectangle at the narrow width, but has unsupported direction.
  await page.addStyleTag({content:'@media(max-width:450px){main .heading-label{direction:rtl!important}}'});
  for (const width of [390,1000]) {
    await page.setViewportSize({width,height:780});
    const observed = await page.evaluate(entry=>{
      const main=document.querySelector('main');
      main.replaceChildren(Product.renderEntry(entry,()=>{},{allowImages:false,allowAudio:false}));
      const label=[...main.querySelectorAll('.heading-label')].find(el=>el.textContent==='Vahcuengh (za)');
      const range=document.createRange();range.selectNodeContents(label);
      const info={direction:getComputedStyle(label).direction,height:range.getBoundingClientRect().height};
      try {Product.validateInlineDestinationLayout(main);} catch(e) {info.error=e.message;}
      return info;
    },derived);
    assert.ok(observed.height>0);
    assert.equal(observed.direction,width===390?'rtl':'ltr');
    assert.equal(observed.error,width===390?'Unsupported inline destination layout':undefined);
    const [variant,retained] = await page.evaluate(inspectBatch,{entries:[derived,original],edition:'zawiktionary'});
    assert.equal(variant.error,observed.error);
    if(observed.error) assert.equal(variant.bodyNodes,undefined);
    else assert.ok(variant.bodyNodes>0);
    assert.equal(retained.error,undefined);assert.ok(retained.bodyNodes>0);
  }
});

test('the Reader still opens a compiled article and returns to Search without a speech backend',async t=>{
  const page=await readerPage(t);
  const root=fileURLToPath(new URL('../tests/fixtures/',import.meta.url));
  const name='el-wiktionary-p855-dutch.wikblb';
  const {source,index}=await openPublicationIndex(root,name,{size:3371,
    sha256:'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736'});
  const member={source,...index,id:name,name},views=collections([member]),reads=[];
  // Real index/search/decoder; only the installed storage/worker is a test port.
  // No writes or downloads. Load the maintained app and renderer as native ES modules.
  await page.exposeFunction('installedReader',async({type,args})=>{
    if(type==='state')return {settings:{historyLimit:0,collapsePronunciation:false,collapseOtherSections:false}};
    if(type==='list')return [{id:name,name,count:index.rows.length,bytes:source.size,...index.metadata}];
    if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
    assert.equal(type,'read');reads.push(args.title);
    return readEntry([member],args,(owner,row)=>owner.source.read(row.offset,row.length));
  });
  await page.addInitScript(()=>{
    Object.defineProperty(window,'speechSynthesis',{value:undefined});
    Object.defineProperty(window,'SpeechSynthesisUtterance',{value:undefined});
    window.Worker=class {
      async postMessage({id,type,args}){
        try{this.onmessage({data:{id,value:await window.installedReader({type,args})}});}
        catch(error){this.onmessage({data:{id,error:error.message}});}
      }
    };
  });
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  const errors=[];page.on('pageerror',error=>errors.push(error.message));
  await page.goto('https://reader.test/app');
  const editor=page.getByRole('searchbox',{name:'Find a word'}),status=page.locator('#status[role=status]');
  await page.waitForFunction(()=>document.querySelector('#query')||document.querySelector('#status.error'));
  assert.ok(await editor.isVisible(),await status.textContent());
  await editor.fill('Wiktionary');
  await page.getByRole('button',{name:'Open Wiktionary',exact:true}).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'}),credit=article.getByRole('link',{name:'ⓘ',exact:true});
  await credit.waitFor();assert.equal(await credit.getAttribute('title'),'Αρχείο:Nl-Wiktionary.ogg');
  const pronounce=article.getByRole('button',{name:'Pronounce word offline'});
  await pronounce.press('Enter');assert.equal(await status.textContent(),'Offline pronunciation is unavailable in this browser.');
  assert.equal(await article.getByRole('status').textContent(),'Enable online audio in Settings.');
  assert.ok(await credit.isVisible());assert.ok(await pronounce.evaluate(b=>b===document.activeElement));
  await page.getByRole('button',{name:'Search',exact:true}).press('Enter');
  await editor.waitFor();assert.ok(await editor.evaluate(el=>el===document.activeElement));
  assert.deepEqual(reads,['Wiktionary']);assert.deepEqual(errors,[]);
});

test('same-title Greek search, history and saved buttons expose the owner that their actions use',async t=>{
  const members=await greekMembers(),views=collections(members);
  const byOwner=new Map(search(views,'Wiktionary').map(hit=>[hit.language,hit]));
  const owners=['Αγγλικά','Γερμανικά','Ολλανδικά'];
  assert.deepEqual([...byOwner.keys()].sort(),owners);
  const page=await readerPage(t),cdp=await page.context().newCDPSession(page),reads=[];
  // Only the installed worker/storage port is controlled. The three member
  // indexes, bytes, lookup, application controls and Chromium AX tree are real.
  await page.exposeFunction('editionPort',async({type,args})=>{
    if(type==='state')return {};
    if(type==='list')return members.map(m=>({id:m.id,name:m.name,...m.metadata}));
    if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
    if(type==='saveState')return true;
    assert.equal(type,'read');
    reads.push(args.dictionary);
    return readEntry(members,args,(owner,row)=>owner.source.read(row.offset,row.length));
  });
  await page.addInitScript(()=>{window.Worker=class {
    async postMessage({id,type,args}){
      try{this.onmessage({data:{id,value:await window.editionPort({type,args})}});}
      catch(e){this.onmessage({data:{id,error:e.message}});}
    }
  };});
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  await page.goto('https://reader.test/app');
  const panel=page.locator('#panel'),named=(role,name)=>page.getByRole(role,{name,exact:true});
  const detail=owner=>owner+' · el.wiktionary.org', openName='Open Wiktionary', removeName='Remove Wiktionary';
  async function descriptions(name) {
    const {nodes}=await cdp.send('Accessibility.getFullAXTree');
    return nodes.filter(n=>!n.ignored && n.role.value==='button' && n.name?.value===name).map(n=>n.description?.value).sort();
  }
  // These retained entries encode their meanings as list items, not definition blocks.
  const expectedClues=new Map([[owners[1],'Ετυμολογία'],[owners[2],'Προφορά']]);
  for(const owner of [owners[1],owners[2]]){
    const editor=named('searchbox','Find a word');
    await editor.fill('Wiktionary');
    const opens=panel.getByRole('button',{name:openName,exact:true});
    await opens.nth(2).waitFor();
    assert.deepEqual(await descriptions(openName),owners.map(detail));
    const selected=opens.filter({has:page.getByText(detail(owner),{exact:true})});
    await selected.press('Enter');
    const article=named('article','Dictionary entry');
    await article.locator('.entry-language').waitFor();
    assert.equal(await article.locator('.entry-language').textContent(),owner);
    assert.ok((await article.textContent()).includes(expectedClues.get(owner)));
    await article.getByRole('button',{name:'Bookmark',exact:true}).press('Enter');
    await article.locator('button[aria-label=Bookmark][aria-pressed=true]').waitFor();
    await named('button','Search').press('Enter');
  }
  const kept=owners[2], removed=owners[1];
  for(const route of ['History','Saved']){
    await named('button',route).press('Enter');
    await panel.getByRole('heading',{name:route,exact:true}).waitFor();
    assert.deepEqual(await descriptions(removeName),[detail(removed),detail(kept)]);
    assert.deepEqual(await descriptions(openName),[removed,kept].map(owner=>detail(owner)+'. '+expectedClues.get(owner)));
  }
  const card=owner=>panel.locator('.word-row').filter({has:page.getByText(detail(owner),{exact:true})});
  await card(removed).getByRole('button',{name:removeName,exact:true}).press('Enter');
  await card(removed).waitFor({state:'detached'});
  assert.deepEqual(await descriptions(removeName),[detail(kept)]);
  assert.ok(await card(kept).getByRole('button',{name:removeName}).evaluate(el=>el===document.activeElement),
    'Keyboard removal should leave focus on the surviving dictionary, not the document body');
  await card(kept).getByRole('button',{name:openName,exact:true}).press('Enter');
  const label=page.locator('#entry .entry-language');
  await label.waitFor();assert.equal(await label.textContent(),kept);
  assert.deepEqual(reads,[removed,kept,kept].map(owner=>byOwner.get(owner).dictionary));
  await named('button','Saved').press('Enter');
  await card(kept).getByRole('button',{name:removeName}).press('Enter');
  await card(kept).waitFor({state:'detached'});
  assert.ok(await panel.getByRole('heading',{name:'Saved'}).evaluate(el=>el===document.activeElement));
  assert.deepEqual(await descriptions(removeName),[]);
});

async function italianCediglia() {
  const root=new URL('../tests/fixtures/it-cediglia-disclosure/',import.meta.url);
  const name='languages/2cb4c2ac5779606a1fc2ff523ddacb4fd3a31294935a676b44c8e5a966586c5a.wikblb';
  const {source,index}=await openPublicationIndex(fileURLToPath(root),name,{
    size:8368,sha256:'43cd39cdfbd3cf14a1dee5e925a872e5b718184d27446690d8e3c6007ff80ee0'});
  const member={...index,source,name,id:name};
  const hit=exact(collections([member]),{context:name,title:'cediglia'});
  return readEntry([member],hit,(d,r)=>d.source.read(r.offset,r.length));
}

test('a styled translation toggle keeps literal U+FEFF at each compiled label run boundary',async t=>{
  const entry=await italianCediglia();
  const policy=entry.sections.find(s=>s.anchor==='Traduzione').blocks[1].container.disclosure;
  assert.deepEqual([policy.expand_label,policy.collapse_label],['Mostra','Nascondi']);
  // Derived boundary case, not a claim that the original Italian labels contain U+FEFF.
  const parts=(word)=>['\uFEFF«','\uFEFF'+word,'\uFEFF»'];
  for(const [field,word] of [['expand','Mostra'],['collapse','Nascondi']]){
    const [before,run,after]=parts(word);
    policy[field+'_label']=before+run+after;
    Object.assign(policy[field+'_run'],{start:Buffer.byteLength(before),end:Buffer.byteLength(before+run)});
  }
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    document.querySelector('main').append(renderEntry(entry,()=>{}, {collapseOtherSections:false}));
  },entry);
  const toggle=page.locator('#Traduzione button.compiled-container-disclosure');
  await toggle.focus();
  for(const [key,word,expanded] of [[null,'Mostra',false],['Enter','Nascondi',true],['Space','Mostra',false]]){
    if(key)await page.keyboard.press(key);
    const actual=await toggle.evaluate(button=>({text:button.textContent,
      parts:[...button.childNodes].map(n=>n.textContent),run:button.querySelector('.compiled-disclosure-run').textContent,
      focused:document.activeElement===button,shown:!button.ariaControlsElements[0].hasAttribute('hidden')}));
    const expected=parts(word);
    assert.deepEqual(actual,{text:expected.join(''),parts:expected,run:expected[1],focused:true,shown:expanded});
    assert.equal(await toggle.getAttribute('aria-expanded'),String(expanded));
  }
});

test('Italian compound etymology honors its own preference and retains the authored lookup',async t=>{
  const entry=await italianCediglia(), page=await readerPage(t);
  const authored=JSON.parse(await readFile(new URL('../tests/fixtures/it-cediglia-disclosure/authored.json',import.meta.url)));
  const raw=await readFile(new URL('../../compiler/tools/testdata/it-cediglia-right-default/raw.wikitext',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),authored.references.raw_sha256);
  assert.ok(raw.toString().includes("{{-etim-}}\ndallo [[spagnolo]] ''[[cedilla]]''"));
  const i=entry.sections.findIndex(s=>s.title==='Etimologia / Derivazione');
  assert.ok(i>=0 && !entry.organization.lexemes.some(l=>l.etymology===i));
  const fold=page.locator('details[id="Etimologia_/_Derivazione"]'), body=fold.locator('.block.paragraph .body');
  for(const width of [390,960]) {
    await page.setViewportSize({width,height:780});
    for(const collapse of [true,false]) {
      await page.evaluate(async({entry,collapse})=>{
        const {renderEntry}=await import('/renderer.js'); window.lookups=[];
        document.querySelector('main').replaceChildren(renderEntry(entry,target=>window.lookups.push(target),{
          collapseEtymology:collapse,collapseOtherSections:!collapse,allowImages:false,allowAudio:false}));
      },{entry,collapse});
      assert.equal(await fold.evaluate(s=>s.open),!collapse);
      assert.equal(await page.locator('details#Sillabazione').evaluate(s=>s.open),collapse);
      assert.equal(await page.locator('details#Sostantivo').evaluate(s=>s.open),true);
      if(collapse) await fold.locator(':scope > summary').press('Enter');
      assert.ok(await body.isVisible());
      assert.equal(await body.innerText(),authored.etymology.plain_text);
      for(const target of authored.etymology.source_link_targets) await body.getByRole('link',{name:target,exact:true}).press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.lookups),authored.etymology.source_link_targets);
    }
  }
});

test('Italian Pronuncia obeys the pronunciation preference without folding the noun or syllabification with it',async t=>{
  const entry=await italianCediglia();
  const ipa='/t͡ʃeˈdiʎʎa/';
  const section=entry.sections.find(s=>s.anchor==='Pronuncia');
  assert.equal(section.title,'Pronuncia');
  assert.ok(section.blocks.some(b=>b.spans.some(s=>s.text===ipa && s.role==='pronunciation')));
  const page=await readerPage(t),fold=page.locator('details#Pronuncia'),summary=fold.locator(':scope > summary');
  const spoken=fold.getByText(ipa,{exact:true}),other=page.locator('details#Sillabazione');
  for(const width of [360,900]) {
    await page.setViewportSize({width,height:780});
    for(const collapse of [true,false]) {
      await page.evaluate(async ({entry,collapse})=>{
        const {renderEntry}=await import('/renderer.js');
        document.querySelector('main').replaceChildren(renderEntry(entry,()=>{},{
          collapsePronunciation:collapse,collapseOtherSections:!collapse,allowImages:false,allowAudio:false}));
        await document.fonts.ready;
      },{entry,collapse});
      assert.equal(await fold.evaluate(d=>d.open),!collapse,'pronunciation setting at '+width);
      assert.equal(await spoken.isVisible(),!collapse);
      assert.equal(await other.evaluate(d=>d.open),collapse);
      assert.equal(await page.locator('details#Sostantivo').evaluate(d=>d.open),true);
      await summary.focus();
      await page.keyboard.press('Enter');
      assert.ok(await summary.evaluate(s=>document.activeElement===s));
      assert.equal(await spoken.isVisible(),collapse);
      assert.equal(await other.evaluate(d=>d.open),collapse,'independent of the manual toggle');
      if(collapse) {
        const r=await spoken.boundingBox();
        assert.ok(r && r.width>0 && r.height>0 && r.x>=0 && r.x+r.width<=width+1);
        assert.match(await fold.ariaSnapshot(),/t͡ʃeˈdiʎʎa/u);
      }
    }
  }
});

test('edition review does not credit an invisible Italian headword or article at a single width',async t=>{
  const page=await readerPage(t),entry=await italianCediglia();
  assert.equal(entry.title,'cediglia');
  assert.deepEqual(entry.display_title,[]);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([import('/renderer.js'),import('/media.js'),
      import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
  });
  const batch=async()=>{
    const [result]=await page.evaluate(inspectBatch,{edition:'itwiktionary',entries:[entry]});
    assert.ifError(result.error);
    return result;
  };
  // A nonzero Range and innerText are both retained under ancestor opacity.
  const css=await page.addStyleTag({content:'@media(max-width:400px){main {opacity:0}}'});
  for(const width of [820,360]) {
    await page.setViewportSize({width,height:780});
    const result=await batch(),hidden=width===360;
    const heading=page.locator('main h1');
    assert.equal(await heading.innerText(),entry.title);
    await page.evaluate(()=>document.fonts.ready);
    const clip=await heading.evaluate(h=>{
      h.scrollIntoView();
      const r=document.createRange();r.selectNodeContents(h);
      const {x,y,width,height}=r.getBoundingClientRect();
      return {x:x+scrollX,y:y+scrollY,width,height};
    });
    assert.ok(clip.width>0 && clip.height>0);
    const image=await page.screenshot({clip,animations:'disabled'});
    const noInk=await page.screenshot({clip,animations:'disabled',style:'main h1 {color:transparent!important;text-shadow:none!important}'});
    assert.equal(image.equals(noInk),hidden,'actual cropped headword pixels at '+width);
    assert.equal(result.bodyNodes===0,hidden,'body under the same ancestor');
    assert.equal(!!result.problems.missingHeading,hidden);
    assert.equal(!!result.problems.emptyVisibleBody,hidden);
  }
  await css.evaluate(el=>el.remove());
  // Keep a nonempty, otherwise completely correct article with its title in
  // the noun section. The other occurrence cannot replace the primary heading.
  await page.evaluate(()=>{
    const render=Product.renderEntry;
    Product.renderEntry=(...args)=>{
      const article=render(...args),h=article.querySelector('h1');
      const span=document.createElement('span');span.style.display='contents';
      span.textContent=window.wrongTitle?'cedille':h.textContent;
      h.replaceChildren(span);
      return article;
    };
  });
  assert.equal((await batch()).problems.missingHeading,undefined);
  await page.evaluate(()=>window.wrongTitle=true);
  const wrong=await batch();
  assert.ok(wrong.bodyNodes>0);
  assert.equal(wrong.problems.missingHeading,true);
  const coverage=editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,
    indexed:1,decoded:1,views:[1,1],categories:{missingHeading:1}},{nativeComparison:'no-reader-row'},[['italian']]);
  assert.equal(coverage.readerReviewPending,true);
});

test('successful native article reflow does not strand a retired action’s keyboard focus on the document',async t=>{
  const name='ilmo-cunug.wikblb',root=fileURLToPath(new URL('./native-ui/tests/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{size:435,sha256:'85ad430424d88ddebe65b4abe4a0fea3340e12f0beb5f8e102fe7dd091259be2'});
  const member={source,...index,id:name,name};
  const entry=await readEntry([member],exact(collections([member]),{title:'ilmo',context:name}),(d,r)=>d.source.read(r.offset,r.length));
  const page=await readerPage(t);
  for (const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,route=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>route.fulfill({contentType:'text/javascript',body})));
  // Only the native page handle is controlled. ResizeObserver, actual DOM
  // removal, focus, keyboard input, range publication and disposal are real.
  await page.evaluate(async entry=>{
    const {createArticleRoute}=await import('/native-ui/article-route.mjs');
    const view=document.querySelector('main'); view.tabIndex=-1;
    const outside=document.createElement('button');outside.textContent='Toolbar';document.body.prepend(outside);
    const binding={mountArticle(host,json,w,h,row){
      if(JSON.parse(json).title!==entry.title) throw Error('wrong entry');
      const handle={rowCount:3,firstRow:row,endRow:3,actionForClick(){return null;},
        showPage(w,h,row){
          this.firstRow=row;
          this.endRow=Math.min(3,row+(w<380?2:3));
          const old=host.firstElementChild,child=document.createElement('div');
          if(this.endRow===3){
            const button=document.createElement('button');button.textContent='cunug';child.append(button);
          }
          host.replaceChildren(child);
          if(old && window.moveFocusDuringCommit) outside.focus();
        },
        free(){host.replaceChildren();}};
      handle.showPage(w,h,row);
      return handle;
    }};
    await createArticleRoute(async()=>binding).mount({entryView:view,entry,actions:document.createElement('div')});
  },entry);
  await page.evaluate(async()=>{
    await document.fonts.ready;
    await new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)));
  });
  const view=page.locator('main'),sourceLink=view.getByRole('button',{name:'cunug',exact:true});
  const focused=locator=>locator.evaluate(el=>el===document.activeElement);
  await sourceLink.focus();
  assert.ok(await focused(sourceLink));
  await page.setViewportSize({width:340,height:780});
  await view.getByText('Rows 1–2 of 3.',{exact:true}).waitFor();
  assert.equal(await sourceLink.count(),0);
  assert.ok(await focused(view),'the entry survives when the focused action does not');
  await page.keyboard.press('Tab');
  assert.ok(await focused(view.getByRole('button',{name:'Next page'})));
  await page.setViewportSize({width:640,height:780});
  await sourceLink.waitFor();
  await sourceLink.focus();
  await page.evaluate(()=>window.moveFocusDuringCommit=true);
  await page.setViewportSize({width:340,height:780});
  await view.getByText('Rows 1–2 of 3.',{exact:true}).waitFor();
  assert.ok(await focused(page.getByRole('button',{name:'Toolbar'})),'do not reclaim a new focus owner');
});

test('Greek and Serbian pronunciation links follow the selected Reader preference from Settings through lookup',async t=>{
  const page=await readerPage(t),members=[];
  for(const [dir,name,size,sha256] of [
    ['../../android/app/src/test/resources/el-p866/','25d77ab928cd7341e3cc64455f93db51c365aeffb6b6558975b28dfac2010667.wikblb',136161,
      '0eb5dfd7d1f615bf1ff542402d913eb9a463616e999718fae64a24deda3433d9'],
    ['testdata/sr-america/','america-dpra.wikblb',46363,'3f1c03f33455bb6f7258aa061de5533f3b41cd86f948f9b017ee2f9f68e56c68']
  ]){
    const {source,index}=await openPublicationIndex(fileURLToPath(new URL(dir,import.meta.url)),name,{size,sha256});
    members.push({source,...index,id:name,name});
  }
  const views=collections(members),reads=[];
  await page.exposeFunction('readerPort',async({type,args})=>{
    if(type==='state')return {settings:{historyLimit:0}};
    if(type==='list')return members.map(m=>({id:m.id,name:m.name,...m.metadata}));
    if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
    if(type==='saveState')return true;
    assert.equal(type,'read');reads.push(args.title);
    return readEntry(members,args,(m,r)=>m.source.read(r.offset,r.length));
  });
  await page.addInitScript(()=>{window.Worker=class{
    async postMessage({id,type,args}){
      try{this.onmessage({data:{id,value:await window.readerPort({type,args})}});}
      catch(e){this.onmessage({data:{id,error:e.message}});}
    }
  };});
  await page.route('https://reader.test/app',route=>readFile(new URL('./index.html',import.meta.url))
    .then(body=>route.fulfill({contentType:'text/html',body})));
  const errors=[];page.on('pageerror',e=>errors.push(e.message));
  await page.goto('https://reader.test/app');
  const named=(role,name)=>page.getByRole(role,{name,exact:true});
  for(const folded of [false,true]){
    await named('button','Settings').press('Enter');
    await named('switch','Pronunciation').setChecked(folded);
    await named('switch','Other sections').setChecked(!folded);
    for(const [title,label,link,other] of [
      ['λέξη','Προφορά','ˈle.ksi','Εκφράσεις'],['America','Изговор','-ɛɹɪkə','Alternative forms']
    ]){
      await page.setViewportSize({width:title==='λέξη'?390:960,height:780});
      await named('button','Search').press('Enter');
      await named('searchbox','Find a word').fill(title);
      await named('button','Open '+title).press('Enter');
      const article=named('article','Dictionary entry');
      const fold=article.locator('details').filter({has:page.locator(':scope > summary',{hasText:label})});
      const neighbor=article.locator('details').filter({has:page.locator(':scope > summary',{hasText:other})});
      await fold.waitFor(); assert.equal(await fold.evaluate(el=>el.open),!folded,title);
      assert.equal(await neighbor.evaluate(el=>el.open),folded,other);
      const phonetic=fold.getByRole('link',{name:link,exact:true});
      if(folded){
        assert.equal(await phonetic.count(),0);
        await fold.locator(':scope > summary').press('Enter');
      }
      assert.ok(await phonetic.isVisible(),title);
      if(!folded){
        await page.evaluate(()=>document.fonts.ready);
        const ink=await phonetic.screenshot({animations:'disabled'});
        const blank=await phonetic.screenshot({animations:'disabled',style:'article a, article a * {color:transparent!important;text-decoration-color:transparent!important;text-shadow:none!important}'});
        assert.ok(!ink.equals(blank),'the open transcription link must paint, not just occupy space: '+title);
      }
      await phonetic.focus();assert.ok(await phonetic.evaluate(el=>el===document.activeElement));
    }
  }
  assert.deepEqual(reads,['λέξη','America','λέξη','America']);assert.deepEqual(errors,[]);
});

test('layout review checks the painted authored DISPLAYTITLE, not a surviving box or a repeated body glyph',async t=>{
  const original = async (path,pin) => {
    const raw=await readFile(new URL('../../compiler/src/encoder/testdata/'+path,import.meta.url));
    assert.equal(createHash('sha256').update(raw).digest('hex'),pin);
    return JSON.parse(raw).entries[0];
  };
  const sr=await original('sr-ji-affix210/reader.json','edc6a9c827c0e53c3bb27a749dd9571609a1e5ffeba34687704776cf426e09be');
  const ms=await original('ms-kaeru-reader146/reader.ja.json','ede3f721c256c40bf81af35815bf6658601b7403d2711fb028da190905932fdb');
  const root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/sr-empty/',import.meta.url)),name='original-ja.wikblb.xz';
  const {index,source}=await openPublicationIndex(root,name,{size:9988,sha256:'87f98c982729ab8d8b58e563ec2dd1895984119bacb740eca721e4084865a617'});
  const member={...index,source,name,id:name},[hit]=search(collections([member]),'日');
  const decoded=await readEntry([member],hit,(owner,row)=>owner.source.read(row.offset,row.length));
  const spelling=e=>e.display_title.map(s=>[s.kind,s.role,s.text]);
  assert.deepEqual(spelling(decoded),[['text','headword','日']]);
  assert.deepEqual(spelling(decoded),spelling(sr));
  assert.deepEqual(spelling(ms),[['text','headword','替える']]);
  const page=await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([import('/renderer.js'),import('/media.js'),
      import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
  });
  const batch=async (entry,edition)=>{
    const [result]=await page.evaluate(inspectBatch,{edition,entries:[entry]});
    assert.ifError(result.error);assert.ok(result.bodyNodes>0);
    return result.problems.missingHeading;
  };
  for (const [e,edition] of [[decoded,'srwiktionary'],[ms,'mswiktionary']]) {
    assert.equal(await batch(e,edition),undefined);
    const heading=page.getByRole('heading',{name:e.title,level:1,exact:true});
    const word=heading.locator('.headword');
    await page.evaluate(()=>document.fonts.ready);
    const painted=await word.screenshot({animations:'disabled'});
    const noInk=await word.screenshot({animations:'disabled',style:'main h1 .headword{color:transparent!important;text-shadow:none!important}'});
    assert.equal(painted.equals(noInk),false,'the actual styled headword paints pixels');
    const css=await page.addStyleTag({content:'main h1 .headword{opacity:0}'});
    const missing=await batch(e,edition);
    assert.equal(await heading.innerText(),e.title);
    assert.ok((await word.boundingBox()).width>0);
    assert.equal((await word.screenshot({animations:'disabled'})).equals(noInk),true);
    assert.equal(missing,true);
    await css.evaluate(el=>el.remove());
  }
  // A compiled DISPLAYTITLE need not equal its lookup key. The oracle for
  // these controls is the original authored text, never a matching body run.
  const alias={...decoded,title:'different lookup key'};
  assert.equal(await batch(alias,'srwiktionary'),undefined);
  await page.evaluate(()=>{
    const render=Product.renderEntry;
    Product.renderEntry=(...args)=>{
      const article=render(...args);article.querySelector('h1 .headword').textContent='月';return article;
    };
  });
  assert.equal(await batch(alias,'srwiktionary'),true);
  assert.equal(await page.locator('main h1').innerText(),'月');
  assert.ok((await page.locator('main').innerText()).includes('日'),'the unchanged article still mentions the headword');
});

test('offline Reader image links identify their actual destinations separately from disabled media status',async t=>{
  const page=await readerPage(t);
  const session=await page.context().newCDPSession(page);
  try {
    const edition='srwiktionary';
    const bytes=await readFile(new URL('../../android/app/src/androidTest/assets/captured-sr-current212.dprj',import.meta.url));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),'f5824c51a366cbc8fa9cca2b078743b4075b2ef99c5eee25933434195d34c534');
    const serbia=decode(bytes,{title:'Србија',kind:'language',language:'Српски',language_code:'sr'});
    const raw=await readFile(new URL('../../compiler/src/encoder/testdata/sr-ji-mul210/chinese-reader.json',import.meta.url));
    assert.equal(createHash('sha256').update(raw).digest('hex'),'6931dcefa5d048090138106d16855d9348b8b34f2e2022b94fc453267a938090');
    const [sun]=JSON.parse(raw).entries;
    const mount=(entry,edition)=>page.evaluate(async({entry,edition})=>{
      const {renderEntry}=await import('/renderer.js'),{loadInlineImage,inlineImageActionURL}=await import('/media.js');
      const main=document.querySelector('main'),settings={allowImages:false,allowAudio:false};
      main.replaceChildren(renderEntry(entry,()=>{},settings,()=>null,(el,img,occ)=>loadInlineImage(el,img,settings,edition,occ),
        (target,frag)=>inlineImageActionURL(target,edition,frag)));
      for(const fold of main.querySelectorAll('details')) fold.open=true;
      window.pressed=[];
      main.onclick=e=>{e.preventDefault();window.pressed.push(e.target.closest('a')?.href);};
    },{entry,edition});
    for (const [entry,links] of [
      [serbia,[['https://sr.wiktionary.org/wiki/File%3ASerbia%20in%20Europe.svg','File:Serbia in Europe.svg']]],
      [sun,[['https://www.wikidata.org/wiki/Q3594977','https://www.wikidata.org/wiki/Q3594977'],
        ['https://commons.wikimedia.org/wiki/Category:Radical_072','https://commons.wikimedia.org/wiki/Category:Radical_072'],
        ['https://sr.wiktionary.org/wiki/File%3A%E6%97%A5-bw.png','4 потеза: Images are disabled.','4 потеза: Images are disabled.']]]
    ]) {
      await mount(entry,edition);
      const {root}=await session.send('DOM.getDocument');
      for(const [url,expected,imageStatus='Images are disabled.'] of links) {
        const selector='a[href="'+url+'"]:has(img)',anchor=page.locator(selector);
        assert.equal(await anchor.count(),1);
        assert.equal(await anchor.getAttribute('target'),'_blank');
        assert.equal(await anchor.locator('img').getAttribute('data-media-state'),'disabled');
        const status=anchor.locator('[role="img"]');
        assert.equal(await status.getAttribute('aria-label'),imageStatus);
        const {nodeId}=await session.send('DOM.querySelector',{nodeId:root.nodeId,selector});
        const {nodes}=await session.send('Accessibility.getPartialAXTree',{nodeId,fetchRelatives:false});
        assert.deepEqual(nodes.filter(n=>!n.ignored).map(n=>[n.role.value,n.name.value]),[['link',expected]]);
        await anchor.focus();assert.ok(await anchor.evaluate(a=>a===document.activeElement));
        await page.keyboard.press('Enter');
        assert.deepEqual(await page.evaluate(()=>window.pressed.splice(0)),[url]);
      }
    }
    // A locally supplied member need not have an edition to resolve File:
    // against. Retain its stored target without inventing a live destination.
    await mount(serbia,null);
    const selector='[role="link"][data-action-target="File:Serbia in Europe.svg"]';
    const unresolved=page.locator(selector);
    assert.equal(await unresolved.count(),1);
    assert.deepEqual(await unresolved.evaluate(el=>[el.tagName,el.tabIndex,el.closest('a'),el.getAttribute('href')]),
      ['SPAN',-1,null,null]);
    const {root}=await session.send('DOM.getDocument');
    const {nodeId}=await session.send('DOM.querySelector',{nodeId:root.nodeId,selector});
    const {nodes:[link]}=await session.send('Accessibility.getPartialAXTree',{nodeId,fetchRelatives:false});
    assert.equal(link.role.value,'link');
    assert.equal(link.properties.find(p=>p.name==='disabled')?.value.value,true);
    assert.equal(link.name.value,'File:Serbia in Europe.svg');
  } finally {await session.detach();}
});

test('Norwegian noun and verb grids keep their own Grammatikk section and cell spans', async t => {
  const qz = await readFile(new URL('../tests/fixtures/no-bibringe-reader.qz',import.meta.url));
  const bytes = inflateSync(qz.subarray(4));
  assert.equal(bytes.length,qz.readUInt32BE(0));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'6a2fa0ab990831638b1129cadbc068741295688fd147ac68d78b75e438d1d2ba');
  const [entry] = JSON.parse(bytes).entries;
  const raw = await readFile(new URL('../../compiler/tools/testdata/no-bibringe/page.raw.wikitext',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'a7a8b45f820644fac327e4dbdcd3cdb98322a57023c2235012792f9910856a06');
  assert.ok(raw.includes('====Grammatikk====\n{{no-sub-m1e|bibring}}'));
  assert.ok(raw.includes('====Grammatikk====\n{{Verb-topp|reg=blandingsform}}'));
  const page = await readerPage(t);
  await page.evaluate(async () => {
    window.Product = Object.assign({},...await Promise.all([import('/check-edition-text.js'),
      import('/renderer.js'),import('/media.js'),import('/check-edition-link-name.js')]));
  });
  const batch = async () => {
    const [result] = await page.evaluate(inspectBatch,{edition:'nowiktionary',entries:[entry]});
    assert.ifError(result.error);
    return result.problems;
  };
  for (const width of [390,900]) {
    await page.setViewportSize({width,height:780});
    assert.equal((await batch()).tableGridMismatches,undefined);
    const noun = page.locator('#Grammatikk table'), verb = page.locator('#Grammatikk_2 table');
    assert.equal(await noun.count(),1);
    assert.equal(await verb.count(),1);
    for (const [table,span,cell] of [[noun,5,'bibringane'],[verb,8,'bibragte']]) {
      const grid = await table.evaluate(el => {
        const heading = el.rows[0].cells[0], box = heading.getBoundingClientRect();
        const next = Array.from(el.rows[1].cells,c=>c.getBoundingClientRect());
        return [el.rows.length,heading.colSpan,box.width,box.left-next[0].left,box.right-next.at(-1).right];
      });
      assert.equal(grid[0],span===5 ? 6 : 4);
      assert.equal(grid[1],span);
      assert.ok(grid[2]>0 && Math.abs(grid[3])<=1 && Math.abs(grid[4])<=1,JSON.stringify(grid));
      assert.ok(await table.getByRole('cell',{name:cell,exact:true}).isVisible());
    }
  }
  // The original marks the two otherwise similar forms as different authored rows.
  const verb = page.locator('#Grammatikk_2 table');
  for (const [form,norm] of [['bibrakte','(bokmål)'],['bibragte','(riksmål)']]) {
    const row = verb.getByRole('row').filter({has:page.getByRole('cell',{name:norm,exact:true})});
    const action = row.getByRole('link',{name:form,exact:true});
    await action.focus();
    await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.auditActions.at(-1)),[form+'#Norsk']);
  }

  // Damage the real mounted projection, leaving the dictionary and every visible word intact.
  await page.evaluate(() => {
    const render = Product.renderEntry;
    Product.renderEntry = (...args) => {
      const article = render(...args);
      const noun = article.querySelector('#Grammatikk table'), verb = article.querySelector('#Grammatikk_2 table');
      if (window.fault === 'owner') {
        const a = noun.parentNode, b = verb.parentNode; a.append(verb); b.append(noun);
      } else if (window.fault === 'span') noun.rows[1].cells[2].rowSpan=1;
      else if (window.fault === 'target') {
        const a = verb.rows[2].cells[2].querySelector('a'), b = verb.rows[3].cells[2].querySelector('a');
        a.href=b.href; // Replaces only the displayed link's destination, not its visible spelling.
      }
      return article;
    };
  });
  for (const [fault,sections] of [['owner',['Grammatikk','Grammatikk_2']],['span',['Grammatikk']],['target',['Grammatikk_2']]]) {
    await page.evaluate(fault=>{window.fault=fault;},fault);
    const problems = await batch();
    assert.equal(problems.missingTextCandidates,undefined);
    assert.equal(problems.tableGridMismatches,sections.length,fault);
    assert.deepEqual(problems.tableGridExamples.map(e=>e.section),sections);
  }
});

test('Manx numbered meanings retain sequential keyboard and accessibility access to each word', async t => {
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const bytes=await readFile(new URL('../../compiler/tools/testdata/gv-vietnamese-etymology/cases.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'860a28ea82f07a3fa32b0cce47cd638fa7eb61f00965c49fd343e552dd976a9d');
  const {title,raw}=JSON.parse(bytes).find(c=>c.title==='nước');
  const targets=[...raw.matchAll(/\[\[([^\]]+)\]\]/gu)].map(m=>m[1]);
  assert.deepEqual(targets,['ushtey','soo','çheer']);
  const name='vietnamese.wikblb', {source,index}=await openPublicationIndex(root,name,
    {size:3114,sha256:'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'});
  const member={...index,source,name,id:name}, hit=exact(collections([member]),{context:name,title});
  const entry=await readEntry([member],hit,(m,r)=>m.source.read(r.offset,r.length));
  const page=await readerPage(t);
  const session=await page.context().newCDPSession(page);
  await session.send('Accessibility.enable');
  const axLink=async()=> (await session.send('Accessibility.getFullAXTree')).nodes.some(n=>
    !n.ignored && n.role?.value==='link' && n.name?.value==='soo' && n.properties?.some(p=>p.name==='url' && p.value.value.endsWith('#soo')));
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([
      import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
  });
  const all=page.locator('#Ennymockle .definition .body a');
  for (const width of [900,390]) {
    await page.setViewportSize({width,height:780});
    const [seen]=await page.evaluate(inspectBatch,{entries:[entry],edition:'gvwiktionary'});
    assert.ifError(seen.error);
    assert.equal(seen.problems.sectionLinkMismatches,undefined);
    assert.deepEqual(await all.allTextContents(),targets);
    await all.first().focus(); await page.keyboard.press('Tab');
    assert.ok(await all.nth(1).evaluate(a=>document.activeElement===a));
    assert.equal(await axLink(),true);
    await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.auditActions),[['soo']]);
    if (width!==390) continue;
    // Preserve every visible glyph and address. Each fault changes only access
    // to the middle word, not the surrounding definition or its other links.
    for (const fault of ['tabindex','inert','aria-hidden']) {
      await all.first().focus();
      const problems=await page.evaluate(({entry,fault})=>{
        const main=document.querySelector('main'), a=main.querySelector('#Ennymockle a[href="#soo"]');
        const wrap=document.createElement('span');
        a.replaceWith(wrap); wrap.append(a);
        if(fault==='tabindex') a.tabIndex=-1;
        else wrap.setAttribute(fault,fault==='inert'?'':'true');
        return Product.entryTextProblems(entry,main.innerText,1,[],main);
      },{entry,fault});
      assert.deepEqual(await all.allInnerTexts(),targets);
      assert.equal(await axLink(),fault==='tabindex',fault);
      await page.keyboard.press('Tab');
      assert.equal(await page.evaluate(()=>document.activeElement.getAttribute('href')),fault==='aria-hidden'?'#soo':'#%C3%A7heer');
      assert.equal(problems.sectionLinkMismatches,1,fault);
      assert.equal(problems.sectionLinkExamples[0].access,fault);
      assert.equal(problems.sectionLinkExamples[0].expectedTarget,'soo');
      await all.nth(1).evaluate(a=>{a.removeAttribute('tabindex');a.parentElement.replaceWith(a);});
    }
  }
});

test('German Reader citations reopen the right Swedish note with a visible separator before its text', async t=>{
  const dir=fileURLToPath(new URL('testdata/de-tiff/',import.meta.url)), name='p519864.wikblb';
  const {source,index}=await openPublicationIndex(dir,name,{size:8982,
    sha256:'217f02b706024d06687f47cad03824ddfc474ea2a7f65688a4aac6a11fc013ec'});
  const m={...index,id:name,name,source}, title='vit som ett lakan';
  const entry=await readEntry([m],exact(collections([m]),{context:name,title}),(owner,r)=>owner.source.read(r.offset,r.length));
  assert.deepEqual(entry.references.map(r=>[r.number,r.group_number,r.spans[0].text.split(/\s/u)[0]]),
    [[1,1,'Norstedt'],[2,2,'Hans'],[3,3,'Übersetzung']]);
  const page=await readerPage(t);
  for(const width of [900,390]){
    await page.setViewportSize({width,height:780});
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js'), main=document.querySelector('main');
      window.followed=[];
      main.replaceChildren(renderEntry(entry,(...a)=>followed.push(a),{collapseOtherSections:false,allowImages:false,allowAudio:false}));
      await document.fonts.ready;
    },entry);
    const notes=page.locator('.compiled-table-flow .reference'), citations=page.locator('main a[href^="#reference-"]');
    assert.equal(await notes.count(),3);
    assert.deepEqual(await citations.allTextContents(),['[1]','[2]','[1]','[3]']);
    for(const [i,n] of [1,2,1,3].entries()){
      const note=notes.nth(n-1);
      await note.evaluate(p=>{p.closest('details').open=false;});
      const link=citations.nth(i); await link.focus(); await page.keyboard.press('Enter');
      const metrics=await note.evaluate(p=>{
        const first=p.firstElementChild, body=p.lastElementChild;
        const glyph=el=>p.ownerDocument.createTreeWalker(el,NodeFilter.SHOW_TEXT).nextNode();
        const label=glyph(first), word=glyph(body), r=p.ownerDocument.createRange();
        const end=label.data.indexOf(']')+1;
        r.setStart(label,end-1);r.setEnd(label,end);const bracket=r.getBoundingClientRect();
        r.setStart(word,0);r.setEnd(word,1);const initial=r.getBoundingClientRect();
        return {id:p.id,focused:p===document.activeElement,opened:p.closest('details').open,
          text:p.innerText,display:getComputedStyle(p).display,gap:initial.left-bracket.right,sameLine:Math.abs(initial.top-bracket.top)<2};
      });
      assert.deepEqual([metrics.id,metrics.focused,metrics.opened,metrics.display],['reference-'+n,true,true,'block']);
      const first=['Norstedt','Hans','Übersetzung'][n-1];
      assert.ok(metrics.text.startsWith('['+n+'] '+first),metrics.text.slice(0,48));
      assert.ok(metrics.sameLine && metrics.gap>1,JSON.stringify(metrics));
    }
    assert.deepEqual(await page.evaluate(()=>followed),[]);
  }
});

test('the native article paints the current lookup heading while its body is still loading',async t=>{
  const name='vietnamese.wikblb', root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const {index,source}=await openPublicationIndex(root,name,{size:3114,sha256:'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'});
  const member={...index,id:name,name},views=collections([member]);
  const read=title=>readEntry([member],exact(views,{context:name,title}),(_,r)=>source.read(r.offset,r.length));
  const first=await read('chim'), current=await read('nước');
  assert.deepEqual(current.display_title,[]);
  const page=await readerPage(t);
  for (const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,route=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>route.fulfill({contentType:'text/javascript',body})));
  const cdp=await page.context().newCDPSession(page);
  for(const width of [360,900]){
    await page.setViewportSize({width,height:700});await page.reload();
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');
      const input=document.createElement('input');input.setAttribute('aria-label','Retained search');document.body.prepend(input);
      input.value='nước';input.focus();input.setSelectionRange(1,3);
      document.querySelector('main').append(renderEntry(entry,()=>{}));
      await document.fonts.load('16px Reader');await document.fonts.ready;
    },current);
    const heading=page.getByRole('heading',{name:'nước',level:1,exact:true});
    const reference=await heading.screenshot({animations:'disabled'});
    const blank=await heading.screenshot({animations:'disabled',style:'main h1{color:transparent!important;text-shadow:none!important}'});
    assert.ok(!reference.equals(blank),'reference crop must actually contain headword ink');
    await page.evaluate(async({first,current})=>{
      const {createArticleRoute}=await import('/native-ui/article-route.mjs'), view=document.querySelector('main');
      view.replaceChildren();
      // Hold the asynchronous load only: do not install a substitute renderer.
      const rejects=[], route=createArticleRoute(()=>new Promise((_,reject)=>rejects.push(reject)));
      const show=entry=>route.mount({entryView:view,entry,actions:document.createElement('div')});
      const old=show(first);window.pendingCurrent=show(current);
      rejects.shift()(Error('superseded'));await old;
      window.refuseCurrent=()=>rejects.shift()(Error('current bindings unavailable'));
    },{first,current});
    assert.equal(await page.locator('main').getAttribute('data-native-article'),'pending');
    assert.equal(await page.getByRole('status').innerText(),'Opening native article…');
    assert.equal(await heading.evaluate(h=>getComputedStyle(h).clipPath),'none','unpainted native rows must not hide the only visible title');
    assert.ok((await heading.screenshot({animations:'disabled'})).equals(reference),'pending title differs from the stock crop at '+width);
    const {nodes}=await cdp.send('Accessibility.getFullAXTree');
    assert.deepEqual(nodes.filter(n=>!n.ignored && n.role?.value==='heading').map(n=>n.name.value),['nước']);
    await page.evaluate(async()=>{window.refuseCurrent();await window.pendingCurrent;});
    assert.equal(await page.locator('main').getAttribute('data-native-article'),'error');
    assert.ok((await heading.screenshot({animations:'disabled'})).equals(reference));
    assert.deepEqual(await page.getByRole('textbox',{name:'Retained search'}).evaluate(el=>
      [el===document.activeElement,el.value,el.selectionStart,el.selectionEnd]),[true,'nước',1,3]);
    t.diagnostic(width+'px pending and refused headword: '+createHash('sha256').update(reference).digest('hex'));
  }
});

test('Manx German noun forms keep their painted text and separate keyboard destinations after Writer organization',async t=>{
  // Original and expected payloads from the same retained Writer cases. They
  // are article frames, not freshly built members or a complete generation.
  const page=await readerPage(t);
  const mount=entry=>page.evaluate(async e=>{
    const {renderEntry}=await import('/renderer.js');
    window.followed=[];
    document.querySelector('main').replaceChildren(renderEntry(e,(...args)=>followed.push(args)));
    await document.fonts.ready;
  },entry);
  let pages=0,actions=0;
  for(const [file,pin] of [
    ['cases','f85a910c6e4369c2837c1a241a37079284b918e394b021078e4fac3631194f24'],
    ['genitive','fb1218395a644ce3d683b2f3a44dac89853ec04da604b6ae0bb287404792b379'],
    ['linked-genitive','cd4843f24f41632ce4cc5cb0bbbb2975e776d3bc0bbc18ce4a1cb6cd4da8f6d6'],
  ]){
    const raw=await readFile(new URL('../../compiler/tools/testdata/gv-german-plural/'+file+'.json',import.meta.url));
    assert.equal(createHash('sha256').update(raw).digest('hex'),pin);
    for(const c of JSON.parse(raw)){
      const links=line=>Array.from(line.matchAll(/\[\[([^\[\]|]+)\]\]/gu),m=>m[1]);
      const formLinks=links(c.raw.split('\n')[2]),senseLinks=links(c.raw.split('\n')[3]);
      assert.equal(formLinks.at(-1),c.plural);assert.deepEqual(senseLinks,c.targets);
      const head=c.reply.split('===Ennymockle===\n')[1].split('\n')[0].replace(/'''+|''|\[\[|\]\]/gu,'');
      const meta={kind:'language',language:'German',language_code:'de',title:c.title};
      const prior=decode(Buffer.from(c.sealed_hex,'hex'),meta),after=decode(Buffer.from(c.expected_hex,'hex'),meta);
      assert.deepEqual(prior.organization.lexemes,[]);
      const [noun]=after.organization.lexemes;
      assert.deepEqual([noun.language,noun.kind,noun.introduction,noun.definitions.map(d=>d.block)],['German','Noun',[0],[1]]);
      assert.equal(after.sections[noun.section].title,'Ennymockle');
      assert.deepEqual(after.sections,prior.sections); // same authored content, new noun ownership
      const fold=page.locator('details').filter({has:page.getByText('Ennymockle',{exact:true})});
      const introduction=fold.locator('.block.paragraph');
      for (const width of [360,900]){
        await page.setViewportSize({width,height:720});
        await mount(prior);
        assert.equal(await introduction.count(),1,c.title);
        assert.equal(await introduction.innerText(),head);
        const reference=await introduction.screenshot({animations:'disabled'});
        await mount(after);
        assert.equal(await introduction.innerText(),head);
        assert.ok(reference.equals(await introduction.screenshot({animations:'disabled'})),c.title+' '+width+'px');
        assert.deepEqual(await introduction.getByRole('link').allTextContents(),formLinks);
        const all=[...formLinks,...senseLinks];
        assert.deepEqual(await fold.getByRole('link').allTextContents(),all);
        await fold.locator('summary').first().focus();
        for(const target of all){
          await page.keyboard.press('Tab');
          const link=page.locator(':focus');
          assert.equal(await link.getAttribute('href'),'#'+encodeURIComponent(target));
          await page.keyboard.press('Enter');
        }
        assert.deepEqual(await page.evaluate(()=>followed),all.map(s=>[s]));
        actions+=all.length;
      }
      pages++;
    }
  }
  assert.equal(pages,20);
  t.diagnostic(pages+' paired original/expected frames at 360 and 900px; '+actions+' dispatched source link actions');
});

test('Malagasy Czech references navigate to their notes without masking visible citation markup', async t=>{
  const bytes=await readFile(new URL('../../compiler/src/encoder/mg-liska-reader80.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'de0fa05ac8b266ef12e6f57155292e2e59b9457c533a451bd22c4be60c65e8a5');
  const reply=JSON.parse(bytes), [entry]=reply.entries;
  assert.deepEqual([entry.title,entry.language_code,entry.references.length],['liška podšitá','cs',2]);
  const section=entry.sections.find(s=>s.title==='Tsiahy');
  assert.deepEqual(section.blocks[3].spans.map(s=>s.text),['<','/references>']);
  const page=await readerPage(t), cdp=await page.context().newCDPSession(page);
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:780});
    const seen=await page.evaluate(async reply=>{
      const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
      const {expandArticleForInspection,entryTextProblems}=await import('/check-edition-text.js');
      const [entry]=validate(reply).entries, main=document.querySelector('main');
      window.outbound=[];
      main.replaceChildren(renderEntry(entry,(...target)=>window.outbound.push(target)));
      const alternatives=expandArticleForInspection(main);
      await document.fonts.ready;
      return entryTextProblems(entry,main.innerText,main.querySelectorAll('p,td').length,alternatives);
    },reply);
    // These are generated in-article destinations. No navigation outside the
    // entry is needed; a surviving link alone doesn't prove the note is reachable.
    for(const number of [1,2]) {
      const marker=page.locator('main a').filter({hasText:new RegExp('^\\['+number+'\\]$')});
      assert.equal(await marker.count(),1);
      await marker.focus();
      await page.keyboard.press('Enter');
      assert.equal(await page.evaluate(()=>document.activeElement?.id),'reference-'+number);
    }
    assert.deepEqual(await page.evaluate(()=>window.outbound),[]);
    const {nodes}=await cdp.send('Accessibility.getFullAXTree');
    assert.ok(nodes.some(n=>!n.ignored && n.role?.value==='StaticText' && n.name?.value?.includes('/references>')));
    assert.equal(seen.visibleCitationMarkupCandidates,1,'both real citations worked, but a closing tag was printed as text');
    assert.deepEqual(seen.visibleCitationMarkupExamples,['</references>']);
  }
});

test('Greek reused notes and Ukrainian numbered groups keep the Reader marker on its own note', async t=>{
  const files=new URL('../../compiler/src/encoder/testdata/',import.meta.url);
  const receipt=async (file,pin)=>{
    const bytes=await readFile(new URL(file,files));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),pin);
    return bytes.toString('utf8');
  };
  const raw=await receipt('el-remaining-organization/diafanis/raw.wikitext','248b1145415d6cc71105400d8eac512dca30222b74709ecf54ec415d4dc4f70c');
  const url='https://www.computerhope.com/jargon/t/transpar.htm';
  // The later self-closing marker reuses the named source, not just its label.
  assert.ok(raw.includes('<ref name="comp">') && raw.includes(url) && raw.includes('<ref name="comp" />'));
  const greek=JSON.parse(await receipt('el-remaining-organization/diafanis/reader.json','db51c76cfa323165c1c2d9fbbb04ef793803d737a7a67432f0f27572875853b8'));
  const ukrainian=JSON.parse(await receipt('uk-tomato/english-reader123.json','3a250492b52fba2156e80159ad98f016e189ce190027bac76ef73800e3f75065'));
  const page=await readerPage(t);
  const mount=(reply,changed=false)=>page.evaluate(async ({reply,changed})=>{
    const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
    const {entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
    const [entry]=validate(reply).entries,main=document.querySelector('main');
    if(changed){
      // Change only the destination. Label, all prose, note count and even
      // each group's ordinal (one) are unchanged.
      const walk=v=>{
        if(!v||typeof v!=='object')return;
        if(v.role==='reference'&&v.text==='[▲ 1]')v.target='#reference-4';
        for(const child of Object.values(v))walk(child);
      };
      walk(entry.sections);
    }
    window.outbound=[];main.replaceChildren(renderEntry(entry,(...args)=>window.outbound.push(args)));
    const alt=expandArticleForInspection(main);
    return entryTextProblems(entry,main.innerText,main.querySelectorAll('p,td').length,alt).citationMarkerDestinationCandidates ?? 0;
  },{reply,changed});
  for(const width of [360,900]){
    await page.setViewportSize({width,height:780});
    assert.equal(await mount(greek),0);
    const named=page.getByRole('link',{name:'[3]',exact:true});
    assert.equal(await named.count(),2);
    for(let i=0;i<2;++i){
      await named.nth(i).focus();await page.keyboard.press('Enter');
      assert.deepEqual(await page.evaluate(url=>[document.activeElement.id,
        [...document.activeElement.querySelectorAll('a')].some(a=>a.href===url),window.outbound],url),['reference-3',true,[]]);
    }
    assert.equal(await mount(ukrainian),0);
    const marker=page.getByRole('link',{name:'[▲ 1]',exact:true});
    await marker.focus();await page.keyboard.press('Enter');
    assert.equal(await page.evaluate(()=>document.activeElement.id),'reference-3');
    assert.match(await page.locator(':focus').innerText(),/fruit, vegetable/u);
    assert.equal(await mount(ukrainian,true),1);
    await marker.focus();await page.keyboard.press('Enter');
    assert.equal(await page.evaluate(()=>document.activeElement.id),'reference-4');
    assert.doesNotMatch(await page.locator(':focus').innerText(),/fruit, vegetable/u);
    assert.deepEqual(await page.evaluate(()=>window.outbound),[]);
  }
});

test('Serbian missing thumbnail keeps the authored upload label, hit box and caption without a table layout',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/testdata/sr-fuhe-senses/reader.json',import.meta.url));
  const observed=await readFile(new URL('../../compiler/tools/testdata/figure-page-observations/sr-fuhe-served-set/figure-page-observations.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'4379aa83d54f857cdd571419dd38d698296476921b584c91c3779882b43697e6');
  assert.equal(createHash('sha256').update(observed).digest('hex'),'82fa07db16c03215dfd6167b85acff8b476d7c67a732833a7e0403e0701b64b3');
  const [entry]=JSON.parse(raw).entries,{wiki,pages:[source]}=JSON.parse(observed);
  assert.deepEqual([entry.title,source.title,source.page_id,source.revision_id],['符合','符合',31899,147909]);
  const page=await readerPage(t);
  const expect=await page.evaluate(html=>{
    const doc=new DOMParser().parseFromString(html,'text/html'),label=doc.querySelector('figure .mw-broken-media');
    return {label:label.textContent,width:Number(label.dataset.width),link:label.closest('a').getAttribute('href'),
      caption:label.closest('figure').querySelector('figcaption').textContent};
  },JSON.parse(source.response).parse.text);
  await page.evaluate(async entry=>{
    const main=document.querySelector('main');
    main.replaceChildren((await import('/renderer.js')).renderEntry(entry,()=>{}));
    for(const details of main.querySelectorAll('details'))details.open=true;
    await document.fonts.ready;
  },{...entry,source_edition:wiki}); // supplied by the selected library, not inferred from the language
  const link=page.getByRole('link',{name:expect.label,exact:true}),label=link.locator('.compiled-missing-label');
  const frame=page.locator('figure').filter({has:label});
  assert.equal(await frame.locator('figcaption').innerText(),expect.caption);
  assert.equal(await frame.locator('img,table').count(),0);
  assert.equal(await link.evaluate(a=>a.href),new URL(expect.link,'https://sr.wiktionary.org').href);
  // The compiled width matches data-width, not necessarily the serving skin's computed CSS.
  assert.equal(await label.evaluate(el=>parseFloat(getComputedStyle(el).width)),expect.width);
  assert.equal(await frame.evaluate(el=>getComputedStyle(el).cssFloat),'right');
  await link.focus();
  assert.ok(await link.evaluate(a=>{const r=a.querySelector('span.compiled-missing-label').getBoundingClientRect();
    return document.activeElement===a && r.width>0 && r.height>0 &&
      a.contains(document.elementFromPoint(r.right-2,r.top+r.height/2));}));
});

test('a refused Ancient Greek article keeps its identity and a keyboard way back',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/testdata/el-lekani-synonym/reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'b8caa414f8444e0ee84b70aa13fa7fd32fcdda994ca4af9c52c0e42265959e61');
  const [refused]=JSON.parse(raw).entries;
  // The retained typed export has columns, but no wire profile. Do not
  // synthesize a newer header, strip layout, or claim a successful render.
  assert.equal(refused.presentation_version,undefined);
  const origin={title:'Origin',kind:'language',language:'Greek',language_code:'el',display_title:[],references:[],media:[],
    sections:[{title:'Route control',level:2,blocks:[{kind:'paragraph',spans:[{kind:'link',target:refused.title,text:refused.title}]}]}]};
  const page=await readerPage(t),reads=[];
  page.setDefaultTimeout(8000);
  const hit=e=>({title:e.title,language:e.language,kind:'language',dictionary:'control',context:'control'});
  await page.exposeFunction('routeReader',({type,args})=>{
    if(type==='state')return {settings:{historyLimit:0,collapseOtherSections:false}};
    if(type==='list')return [{id:'control',name:'route control',kind:'language',count:2}];
    if(type==='search')return {hits:[hit(args.query==='Origin'?origin:refused)],hasDictionaries:true};
    if(type==='exact'&&args.title===refused.title)return hit(refused);
    assert.equal(type,'read');reads.push(args.title);return args.title==='Origin'?origin:refused;
  });
  await page.addInitScript(()=>{window.Worker=class{
    async postMessage({id,type,args}){
      try{this.onmessage({data:{id,value:await window.routeReader({type,args})}});}
      catch(error){this.onmessage({data:{id,error:error.message}});}
    }
  };});
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  await page.goto('https://reader.test/app');
  const article=page.getByRole('article',{name:'Dictionary entry'}),edit=page.getByRole('searchbox');
  async function rejected(){
    await page.locator('#status.error').waitFor();
    assert.match(await page.locator('#status').textContent(),/Invalid compiled container/);
    const title=article.getByRole('heading',{level:1,name:refused.title,exact:true});
    assert.equal(await title.count(),1);
    assert.deepEqual(await title.evaluate(h=>[h.lang,h.dir,h.matches(':lang(grc)'),h.closest('article').lang]),
      [refused.language_code,'auto',true,'']); // the failed headword is Ancient Greek, not the recovery UI
    assert.equal(await article.locator('.entry-language').textContent(),refused.language);
    assert.equal(await article.locator('details,.block,.compiled-container').count(),0);
    assert.equal(await article.getByRole('button',{name:'Bookmark'}).count(),0);
    assert.equal(await article.evaluate(a=>a===document.activeElement),true);
  }
  await page.getByRole('button',{name:'Open '+refused.title,exact:true}).press('Enter');
  await rejected();
  const find=article.getByRole('button',{name:'Find a word',exact:true});
  await find.evaluate(b=>window.retiredFind=b);await find.press('Enter');
  assert.equal(await edit.evaluate(e=>e===document.activeElement),true);
  await edit.fill('Origin');await page.getByRole('button',{name:'Open Origin',exact:true}).press('Enter');
  const link=article.getByRole('link',{name:refused.title,exact:true});
  await link.press('Enter');await rejected();
  const back=article.getByRole('button',{name:'Back',exact:true});await back.evaluate(b=>window.retiredBack=b);await back.press('Enter');
  await link.waitFor();await page.waitForFunction(()=>document.activeElement?.tagName==='A');
  assert.equal(await link.evaluate(a=>a===document.activeElement),true);
  assert.equal(await page.locator('#status').textContent(),'');
  await page.evaluate(()=>{window.retiredBack.click();window.retiredFind.click();});
  assert.equal(await link.evaluate(a=>a===document.activeElement),true);
  assert.equal(await edit.count(),0);
  assert.deepEqual(reads,[refused.title,'Origin',refused.title,'Origin']);
});

test('visible Writer diagnostics keep a fully measured Reader record under review', async t => {
  const bytes = await readFile(new URL('../../compiler/src/encoder/testdata/sr-ji-affix210/reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'edc6a9c827c0e53c3bb27a749dd9571609a1e5ffeba34687704776cf426e09be');
  const page = await readerPage(t);
  const entry = await page.evaluate(async reply => {
    globalThis.Product = Object.assign({},...await Promise.all([import('/renderer.js'),import('/media.js'),
      import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
    const {validate} = await import('/validate.js');
    return validate(reply).entries[0];
  },JSON.parse(bytes));
  assert.deepEqual([entry.title,entry.language],['日','Јапански']);
  const views=[],categories={};
  for (const width of [1000,640]) {
    await page.setViewportSize({width,height:780});
    const [observed] = await page.evaluate(inspectBatch,{edition:'srwiktionary',entries:[entry]});
    assert.ifError(observed.error);
    assert.ok(observed.bodyNodes > 0);
    assert.ok(observed.problems.visibleCompilerDiagnosticCandidates > 0);
    assert.ok((await page.locator('main').innerText()).includes('[malformed link]'));
    t.diagnostic(width+'px: '+observed.problems.visibleCompilerDiagnosticCandidates+' visible diagnostic candidates');
    views.push(1);
    categories.visibleCompilerDiagnosticCandidates=(categories.visibleCompilerDiagnosticCandidates ?? 0)+1;
  }
  // Isolate the measured category: other findings must not be needed to keep
  // review open. One historical Reader record is not a complete publication.
  const measured={members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views};
  const finish=categories=>editionCoverage({...measured,categories},{nativeScanStatus:'passed'},[['test-member',{}]]);
  assert.equal(finish(categories).fullLayoutAtBothWidths,true);
  assert.equal(finish(categories).readerReviewPending,true);
  assert.equal(finish({visibleCompilerDiagnosticCandidates:0}).readerReviewPending,undefined);
});

test('Saved cannot open a Greek definition under a different retained dictionary',async t=>{
  const members=await greekMembers(), views=collections(members);
  const first=exact(views,{title:'Wiktionary',context:members[0].id});
  const second=exact(views,{title:first.title,context:members[1].id});
  assert.notEqual(first.language,second.language);
  const crossed={...first,context:second.context,clue:'crossed saved selection'};
  const page=await readerPage(t), reads=[],writes=[];
  // Supply a stale saved pair, not a different edition or a rewritten blob.
  // Real search/read/index/decoder on the other side of the page's message port.
  await page.exposeFunction('savedRoute',async ({type,args})=>{
    if(type==='state')return {saved:[crossed,second],settings:{collapseOtherSections:false}};
    if(type==='list')return members.map(m=>({id:m.id,name:m.name,count:m.rows.length,...m.metadata}));
    if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
    if(type==='read')return readEntry(members,args,(d,r)=>{reads.push(d.id);return d.source.read(r.offset,r.length);});
    assert.equal(type,'saveState');writes.push(args);return true;
  });
  await page.addInitScript(()=>{window.Worker=class{
    async postMessage({id,type,args}){try{this.onmessage({data:{id,value:await window.savedRoute({type,args})}});}
      catch(e){this.onmessage({data:{id,error:e.message}});}}
  };});
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  await page.goto('https://reader.test/app');
  await page.getByRole('searchbox').waitFor();
  await page.getByRole('button',{name:'Saved',exact:true}).press('Enter');
  const choices=page.getByRole('button',{name:'Open Wiktionary',exact:true});
  assert.equal(await choices.count(),2);
  await choices.first().press('Enter');
  await page.waitForFunction(()=>document.querySelector('#status.error') || document.querySelector('#entry h1'));
  assert.match(await page.locator('#status').innerText(),/different dictionary/);
  assert.equal(await choices.first().evaluate(b=>b===document.activeElement),true);
  assert.deepEqual(reads,[]);assert.deepEqual(writes,[]);
  await choices.last().press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  await article.getByRole('heading',{name:second.title,level:1,exact:true}).waitFor();
  const language=article.locator('.entry-language');
  assert.ok(await language.isVisible());
  assert.equal(await language.textContent(),second.language);
  assert.ok(await article.getByRole('link',{name:'Βικιλεξικό',exact:true}).isVisible());
  assert.equal(await page.locator('#status.error').count(),0);
  assert.deepEqual(reads,[second.dictionary]);
  assert.deepEqual(writes.at(-1).history.map(h=>[h.dictionary,h.context]),[[second.dictionary,second.context]]);
});

test('Slovak case labels stay with their Czech inflections at both Reader widths', async t => {
  const bytes=await readFile(new URL('../../compiler/src/encoder/sk-houslista-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'546cd0bff7fe9b303664c5492bc025c09061af7b32e2b571241245a2c8a32b70');
  const page=await readerPage(t);
  const entry=await page.evaluate(async reply=>{
    window.Product=Object.assign({},...await Promise.all([import('/renderer.js'),import('/media.js'),
      import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
    const {validate}=await import('/validate.js');
    return validate(reply).entries[0];
  },JSON.parse(bytes));
  assert.deepEqual([entry.title,entry.language],['houslista','čeština']);
  const grid=page.locator('#Skloňovanie table');
  let swappedViews=0;
  for (const width of [1000,640]) {
    await page.setViewportSize({width,height:780});
    const [seen]=await page.evaluate(inspectBatch,{edition:'skwiktionary',entries:[entry]});
    assert.ifError(seen.error);
    assert.equal(seen.problems.tableGridMismatches,undefined);
    for (const [label,forms] of [['Genitív',['houslisty','houslistů']],['Datív',['houslistovi','houslistům']]]) {
      const row=grid.getByRole('row').filter({has:page.getByText(label,{exact:true})});
      assert.ok(await row.isVisible());
      assert.deepEqual(await row.locator('a').allInnerTexts(),forms);
    }
    const damaged=await page.evaluate(entry=>{
      const main=document.querySelector('main'),table=document.querySelector('#Skloňovanie table');
      const a=table.rows[2].cells[0], b=table.rows[3].cells[0];
      [a.textContent,b.textContent]=[b.textContent,a.textContent];
      return Product.entryTextProblems(entry,main.innerText,main.querySelectorAll('td,th').length,[],main);
    },entry);
    assert.equal(damaged.missingTextCandidates,undefined);
    assert.deepEqual(damaged.tableGridExamples,[{section:'Skloňovanie',row:3,cell:1,reason:'cell-text'}]);
    assert.equal(damaged.tableGridMismatches,1);
    swappedViews++;
  }
  for (const [mismatches,review] of [[0,undefined],[swappedViews,true]]) {
    const stat={members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,
      views:[1,1],categories:{tableGridMismatches:mismatches}};
    const result=editionCoverage(stat,{nativeScanStatus:'passed'},[['control',{}]]);
    assert.equal(result.fullLayoutAtBothWidths,true);
    assert.equal(result.readerReviewPending,review);
  }
});

test('a history write failure cannot hide why the open dictionary entry was refused',async t=>{
  const cases=[];
  for(const [path,pin,reason] of [
    ['../../compiler/src/encoder/testdata/sr-fuhe-senses/reader.json','4379aa83d54f857cdd571419dd38d698296476921b584c91c3779882b43697e6','Invalid compiled rich content'],
    ['../tests/fixtures/zh-408-noun-radius-reader.json','ea58bf806097d1fa8b6774cfcf3b5e6d8021ecac6ef2a3250adc5f3a3b6fafe7','Invalid compiled inline box group'],
  ]){
    const bytes=await readFile(new URL(path,import.meta.url));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),pin);
    const [entry]=JSON.parse(bytes).entries;
    cases.push({entry,reason,hit:{title:entry.title,language:entry.language,kind:entry.kind,dictionary:pin,context:pin}});
  }
  const page=await readerPage(t),reads=[],writes=[];
  const failure='History was not saved: storage unavailable';
  // Only the storage port is controlled. Keep both retained Reader payloads
  // unchanged; let the real app and renderer decide whether they are usable.
  await page.exposeFunction('retainedReader',({type,args})=>{
    if(type==='state')return {settings:{historyLimit:10}};
    if(type==='list')return cases.map(({hit})=>({id:hit.dictionary,kind:'language',name:hit.language,count:1}));
    if(type==='search')return {hits:cases.map(c=>c.hit),hasDictionaries:true};
    if(type==='read'){
      reads.push(args.dictionary);
      return cases.find(c=>c.hit.dictionary===args.dictionary).entry;
    }
    assert.equal(type,'saveState');writes.push(args.history[0].dictionary);throw Error(failure);
  });
  await page.addInitScript(()=>{window.Worker=class{
    async postMessage({id,type,args}){
      try{this.onmessage({data:{id,value:await window.retainedReader({type,args})}});}
      catch(error){this.onmessage({data:{id,error:error.message}});}
    }
  };});
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  await page.goto('https://reader.test/app');
  const article=page.getByRole('article',{name:'Dictionary entry'}),edit=page.getByRole('searchbox');
  const session=await page.context().newCDPSession(page);
  for(const {entry,hit,reason} of cases){
    await page.getByRole('button',{name:'Open '+hit.title,exact:true}).press('Enter');
    await article.getByRole('heading',{level:1,name:entry.title,exact:true}).waitFor();
    assert.equal(await article.locator('.entry-language').textContent(),entry.language);
    assert.equal(await page.locator('#status.error').innerText(),failure);
    assert.ok((await article.innerText()).includes(reason),'missing persistent render refusal: '+reason);
    assert.equal(await article.locator('[aria-live],[role="alert"],[role="status"],.block,table').count(),0);
    const leave=article.getByRole('button',{name:'Find a word',exact:true});
    const {nodes}=await session.send('Accessibility.getFullAXTree');
    const exposed=nodes.filter(n=>!n.ignored);
    assert.ok(exposed.some(n=>n.role.value==='StaticText'&&n.name.value.includes(reason)));
    assert.ok(exposed.some(n=>n.role.value==='StaticText'&&n.name.value===failure));
    assert.ok(await article.evaluate(a=>a===document.activeElement));
    await page.keyboard.press('Tab');assert.ok(await leave.evaluate(b=>b===document.activeElement));
    await page.keyboard.press('Enter');await edit.waitFor();
    assert.ok(await edit.evaluate(e=>document.activeElement===e));
    assert.equal(await article.getByText(reason,{exact:false}).count(),0);
  }
  assert.deepEqual(reads,cases.map(c=>c.hit.dictionary));
  assert.deepEqual(writes,reads); // One attempted save per open; no retry on recovery.
});

test('Back restores the activated Limburgish dictionary link even if focus moved during lookup',{timeout:20000},async t=>{
  const entries=new Map();
  for(const [title,pin] of [['ik','792ea793799f03803d437fde8e18728267336455f50a5e55e986d1bde319ade6'],
                            ['ich','511fece8aa4b011eb67dfcf59dd4d1a9035da2f9569ab9d92d9e404706a6d7df']]){
    const bytes=await readFile(new URL('../../compiler/src/encoder/li-'+title+'-reader.json',import.meta.url));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),pin);
    const [entry]=JSON.parse(bytes).entries;
    assert.equal(entry.title,title);entries.set(title,entry);
  }
  const hit=title=>({title,language:entries.get(title).language,kind:'language',dictionary:'li',context:'li'});
  const page=await readerPage(t),reads=[],exact=[];
  let release,signal;
  const started=new Promise(resolve=>signal=resolve);
  await page.exposeFunction('liReader',async({type,args})=>{
    if(type==='state')return {settings:{historyLimit:0,collapseOtherSections:false}};
    if(type==='list')return [{id:'li',kind:'language',name:'Limburgish',count:2}];
    if(type==='search')return {hits:[hit('ik')],hasDictionaries:true};
    if(type==='exact'){
      exact.push(args.title);
      return new Promise(resolve=>{release=()=>resolve(hit(args.title));signal();});
    }
    assert.equal(type,'read');reads.push(args.title);return entries.get(args.title);
  });
  await page.addInitScript(()=>{window.Worker=class{
    async postMessage({id,type,args}){
      try{this.onmessage({data:{id,value:await window.liReader({type,args})}});}
      catch(error){this.onmessage({data:{id,error:error.message}});}
    }
  };});
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  await page.goto('https://reader.test/app');
  await page.getByRole('button',{name:'Open ik',exact:true}).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  const origin=article.getByRole('link',{name:'ich',exact:true});
  await origin.press('Enter');await started;
  // The user is free to move while the original lookup remains pending.
  try{
    await page.keyboard.press('Shift+Tab');
    assert.equal(await page.evaluate(()=>document.activeElement.textContent),'mij');
    assert.deepEqual(reads,['ik']);
  }finally{release();}
  await article.getByRole('heading',{name:'ich',level:1,exact:true}).waitFor();
  await article.getByRole('button',{name:'Back',exact:true}).press('Enter');
  await article.getByRole('heading',{name:'ik',level:1,exact:true}).waitFor();
  // Back restores on the next frame; wait for restoration, not a timer.
  await page.waitForFunction(()=>document.activeElement.tagName==='A');
  assert.ok(await origin.evaluate(a=>a===document.activeElement),'focus did not return to the activated ich link');
  assert.deepEqual(exact,['ich']);assert.deepEqual(reads,['ik','ich','ik']);
});

test('edition review binds the eleven lunsj quotations to their two source senses',async t=>{
  const dir=new URL('../../compiler/src/encoder/testdata/mg-affix-form-organization/',import.meta.url);
  const [raw,wire]=await Promise.all(['lunsj.raw.wikitext','lunsj-nb.json'].map(p=>readFile(new URL(p,dir))));
  const digest=b=>createHash('sha256').update(b).digest('hex');
  assert.equal(digest(raw),'4f45e9a84934b589d9d29bcaa966f2901078df7606f9ff6d0bd8fe90e02e88f4');
  assert.equal(digest(wire),'79272c904168e80f07d9e4b4e7f6937bde65d0d4b18517da7c968849ebf367ee');
  const original=[];
  for(const line of raw.toString().split('{{-ana-|nb}}')[1].split('\n')){
    if(line.startsWith('{{-'))break; // next source section
    if(line.startsWith('# '))original.push([]);
    else if(line.startsWith('#* '))original.at(-1).push(line.slice(3).replace(/'{2,5}/gu,''));
  }
  assert.deepEqual(original.map(quotes=>quotes.length),[9,2]);
  const reply=JSON.parse(wire),entry=reply.entries[0],[noun]=entry.organization.lexemes,section=entry.sections[noun.section];
  assert.deepEqual(noun.definitions.map(s=>s.quotations.map(i=>section.blocks[i].spans.map(x=>x.text+(x.trail||'')).join(''))),original);
  const page=await readerPage(t);
  for(const width of [390,960]){
    await page.setViewportSize({width,height:780});
    const result=await page.evaluate(async({reply,id})=>{
      const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
      const {expandArticleForInspection,entryTextProblems}=await import('/check-edition-text.js');
      const entry=validate(reply).entries[0],main=document.querySelector('main');
      main.replaceChildren(renderEntry(entry,()=>{}));
      const extra=expandArticleForInspection(main);
      const check=()=>entryTextProblems(entry,main.innerText,main.querySelectorAll('.block').length,extra,main);
      const items=[...document.getElementById(id).querySelectorAll(':scope > ol.compiled-sense-list > li')];
      const rows=items.map(item=>[...item.querySelectorAll(':scope > .compiled-list > li > .quotation > .body')]);
      const seen=rows.map(group=>group.map(b=>b.innerText)),original=check();
      // Exchange two different examples without changing either definition,
      // either list length, the global text inventory, or the compiled record.
      const a=rows[0][0],b=rows[1][0],marker=document.createComment('');
      a.replaceWith(marker);b.replaceWith(a);marker.replaceWith(b);
      return {seen,good:original.senseDetailMismatches,bad:check()};
    },{reply,id:section.anchor});
    assert.deepEqual(result.seen,original);
    assert.equal(result.good,undefined);
    assert.equal(result.bad.missingTextCandidates,undefined);
    assert.equal(result.bad.senseDetailMismatches,2);
    assert.deepEqual(result.bad.senseDetailExamples.map(e=>[e.section,e.sense,e.kind,e.ordinal]),
      [[section.anchor,1,'quotation',1],[section.anchor,2,'quotation',1]]);
    const row=editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,
      views:[1,1],categories:{senseDetailMismatches:2}},{nativeScanStatus:'passed'},[['control',{}]]);
    assert.equal(row.fullLayoutAtBothWidths,true);assert.equal(row.readerReviewPending,true);
  }
});

test('a painted Thai example moved to the next meaning is not evidence for the computing sense',async t=>{
  const bytes=await readFile(new URL('../../compiler/src/encoder/testdata/th-image-pos/reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'a0159bf47e6af6d973323db1eecefca4595383ffa78eadd99d8056dcefda0afa');
  const reply=JSON.parse(bytes),entry=reply.entries[0];
  const lexeme=entry.organization.lexemes.find(l=>entry.sections[l.section].anchor==='คำนาม');
  const sense=lexeme.definitions[3],section=entry.sections[lexeme.section];
  const sentence='Most game console emulators do not come with any ROM images for copyright reasons.';
  assert.ok(section.blocks[sense.block].spans.some(s=>s.text.includes('การคอมพิวเตอร์')));
  assert.deepEqual(sense.examples.map(i=>section.blocks[i].spans.map(s=>s.text).join('')),[sentence]);
  const page=await readerPage(t);
  const result=await page.evaluate(async({reply,id})=>{
    const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
    const {expandArticleForInspection,entryTextProblems}=await import('/check-edition-text.js');
    const main=document.querySelector('main'),entry=validate(reply).entries[0];
    main.replaceChildren(renderEntry(entry,()=>{}));
    const extra=expandArticleForInspection(main);
    const check=()=>entryTextProblems(entry,main.innerText,main.querySelectorAll('.block').length,extra,main);
    const items=document.getElementById(id).querySelectorAll(':scope > ol.compiled-sense-list > li');
    const details=items[3].querySelector(':scope > dl'),body=details.querySelector('.example > .body');
    const good=check();
    const before=body.innerText;items[4].append(details);
    const moved=check();items[3].append(details);
    const bold=[...body.querySelectorAll('*')].find(n=>n.textContent==='images');
    bold.style.opacity=0;
    return {before,good:good.senseDetailMismatches,moved:moved.senseDetailExamples,hidden:check().senseDetailExamples};
  },{reply,id:section.anchor});
  assert.equal(result.before,sentence);assert.equal(result.good,undefined);
  for(const [defect,visible] of [[result.moved,null],[result.hidden,sentence.replace('images ','')]]){
    assert.deepEqual(defect,[{section:section.anchor,sense:4,kind:'example',ordinal:1,expected:sentence,visible}]);
  }
});

test('the two Persian quotations in Malagasy paint the emphasis of their own source line', async t => {
  const base = new URL('../../compiler/src/encoder/testdata/mg-karbord-etymology210/', import.meta.url);
  const [raw, exported] = await Promise.all(['page.raw.wikitext','reader.json'].map(n => readFile(new URL(n,base))));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'a9fb9b05188db8235f0d1b9060bcac3d19e70239b460364be992a926c5e324e3');
  assert.equal(createHash('sha256').update(exported).digest('hex'),'0f408c810ad6f1a1fbb1be9dfeff674eead240d2d7d4d65fc461fc11fdfc22da');
  const prefix='کاربردها', tail='ی هوش مصنوعی', quote=prefix+tail;
  assert.deepEqual(raw.toString().split('\n').filter(line=>line.startsWith('#*')),[
    "#* ''"+quote+"''", "#* '''''"+prefix+"'''"+tail+"''"
  ]);
  const [entry]=JSON.parse(exported).entries;
  const ids=['Anarana_iombonana','Anarana_iombonana_2'];
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    const main=document.querySelector('main');
    const {renderEntry}=await import('/renderer.js');
    const {expandArticleForInspection}=await import('/check-edition-text.js');
    main.append(renderEntry(entry,()=>{}));
    expandArticleForInspection(main);
    await document.fonts.ready;
  },entry);
  for(const width of [390,960]) {
    await page.setViewportSize({width,height:780});
    for(const [i,id] of ids.entries()) {
      const body=page.locator('#'+id+' .compiled-sense-list .quotation > .body');
      assert.equal(await body.count(),1);
      assert.equal(await body.textContent(),quote);
      await body.scrollIntoViewIfNeeded();
      const clip=await body.boundingBox();
      assert.ok(clip && clip.width>0 && clip.height>0);
      const crop=()=>page.screenshot({clip,animations:'disabled'});
      const actual=await crop();
      // Same reading surface, line width and font. Construct the oracle from
      // the two literal source lines, not from the emitted inline elements.
      const original=await body.evaluateHandle(el=>Array.from(el.childNodes));
      for(const bold of [!!i,!i]) {
        await body.evaluate((el,{prefix,tail,bold})=>{
          const em=document.createElement('em');
          if(bold) {
            const strong=document.createElement('strong');
            strong.textContent=prefix; em.append(strong,tail);
          } else em.textContent=prefix+tail;
          el.replaceChildren(em);
        },{prefix,tail,bold});
        assert.equal(actual.equals(await crop()),bold===!!i,'painted bold range at '+id+' / '+width+'px');
      }
      await body.evaluate((el,children)=>el.replaceChildren(...children),original);
      await original.dispose();
    }
  }
});

test('Manx translation columns retain every dated source line and lookup destination',async t=>{
  const {checkManxTranslations}=await import('./manx-translations.browser-case.mjs');
  await checkManxTranslations(await readerPage(t));
});

test('an edition scan flags an intact translation sent to the next language in its column',async t=>{
  const wire=await readFile(new URL('../../renderer/src/frontend/testdata/gv-quotation-list/Corinthianee.dpr',import.meta.url));
  const entry=decode(wire,{kind:'language',title:'Corinthianee',language:'Gaelg',language_code:'gv'});
  const page=await readerPage(t);
  const result=await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    const {entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
    const main=document.querySelector('main');main.append(renderEntry(entry,()=>{}));
    const alternate=expandArticleForInspection(main);
    const check=()=>entryTextProblems(entry,main.innerText,main.querySelectorAll('.block').length,alternate,main);
    const cell=main.querySelector('#Çhyndaaghyn td');
    const [a,b]=cell.querySelectorAll('a'); const before=check();
    const original=a.getAttribute('href');a.setAttribute('href',b.getAttribute('href'));b.setAttribute('href',original);
    const crossed=check();
    // Keep both actual links and all their glyphs in order. A column-wide
    // array of hrefs cannot notice both translations now belong to row two.
    b.setAttribute('href',a.getAttribute('href')); a.setAttribute('href',original); b.before(a);
    return {before:before.tableGridMismatches,crossed:crossed.tableGridExamples,shifted:check().tableGridExamples};
  },entry);
  assert.equal(result.before,undefined);
  for(const mismatch of [result.crossed,result.shifted])
    assert.deepEqual(mismatch,[{section:'Çhyndaaghyn',row:1,cell:1,reason:'bullet-line-links',line:1}]);
  const coverage=editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,
    views:[1,1],categories:{tableGridMismatches:1}},{nativeScanStatus:'passed'},[['record',{}]]);
  assert.equal(coverage.fullLayoutAtBothWidths,true);
  assert.equal(coverage.readerReviewPending,true);
});

test('French and Vietnamese Reader captures fold pronunciation independently of references and further reading', async t => {
  const page=await readerPage(t);
  for(const [wire,source,hash,title,code,label,id,other,link,target,occurrences] of [
    ['../../compiler/src/encoder/testdata/fr-reader13-organization/desaparecido-pt.json',
      '../../compiler/src/encoder/testdata/fr-reader13-organization/desaparecido.expanded.wikitext',
      '3ba81fc650e4f5dbc891a295bec05143ed6712cf3e7f8fdcc86cdd531ebe73de','desaparecido','pt',
      'Prononciation','Prononciation_2','Références_3','\\dɨ.zə.pə.ɾɨ.sˈi.dʊ\\','Annexe:Prononciation/portugais',1],
    ['../tests/fixtures/vi-barracuda-es-installed-decoder.json','../../compiler/tools/testdata/vi-context347/01/expanded.wikitext',
      'bb443bf2c091ca3f40e1eace775f565ce4d476d4a26199a97f00d9f21a581608','barracuda','es',
      'Cách phát âm','Cách_phát_âm_6','Đọc_thêm_4','-uda','Vần:Tiếng Tây Ban Nha/uda',1]
  ]){
    const [bytes,expanded]=await Promise.all([wire,source].map(path=>readFile(new URL(path,import.meta.url))));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),hash);
    const reply=JSON.parse(bytes);
    assert.deepEqual([reply.operation,reply.query,reply.match_mode,reply.entries.length,reply.entries[0].language_code],
      ['lookup',title,'exact-utf8',1,code]);
    const original=expanded.toString().split('\n');
    assert.ok(original.some(l=>l.startsWith('===')&&l.includes(label)&&l.endsWith('===')));
    assert.ok(original.some(l=>l.startsWith('*')&&l.includes('[['+target+'|')&&l.includes('>'+link+'<')));
    for(const [width,collapsed] of [[390,true],[960,false]]){
      await page.setViewportSize({width,height:780});
      await page.evaluate(async ({reply,collapsed})=>{
        const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
        window.followed=[];
        document.querySelector('main').replaceChildren(renderEntry(validate(reply).entries[0],(...args)=>window.followed.push(args),
          {collapsePronunciation:collapsed,collapseOtherSections:!collapsed,allowAudio:false,allowImages:false}));
      },{reply,collapsed});
      const section=page.locator('details[id="'+id+'"]'),neighbor=page.locator('details[id="'+other+'"]');
      const summary=section.locator(':scope > summary'),read=section.getByRole('link',{name:link,exact:true});
      assert.equal(await summary.innerText(),label);
      assert.equal(await section.evaluate(e=>e.open),!collapsed,title+' pronunciation');
      assert.equal(await neighbor.evaluate(e=>e.open),collapsed,title+' other section');
      if(collapsed){
        assert.equal(await read.count(),0);
        await summary.press('Enter');
        assert.ok(await summary.evaluate(e=>document.activeElement===e));
      }
      assert.equal(await read.count(),occurrences);
      await read.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.followed),[[target]]);
      assert.equal(await neighbor.evaluate(e=>e.open),collapsed);
    }
  }
});

test('an unevaluated Hungarian E number cannot qualify an otherwise reviewed edition layout',async t=>{
  const name='article-exterior.wikblb.xz';
  const {source,index}=await openPublicationIndex(fileURLToPath(new URL('../../android/app/src/androidTest/assets/hu-klavulansav/',import.meta.url)),
    name,{size:6664,sha256:'9430388199d6cc1c9ea8a48fba5123aaf5021fc1a3c4482416357b6aa87ac67c'});
  const m={...index,id:name,name,source};
  const entry=await readEntry([m],exact(collections([m]),{title:'klavulánsav',context:name}),(owner,row)=>owner.source.read(row.offset,row.length));
  const page=await readerPage(t);
  // Isolate this cell's disposition: the absence of a Scribunto error in it
  // cannot turn its literal parser call into a usable identifier.
  const counts=[];
  for(const width of [1000,640]){
    await page.setViewportSize({width,height:720});
    const observed=await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js'),{entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
      const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,()=>{},{allowImages:false,allowAudio:false}));
      expandArticleForInspection(main);
      const link=Array.from(main.querySelectorAll('th a')).find(a=>a.textContent==='E number');
      const cell=link.closest('tr').cells[1],text=cell.innerText;
      return {text,visible:cell.getBoundingClientRect().height>0,issues:entryTextProblems({sections:[]},text,1)};
    },entry);
    assert.deepEqual([observed.visible,observed.text],[true,'{{#property:P628}}']);
    assert.equal(observed.issues.decodedScriptErrorFields,undefined);
    counts.push(observed.issues.visiblePropertyInvocationCandidates);
  }
  assert.deepEqual(counts,[1,1]);
  const stat={selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[1,1]};
  const measured=editionCoverage({...stat,categories:{visiblePropertyInvocationCandidates:counts.length}},{},[[name]]);
  assert.equal(measured.fullLayoutAtBothWidths,true);
  assert.equal(measured.readerReviewPending,true);
  assert.equal(editionCoverage({...stat,categories:{}},{},[[name]]).readerReviewPending,undefined);
});

async function oneRecordBack(t,source,member,title,settings={historyLimit:0,collapseOtherSections:false}){
  assert.deepEqual(member.rows.map(r=>r.title),[title]);
  return compiledMemberVisit(t,source,member,title,settings,true);
}

async function compiledMemberVisit(t,source,member,title,settings,revisit=false){
  const views=collections([member]),load=(_,r)=>source.read(r.offset,r.length),reads=[],lookups=[];
  const page=await readerPage(t);
  await page.exposeFunction('tableReader',async({type,args})=>{
    if(type==='state')return {settings};
    if(type==='list')return [{id:member.id,name:member.name,kind:member.metadata.kind,count:member.rows.length}];
    if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
    if(type==='exact'){lookups.push([args.title,args.fragment]);return readingLink(views,args,h=>readEntry([member],h,load));}
    assert.equal(type,'read');reads.push(args.raw_key);return readEntry([member],args,load);
  });
  await page.addInitScript(()=>{window.Worker=class{
    async postMessage({id,type,args}){
      try{this.onmessage({data:{id,value:await window.tableReader({type,args})}});}
      catch(error){this.onmessage({data:{id,error:error.message}});}
    }
  };});
  // There is one genuine record in the member. Admit a second visit to that
  // same key to exercise the real trail/Back, not a fabricated inflection entry.
  if(revisit)await page.route('https://reader.test/app.js',async route=>route.fulfill({contentType:'text/javascript',
    body:(await readFile(new URL('./app.js',import.meta.url),'utf8'))+'\nwindow.revisitWord=()=>open(currentHit,undefined,{fromLink:true});'}));
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  await page.goto('https://reader.test/app');
  await page.getByRole('button',{name:'Open '+title,exact:true}).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'}),ax=await page.context().newCDPSession(page);
  async function restore(toggle,link){
    const initial=reads.length;
    await toggle.press('Enter');await link.focus();
    const label=await link.innerText();
    assert.ok(await link.evaluate(a=>a===document.activeElement));
    await page.evaluate(()=>window.revisitWord());
    assert.equal(await link.count(),0,'new visit uses the actual initially collapsed policy');
    // Wait for the Back action's own RAF, not the still-identical page title.
    await article.getByRole('button',{name:'Back',exact:true}).press('Enter');
    await article.getByRole('button',{name:'Back',exact:true}).waitFor({state:'detached'});
    await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))));
    assert.equal(reads.length,initial+2);
    const {nodes}=await ax.send('Accessibility.getFullAXTree');
    assert.deepEqual(nodes.filter(n=>!n.ignored&&n.role?.value==='link'&&
      n.properties?.some(p=>p.name==='focused'&&p.value.value===true)).map(n=>n.name.value),[label]);
  }
  return {page,article,restore,reads,lookups};
}

test('Reader Back makes the activated Marathi inflection row visible before restoring keyboard focus',async t=>{
  const {openSource}=await import('./xz.js'),{buildIndex}=await import('./blob.js');
  const bytes=await readFile(new URL('../../android/app/src/androidTest/assets/tl-society/disclosure.wikblb.xz',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918');
  const source=await openSource(new Blob([bytes])),member={...await buildIndex(source),name:'disclosure.wikblb.xz',id:'tl-society'};
  const {page,article,restore,reads,lookups}=await oneRecordBack(t,source,member,'समाज');
  const buttons=article.locator('.table-disclosure-header button');
  for(const [i,row,width,label] of [[0,5,390,'समाजा'],[1,3,960,'समाजाचा']]){
    await page.setViewportSize({width,height:780});
    const table=buttons.nth(i).locator('xpath=ancestor::table[1]'),link=table.locator(':scope > tbody > tr').nth(row).getByRole('link',{name:label,exact:true});
    await restore(buttons.nth(i),link);
    assert.equal(await buttons.nth(i).getAttribute('aria-expanded'),'true');
    assert.equal(await buttons.nth(1-i).getAttribute('aria-expanded'),'false');
    assert.ok(await link.evaluate(a=>a===document.activeElement&&a.getBoundingClientRect().width>0));
    await page.keyboard.press('Enter');
    await page.getByText('Word is not installed in this dictionary.',{exact:true}).waitFor();
    assert.deepEqual(lookups.at(-1),[label,'Marati']);
    await buttons.nth(i).press('Enter'); // restore this independent table for the next case
  }
  assert.ok(reads.every(key=>key==='समाज'));assert.equal(lookups.length,2);
});

test('Reader Back reveals the specific collapsed Italian translation before focusing its link',async t=>{
  const fixture=new URL('../tests/fixtures/it-cediglia-disclosure/',import.meta.url);
  const {files}=JSON.parse(await readFile(new URL('manifest.json',fixture)));
  const [name]=Object.keys(files).filter(k=>k.endsWith('.wikblb'));
  const {source,index}=await openPublicationIndex(fileURLToPath(fixture),name,{size:files[name].bytes,sha256:files[name].sha256});
  const {page,article,restore,reads,lookups}=await oneRecordBack(t,source,{...index,id:name,name},'cediglia');
  const toggle=article.locator('button.compiled-container-disclosure'),link=article.getByRole('link',{name:'cedilo',exact:true});
  await restore(toggle,link);
  assert.equal(await toggle.getAttribute('aria-expanded'),'true');
  assert.ok(await link.evaluate(a=>a===document.activeElement&&a.getBoundingClientRect().width>0));
  await page.keyboard.press('Enter');
  await page.getByText('Word is not installed in this dictionary.',{exact:true}).waitFor();
  assert.deepEqual(lookups,[['cedilo',undefined]]);assert.deepEqual(reads,['cediglia','cediglia','cediglia']);
});

test('Reader Back keeps a Betawi caption open when focus was outside the table',async t=>{
  const base=new URL('../tests/fixtures/',import.meta.url);
  const contract=JSON.parse(await readFile(new URL('bew-pisany-contract01.json',base))),name=contract.member_relative;
  const {source,index}=await openPublicationIndex(fileURLToPath(new URL('bew-pisany/',base)),name,
    {size:contract.member.bytes,sha256:contract.member.sha256});
  const {page,article,reads,lookups}=await oneRecordBack(t,source,{...index,id:name,name},'pisany');
  const table=article.locator('table').filter({hasText:contract.expected.caption_text}),toggle=table.locator('caption button');
  const outside=article.getByRole('link',{name:'pisać',exact:true}),back=article.getByRole('button',{name:'Back',exact:true});
  for(const width of [390,1000]){
    await page.setViewportSize({width,height:780});
    assert.equal(await toggle.getAttribute('aria-expanded'),'false');
    await toggle.press('Enter');await outside.focus();
    assert.ok(await outside.evaluate(a=>a===document.activeElement&&!a.closest('table')));
    const opened=await table.screenshot({animations:'disabled'}),tree=await table.ariaSnapshot();
    await page.evaluate(()=>window.revisitWord());
    assert.equal(await toggle.getAttribute('aria-expanded'),'false','new visit uses the compiled default');
    await back.press('Enter');await back.waitFor({state:'detached'});
    await page.waitForFunction(()=>document.activeElement?.textContent==='pisać');
    assert.equal(await toggle.getAttribute('aria-expanded'),'true','Back must also restore tables outside the focused link path');
    assert.equal(await table.ariaSnapshot(),tree);
    assert.equal(createHash('sha256').update(await table.screenshot({animations:'disabled'})).digest('hex'),
      createHash('sha256').update(opened).digest('hex'),'restored table paint');
    await toggle.press('Enter');
  }
  assert.equal(reads.length,5);assert.deepEqual(lookups,[]);
});

test('Reader Back restores a mixed Marathi row category without overwriting the newer edition preference',async t=>{
  const root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/tl-society/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,'disclosure.wikblb.xz',
    {size:2832,sha256:'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918'});
  // A scoped name for the preference test, not evidence of a complete generation.
  const name='tlwiktionary-20261001-'+createHash('sha256').update(index.metadata.language).digest('hex')+'.wikblb.xz';
  const {page,article,reads,lookups}=await oneRecordBack(t,source,{...index,id:name,name},'समाज');
  const toggles=article.locator('.table-disclosure-header > .table-disclosure > button');
  const group=article.getByRole('navigation',{name:'Visibility'}).getByRole('button');
  const outside=article.getByRole('link',{name:'lipunan',exact:true}),back=article.getByRole('button',{name:'Back',exact:true});
  const states=()=>toggles.evaluateAll(bs=>bs.map(b=>b.getAttribute('aria-expanded')));
  const pref=()=>page.evaluate(()=>localStorage.getItem('wikidict.visibility.'+JSON.stringify(['tlwiktionary','inflection'])));
  await toggles.first().press('Enter');await toggles.last().press('Enter');await toggles.first().press('Enter');
  assert.deepEqual(await states(),['false','true']);assert.equal(await group.textContent(),'Hide inflection');assert.equal(await pref(),null);
  await outside.focus();await page.evaluate(()=>window.revisitWord());
  assert.deepEqual(await states(),['false','false']);
  // Set the edition default explicitly on this new visit. The first visit had
  // the same persisted default but a different local category action.
  await group.press('Enter');await group.press('Enter');assert.equal(await pref(),'false');
  await back.press('Enter');await page.waitForFunction(()=>document.activeElement?.textContent==='lipunan');
  assert.deepEqual(await states(),['false','true']);assert.equal(await group.textContent(),'Hide inflection');assert.equal(await pref(),'false');
  await group.press('Enter');assert.deepEqual(await states(),['false','false']);assert.equal(await pref(),'false');
  assert.deepEqual(reads,['समाज','समाज','समाज']);assert.deepEqual(lookups,[]);
});

test('edition intake starts the retained Italian article with the same visible sections as a new Reader',async t=>{
  const base=new URL('../tests/fixtures/it-cediglia-disclosure/',import.meta.url);
  const {files}=JSON.parse(await readFile(new URL('manifest.json',base)));
  const [name]=Object.keys(files).filter(k=>k.endsWith('.wikblb'));
  const {source,index}=await openPublicationIndex(fileURLToPath(base),name,{size:files[name].bytes,sha256:files[name].sha256});
  const member={...index,id:name,name};
  const {page,article}=await oneRecordBack(t,source,member,'cediglia',{historyLimit:0});
  const entry=await readEntry([member],exact(collections([member]),{title:'cediglia',context:name}),(_,r)=>source.read(r.offset,r.length));
  const folds=article.locator('details'),snapshot=()=>folds.evaluateAll(ds=>ds.map(d=>[d.id,
    d.querySelector(':scope > summary').textContent,d.open]));
  const initial=await snapshot(),visible=await folds.allInnerTexts();
  assert.ok(initial.some(([, ,open])=>open) && initial.some(([, ,open])=>!open),'exercise both the definition and initially closed sections');
  const before=await Promise.all((await folds.all()).map(el=>el.ariaSnapshot()));
  await page.evaluate(async entry=>{
    globalThis.Product=Object.assign({},await import('/renderer.js'),await import('/media.js'));
    const {mountAuditEntry}=await import('/check-edition-text.js');
    mountAuditEntry(document.querySelector('#entry'),entry,entry.source_edition);
  },entry);
  assert.deepEqual(await snapshot(),initial);
  assert.deepEqual(await folds.allInnerTexts(),visible);
  assert.deepEqual(await Promise.all((await folds.all()).map(el=>el.ariaSnapshot())),before);
  t.diagnostic(initial.length+' sections; '+initial.filter(v=>v[2]).length+' initially open');
});

test('Reader Back preserves an independently revealed Italian translation container',async t=>{
  const base=new URL('../tests/fixtures/it-cediglia-disclosure/',import.meta.url);
  const {files}=JSON.parse(await readFile(new URL('manifest.json',base)));
  const [name]=Object.keys(files).filter(k=>k.endsWith('.wikblb'));
  const {source,index}=await openPublicationIndex(fileURLToPath(base),name,{size:files[name].bytes,sha256:files[name].sha256});
  const {page,article,reads,lookups}=await oneRecordBack(t,source,{...index,id:name,name},'cediglia');
  const toggle=article.locator('button.compiled-container-disclosure'),translation=article.getByRole('link',{name:'cedilo',exact:true});
  const outside=article.getByRole('link',{name:'ortografico',exact:true}),back=article.getByRole('button',{name:'Back',exact:true});
  await toggle.press('Enter');await translation.waitFor({state:'visible'});await outside.focus();
  await page.evaluate(()=>window.revisitWord());assert.equal(await translation.count(),0);
  await back.press('Enter');await page.waitForFunction(()=>document.activeElement?.textContent==='ortografico');
  assert.equal(await toggle.getAttribute('aria-expanded'),'true');assert.equal(await translation.count(),1);
  assert.deepEqual(reads,['cediglia','cediglia','cediglia']);assert.deepEqual(lookups,[]);
});

test('Reader Back distinguishes the second pisane link inside the compiled Betawi caption group',async t=>{
  const base=new URL('../tests/fixtures/',import.meta.url);
  const contract=JSON.parse(await readFile(new URL('bew-pisany-contract01.json',base)));
  const name=contract.member_relative;
  const {source,index}=await openPublicationIndex(fileURLToPath(new URL('bew-pisany/',base)),name,
    {size:contract.member.bytes,sha256:contract.member.sha256});
  const {page,article,restore,reads,lookups}=await oneRecordBack(t,source,{...index,id:name,name},'pisany');
  const table=article.locator('table').filter({hasText:contract.expected.caption_text});
  const toggle=table.locator('caption button'),repeats=table.getByRole('link',{name:'pisane',exact:true});
  await restore(toggle,repeats.nth(1));
  assert.equal(await repeats.count(),2);
  assert.equal(await toggle.getAttribute('aria-expanded'),'true');
  assert.ok(await repeats.nth(1).evaluate(a=>a===document.activeElement&&a.getBoundingClientRect().width>0));
  await page.keyboard.press('Enter');
  await page.getByText('Word is not installed in this dictionary.',{exact:true}).waitFor();
  assert.deepEqual(lookups,[['pisane',undefined]]);assert.deepEqual(reads,['pisany','pisany','pisany']);
});

test('Upper Sorbian Wurjekowanje exposes the correct pronunciation and help action for each stary article',async t=>{
  const base=new URL('../../compiler/src/encoder/testdata/hsb-stary-organization/',import.meta.url);
  const expansion=await readFile(new URL('expanded.wikitext',base));
  assert.equal(createHash('sha256').update(expansion).digest('hex'),'d9dc29fb9fd2acf9ca3c3dd638827b464ab10de8bcd6796c2e3d5cde2e56728f');
  const sections=expansion.toString().split(/^====\s*Wurjekowanje\s*====$/mu).slice(1).map(s=>s.split(/^=/mu)[0]);
  assert.equal(sections.length,3);
  const page=await readerPage(t);
  for(const [i,[name,hash,id,ipa,label]] of [
    ['upper','4baf5b48f2df35021672cca712d8450f555b38fb51e3ec752ef0ceae91db4be0','Wurjekowanje',"'starɛ / 'stara / 'starɨɪ",'IPA'],
    ['lower','b3a6532aaf8c62369da4396a3f5a806c33a67f067cf5cf2f21e6293c993ec2fa','Wurjekowanje_2',"'starɛ / 'stara / 'starɨ",'Mfa'],
    ['polish','abdf77a48ceb251304f046b438d0369379f48502f24a62def9cb1ff622b92748','Wurjekowanje_3',"'starɛ / 'stara / 'starɪ",'Mfa']
  ].entries()){
    const bytes=await readFile(new URL(name+'.json',base));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),hash);
    const entry=JSON.parse(bytes),other=entry.sections.find(s=>s.title==='Ortografija').anchor;
    assert.equal(entry.title,'stary');
    assert.ok(sections[i].includes(ipa) && sections[i].includes('[[Pomoc:IPA|'+label+']]'));
    for(const [width,collapsed] of [[390,true],[960,false]]){
      await page.setViewportSize({width,height:780});
      await page.evaluate(async ({entry,collapsed})=>{
        const {renderEntry}=await import('/renderer.js');
        window.targets=[];
        document.querySelector('main').replaceChildren(renderEntry(entry,(...args)=>window.targets.push(args),
          {collapsePronunciation:collapsed,collapseOtherSections:!collapsed,allowAudio:false,allowImages:false}));
      },{entry,collapsed});
      const group=page.locator('details[id="'+id+'"]'),summary=group.locator(':scope > summary');
      const transcription=group.getByText(ipa,{exact:true}),help=group.getByRole('link',{name:label,exact:true});
      assert.equal(await summary.innerText(),'Wurjekowanje');
      assert.equal(await group.evaluate(d=>d.open),!collapsed,name+' pronunciation setting');
      assert.equal(await transcription.isVisible(),!collapsed);
      assert.equal(await page.locator('details[id="'+other+'"]').evaluate(d=>d.open),collapsed);
      if(collapsed){
        assert.equal(await help.count(),0);
        await summary.press('Enter');
        assert.ok(await summary.evaluate(s=>document.activeElement===s));
      }
      assert.ok(await transcription.isVisible());
      assert.ok((await group.ariaSnapshot()).includes(ipa));
      await help.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.targets),[['Pomoc:IPA']]);
    }
  }
});

test('French desaparecido keeps identically labelled definition links on their own disparu sections', async t => {
  const base=new URL('../../compiler/src/encoder/testdata/fr-reader13-organization/',import.meta.url);
  const [reply,expansion]=await Promise.all(['desaparecido-es.json','desaparecido.expanded.wikitext'].map(f=>readFile(new URL(f,base))));
  assert.equal(createHash('sha256').update(reply).digest('hex'),'dfddb7151b54bd1d27957990f333e677c428ccb144b86550efed05cbe761509e');
  assert.equal(createHash('sha256').update(expansion).digest('hex'),'44c5662a4d4198aecfb0b39b45acb83043f0c1b37a52e9bdd8d220093960ff3a');
  const entry=JSON.parse(reply).entries[0], page=await readerPage(t);
  const owners=[['Adjectif','Adjectif'],['Nom_commun_2','fr-nom']];
  for(const [,fragment] of owners)assert.ok(expansion.toString().split('\n').includes('# [[disparu#'+fragment+'|Disparu]].'));
  // The captured Reader uses the legacy one-string spelling. Exercise the
  // supported split-component form separately, without claiming a second capture.
  for(const [width,split] of [[960,false],[390,true]]){
    await page.setViewportSize({width,height:780});
    const clean=await page.evaluate(async ({entry,owners,split})=>{
      const {renderEntry}=await import('/renderer.js');
      const {entryTextProblems}=await import('/check-edition-text.js');
      if(split)for(const [id,fragment] of owners){
        const section=entry.sections.find(s=>s.anchor===id);
        const s=section.blocks.flatMap(b=>b.spans??[]).find(s=>s.target==='disparu#'+fragment);
        s.target='disparu';s.target_fragment=fragment;
      }
      const main=document.querySelector('main');
      window.routes=[];
      main.replaceChildren(renderEntry(entry,(...args)=>window.routes.push(args),{allowAudio:false,allowImages:false}));
      window.inspectDefinitions=()=>entryTextProblems(entry,main.innerText,1,[],main);
      return window.inspectDefinitions();
    },{entry,owners,split});
    assert.equal(clean.sectionLinkMismatches,undefined);
    for(const [id,fragment] of owners){
      const link=page.locator('#'+id+' .definition').getByRole('link',{name:'Disparu',exact:true});
      assert.equal(await link.count(),1);
      await link.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.routes.at(-1)),split?['disparu',fragment]:['disparu#'+fragment]);
    }
    const first=page.locator('#Adjectif .definition').getByRole('link',{name:'Disparu',exact:true});
    const other=page.locator('#Nom_commun_2 .definition').getByRole('link',{name:'Disparu',exact:true});
    const good=await other.getAttribute('href');
    for(const href of [await first.getAttribute('href'),'#disparu',...(split?['#disparu%23fr-nom']:[])]){
      const result=await other.evaluate((link,href)=>{
        link.setAttribute('href',href);
        return window.inspectDefinitions();
      },href);
      assert.equal(result.missingRepeatedSectionSenses,undefined);
      assert.equal(result.sectionLinkMismatches,1);
      assert.equal(result.sectionLinkExamples[0].section,'Nom_commun_2');
      assert.equal(result.sectionLinkExamples[0].expectedTarget,'disparu#fr-nom');
    }
    await other.evaluate((a,href)=>a.setAttribute('href',href),good);
    assert.equal((await page.evaluate(()=>window.inspectDefinitions())).sectionLinkMismatches,undefined);
  }
});

test('both Romanian casă pronunciations obey the preference and the second fragment opens only its own section', async t=>{
  const base=new URL('../../compiler/src/encoder/testdata/ro-casa-etymology83/',import.meta.url);
  const [raw,reply]=await Promise.all(['page.raw.wikitext','reader.json'].map(f=>readFile(new URL(f,base))));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'38ea070097ee1026b33e25336d9611820d4c9a005cb61f13989f4065e9d2dc4d');
  assert.equal(createHash('sha256').update(reply).digest('hex'),'d7086f12204989b8d122111342b81d86c398dfedc8cd9ba1ab101cab03ad8a0e');
  assert.equal(raw.toString().split("{{-pronunție-}}\n* {{AFI}}: {{AFI|/'ka.sə/}}").length-1,2);
  const entry=JSON.parse(reply).entries[0], page=await readerPage(t);
  const ids=['Pronunție','Pronunție_2'];
  assert.deepEqual(entry.sections.filter(s=>s.title==='Pronunție').map(s=>s.anchor),ids);
  for(const [width,collapse] of [[390,true],[960,false]]){
    await page.setViewportSize({width,height:780});
    await page.evaluate(async ({entry,collapse})=>{
      const {renderEntry,revealFragment}=await import('/renderer.js');
      const main=document.querySelector('main');window.routes=[];
      main.replaceChildren(renderEntry(entry,(...args)=>window.routes.push(args),
        {collapsePronunciation:collapse,collapseOtherSections:!collapse,allowImages:false,allowAudio:false}));
      window.goToFragment=f=>revealFragment(main,f);
    },{entry,collapse});
    const [first,second]=ids.map(id=>page.locator('details[id="'+id+'"]'));
    for(const group of [first,second]){
      assert.equal(await group.locator(':scope > summary').innerText(),'Pronunție');
      assert.equal(await group.getByText("/'ka.sə/",{exact:true}).isVisible(),!collapse);
    }
    assert.equal(await page.locator('#Anagrame').evaluate(d=>d.open),collapse);
    if(collapse){
      assert.ok(await page.evaluate(()=>window.goToFragment('Pronunție_2')));
      assert.ok(await second.evaluate(d=>d.open&&document.activeElement===d));
      assert.equal(await first.evaluate(d=>d.open),false);
    }
    assert.ok((await second.ariaSnapshot()).includes("/'ka.sə/"));
    await second.getByRole('link',{name:'AFI',exact:true}).press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.routes),[['Wikționar:Alfabetul Fonetic Internațional']]);
  }
});
test('a translated French quotation retains its verse breaks and Spanish sense owner',async t=>{
  const dir=new URL('../../compiler/src/encoder/testdata/fr-reader13-organization/',import.meta.url);
  const [src,bytes]=await Promise.all(['desaparecido.expanded.wikitext','desaparecido-es.json'].map(n=>readFile(new URL(n,dir))));
  assert.equal(createHash('sha256').update(src).digest('hex'),'44c5662a4d4198aecfb0b39b45acb83043f0c1b37a52e9bdd8d220093960ff3a');
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'dfddb7151b54bd1d27957990f333e677c428ccb144b86550efed05cbe761509e');
  const translation=src.toString().split('\n').find(line=>line.startsWith('#*: Elles dansent'));
  const category='[[Catégorie:Exemples en espagnol]]';
  assert.ok(translation.endsWith(category));
  const lines=translation.slice(4,-category.length).split('<br>');
  assert.equal(lines.length,9);assert.equal(lines[0],'Elles dansent avec les disparus.');
  const [entry]=JSON.parse(bytes).entries;
  const noun=entry.organization.lexemes.find(l=>l.kind==='Noun'),id=entry.sections[noun.section].anchor;
  const page=await readerPage(t);
  for(const width of [390,960]) {
    await page.setViewportSize({width,height:780});
    const result=await page.evaluate(async({entry,id})=>{
      const {renderEntry}=await import('/renderer.js');
      const {expandArticleForInspection,entryTextProblems}=await import('/check-edition-text.js');
      const main=document.querySelector('main');
      main.replaceChildren(renderEntry(entry,()=>{}));
      const extra=expandArticleForInspection(main);await document.fonts.ready;
      const check=()=>entryTextProblems(entry,main.innerText,main.querySelectorAll('.block').length,extra,main);
      const senses=document.getElementById(id).querySelectorAll(':scope > ol.compiled-sense-list > li');
      const bullets=[...senses].map(li=>li.querySelector(':scope > ul.compiled-list > li'));
      const [quote,translation]=bullets[1].querySelectorAll(':scope > .quotation');
      const body=translation.querySelector('.body');
      const original=body.innerText.split('\n'),good=check();
      const sourceLink=quote.querySelector('a[href="https://fr.wikipedia.org/wiki/Gordon_Sumner"]');
      const accessible=sourceLink.innerText;sourceLink.focus();
      const focused=document.activeElement===sourceLink;
      bullets[0].append(translation);const misplaced=check();bullets[1].append(translation);
      // Retain every word and the translation's owner. Joining the first
      // two lines with a space used to survive normalized-text comparison.
      body.querySelector('br').replaceWith(document.createTextNode(' '));const joined=check();
      return {original,focused,accessible,good:good.senseDetailMismatches,
        misplaced:misplaced.senseDetailExamples,joined:joined.senseDetailExamples};
    },{entry,id});
    assert.deepEqual(result.original,lines);assert.equal(result.accessible,'Gordon Sumner');assert.equal(result.focused,true);
    assert.equal(result.good,undefined);
    for(const examples of [result.misplaced,result.joined]){
      assert.equal(examples?.length,1);
      assert.deepEqual([examples[0].section,examples[0].sense,examples[0].kind,examples[0].line],[id,2,'quotation-continuation',1]);
      assert.equal(examples[0].expected,lines[0]);
    }
    assert.equal(result.misplaced[0].visible,null);
    assert.equal(result.joined[0].visible,lines.slice(0,2).join(' '));
  }
});

async function localizedPronunciations(t,cases){
  const page=await readerPage(t);
  for(const c of cases) await t.test(c.title,async()=>{
    const bytes=await readFile(new URL('../../compiler/'+c.file,import.meta.url));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),c.sha);
    const [entry]=JSON.parse(bytes).entries;
    assert.equal(entry.title,c.title);
    assert.deepEqual(entry.sections.filter(s=>s.title===c.ids[0]).map(s=>s.anchor),c.ids);
    for(const [width,collapse] of [[390,true],[960,false]]){
      await page.setViewportSize({width,height:780});
      await page.evaluate(async ({entry,collapse})=>{
        const {renderEntry,revealFragment}=await import('/renderer.js');
        const main=document.querySelector('main');window.followed=[];
        main.replaceChildren(renderEntry(entry,(...args)=>window.followed.push(args),
          {collapsePronunciation:collapse,collapseOtherSections:!collapse,allowAudio:false,allowImages:false}));
        window.go=id=>revealFragment(main,id);
      },{entry,collapse});
      const groups=c.ids.map(id=>page.locator('details[id="'+id+'"]'));
      for(const group of groups)assert.equal(await group.evaluate(d=>d.open),!collapse);
      assert.equal(await page.locator('details[id="'+c.other+'"]').evaluate(d=>d.open),collapse);
      if(c.meaning)assert.ok(await page.locator('details[id="'+c.meaning+'"]').evaluate(d=>d.open));
      const chosen=groups.at(-1);
      if(collapse){
        assert.ok(await page.evaluate(id=>window.go(id),c.ids.at(-1)));
        assert.ok(await chosen.evaluate(d=>d.open&&document.activeElement===d));
        if(groups.length>1)assert.equal(await groups[0].evaluate(d=>d.open),false);
      }
      const text=await chosen.innerText();
      for(const form of c.forms)assert.ok(text.includes(form),form);
      const ipa=chosen.getByRole('link',{name:c.label??'IPA',exact:true}).first();
      if(c.external){
        await ipa.focus();
        assert.ok(await ipa.evaluate(a=>document.activeElement===a));
        assert.equal(decodeURI(await ipa.getAttribute('href')),c.external);
      }else{
        await ipa.press('Enter');
        assert.deepEqual(await page.evaluate(()=>window.followed),[[c.target]]);
      }
    }
  });
}

test('Turkish and Malagasy pronunciations keep their own folding preference and link targets',t=>localizedPronunciations(t,[
    {file:'src/encoder/testdata/tr-sadaka-reader151/reader.tr.json',sha:'c8bacaa5971d7c01ddf3087e768cca25ca5e3fe9e9acf6ffc031294989c10c11',
      title:'sadaka-i cariye',ids:['Söyleniş'],other:'Kaynakça',meaning:'Ad',forms:['/sa.da.ˈka.ʔi d͡ʒaː.ɾi.ˈje/','/sa.da.ka.ˈʔi d͡ʒaː.ɾi.ˈje/'],
      target:'Vikisözlük:Uluslararası Fonetik Alfabesi'},
    {file:'src/encoder/testdata/mg-karbord-etymology210/reader.json',sha:'0f408c810ad6f1a1fbb1be9dfeff674eead240d2d7d4d65fc461fc11fdfc22da',
      title:'کاربرد',ids:['Fanononana','Fanononana_2'],other:'Tsiahy_2',meaning:'Anarana_iombonana_2',forms:['[kʰɑːɾ.bʊ́ɹd̪]'],
      target:'Wiktionary:International Phonetic Alphabet'},
]));

test('Russian and Thai pronunciation stays independent of other section settings',t=>localizedPronunciations(t,[
    {file:'tools/testdata/ru-current5573/prior-reader.json',sha:'cf45f50b089a3c9fef5394153601beb52f3f882168cbc2de3785c8b36b16a03c',
      title:'𛀁',ids:['Произношение'],other:'Использование',forms:['[je]'],label:'МФА',
      external:'https://ru.wikipedia.org/wiki/Международный_фонетический_алфавит'},
    {file:'src/encoder/testdata/th-image-pos/reader.json',sha:'a0159bf47e6af6d973323db1eecefca4595383ffa78eadd99d8056dcefda0afa',
      title:'image',ids:['การออกเสียง'],other:'อ้างอิง',meaning:'คำนาม',forms:['/ˈɪmɪd͡ʒ/'],label:'ไอพีเอ',
      target:'วิกิพจนานุกรม:สัทอักษรสากล'},
]));

test('Vietnamese acceleration keeps its inline pronunciation table and separate media action',async t=>{
  const {checkPronunciationTable}=await import('./pronunciation-table.browser-case.mjs');
  await checkPronunciationTable(await readerPage(t));
});
test('Inline pronunciation table media require the correct version and exact catalog owner',async t=>{
  const {checkPronunciationTableOwners}=await import('./pronunciation-table.browser-case.mjs');
  await checkPronunciationTableOwners(await readerPage(t));
});

test('Vietnamese whole-member scan keeps a soft-wrapped link separator in its actual noun sense',async t=>{
  const {checkVietnameseSense}=await import('./vietnamese-sense.browser-case.mjs');
  await checkVietnameseSense(await readerPage(t));
});

test('compiled Vietnamese translations dispatch the original multilingual targets',async t=>{
  const {checkVietnameseTranslationRoutes}=await import('./vietnamese-sense.browser-case.mjs');
  await checkVietnameseTranslationRoutes(await readerPage(t));
});

test('Tigrinya source sense cannot be credited across two retained language frames',async t=>{
  const page=await readerPage(t);
  const {verifySourceSense}=await import('./check-edition-record-owners.mjs');
  const dir=new URL('../../compiler/tools/testdata/ti-amharic-partition01/',import.meta.url);
  const pinned=async(name,digest)=>{
    const raw=await readFile(new URL(name,dir));
    assert.equal(createHash('sha256').update(raw).digest('hex'),digest);
    return raw;
  };
  const article=await pinned('raw.wikitext','d011fe3997ca7686801752dd94fa2fc482aaa347a55f7befe043762eef72292c');
  const evidence=JSON.parse(await pinned('source-evidence.json','496144d228b6a16da82ca85c34e2196856142a2c1cfaa2693026b2300f5a0e6c'));
  const frames=JSON.parse(await pinned('current-two-frames.json','343c394aea4a6f249f78fc354e5c97cca942214cf87ae9d0bbd7a6ebb41439f2'));
  const witness={heading:'ኣምሓርኛ',code:'am',section:'ተርጓሚ',text:'እንስሳ'};
  const registry=await pinned('language-registry.tsv',evidence.files['language-registry.tsv'].sha256);
  const provider=await pinned('am-provider.wikitext',evidence.files['am-provider.wikitext'].sha256);
  assert.match(registry.toString(),/^am\tኣምሓርኛ\t/m);
  assert.ok(provider.toString().includes(' (am) '));
  assert.deepEqual([evidence.page,evidence.revision,evidence.title],[2755,8770,'እንሰሳ']);
  assert.ok(article.toString().startsWith('{{-am-}}\n== '+witness.section+' =='));
  assert.ok(article.toString().trimEnd().endsWith('# [['+witness.text+']]'));
  assert.deepEqual(frames.map(r=>[r.key,r.code]),[[evidence.title,''],[evidence.title,'am']]);
  for(const r of frames) {
    const bytes=await pinned(r.code?'current-am.dpr':'current-unclassified.dpr',r.sha256);
    const entry=decode(bytes,{kind:r.kind,title:r.key,language:r.language,language_code:r.code});
    const senses=e=>e.sections.map(s=>[s.anchor,s.blocks.filter(b=>b.kind==='definition').map(b=>b.spans.map(x=>[x.text,x.target]))]);
    assert.deepEqual(senses(entry),senses(r.entry)); // captured Reader export, not another Web decode
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');
      window.Product=await import('/check-edition-text.js');
      const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,()=>{}));
      Product.expandArticleForInspection(main);
    },entry);
    if(r.code) {
      await assert.rejects(verifySourceSense(page,entry,witness),/one visible source definition/);
    } else {
      await assert.rejects(verifySourceSense(page,entry,witness),/different language member/);
      // This is an observation about the old output, not approval of that owner.
      const old={...witness,heading:'Unclassified',code:''};
      assert.deepEqual(await verifySourceSense(page,entry,old),{owner:'Unclassified',sectionFound:true,matches:1});
      const body=page.locator('.definition > .body');
      await body.evaluate(el=>el.style.opacity='0');
      await assert.rejects(verifySourceSense(page,entry,old),/one visible source definition/);
      await body.evaluate(el=>el.style.removeProperty('opacity'));
      await assert.rejects(verifySourceSense(page,entry,{...old,text:entry.title}),/one visible source definition/);
    }
  }
});

test('a reviewed Vietnamese definition belongs to one visible language record',async t=>{
  const {checkReviewedVietnameseDefinition}=await import('./vietnamese-sense.browser-case.mjs');
  await checkReviewedVietnameseDefinition(await readerPage(t));
});

test('Serbian BookSources keeps its authored name and names a blank special-page action without changing its target',async t=>{
  const {americaFixture,orderedActions,at}=await import('./source-anchor-fixtures.mjs');
  const {filename,file,bytes}=await americaFixture('candidate');
  const {RawSource,buildIndex}=await import('./blob.js');
  const source=new RawSource(new Blob([bytes])), index=await buildIndex(source,{publication:true});
  const member={...index,source,id:file,name:filename};
  const hit=exact(collections([member]),{title:'America',context:file});
  const entry=await readEntry([member],hit,(owner,row)=>owner.source.read(row.offset,row.length));
  assert.equal(entry.source_edition,'srwiktionary');
  const target='Special:BookSources/9780897338677';
  const records=orderedActions.filter(row=>row.target===target);
  assert.equal(records.length,1);
  const span=at(entry,records[0].path);
  assert.deepEqual([span.kind,span.text,span.target],['link','→ISBN',target]);
  const page=await readerPage(t), dest='https://sr.wiktionary.org/wiki/'+encodeURIComponent(target);
  const capture=new URL('../../compiler/tools/testdata/sr-wmf5-america/',import.meta.url);
  const html=await readFile(new URL('get.html',capture));
  const receipt=JSON.parse(await readFile(new URL('get-receipt.json',capture))).sources[0];
  assert.equal(receipt.final_url,'https://sr.wiktionary.org/w/index.php?title=America&oldid=711271&useskin=vector-2022');
  assert.equal(createHash('sha256').update(html).digest('hex'),receipt.sha256);
  assert.deepEqual(await page.evaluate(html=>[...new DOMParser().parseFromString(html,'text/html')
    .querySelectorAll('a[href$="/9780897338677"]')].map(a=>[a.textContent,decodeURIComponent(a.getAttribute('href'))]),
    html.toString()),[['→ISBN','/wiki/Посебно:Штампани_извори/9780897338677']]);
  const visits=[];
  await page.context().route('https://sr.wiktionary.org/**',route=>{
    visits.push(route.request().url());
    return route.fulfill({status:200,contentType:'text/plain',body:'Local navigation witness'});
  });
  const cdp=await page.context().newCDPSession(page);
  await cdp.send('Accessibility.enable');
  for(const [label,name] of [['→ISBN','→ISBN'],['\u00a0',target]]) {
    // Only the second iteration alters the decoded control, never the original bytes.
    await page.evaluate(async({entry,path,label})=>{
      path.reduce((o,k)=>o[k],entry).text=label;
      const {renderEntry}=await import('/renderer.js');
      const {expandArticleForInspection}=await import('/check-edition-text.js');
      const main=document.querySelector('main');
      main.replaceChildren(renderEntry(entry,()=>{throw Error('Unexpected local lookup');},{allowImages:false,allowAudio:false}));
      expandArticleForInspection(main);
    },{entry,path:records[0].path,label});
    const link=page.locator('a[href="'+dest+'"]');
    assert.equal(await link.count(),1);
    assert.equal(await link.textContent(),label);
    assert.equal(await link.getAttribute('target'),'_blank');
    assert.equal(await link.getAttribute('rel'),'noopener noreferrer');
    await link.focus();
    const {nodes}=await cdp.send('Accessibility.getFullAXTree');
    const focused=nodes.filter(n=>n.role?.value==='link' && n.properties?.some(p=>p.name==='focused' && p.value.value));
    assert.deepEqual(focused.map(n=>[n.name.value,n.properties.find(p=>p.name==='url')?.value.value]),[[name,dest]]);
    if(label===name) assert.equal(await link.getAttribute('aria-label'),null);
    const [popup]=await Promise.all([page.waitForEvent('popup'),link.press('Enter')]);
    try { await popup.waitForURL(dest); } finally { await popup.close(); }
  }
  assert.deepEqual(visits,[dest,dest]);
});

test('the Greek etymology preference keeps the retained Ancient Greek source link usable', async t=>{
  const page=await readerPage(t);
  const dir=new URL('../../compiler/src/encoder/testdata/el-remaining-organization/diafanis/',import.meta.url);
  const bytes=await readFile(new URL('reader.json',dir)),raw=await readFile(new URL('raw.wikitext',dir));
  const sha=data=>createHash('sha256').update(data).digest('hex');
  assert.equal(sha(bytes),'db51c76cfa323165c1c2d9fbbb04ef793803d737a7a67432f0f27572875853b8');
  const [entry]=JSON.parse(bytes).entries;
  const capture=JSON.parse(await readFile(new URL('../../compiler/tools/testdata/el-relation-style-conjunction/candidate-source.json',import.meta.url)));
  const row=capture.pages.find(p=>p.page_id===59754 && p.revision_id===7300972);
  assert.deepEqual([capture.wiki,capture.date,row.title,row.raw_sha256],
    ['elwiktionary','20261001',entry.title,'248b1145415d6cc71105400d8eac512dca30222b74709ecf54ec415d4dc4f70c']);
  const parsed=JSON.parse(row.response).parse;
  assert.equal(parsed.pageid,row.page_id);
  const section='Ετυμολογία', target='διαφανής#Αρχαία ελληνικά (grc)';
  assert.equal(sha(raw),row.raw_sha256);
  assert.equal(sha(row.response),'a89df12deaf0fee417682674fac9e8c2c033c947fd92cd531663ebca16744735');
  assert.ok(raw.toString().includes('==={{ετυμολογία}}==='));
  const source=await page.evaluate(({html,section})=>{
    const doc=new DOMParser().parseFromString(html,'text/html');
    const h=doc.getElementById(section).closest('h2,h3,h4');
    let owner=h.closest('.mw-heading')??h;
    const links=[];
    for(let block=owner.nextElementSibling;block&&!block.matches('.mw-heading,h2,h3,h4');block=block.nextElementSibling)
      for(const a of block.querySelectorAll('a[href]')) links.push([a.textContent,decodeURIComponent(a.getAttribute('href')).replaceAll('_',' ')]);
    return links;
  },{html:parsed.text,section});
  assert.deepEqual(source.filter(([text])=>text===entry.title),[[entry.title,'#Αρχαία ελληνικά (grc)']]);
  for(const [width,collapse] of [[390,false],[960,true]]) {
    await page.setViewportSize({width,height:780});
    await page.evaluate(async({entry,collapse})=>{
      const {renderEntry}=await import('/renderer.js');
      window.followed=[];
      document.querySelector('main').replaceChildren(renderEntry(entry,(...args)=>window.followed.push(args),
        {collapseEtymology:collapse,collapsePronunciation:!collapse,collapseOtherSections:!collapse}));
    },{entry,collapse});
    const origin=page.locator('details[id="'+section+'"]');
    assert.equal(await origin.evaluate(d=>d.open),!collapse);
    for(const other of ['Προφορά','Αντώνυμα']) assert.equal(await page.locator('details[id="'+other+'"]').evaluate(d=>d.open),collapse);
    assert.ok(await page.locator('details[id="Επίθετο"]').evaluate(d=>d.open));
    if(collapse)await origin.locator('summary').press('Enter');
    await origin.getByRole('link',{name:entry.title,exact:true}).press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.followed),[[target]]);
  }
});

test('a source-bound Greek lookup distinguishes one authored link from three separately focusable runs',async t=>{
  const dir=new URL('../../compiler/src/encoder/testdata/el-remaining-organization/diafanis/',import.meta.url);
  const bytes=await readFile(new URL('reader.json',dir));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'db51c76cfa323165c1c2d9fbbb04ef793803d737a7a67432f0f27572875853b8');
  const [entry]=JSON.parse(bytes).entries;
  const capture=JSON.parse(await readFile(new URL('../../compiler/tools/testdata/el-relation-style-conjunction/candidate-source.json',import.meta.url)));
  const row=capture.pages.find(p=>p.page_id===59754 && p.revision_id===7300972);
  assert.equal(createHash('sha256').update(row.response).digest('hex'),'a89df12deaf0fee417682674fac9e8c2c033c947fd92cd531663ebca16744735');
  const page=await readerPage(t), section='Ετυμολογία', split='λόγιο διαχρονικό δάνειο';
  const expanded=await readFile(new URL('expanded.wikitext',dir));
  assert.equal(createHash('sha256').update(expanded).digest('hex'),'cb4ae544c1e09e77b751fdc0f507bfc3cda0ffcd201e916f7f0e01300dd7f9ca');
  assert.equal(expanded.toString().split('[[λόγιο διαχρονικό δάνειο|διαχρονικό&nbsp;δάνειο]]').length-1,1);
  const native=entry.sections.find(s=>s.anchor===section).blocks.flatMap(b=>b.spans)
    .filter(s=>s.kind==='link' && s.target===split);
  assert.deepEqual(native.map(s=>s.text),['διαχρονικό','\u00a0','δάνειο']);
  const witnesses=await page.evaluate(({html,section,split})=>{
    const root=new DOMParser().parseFromString(html,'text/html'), heading=root.getElementById(section).closest('.mw-heading');
    const witnesses=[];
    for(let b=heading.nextElementSibling;b&&!b.matches('.mw-heading');b=b.nextElementSibling) {
      for(const link of b.querySelectorAll('a[href^="/wiki/"]')) {
        const target=decodeURIComponent(link.getAttribute('href').slice(6)).replaceAll('_',' ');
        if(target===split||target==='αρχαία ελληνικά')
          witnesses.push({name:link.textContent,target,section,heading:'Ελληνικά',code:'el'});
      }
    }
    return witnesses;
  },{html:JSON.parse(row.response).parse.text,section,split});
  assert.deepEqual(witnesses.map(w=>[w.target,w.name]),[[split,'διαχρονικό\u00a0δάνειο'],['αρχαία ελληνικά','αρχαία ελληνική']]);
  const {verifySourceLookup}=await import('./check-edition-record-owners.mjs');
  await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');window.Product=await import('/check-edition-text.js');
    window.auditActions=[];
    const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,(...args)=>window.auditActions.push(args)));
    Product.expandArticleForInspection(main);
  },entry);
  assert.deepEqual(await verifySourceLookup(page,entry,witnesses[1]),{owner:'Ελληνικά',name:'αρχαία ελληνική',target:'αρχαία ελληνικά'});
  // The reference has one keyboard action. This historical native export has
  // three. Never coalesce equal targets in the reader: they can be distinct links.
  await assert.rejects(verifySourceLookup(page,entry,witnesses[0]),/expected one lookup target.*observed 3/i);
  await assert.rejects(verifySourceLookup(page,entry,{...witnesses[1],section:'Προφορά'}),/expected one lookup target.*observed 0/i);
  const link=page.locator('details[id="'+section+'"] a[href="#'+encodeURIComponent(witnesses[1].target)+'"]');
  await link.evaluate(a=>a.setAttribute('aria-label','Other'));
  await assert.rejects(verifySourceLookup(page,entry,witnesses[1]),/accessible name/);
  await link.evaluate(a=>{a.removeAttribute('aria-label');a.tabIndex=-1;});
  await assert.rejects(verifySourceLookup(page,entry,witnesses[1]),/keyboard reachable/);
  assert.deepEqual(await page.evaluate(()=>window.auditActions),[['αρχαία ελληνικά']]);
  // Keep the name, tab stop and href; a wrong callback must not qualify.
  await link.evaluate(a=>{
    a.removeAttribute('tabindex');
    a.addEventListener('click',e=>{e.preventDefault();e.stopImmediatePropagation();window.auditActions.push(['wrong']);},true);
  });
  await assert.rejects(verifySourceLookup(page,entry,witnesses[1]),/keyboard destination/);
});

test('plain mirrored Greek section headings expose one source fragment and keep independent destinations',async t=>{
  const bytes=await readFile(new URL('../../compiler/src/encoder/testdata/el-remaining-organization/diafanis/reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'db51c76cfa323165c1c2d9fbbb04ef793803d737a7a67432f0f27572875853b8');
  const [entry]=JSON.parse(bytes).entries;
  const capture=JSON.parse(await readFile(new URL('../../compiler/tools/testdata/el-relation-style-conjunction/candidate-source.json',import.meta.url)));
  const row=capture.pages.find(p=>p.page_id===59754 && p.revision_id===7300972);
  assert.equal(createHash('sha256').update(row.response).digest('hex'),'a89df12deaf0fee417682674fac9e8c2c033c947fd92cd531663ebca16744735');
  const page=await readerPage(t),cases=['Άλλες μορφές','Αντώνυμα','Συγγενικά','Σύνθετα'];
  const ref=await page.evaluate(({html,cases})=>{
    const doc=new DOMParser().parseFromString(html,'text/html');
    return cases.map(title=>{
      const ids=Array.from(doc.querySelectorAll('h4[id]')).filter(h=>h.id===title.replaceAll(' ','_'));
      return ids.map(h=>[h.id,h.textContent.trim(),h.querySelector('[title]')?.getAttribute('title')??null]);
    });
  },{html:JSON.parse(row.response).parse.text,cases});
  const mount=async change=>page.evaluate(async({entry,change})=>{
    const {renderEntry,revealFragment}=await import('/renderer.js');
    const main=document.querySelector('main'),s=entry.sections.find(s=>s.title==='Άλλες μορφές');
    if(change==='distinct')s.blocks[0].anchor='independent';
    if(change==='later')s.blocks.push(structuredClone(s.blocks[0]));
    main.replaceChildren(renderEntry(entry,()=>{}, {collapseOtherSections:true}));
    window.reveal=id=>revealFragment(main,id);
  },{entry,change});
  await mount(null);
  for(const [i,title] of cases.entries()) {
    const s=entry.sections.find(s=>s.title===title),first=s.blocks[0];
    assert.deepEqual(ref[i],[[s.anchor,title,first.spans[0].tooltip??null]]);
    for(const id of [s.anchor,s.anchor_fallback]){
      const addressed=page.locator('[id="'+id+'"]');
      assert.equal(await addressed.count(),1,'one destination for '+id);
      assert.ok(await page.evaluate(id=>window.reveal(id),id));
      assert.ok(await addressed.evaluate(el=>el.closest('details').open && el===document.activeElement));
    }
    const h=page.locator('details[id="'+s.anchor+'"] summary').getByRole('heading',{name:title,level:4,exact:true});
    assert.ok(await h.isVisible());
    if(first.spans[0].tooltip)assert.equal(await h.locator('[title]').getAttribute('title'),first.spans[0].tooltip);
  }
  await mount('distinct');
  assert.ok(await page.evaluate(()=>window.reveal('independent')));
  await mount('later');
  assert.equal(await page.evaluate(()=>window.reveal('Άλλες_μορφές')),false,'independent repeated IDs stay ambiguous');
});

test('inflection lookups belong to the source table cell, not another case or number',async t=>{
  const data=new URL('../../compiler/',import.meta.url),sha=b=>createHash('sha256').update(b).digest('hex');
  const capture=await readFile(new URL('tools/testdata/el-relation-style-conjunction/candidate-source.json',data));
  assert.equal(sha(capture),'b1617f96177e114861488d4e87ab9d5a02cf6f86bba83fd5bb179594ed39cf17');
  const {verifySourceLookup}=await import('./check-edition-record-owners.mjs');
  const page=await readerPage(t);
  for(const [folder,pageId,revision,readerSHA,cells,target,expected] of [
    ['el-remaining-organization/diafanis',59754,7300972,'db51c76cfa323165c1c2d9fbbb04ef793803d737a7a67432f0f27572875853b8',[[2,2],[8,2]],'αρσενικό',1],
    ['el-feminismos-starred',47830,7126690,'bc6f2ccd0b6eefa4f74049697296fb39262fb9c2f61cb6fd254d77645b9a42c7',[[2,5],[5,5]],'φεμινισμοί',2],
  ]){
    const root=new URL('src/encoder/testdata/'+folder+'/',data);
    const [reader,raw,expanded]=await Promise.all(['reader.json','raw.wikitext','expanded.wikitext'].map(f=>readFile(new URL(f,root))));
    assert.equal(sha(reader),readerSHA);
    const entry=JSON.parse(reader).entries[0],row=JSON.parse(capture).pages.find(p=>p.page_id===pageId && p.revision_id===revision);
    assert.deepEqual([entry.title,sha(raw)],[row.title,row.raw_sha256]);
    const parse=JSON.parse(row.response).parse,request=JSON.parse(row.request);
    assert.deepEqual([request.requested_revision_id,parse.pageid,sha(row.form_body),sha(row.response)],
      [revision,pageId,request.form.sha256,JSON.parse(row.receipt).response.sha256]);
    assert.equal(new URLSearchParams(row.form_body).get('text'),expanded.toString());
    assert.equal(parse.wikitext,expanded.toString());
    const section=entry.sections.find(s=>s.blocks.some(b=>b.table)).anchor;
    const source=await page.evaluate(({html,section,cells})=>{
      const doc=new DOMParser().parseFromString(html,'text/html');
      let table=doc.getElementById(section).closest('.mw-heading').nextElementSibling;
      while(table&&!table.matches('.mw-heading,table'))table=table.nextElementSibling;
      return cells.map(([r,c])=>Array.from(table.rows[r-1].cells[c-1].querySelectorAll('a[href]'),
        a=>[a.textContent,decodeURIComponent(a.getAttribute('href'))]));
    },{html:parse.text,section,cells});
    assert.deepEqual(source, cells.map(()=>[[target,'/wiki/'+target]]));
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');window.Product=await import('/check-edition-text.js');
      window.auditActions=[];const main=document.querySelector('main');
      main.replaceChildren(renderEntry(entry,(...args)=>auditActions.push(args)));Product.expandArticleForInspection(main);
    },entry);
    const w={name:target,target,section,heading:entry.language,code:entry.language_code};
    for(const [r,c] of cells){
      const check=verifySourceLookup(page,entry,{...w,tableCell:[1,r,c]});
      if(expected===1)assert.equal((await check).target,target);
      else await assert.rejects(check,/expected one lookup target.*observed 2/i);
      await assert.rejects(verifySourceLookup(page,entry,{...w,tableCell:[1,r,c-1]}),/observed 0/);
    }
    await assert.rejects(verifySourceLookup(page,entry,{...w,tableCell:[0,1,1]}),/Invalid source lookup table cell/);
    assert.deepEqual(await page.evaluate(()=>auditActions),expected===1?cells.map(()=>[target]):[]);
  }
});

test('localized origins in retained Malagasy, Chinese and French entries use the etymology preference', async t=>{
  const page=await readerPage(t),data=new URL('../../compiler/src/encoder/testdata/',import.meta.url);
  for(const c of [
    ['mg-karbord-etymology210','reader.json','0f408c810ad6f1a1fbb1be9dfeff674eead240d2d7d4d65fc461fc11fdfc22da','page.expanded.wikitext','68ea7cb5e325d80854167375937ffe42a6913562a3f48f208c321aa392aa68c1',['Etimôlôjia'],'Teny_mifandraika','بردن'],
    ['zh-estoire-etymology','reader.json','ccc129ac9f8412da13267fb1378640397d0bc66c60496cca85c46685acf867af','expanded.wikitext','48bbadcde64d36556b4ccdb08fba228b77ba474e93368f610fdd69934875893c',['词源1','词源2'],'其他写法','στολή'],
    ['fr-borracho-organization','stored.json','bf7ad1c6618d5db98b81231c09d2c5a2f2d5cfaf45470f2859f4ff763cb185f7','expanded.wikitext','cbe2925704897feefbd00e44b02ab7534e590239e13ff3b853ad0b9a14669f31',['Étymologie'],'Dérivés','borracha'],
  ]){
    const [folder,file,digest,source,sourceDigest,titles,other,linkName]=c;
    const pinned=async(name,hash)=>{
      const bytes=await readFile(new URL(folder+'/'+name,data));
      assert.equal(createHash('sha256').update(bytes).digest('hex'),hash);return bytes.toString();
    };
    const reply=JSON.parse(await pinned(file,digest)),expanded=await pinned(source,sourceDigest);
    const entry=reply.entries?.[0]??reply.records[0].stored.entry;
    const sections=titles.map(title=>{
      assert.ok(expanded.split('\n').some(s=>s.startsWith('===')&&s.includes(title)),title);
      const index=entry.sections.findIndex(s=>s.title===title);
      assert.ok(index>=0 && !entry.organization.lexemes.some(lex=>lex.etymology===index));return entry.sections[index];
    });
    for(const [width,collapsed] of [[390,false],[960,true]]){
      await page.setViewportSize({width,height:780});
      await page.evaluate(async({entry,collapsed})=>{
        const {renderEntry}=await import('/renderer.js');window.calls=[];
        document.querySelector('main').replaceChildren(renderEntry(entry,(...args)=>calls.push(args),
          {collapseEtymology:collapsed,collapsePronunciation:!collapsed,collapseOtherSections:!collapsed}));
      },{entry,collapsed});
      const detail=id=>page.locator('main details').and(page.locator('[id="'+id+'"]'));
      for(const s of sections)assert.equal(await detail(s.anchor).evaluate(d=>d.open),!collapsed,folder+': '+s.title);
      assert.equal(await detail(other).evaluate(d=>d.open),collapsed);
      const origin=detail(sections.at(-1).anchor);
      if(collapsed)await origin.locator(':scope > summary').press('Enter');
      const link=origin.getByRole('link',{name:linkName,exact:true});
      await link.focus();assert.ok(await link.evaluate(a=>a===document.activeElement));
      assert.deepEqual(await page.evaluate(()=>calls),[]);
      await link.press('Enter');
      const expected=sections.at(-1).blocks.flatMap(b=>b.spans).find(s=>s.kind==='link'&&s.text===linkName).target;
      assert.deepEqual(await page.evaluate(()=>calls),[[expected]]);
    }
  }
});

test('source sense reviews distinguish recorded etymologies from visible homograph sections', async t=>{
  const {verifySourceSense}=await import('./check-edition-record-owners.mjs');
  const page=await readerPage(t);
  async function mount(folder,sourceName,sourceHash,readerHash){
    const base=new URL('../../compiler/src/encoder/testdata/'+folder+'/',import.meta.url);
    const pinned=async(name,digest)=>{
      const bytes=await readFile(new URL(name,base));
      assert.equal(createHash('sha256').update(bytes).digest('hex'),digest);return bytes.toString();
    };
    const source=await pinned(sourceName,sourceHash), {entries:[entry]}=JSON.parse(await pinned('reader.json',readerHash));
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');window.Product=await import('/check-edition-text.js');
      const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,()=>{}));Product.expandArticleForInspection(main);
    },entry);
    return {source,entry,check:(section,text,etymology)=>verifySourceSense(page,entry,{heading:entry.language,code:entry.language_code,section,text,etymology})};
  }
  const zh=await mount('zh-estoire-etymology','raw.wikitext','19a98aad649fe37d6a7ac33042cc20499c2396765366f2025872170bbab736e3','ccc129ac9f8412da13267fb1378640397d0bc66c60496cca85c46685acf867af');
  const [first,second]=zh.source.split('===词源2===');
  assert.match(first,/===词源1===[\s\S]*?====名词====[\s\S]*?# \[\[历史\]\]\n# \[\[故事\]\]/);
  assert.match(second,/====名词====[\s\S]*?# \{\{alt form\|fro\|estoile\}\}/);
  for(const [id,text,origin] of [['名词','历史','词源1'],['名词','故事','词源1'],['名词_2','estoile的另一種寫法','词源2']])
    await assert.rejects(zh.check(id,text,origin),/Recorded source sense etymology differs/);
  const mg=await mount('mg-karbord-etymology210','page.raw.wikitext','a9fb9b05188db8235f0d1b9060bcac3d19e70239b460364be992a926c5e324e3','0f408c810ad6f1a1fbb1be9dfeff674eead240d2d7d4d65fc461fc11fdfc22da');
  const languages=mg.source.split('=={{=fa=}}==').slice(1);
  assert.equal(languages.length,2);assert.match(languages[0],/\{\{-etim-\}\}/);assert.doesNotMatch(languages[1],/\{\{-etim-\}\}/);
  for(const region of languages)assert.ok(region.includes('# [[fampiasana]], [[fampiharana]]'));
  await assert.rejects(mg.check('Anarana_iombonana','fampiasana, fampiharana','_Etimôlôjia'),/Recorded source sense etymology differs/);
  assert.equal((await mg.check('Anarana_iombonana_2','fampiasana, fampiharana',null)).etymology,null);
  // Keep the correct painted body and an identical owned gloss in the first region.
  // Removing only this reference must not be mistaken for explicit no-etymology.
  mg.entry.organization.lexemes[1].definitions=[];
  await assert.rejects(mg.check('Anarana_iombonana_2','fampiasana, fampiharana',null),/Missing or ambiguous source sense owner/);
  const sr=await mount('sr-ji-affix210','page.raw.wikitext','1634115535e388cc353290f2e56f638a0cb38d2910485b11f54d4fd459e62c61','edc6a9c827c0e53c3bb27a749dd9571609a1e5ffeba34687704776cf426e09be');
  const japanese=sr.source.split('{{-ja-}}')[1].split(/^----$/m)[0];
  for(const [sourceOrigin,pos,raw,section,text,anchor] of [
    [1,'Counter','# [[ordinal]] [[day]] of a [[month]]','Counter','ordinal day of a month','Etymology_1_2'],
    [3,'Noun','# [[sunlight]], [[sunshine]]','Noun_2','sunlight, sunshine','Etymology_3_2'],
  ]){
    const region=japanese.split('===Etymology '+sourceOrigin+'===')[1].split(/^===[^=\n]+===$/m)[0];
    assert.ok(region.split('===='+pos+'====')[1].includes(raw));
    assert.equal((await sr.check(section,text,anchor)).etymology,anchor);
    await assert.rejects(sr.check(section,text,anchor==='Etymology_3_2'?'Etymology_1_2':'Etymology_3_2'),/Recorded source sense etymology differs/);
  }
});


test('decomposed Vietnamese search opens the stored headword without changing its lookup identity',async t=>{
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const name='vietnamese.wikblb', title='mặt trời', input=title.normalize('NFD');
  const {source,index}=await openPublicationIndex(root,name,{size:3114,
    sha256:'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'});
  const member={source,...index,name,id:name}, views=collections([member]);
  assert.notEqual(input,title);
  assert.deepEqual(search(views,input,1).map(h=>[h.title,h.raw_key]),[[title,title]]);
  assert.deepEqual(search(views,'mat troi'),[],'do not strip accents');
  assert.equal(exact(views,{context:name,title:input}),null,'exact internal addresses stay literal');
  // Index-only collision control: a canonical peer must not replace a
  // literal key or consume its last result slot. No edition is created.
  const peer={...member,rows:[{title:input},{title}]};
  for(const key of [input,title])assert.equal(search(collections([peer]),key,1)[0].raw_key,key);
  const page=await readerPage(t), queries=[],reads=[];
  await page.exposeFunction('retainedSearch',async({type,args})=>{
    if(type==='state')return {settings:{historyLimit:0}};
    if(type==='list')return [{id:name,name,count:index.rows.length,...index.metadata}];
    if(type==='search'){
      queries.push(args.query);
      return {hits:search(views,args.query),hasDictionaries:true};
    }
    assert.equal(type,'read');reads.push(args.raw_key);
    return readEntry([member],args,(_,row)=>source.read(row.offset,row.length));
  });
  await page.addInitScript(()=>{window.Worker=class{
    async postMessage({id,type,args}){
      try{this.onmessage({data:{id,value:await window.retainedSearch({type,args})}});}
      catch(error){this.onmessage({data:{id,error:error.message}});}
    }
  };});
  await page.route('https://reader.test/app',async route=>route.fulfill({contentType:'text/html',
    body:await readFile(new URL('./index.html',import.meta.url))}));
  await page.goto('https://reader.test/app');
  const editor=page.getByRole('searchbox',{name:'Find a word'}), query='MẶT TR'.normalize('NFD');
  await editor.fill(query);
  // The initial empty query can also show this result, so wait for the edited
  // response rather than crediting a stale button.
  await page.waitForFunction(()=>document.querySelectorAll('#matches button').length===1);
  const open=page.getByRole('button',{name:'Open '+title,exact:true});
  assert.equal(await editor.inputValue(),query);
  assert.equal(queries.at(-1),query);
  await open.press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  await article.getByRole('heading',{level:1,name:title,exact:true}).waitFor();
  assert.equal(await article.locator('.entry-language').textContent(),'Vietnamese');
  assert.ok((await article.innerText()).includes('grian'));
  assert.deepEqual(reads,[title]);
});

test('Greek sigma variants find original record keys without changing the opened article',async t=>{
  const member=await verifiedGreekMember(), views=collections([member]), page=await readerPage(t);
  for(const [queries,title] of [[['γένοσ','ΓΈΝΟΣ'],'γένος'],[['ςυ','ΣΥ'],'συντομογραφία']]){
    for(const query of queries){
      const hits=search(views,query,1);
      assert.deepEqual(hits.map(h=>[h.title,h.raw_key,h.context,h.dictionary]),[[title,title,member.id,member.id]],query);
      assert.equal(exact(views,{title:query,context:member.id}),null,'internal link lookup stays literal');
      const entry=await readEntry([member],hits[0],(owner,row)=>owner.source.read(row.offset,row.length));
      await page.evaluate(async entry=>{
        const {renderEntry}=await import('/renderer.js');
        document.querySelector('main').replaceChildren(renderEntry(entry,()=>{}));
      },entry);
      const h=page.getByRole('heading',{level:1,name:title,exact:true});
      assert.equal(await h.innerText(),title);
      assert.ok(await h.isVisible());
      const noun=page.locator('main details[id="Ουσιαστικό"]');
      if(!await noun.evaluate(d=>d.open))await noun.locator(':scope > summary').press('Enter');
      // The second original record stores the meaning as a bullet, not a numbered definition.
      const gloss=title==='γένος'?'ένα σύνολο ανθρώπων':'σύντμηση μιας λέξης';
      assert.ok((await noun.innerText()).includes(gloss));
    }
  }
  assert.deepEqual(search(views,'γενοσ'),[],'preserve the source accent');
});

test('all seven Japanese affix senses in Serbian 日 retain their particular source origin',async t=>{
  const {verifySourceSense}=await import('./check-edition-record-owners.mjs'), page=await readerPage(t);
  const data=new URL('../../compiler/src/encoder/testdata/sr-ji-affix210/',import.meta.url);
  const pinned=async(name,sha)=>{
    const bytes=await readFile(new URL(name,data));assert.equal(createHash('sha256').update(bytes).digest('hex'),sha);
    return bytes.toString();
  };
  const japanese=(await pinned('page.raw.wikitext','1634115535e388cc353290f2e56f638a0cb38d2910485b11f54d4fd459e62c61')).split('{{-ja-}}')[1].split(/^----$/m)[0];
  const expected=[
    [['[[sun]]','sun'],['[[daytime]], [[daylight]]','daytime, daylight'],['[[day]]','day'],
      ['{{short for|ja|日本|tr=Nihon, Nippon|dot=:|sort=にち}} [[Japan]], [[Japanese]], [[Nippo-]]','Short for 日本 (Nihon, Nippon): Japan, Japanese, Nippo-'],
      ['{{short for|ja|日向国|tr=Hyūga-no-kuni|dot=:}} [[w:Hyūga Province|Hyūga Province]]','Short for 日向国 (Hyūga-no-kuni): Hyūga Province']],
    [['[[sun]]','sun'],['[[day]]','day']],
  ];
  const saved=JSON.parse(await pinned('reader.json','edc6a9c827c0e53c3bb27a749dd9571609a1e5ffeba34687704776cf426e09be')).entries[0];
  for(const [i,senses] of expected.entries()){
    const raw=japanese.split('===Etymology '+(i+1)+'===')[1].split(/^===[^=\n]+===$/m)[0].split('====Affix====')[1].split(/^=====/m)[0];
    assert.deepEqual(raw.split('\n').filter(s=>s.startsWith('# ')),senses.map(([w])=>'# '+w));
  }
  for(const entry of [saved,await openSerbianJapaneseDay()]){
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');window.Product=await import('/check-edition-text.js');
      const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,()=>{}));Product.expandArticleForInspection(main);
    },entry);
    for(const [i,senses] of expected.entries())for(const [,text] of senses){
      const witness={heading:'Јапански',code:'ja',section:i===0?'Affix':'Affix_2',text,etymology:'Etymology_'+(i+1)+'_2'};
      // Both retained outputs paint the gloss, including "sun" and "day" twice. The older
      // JSON lacks both lexical owners; matching pixels or page titles cannot replace them.
      const checked=verifySourceSense(page,entry,witness);
      if(entry===saved)await assert.rejects(checked,/Missing or ambiguous source sense owner/);
      else{
        assert.equal((await checked).etymology,witness.etymology);
        await assert.rejects(verifySourceSense(page,entry,{...witness,etymology:'Etymology_'+(2-i)+'_2'}),/Recorded source sense etymology differs/);
      }
    }
  }
});

async function hungarianExteriorEntry() {
  const dir=fileURLToPath(new URL('../../android/app/src/androidTest/assets/hu-klavulansav/',import.meta.url));
  const name='article-exterior.wikblb.xz', {source,index}=await openPublicationIndex(dir,name,{size:6664,
    sha256:'9430388199d6cc1c9ea8a48fba5123aaf5021fc1a3c4482416357b6aa87ac67c'});
  const m={source,...index,id:name,name},title='klavulánsav';
  return readEntry([m],exact(collections([m]),{title,context:name}),(owner,row)=>owner.source.read(row.offset,row.length));
}

test('Hungarian accessibility-only infobox text is not an unreachable painted range',async t=>{
  const entry=await hungarianExteriorEntry(),page=await readerPage(t);
  const label='Tooltip time to peak concentrations';
  await page.setViewportSize({width:360,height:800});
  await page.evaluate(async()=>{window.Product=Object.assign({},...await Promise.all([
    import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')]));});
  const [batch]=await page.evaluate(inspectBatch,{edition:'huwiktionary',entries:[entry]});
  assert.ifError(batch.error);
  const body=page.locator('.compiled-clipped-body').filter({hasText:label});
  assert.equal(await body.count(),1);
  assert.match(await body.ariaSnapshot(),/Tooltip time to peak concentrations/);
  const included=()=>page.evaluate(label=>Array.from(Product.articleGeometryText(document.querySelector('main')),
    node=>node.data).includes(label),label);
  assert.equal(await included(),false);
  const scroll=await page.evaluate(inspectScroll);
  assert.ok(scroll.outsideNodes>0);
  assert.equal(scroll.reachableNodes,scroll.outsideNodes);
  // Both independent CSS clips hide the semantic body. Removing just the
  // class's clip-path is not enough to expose it; removing both really is.
  await body.evaluate(el=>{el.style.clipPath='none';el.style.overflow='visible';});
  assert.equal(await included(),false);
  await body.evaluate(el=>{el.style.clip='auto';});
  assert.equal(await included(),true);
  assert.ok((await page.evaluate(inspectScroll)).outsideNodes>scroll.outsideNodes);
});

test('the Hungarian Reader keeps the addressed heading on screen, not the middle of its definition list',async t=>{
  const entry=await hungarianExteriorEntry();
  const section=entry.sections.find(s=>s.title==='Alkalmazási területek');
  assert.equal(section.anchor,'Alkalmazási_területek');
  const page=await readerPage(t);
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:240});
    const result=await page.evaluate(async({entry,primary})=>{
      const {renderEntry,revealFragment}=await import('/renderer.js'),main=document.querySelector('main');
      main.replaceChildren(renderEntry(entry,()=>{}, {collapseOtherSections:true}));
      await document.fonts.ready;
      const section=document.getElementById(primary);
      section.open=false; // The reader may close a meaning section manually.
      const closed=!section.open, found=revealFragment(main,primary),summary=section.querySelector(':scope > summary');
      const {top,bottom}=summary.getBoundingClientRect();
      return {closed,found,opened:section.open,focused:document.activeElement===section,
        sectionHeight:section.getBoundingClientRect().height,top,bottom,viewport:innerHeight};
    },{entry,primary:section.anchor});
    assert.ok(result.closed && result.found && result.opened && result.focused,JSON.stringify(result));
    if(width===360)assert.ok(result.sectionHeight>result.viewport);
    assert.ok(result.top>=-1 && result.bottom<=result.viewport+1,JSON.stringify({width,...result}));
  }
});

test('Hungarian source fragment review distinguishes all nine explicit IDs from generated headings',async t=>{
  const entry=await hungarianExteriorEntry();
  const {verifySourceHeadingFragment}=await import('./check-edition-record-owners.mjs');
  const source=new URL('../../compiler/tools/testdata/hu-klavulansav158/',import.meta.url);
  const pairs=[];
  for(const [name,sha] of [
    ['raw.wikitext','ea973f4c09b17622b52bdccd838a2c782f8a9fea9286b1d33b05766e717cc0bd'],
    ['expanded.wikitext','50a9f702730d1c36a72a4736383c782c55dd2cfd71a953b28055cdeaa800a824']]){
    const bytes=await readFile(new URL(name,source));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),sha);
    pairs.push([...bytes.toString().matchAll(/^<span id="([^"]+)"><\/span>\n=== (.+) ===$/gmu)].map(m=>[m[1],m[2]]));
  }
  assert.equal(pairs[0].length,9);
  assert.deepEqual(pairs[1],pairs[0]);
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    window.Product=Object.assign({},await import('/renderer.js'),await import('/check-edition-text.js'));
    document.querySelector('main').replaceChildren(Product.renderEntry(entry,()=>{},{}));
    await document.fonts.ready;
  },entry);
  for(const width of [360,900]){
    await page.setViewportSize({width,height:500});
    for(const [fragment,label] of pairs[0]){
      const section=label.replaceAll(' ','_'), w={heading:'Unclassified',code:'',section,label,fragment};
      // On the retained Writer member the generated section destination works,
      // but it is not the independent, hyphenated/lowercase authored address.
      const ok=await verifySourceHeadingFragment(page,entry,{...w,fragment:section});
      assert.ok(ok.reached && ok.focused && ok.visible);
      await assert.rejects(verifySourceHeadingFragment(page,entry,w),/Missing or ambiguous source fragment/);
    }
    const w={heading:'Unclassified',code:'',section:'Rezisztencia',label:'Rezisztencia',fragment:'Összegzés'};
    await assert.rejects(verifySourceHeadingFragment(page,entry,w),/did not focus the visible heading/);
  }
});

test('the retained Yiddish DPRP record does not invent a destination from its empty section anchor', async t=>{
  const file=new URL('./testdata/yi-named-font/tog.dpr',import.meta.url),bytes=await readFile(file);
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'351046ab2224cd239539115b2b6b7a43bcf8377265c56b90e1f6b3a6d1b03f26');
  const current=decode(bytes,{kind:'language',title:'טאָג',language_code:'',language:'Unclassified'});
  assert.equal(current.presentation_version,'DPRP');
  assert.deepEqual(current.sections.map(s=>[s.title,s.anchor,s.anchor_fallback]),[['Unclassified','','']]);
  const legacy=JSON.parse(await readFile(new URL('./native-ui/tests/supplemental-ecole.json',import.meta.url)));
  assert.equal(legacy.presentation_version,'DPR2');
  const page=await readerPage(t);
  for(const [entry,label,reachable] of [[legacy,'Supplemental',true],[current,'Unclassified',false]]){
    const {legacyFragmentRank}=await import('./heading-addresses.js');
    assert.equal(legacyFragmentRank(entry,id=>id===label),reachable?2:0);
    const seen=await page.evaluate(async({entry,label})=>{
      const {renderEntry,revealFragment}=await import('/renderer.js'),root=document.querySelector('main');
      root.replaceChildren(renderEntry(entry,()=>{}));
      const before=document.activeElement,found=revealFragment(root,label);
      return {found,ids:[...root.querySelectorAll('[id]')].filter(el=>el.id===label).length,
        moved:before!==document.activeElement,title:root.querySelector('h1').textContent};
    },{entry,label});
    assert.deepEqual(seen,{found:reachable,ids:Number(reachable),moved:reachable,title:entry.title});
  }
});

test('Serbian source body addresses reach the right rendered meaning or translation, not just a matching heading',async t=>{
  const {readAmerica,oracle}=await import('./source-anchor-fixtures.mjs');
  const {verifySourceBodyFragment}=await import('./check-edition-record-owners.mjs');
  const dir=new URL('../../compiler/tools/testdata/sr-wmf5-america/',import.meta.url);
  const html=await readFile(new URL('get.html',dir));
  const receipt=JSON.parse(await readFile(new URL('get-receipt.json',dir))).sources[0];
  assert.equal(receipt.final_url,'https://sr.wiktionary.org/w/index.php?title=America&oldid=711271&useskin=vector-2022');
  assert.equal(createHash('sha256').update(html).digest('hex'),receipt.sha256);
  const page=await readerPage(t);
  // Read the original IDs and their direct text out of the reference DOM. A
  // quotation in the meaning's nested list does not name the destination.
  const witnesses=await page.evaluate(html=>{
    const doc=new DOMParser().parseFromString(html,'text/html'), rows=[];
    let heading,section;
    for(const el of doc.querySelectorAll('.mw-parser-output :is(h2,h3,h4,h5,h6,li.senseid[id],div.NavHead[id])')){
      if(el.tagName[0]==='H'){section=el.id;if(el.tagName==='H2')heading=el.id;continue;}
      if(!el.matches('li.senseid,div.NavHead') || heading!=='Енглески')continue;
      const copy=el.cloneNode(true);copy.querySelectorAll('ol,ul,dl').forEach(list=>list.remove());
      rows.push({heading,code:'en',section,fragment:el.id,kind:el.tagName==='LI'?'definition':'paragraph',text:copy.textContent.trim()});
    }
    return rows;
  },html.toString('utf8'));
  assert.deepEqual(witnesses.map(w=>[w.fragment,w.section,w.kind,w.text]),[
    ['Енглески:_Q828','Властита_именица','definition','The Americas.'],
    ['Енглески:_Q30','Властита_именица','definition','The United States of America.'],
    ['Translations-Q30','Translations','paragraph','United States of America — see United States of America'],
    ['Translations-Q828','Translations','paragraph','Americas — see Americas'],
  ]);
  const mount=async entry=>page.evaluate(async entry=>{
    window.Product=Object.assign({},await import('/renderer.js'),await import('/check-edition-text.js'));
    document.querySelector('main').replaceChildren(Product.renderEntry(entry,()=>{},{}));await document.fonts.ready;
  },entry);
  for(const branch of ['candidate','baseline']){
    const {entry}=await readAmerica(branch);assert.equal(entry.title,oracle.title);
    for(const width of [390,1000]){
      await page.setViewportSize({width,height:600});await mount(entry);
      for(const w of witnesses){
        if(branch==='baseline')await assert.rejects(verifySourceBodyFragment(page,entry,w),/Missing or ambiguous source body destination/);
        else {
          const starting=await page.evaluate(section=>{
            const fold=document.getElementById(section);fold.open=false;
            fold.querySelector(':scope > summary').focus();return [scrollX,scrollY];
          },w.section);
          const result=await verifySourceBodyFragment(page,entry,w);
          assert.equal(result.text.trim(),w.text);
          assert.ok(result.focused && result.visible);
          assert.deepEqual(await page.evaluate(section=>{
            const fold=document.getElementById(section);
            return [fold.open,document.activeElement===fold.querySelector(':scope > summary'),scrollX,scrollY];
          },w.section),[false,true,...starting]);
        }
      }
    }
    if(branch==='candidate'){
      // Same number of IDs, same visible text and links in the same section,
      // but the IDs are swapped between the two translation paragraphs.
      const [a,b]=witnesses.slice(2);
      await page.evaluate(([a,b])=>{
        const first=document.getElementById(a),second=document.getElementById(b);
        first.id=b;second.id=a;
      },[a.fragment,b.fragment]);
      await assert.rejects(verifySourceBodyFragment(page,entry,a),/Source body text differs/);
    }
  }
});

async function checkInflectionLinkBack(t,fromWidth,toWidth,fromHeight=600,toHeight=600,scrollAway=false){
  const base=new URL('../tests/fixtures/',import.meta.url);
  const contract=JSON.parse(await readFile(new URL('bew-pisany-contract01.json',base)));
  const name=contract.member_relative;
  const {source,index}=await openPublicationIndex(fileURLToPath(new URL('bew-pisany/',base)),name,
    {size:contract.member.bytes,sha256:contract.member.sha256});
  const {page,article,reads,lookups}=await oneRecordBack(t,source,{...index,id:name,name},'pisany');
  await page.setViewportSize({width:360,height:600});
  const table=article.locator('table').filter({hasText:contract.expected.caption_text});
  await table.locator('caption button').press('Enter');
  // Select a real, initially off-screen dictionary link. Capture its occurrence
  // rather than identifying it only by a name shared by several grammatical cells.
  const ordinal=await table.evaluate(el=>{
    const clip=el.closest('.table-scroll').getBoundingClientRect();
    return [...el.querySelectorAll('a')].findIndex(a=>a.getClientRects().length && a.getBoundingClientRect().left>clip.right);
  });
  assert.ok(ordinal>=0,'expected a link beyond the right edge at 360px');
  const link=table.locator('a').nth(ordinal);
  const position=()=>link.evaluate(a=>{
    const port=a.closest('.table-scroll'),edge=port.getBoundingClientRect().left+port.clientLeft;
    const r=a.getBoundingClientRect();
    const x=(r.left+r.right)/2,y=(r.top+r.bottom)/2;
    return {offset:port.scrollLeft,inside:r.left>=edge-1 && r.right<=edge+port.clientWidth+1,
      exposed:a.contains(document.elementFromPoint(x,y)),centerY:Math.round(y),scrollY,href:a.getAttribute('href')};
  });
  await page.setViewportSize({width:fromWidth,height:fromHeight});
  await link.focus();
  if(fromHeight!==toHeight)await link.evaluate(a=>a.scrollIntoView({block:'center',inline:'nearest',behavior:'instant'}));
  if(scrollAway)await page.evaluate(()=>window.scrollTo({top:0,behavior:'instant'}));
  const before=await position();
  if(fromHeight!==toHeight)assert.equal(before.exposed,!scrollAway,JSON.stringify(before));
  assert.ok(before.inside);
  assert.equal(before.offset>0,fromWidth===360);
  await page.evaluate(()=>window.revisitWord()); // another real read of the one installed key
  await page.setViewportSize({width:toWidth,height:toHeight});
  await article.getByRole('button',{name:'Back',exact:true}).press('Enter');
  await page.waitForFunction(()=>document.activeElement?.matches('.table-scroll a'));
  assert.ok(await link.evaluate(a=>document.activeElement===a));
  const after=await position();
  assert.equal(after.href,before.href);
  if(fromHeight!==toHeight)assert.equal(after.exposed,!scrollAway,JSON.stringify({fromHeight,toHeight,before,after}));
  if(scrollAway)assert.equal(after.scrollY,before.scrollY);
  assert.ok(after.inside,JSON.stringify({fromWidth,toWidth,before,after}));
  if(fromWidth===toWidth)assert.equal(after.offset,before.offset);
  else assert.equal(after.offset>0,toWidth===360);
  await page.keyboard.press('Enter');
  await page.getByText('Word is not installed in this dictionary.',{exact:true}).waitFor();
  assert.deepEqual(lookups,[[decodeURIComponent(before.href.slice(1)),undefined]]);
  assert.deepEqual(reads,['pisany','pisany','pisany']);
}

test('Back keeps the focused Betawi inflection link inside its horizontal scrollport',t=>checkInflectionLinkBack(t,360,360));
for(const [from,to] of [[900,360],[360,900]]){
  test(`Back after resize ${from} to ${to} keeps the Betawi inflection link visible`,t=>checkInflectionLinkBack(t,from,to));
}
test('Back exposes the same focused link in the shorter reading window',t=>checkInflectionLinkBack(t,900,360,800,280));
test('Back respects an intentional scroll away from the focused link across a resize',t=>checkInflectionLinkBack(t,900,360,280,240,true));

test('narrow citations keep literal URL components and following English words legible without changing link owners',async t=>{
  const {buildIndex,RawSource}=await import('./blob.js');
  const raw=await readFile(new URL('../../android/app/src/debug/assets/English.wikblb',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'1388760245fdfc7aaadebe1770415f44cf26e391811abae8d62b4044528b4ee3');
  const source=new RawSource(new Blob([raw])),member={...await buildIndex(source),id:'en',name:'English'};
  const page=await readerPage(t);
  await page.setViewportSize({width:360,height:800});
  for(const title of ['April','floccinaucinihilipilification']){
    const entry=await readEntry([member],{dictionary:'en',title},(_,r)=>source.read(r.offset,r.length));
    const blocks=entry.sections.flatMap(s=>s.blocks);
    const run=blocks.flatMap(b=>b.spans??[]).find(s=>s.kind==='external_link'&&
      (title==='April'?s.target.startsWith('https://web.archive.org/web/20250429123039/'):s.target.startsWith('http://books.google.com/books?id=raN6AAAAIAAJ')));
    assert.ok(run);
    const names=blocks.flatMap(b=>b.spans??[]).filter(s=>s.kind==='external_link'&&s.target===run.target).map(s=>s.text);
    assert.equal(names.join(''),run.target);
    const result=await page.evaluate(async({entry,href,names})=>{
      const {renderEntry}=await import('/renderer.js');
      const {expandArticleForInspection}=await import('/check-edition-text.js');
      const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,()=>{},{allowImages:false}));
      expandArticleForInspection(main);await document.fonts.ready;
      const links=[...main.querySelectorAll('a')].filter(a=>a.getAttribute('href')===href);
      function lines(root,word){
        const from=root.textContent.indexOf(word),to=from+word.length;
        if(from<0)throw Error('Missing text: '+word);
        const walk=document.createTreeWalker(root,NodeFilter.SHOW_TEXT),range=document.createRange();
        let i=0;
        while(walk.nextNode()){
          const n=walk.currentNode,j=i+n.length;
          if(i<=from&&from<j)range.setStart(n,from-i);
          if(i<to&&to<=j){range.setEnd(n,to-i);break;}
          i=j;
        }
        if(range.toString()!==word)throw Error('Changed text: '+word);
        return new Set([...range.getClientRects()].filter(r=>r.height&&r.width).map(r=>r.top)).size;
      }
      const selection=getSelection(),copy=links.map(link=>{
        const range=document.createRange();range.selectNodeContents(link);selection.removeAllRanges();selection.addRange(range);
        return selection.toString();
      });
      selection.removeAllRanges();
      const text=links.map(a=>a.textContent);
      const body=links[0].closest('.body');
      const filename='en-us-floccinaucinihilipilification.ogg';
      const audioLinks=[...main.querySelectorAll('a')].filter(a=>a.getAttribute('href')==='#'+encodeURIComponent('File:'+filename));
      return {text,copy,lines:lines(links[0],names.length===1?'org':'com'),
        passage:names.length>1?lines(body,'They'):null,
        audio:names.length>1?{labels:audioLinks.map(a=>a.textContent),lines:lines(audioLinks[1],'file'),
          joined:audioLinks[1].parentElement.textContent.includes(filename+'(file)')}:null,
        // Ordinary labeled references adjacent to one another are not a displayed URL.
        other:[...main.querySelectorAll('a')].filter(a=>a.textContent==='page ').map(a=>a.querySelectorAll('wbr').length)};
    },{entry,href:run.target,names});
    assert.deepEqual(result.text,names);
    assert.deepEqual(result.copy,names);
    assert.equal(result.lines,1,title+' domain component');
    if(names.length>1){
      assert.equal(result.passage,1,'The ordinary word after the split styled URL');
      assert.deepEqual(result.audio,{labels:['en-us-floccinaucinihilipilification.ogg','file'],lines:1,joined:true});
      assert.ok(result.other.length && result.other.every(n=>n===0));
    }
    for(const label of new Set(names)){
      const loc=page.getByRole('link',{name:label,exact:true}).and(page.locator('a[href='+JSON.stringify(run.target)+']'));
      assert.equal(await loc.count(),names.filter(n=>n===label).length);
    }
  }
});

test('Japanese day-counter table renders the expanded source readings and links in their own spanned cells',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/testdata/sr-ji-affix210/page.expanded.wikitext',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'c042ac0556b81424befbc42f554eee90b2b549dfc59db9bf4116563b0a83bea0');
  // In this retained expansion each physical line is one cell. Only the
  // selected table uses this oracle; this is not a general wikitext parser.
  const table=raw.toString().split('=====See also=====\n')[1].split('|}')[0];
  const rows=table.split('\n|-\n').slice(1).map(row=>row.trimEnd().split('\n').map(line=>{
    assert.match(line,/^[!|]/);
    const links=[...line.matchAll(/\[\[([^|\]]+)\|[^\]]*\]\]/gu)];
    const readings=Array.from(line.matchAll(/<ruby>([^<>]+)<rp>\(<\/rp><rt>([^<>]+)<\/rt><rp>\)<\/rp><\/ruby>/gu),m=>{
      const target=links.find(l=>m.index>l.index && m.index+m[0].length<=l.index+l[0].length)?.[1]??null;
      return [m[1],m[2],target,target];
    });
    assert.equal(readings.length,(line.match(/<ruby>/gu)??[]).length);
    return [line[0]==='!'?'TH':'TD',+(line.match(/^[!|]\s*colspan=(\d+)/u)?.[1]??1),
      +(line.match(/^[!|]\s*rowspan=(\d+)/u)?.[1]??1),readings];
  }));
  assert.deepEqual([rows.length,rows.flat().length,rows.flat().reduce((n,c)=>n+c[3].length,0)],[8,66,94]);
  const entry=await openSerbianJapaneseDay(), page=await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    window.followed=[];
    document.querySelector('main').replaceChildren(renderEntry(entry,(...target)=>window.followed.push(target),
      {collapseOtherSections:false,allowAudio:false,allowImages:false}));
  },entry);
  const grid=page.locator('details#See_also > .table-scroll > table');
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:780});
    assert.equal(await grid.isVisible(),true);
    const actual=await grid.evaluate(table=>Array.from(table.rows,row=>Array.from(row.cells,cell=>[
      cell.tagName,cell.colSpan,cell.rowSpan,Array.from(cell.querySelectorAll('ruby'),ruby=>{
        const base=ruby.querySelector('.compiled-ruby-base'),reading=ruby.querySelector('rt');
        function destination(el) {
          const link=el.querySelector('a[href]')??el.closest('a[href]');
          return link&&decodeURIComponent(link.getAttribute('href').slice(1));
        }
        return [base.textContent,reading.textContent,destination(base),destination(reading)];
      })
    ])));
    assert.deepEqual(actual,rows);
    const reading=grid.locator('tr').nth(2).locator('td').nth(1).getByRole('link',{name:'ふつ',exact:true});
    await reading.focus();
    assert.equal(await reading.evaluate(a=>a===document.activeElement&&a.getBoundingClientRect().width>0),true);
    await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.followed.splice(0)),[['二日#Јапански']]);
  }
});

test('Macedonian aller disclosure keeps the retained conjugation cells and links keyboard-accessible',async t=>{
  const qt=await readFile(new URL('../tests/fixtures/mk-aller-caption.expected.qz',import.meta.url));
  const sha=bytes=>createHash('sha256').update(bytes).digest('hex');
  assert.equal(sha(qt),'1ff368babb026e0eac86a0cf6151e800f74fb0be18505ea3e7c841f3f508fd3f');
  const raw=inflateSync(qt.subarray(4),{maxOutputLength:426058});
  assert.deepEqual([qt.readUInt32BE(),raw.length,sha(raw)],[426058,426058,'deac77542e07accf7f7fe600357348a054d013648b980996b60f9039e665079d']);
  const ref=JSON.parse(raw), grid=ref.sections[4].blocks[32].table;
  const bytes=await readFile(new URL('../../android/app/src/androidTest/assets/mk-caption/aller.dpr',import.meta.url));
  assert.equal(sha(bytes),'5a9c68c51bf556afa18a69e677a0def0c2875d70eae0ebbfa780e9b464b820b0');
  const entry=decode(bytes,{kind:'language',title:'aller',language:'Француски',language_code:'fr'});
  // The stock renderer elides a whitespace-only edge span. Otherwise keep
  // every character, and compare literal hrefs (including local note IDs).
  const text=runs=>{const value=runs.map(s=>s.text+s.trail).join('');return value.trim()?value:'';};
  const href=s=>s.target_fragment==null ? '#'+encodeURIComponent(s.target.replace(/^#/,'')) :
    '#'+(s.target?encodeURIComponent(s.target)+'#':'')+encodeURIComponent(s.target_fragment);
  const expected=grid.rows.map(r=>r.cells.map(c=>[c.header?'TH':'TD',c.colspan,c.rowspan,text(c.spans),
    c.spans.filter(s=>s.kind==='link').map(href)]));
  assert.deepEqual([expected.length,expected.flat().length,expected.flat().reduce((n,c)=>n+c[4].length,0)],[27,125,65]);
  const page=await readerPage(t);
  await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    window.followed=[];
    document.querySelector('main').replaceChildren(renderEntry(entry,target=>window.followed.push(target),
      {collapseOtherSections:false,allowAudio:false,allowImages:false}));
  },entry);
  const table=page.locator('table').filter({has:page.locator('caption .table-caption-disclosure')});
  const button=table.getByRole('button');
  for (const width of [360,900]) {
    await page.setViewportSize({width,height:720});
    assert.equal(await button.getAttribute('aria-expanded'),'false');
    assert.equal(await button.innerText(),grid.caption_disclosure.expand_label);
    assert.match(await table.locator('caption').innerText(),/Коњугација на глаголот aller/u);
    assert.equal(await table.getByRole('row').count(),0);
    await button.focus();await page.keyboard.press('Tab');
    assert.equal(await table.locator('tbody :focus').count(),0);
    await button.focus();await page.keyboard.press('Enter');
    assert.equal(await button.getAttribute('aria-expanded'),'true');
    assert.equal(await button.innerText(),grid.caption_disclosure.collapse_label);
    assert.equal(await table.getByRole('row').count(),27);
    const actual=await table.evaluate(el=>Array.from(el.rows,r=>Array.from(r.cells,c=>[c.tagName,c.colSpan,c.rowSpan,c.textContent,
      Array.from(c.querySelectorAll('a[href]'),a=>a.getAttribute('href'))])));
    assert.deepEqual(actual,expected);
    const person=table.locator('tr').nth(8).getByRole('link',{name:'vont',exact:true});
    await person.focus();
    const focus=await person.evaluate(link=>{
      const port=link.closest('.table-scroll'), box=port.getBoundingClientRect(), rect=link.getBoundingClientRect();
      return {active:link===document.activeElement, inView:rect.right>Math.max(box.left,0) &&
        rect.left<Math.min(box.right,innerWidth) && rect.bottom>0 && rect.top<innerHeight,
        overflow:port.scrollWidth-port.clientWidth,offset:port.scrollLeft};
    });
    assert.ok(focus.active&&focus.inView,`Focused last person is clipped at ${width}px: ${JSON.stringify(focus)}`);
    if (width===360) assert.ok(focus.overflow>0&&focus.offset>0,'Wide table did not reveal its last column');
    await page.keyboard.press('Enter');
    assert.deepEqual(await page.evaluate(()=>window.followed.splice(0)),['vont']);
    await button.focus();await page.keyboard.press('Space');
    assert.equal(await button.evaluate(b=>document.activeElement===b),true);
    assert.equal(await table.getByRole('row').count(),0);
  }
});

async function checkLearnCard(t,hit,word,size,meaning){
  const page=await readerPage(t,{app:true,setup:p=>p.addInitScript(({hit,word,size})=>{
    // Read-only fixture connection. The card, clue, activation and accessible
    // name come from stock app.js, not a replacement view.
    window.Worker=class {
      postMessage({id,type,args}){
        let value,error;
        if(type==='state')value={history:[hit],settings:{randomPool:'history'}};
        else if(type==='list')value=[{id:hit.dictionary,language:word.language,count:1,bytes:size}];
        else if(type==='search')value=args?.includeCollectionState?{hits:[],hasDictionaries:true}:[];
        else if(type==='read'&&args.title===hit.title&&args.dictionary===hit.dictionary)value=word;
        else if(type!=='saveState')error='Unexpected request '+type;
        queueMicrotask(()=>this.onmessage({data:{id,value,error}}));
      }
    };
  },{hit,word,size})});
  for(const width of [360,900]){
    await page.setViewportSize({width,height:700});
    await page.getByRole('button',{name:'Learn',exact:true}).click();
    const hidden=page.getByRole('button',{name:hit.title+'. Reveal meaning',exact:true});
    await hidden.focus();await page.keyboard.press('Enter');
    const shown=page.getByRole('button',{name:hit.title+'. '+meaning+'. Hide meaning',exact:true});
    assert.equal(await shown.getAttribute('aria-expanded'),'true');
    assert.equal(await shown.locator('p').innerText(),meaning);
    assert.ok(await shown.evaluate(el=>el===document.activeElement && el.clientWidth>0 && el.clientHeight>0));
    await page.keyboard.press('Space');
    assert.equal(await hidden.getAttribute('aria-expanded'),'false');
  }
  return page;
}

test('stock Learn reveals the Chinese edition’s table-only Japanese meaning from the original Writer record', async t => {
  const name='zh-tabiji-typed-ruby.wikblb', root=fileURLToPath(new URL('../../android/app/src/test/resources/',import.meta.url));
  const {index,source}=await openPublicationIndex(root,name,{size:1852,sha256:'5a674511ec65701532d90c002e9285d76dcbe806c050a488c463b79a24bfcce4'});
  const member={...index,name,id:name}, views=collections([member]);
  const [hit]=search(views,'たびぢ',1);
  const word=await readEntry([member],hit,(_member,row)=>source.read(row.offset,row.length));
  // Android's retained test asserts the ruby fallback against these Writer bytes.
  const meaning='對於 たびぢ 的發音和釋義，請參見下方詞條。 · 【旅路（たびじ）】 · [名词] (詩歌) 旅途，旅程 · (本詞條「たびぢ (tabidi)」是上方詞條的歷史假名表記。)';
  await checkLearnCard(t,hit,word,1852,meaning);
});

test('stock Learn reveals cow rather than just the Cherokee dictionary headword C',async t=>{
  const name='1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6.wikblb.xz';
  const root=fileURLToPath(new URL('./testdata/chr-redirect/',import.meta.url));
  const {index,source}=await openPublicationIndex(root,name,{size:8928,sha256:'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a'});
  const member={...index,id:'unclassified',name:'chrwiktionary-20261001-'+name},views=collections([member]);
  const hit=exact(views,{context:member.id,title:'C'});
  const word=await readEntry([member],hit,async(_,row)=>{
    assert.deepEqual([row.offset,row.length],[151,153]);
    const bytes=await source.read(row.offset,row.length);
    assert.equal(createHash('sha256').update(bytes).digest('hex'),'3317d14e10433812b64b1f1c44464c630010f0e7474d02c008b0d62d8ed5c61d');
    return bytes;
  });
  await checkLearnCard(t,hit,word,8928,'C · cow');
});

test('Hungarian study card stops at the native limit while Read retains the whole definition',async t=>{
  const root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/hu-klavulansav/',import.meta.url));
  const name='article-exterior.wikblb.xz',size=6664;
  const {source,index}=await openPublicationIndex(root,name,{size,sha256:'9430388199d6cc1c9ea8a48fba5123aaf5021fc1a3c4482416357b6aa87ac67c'});
  const member={...index,id:name,name},[hit]=search(collections([member]),'klavulánsav',1);
  const word=await readEntry([member],hit,(_,row)=>source.read(row.offset,row.length));
  const def=word.sections.flatMap(s=>s.blocks).find(b=>b.kind==='definition');
  const full=def.spans.map(s=>s.text+s.trail).join('').trim();
  assert.equal(full.length,534);
  assert.equal(createHash('sha256').update(full).digest('hex'),'840435d6668db3ed6f8fde7d35f92bd903de6d0e816be32429d371975f0a6c16');
  const page=await checkLearnCard(t,hit,word,size,full.slice(0,420));
  await page.getByRole('button',{name:hit.title+'. Reveal meaning',exact:true}).press('Enter');
  await page.locator('.practice').getByRole('button',{name:'Read',exact:true}).click();
  const article=page.getByRole('article',{name:'Dictionary entry'});
  const meaning=article.locator('.definition').filter({hasText:full});
  await meaning.waitFor({state:'visible',timeout:5000});
  assert.ok((await meaning.innerText()).includes(full),'Reading lost the tail present in the Writer record');
});

async function savedSelectionPage(t,members,saved,listed,reads,history=[],setupState){
  return readerPage(t,{app:true,setup:async p=>{
    await p.exposeFunction('readSelected',input=>readEntry(members,input,async(m,r)=>{
      reads.push([m.id,r.raw_key??r.title]);
      return m.source.read(r.offset,r.length);
    },{restoreSelection:true}));
    if(setupState)await setupState(p);
    await p.addInitScript(({saved,listed,history})=>{
      const StateWorker=window.Worker;window.saves=[];
      window.Worker=class {
        async postMessage({id,type,args}){
          let value,error;
          try {
            if(type==='list')value=listed;
            else if(type==='state')value=window.statePort?await window.statePort(type,{saved,history},StateWorker):{saved,history};
            else if(type==='saveState'){if(window.statePort)await window.statePort(type,args,StateWorker);window.saves.push(args);value=true;}
            else if(type==='search')value=args.includeCollectionState?{hits:[],hasDictionaries:true}:[];
            else if(type==='read')value=await window.readSelected(args);
            else throw Error('Unexpected request '+type);
          }catch(e){error=e.message;}
          queueMicrotask(()=>this.onmessage({data:{id,value,error}}));
        }
      };
    },{saved,listed,history});
  }});
}


test('Saved refuses a stale dated alias without reading it, then opens the surviving Cherokee word by keyboard',async t=>{
  const members=await retainedCherokeeMembers();
  const hit=exact(collections(members),{context:'english',title:'Abandon'});
  assert.equal(hit.raw_key,'1\tAbandon');
  // Stale persisted metadata only: no bytes are claimed for the later date.
  members.push({id:'other-date',name:members[0].name.replace('20261001','20261002'),metadata:members[0].metadata});
  const reads=[], page=await savedSelectionPage(t,members,[{...hit,context:'other-date'},hit],
    [{id:hit.context,count:69,language:hit.language}],reads);
  await page.setViewportSize({width:360,height:700});
  await page.getByRole('button',{name:'Saved',exact:true}).click();
  const open=page.getByRole('button',{name:'Open Abandon',exact:true});
  assert.equal(await open.count(),2);
  await open.first().press('Enter');
  await page.waitForFunction(()=>document.querySelector('#status').textContent.includes('Alias selection belongs to a different dictionary'));
  assert.deepEqual(reads,[]);
  assert.equal(await open.first().evaluate(b=>b===document.activeElement),true);
  assert.equal(await page.evaluate(()=>window.saves.length),0);
  await page.keyboard.press('Tab');await page.keyboard.press('Enter');
  await page.waitForFunction(()=>document.querySelectorAll('button[aria-label="Open Abandon"]').length===1);
  assert.equal(await page.evaluate(()=>document.activeElement.getAttribute('aria-label')),'Remove Abandon');
  await page.keyboard.press('Shift+Tab');await page.keyboard.press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  await article.getByRole('heading',{name:'abandon',exact:true}).waitFor({state:'visible',timeout:5000});
  assert.deepEqual(reads,[['aliases','1\tAbandon'],['english','abandon']]);
  assert.equal(await article.evaluate(a=>a===document.activeElement),true);
  assert.deepEqual(await page.evaluate(()=>window.saves.at(-1).saved.map(item=>item.context)),['english']);
});

test('native article bridge defers release when replacing a focused word widget triggers blur',async t=>{
  const name='supplemental.wikblb';
  const {source,index}=await openPublicationIndex(fileURLToPath(new URL('../tests/fixtures/',import.meta.url)),
    name,{size:263,sha256:'65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c'});
  const member={...index,id:'supplemental',name}, hit=exact(collections([member]),{title:'Annexe:école'});
  const entry=await readEntry([member],hit,(_,r)=>source.read(r.offset,r.length));
  const page=await readerPage(t);
  const readBridge=await readFile(new URL('./native-ui/entry.mjs',import.meta.url));
  await page.route('https://reader.test/native-ui/entry.mjs',route=>route.fulfill({contentType:'text/javascript',body:readBridge}));
  const result=await page.evaluate(async record=>{
    const {mountDecodedEntry}=await import('/native-ui/entry.mjs');
    const host=document.querySelector('main'), search=document.createElement('input');
    document.body.append(search);
    const log=[];
    // ABI boundary only: do not emulate the Rust layout or infer it ran. Chromium
    // owns the focused widget, its removal, synchronous blur, and subsequent focus.
    const abi={mountArticle(parent,json){
      const button=document.createElement('button');button.textContent=JSON.parse(json).title;parent.append(button);
      return {showPage(){
        log.push('enter');parent.replaceChildren(document.createElement('button'));log.push('leave');
      },free(){log.push('free');parent.replaceChildren();}};
    }};
    const article=mountDecodedEntry(abi,host,record,{width:360,height:240,onLink(){throw Error('unexpected navigation');}});
    const word=host.firstChild;word.focus();const initial=document.activeElement.textContent;
    word.addEventListener('blur',()=>{log.push('blur');article.dispose();search.focus();},{once:true});
    article.showPage(360,240,1);
    article.dispose();
    return {log,initial,focused:document.activeElement===search,remaining:host.childElementCount};
  },entry);
  assert.deepEqual(result,{log:['enter','blur','leave','free'],initial:'Annexe:école',focused:true,remaining:0});
});

test('retained Serbian аверз keeps its visible positional arguments open for edition review',async t=>{
  const root=new URL('../../compiler/src/encoder/testdata/sr-naslov-owner/',import.meta.url);
  const pinned=async(name,digest)=>{
    const raw=await readFile(new URL(name,root));
    assert.equal(createHash('sha256').update(raw).digest('hex'),digest);
    return raw.toString('utf8');
  };
  const [source,expanded,reply]=await Promise.all([
    pinned('page.raw.wikitext','07e97d6f54d6f2747a9002c94db0da690dd679a36757052d084066aff4855580'),
    pinned('page.expanded.wikitext','48b1383ee38454d081f811b7a4ae675de5e6ba740ca088b5b18a6da56b62665b'),
    pinned('reader.json','40dca62ccabdea6b229b98bb01818dd1c75742fa61d024906be2d97bef979210')
  ]);
  const meaning=await pinned('../../../../tools/testdata/sr-naslov-owner/meaning.xml-source',
    'e8aef090c4c8aa3ae270a630a1efb1ddd01056a9ea8672e07bf7d9b904fe1715');
  // No argument was supplied to Значење, and its retained template has no
  // default. The displayed literal is evidence for review, not proof of a bug.
  assert.ok(source.includes('{{Значење}}') && meaning.includes('Значења:') && meaning.includes('{{{1}}}'));
  assert.ok(source.includes('{{Слогови}} а-верз') && !source.includes('{{{1}}}'));
  assert.equal(expanded.split('{{{1}}}').length-1,3);
  const page=await readerPage(t);
  const entry=await page.evaluate(async reply=>{
    globalThis.Product=Object.assign({},...await Promise.all([import('/renderer.js'),import('/media.js'),
      import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
    return (await import('/validate.js')).validate(reply).entries[0];
  },JSON.parse(reply));
  assert.equal(entry.title,'аверз');
  for(const width of [1000,640]){
    await page.setViewportSize({width,height:780});
    const [row]=await page.evaluate(inspectBatch,{entries:[entry],edition:'srwiktionary'});
    assert.ifError(row.error);
    assert.equal(row.problems.visiblePositionalParameterCandidates,3);
    assert.deepEqual(row.problems.visiblePositionalParameterExamples,Array(3).fill('{{{1}}}'));
    assert.match(await page.locator('main').innerText(),/предња страна новцу/);
  }
});

test('Greek study card reveals authored content instead of repeating its language heading',async t=>{
  const root=new URL('../../compiler/src/encoder/testdata/el-feminismos-starred/',import.meta.url);
  const [reader,source]=await Promise.all(['reader.json','raw.wikitext'].map(n=>readFile(new URL(n,root))));
  assert.equal(createHash('sha256').update(reader).digest('hex'),'bc6f2ccd0b6eefa4f74049697296fb39262fb9c2f61cb6fd254d77645b9a42c7');
  assert.equal(createHash('sha256').update(source).digest('hex'),'73c14ee93f4a87baf9d0ea19470b14d2c40b79699efe02988d27bc4ce094aa2f');
  const [word]=JSON.parse(reader).entries;
  assert.equal(word.title,'φεμινισμός');
  assert.equal(word.sections[0].title,'Νέα ελληνικά (el)');
  assert.ok(source.toString().includes('* κοινωνική και πολιτική [[αντίληψη]] και [[κίνημα]]'));
  // The old Reader classified the authored sense as a list item. Do not
  // invent a definition or rebuild it: resolve the six real visible runs
  // independently of the card traversal, as in the stock native fallback.
  const runs=[[1,1],[1,2],[2,1],[2,2],[3,1],[3,2]].map(([s,b])=>word.sections[s].blocks[b].spans
    .map(span=>(span.text??'')+(span.trail??'')).join('').trim().replace(/\s+/gu,' '));
  const expected=runs.join(' · ').slice(0,420);
  assert.ok(expected.includes('κοινωνική και πολιτική αντίληψη και κίνημα'));
  const hit={dictionary:'retained-greek-reader',context:'retained-greek-reader',title:word.title};
  const page=await checkLearnCard(t,hit,word,undefined,expected);
  await page.getByRole('button',{name:word.title+'. Reveal meaning',exact:true}).press('Enter');
  await page.locator('.practice').getByRole('button',{name:'Read',exact:true}).click();
  await page.getByRole('article',{name:'Dictionary entry'}).getByRole('heading',{name:word.title,exact:true}).waitFor();
  const noun=page.locator('#entry summary').filter({hasText:/^\s*Ουσιαστικό\s*$/});
  if(!await noun.evaluate(s=>s.parentElement.open))await noun.press('Enter');
  assert.ok(await noun.evaluate(s=>s.parentElement.open && s.parentElement.innerText.includes('διεύρυνση του γυναικείου ρόλου')));
});

test('every credited title in the Android English development member renders its complete stored article in Web',async t=>{
  const assets=new URL('../../android/app/src/debug/assets/',import.meta.url);
  const attribution=await readFile(new URL('../ATTRIBUTION.md',assets),'utf8');
  const titles=Array.from(attribution.matchAll(/^- \[([^\]]+)\]\(https:\/\/en\.wiktionary\.org\/wiki\//gm),m=>m[1]);
  const {source,index}=await openPublicationIndex(fileURLToPath(assets),'English.wikblb',{size:3365898,
    sha256:'1388760245fdfc7aaadebe1770415f44cf26e391811abae8d62b4044528b4ee3'});
  assert.equal(titles.length,30);
  assert.deepEqual(index.rows.map(row=>row.title).sort(),titles.slice().sort());
  const member={...index,id:'en-dev',name:'English.wikblb',source}, views=collections([member]);
  const page=await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([import('/renderer.js'),import('/media.js'),
      import('/check-edition-text.js'),import('/check-edition-link-name.js')]));
    if(!(await document.fonts.load('16px Reader')).length) throw Error('Reader font unavailable');
  });
  const failures=[];
  for(const title of titles){
    const hit=exact(views,{context:member.id,title});
    assert.equal(hit?.raw_key,title);
    const entry=await readEntry([member],hit,(d,r)=>d.source.read(r.offset,r.length));
    assert.deepEqual([entry.title,entry.language],[title,'English']);
    // One article in memory; no unpacked dictionary or screenshots written to disk.
    for(const width of [360,900]){
      await page.setViewportSize({width,height:780});
      const [result]=await page.evaluate(inspectBatch,{edition:'enwiktionary',entries:[entry]});
      if(result.problems?.outsideViewportCandidates){
        // Wide authored content may live in a horizontal scroller. Exercise both
        // edges of every flagged text range rather than treating overflow as lost text.
        const reach=await page.evaluate(inspectScroll);
        assert.equal(reach.outsideNodes,result.problems.outsideViewportCandidates,title);
        if(reach.reachableNodes===reach.outsideNodes)delete result.problems.outsideViewportCandidates;
        else result.problems.unreachable=reach.unreachableExamples;
      }
      if(result.error||!result.bodyNodes||Object.keys(result.problems).length)
        failures.push({title,width,issue:result.error??result.problems,bodyNodes:result.bodyNodes});
    }
  }
  assert.deepEqual(failures,[]);
});

function installedEnglishPage(t){
  return installedMemberPage(t,'../../android/app/src/debug/assets/','English.wikblb',
    {size:3365898,sha256:'1388760245fdfc7aaadebe1770415f44cf26e391811abae8d62b4044528b4ee3'});
}

async function installedMemberPage(t,directory,name,pin){
  const root=fileURLToPath(new URL(directory,import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,pin);
  const member={source,...index,id:name,name},views=collections([member]),reads=[],lookups=[];
  const read=hit=>readEntry([member],hit,(m,r)=>{reads.push(r.raw_key??r.title);return m.source.read(r.offset,r.length);});
  const page=await readerPage(t,{app:true,setup:async p=>{
    // Only worker transport/storage are replaced; keep the real app, lookup,
    // decoder and the member byte ranges chosen by the library.
    await p.exposeFunction('installedReader',({type,args})=>{
      if(type==='state')return {settings:{historyLimit:0,collapseOtherSections:false}};
      if(type==='list')return [{id:name,name,count:index.rows.length,kind:index.metadata.kind}];
      if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
      if(type==='read')return read(args);
      assert.equal(type,'exact');lookups.push([args.context,args.title,args.fragment]);
      return readingLink(views,args,read);
    });
    await p.addInitScript(()=>{window.Worker=class{
      async postMessage({id,type,args}){
        try{this.onmessage({data:{id,value:await window.installedReader({type,args})}});}
        catch(error){this.onmessage({data:{id,error:error.message}});}
      }
    };});
  }});
  const article=page.getByRole('article',{name:'Dictionary entry'});
  async function findWord(origin){
    await page.getByRole('button',{name:'Search',exact:true}).press('Enter');
    await page.getByRole('searchbox',{name:'Find a word'}).fill(origin);
    const result=page.getByRole('button',{name:'Open '+origin,exact:true});
    await result.waitFor();
    return result;
  }
  async function openWord(origin){
    await (await findWord(origin)).press('Enter');
    await article.getByRole('heading',{name:origin,exact:true,level:1}).waitFor();
  }
  return {page,article,member,reads,lookups,findWord,openWord};
}

test('both installed Arabic portrait titles preserve logical text and first-strong glyph order',async t=>{
  // Same unchanged 20261001 excerpt and plain-title direction contract as the
  // Android EntryTitle portrait case. Measure painted text positions, not just dir.
  const {page,article,member,findWord}=await installedMemberPage(t,'../../android/app/src/androidTest/assets/','arabic-visual.wikblb',
    {size:4442,sha256:'e88272c938178f2a74a9c5ab0f96608bb6cb56d3524f27ae98d25c16545a016e'});
  assert.deepEqual(member.rows.map(r=>r.title),['-هُم','آ']);
  async function titleLayout(el){
    await document.fonts.ready;
    const text=document.createTreeWalker(el,NodeFilter.SHOW_TEXT).nextNode(),range=document.createRange();
    range.selectNodeContents(text);
    const lines=[...range.getClientRects()];
    const visible=lines.every(r=>r.width>0 && r.height>0 && r.left>=0 && r.right<=innerWidth &&
      r.top>=0 && r.bottom<=innerHeight && el.contains(document.elementFromPoint((r.left+r.right)/2,(r.top+r.bottom)/2)));
    let hyphenOnRight;
    if(text.data.startsWith('-')){
      range.setStart(text,0);range.setEnd(text,1);
      const hyphen=range.getBoundingClientRect();
      range.setStart(text,1);range.setEnd(text,text.length);
      const letters=range.getBoundingClientRect();
      hyphenOnRight=letters.width>0 && hyphen.width>0 && hyphen.left>=letters.right-1;
    }
    return {title:text.data,singleLine:new Set(lines.map(r=>r.top)).size===1,visible,hyphenOnRight,
      direction:getComputedStyle(text.parentElement).direction};
  }
  function check(layout,title,where){
    assert.equal(layout.title,title);
    assert.ok(layout.singleLine && layout.visible,where);
    if(title.startsWith('-'))assert.equal(layout.hyphenOnRight,true,'The hyphen belongs on the visual right: '+where);
    assert.equal(layout.direction,'rtl',where);
  }
  for(const width of [320,390]){
    await page.setViewportSize({width,height:730});
    for(const title of ['-هُم','آ']){
      const result=await findWord(title);
      check(await result.evaluate(titleLayout),title,'search result at '+width);
      const query=page.getByRole('searchbox',{name:'Find a word'});
      assert.equal(await query.evaluate(el=>getComputedStyle(el).direction),'rtl');
      await result.press('Enter');
      const heading=article.getByRole('heading',{level:1,name:title,exact:true});
      check(await heading.evaluate(titleLayout),title,'article at '+width);
      assert.equal(await page.evaluate(()=>getComputedStyle(document.body).direction),'ltr');
    }
  }
  await page.getByRole('button',{name:'Search',exact:true}).press('Enter');
  const query=page.getByRole('searchbox',{name:'Find a word'});
  await query.fill('-abc');
  assert.equal(await query.evaluate(el=>getComputedStyle(el).direction),'ltr');
});

test('Arabic entry bodies keep punctuation with the source phrase and the IPA run in reading order',async t=>{
  const {page,article,openWord}=await installedMemberPage(t,'../../android/app/src/androidTest/assets/','arabic-visual.wikblb',
    {size:4442,sha256:'e88272c938178f2a74a9c5ab0f96608bb6cb56d3524f27ae98d25c16545a016e'});
  // Measure text runs (including across styled span boundaries), not DOM order.
  // These are plain article paragraphs, not an authored table/column direction.
  async function positions(el,wanted){
    await document.fonts.ready;
    const walk=document.createTreeWalker(el,NodeFilter.SHOW_TEXT),nodes=[];
    while(walk.nextNode())nodes.push(walk.currentNode);
    return wanted.map(([literal,offset,length])=>{
      const text=nodes.find(node=>node.data.includes(literal));
      const start=text.data.indexOf(literal)+offset,range=document.createRange();
      range.setStart(text,start);range.setEnd(text,start+length);
      const r=range.getBoundingClientRect();
      return {x:r.x+r.width/2,y:r.y+r.height/2,width:r.width};
    });
  }
  for(const width of [320,730]){
    await page.setViewportSize({width,height:820});
    await openWord('-هُم');
    const paragraph=article.locator('.paragraph > .body').filter({hasText:'ضَمِيْرٌ مُتَّصِلٌ'});
    const referent=paragraph.getByRole('link',{name:'هُمْ',exact:true});
    assert.equal(await referent.getAttribute('href'),'#'+encodeURIComponent('هُمْ'));
    const [hyphen,letters]=await paragraph.evaluate(positions,[['-هُم',0,1],['-هُم',1,3]]);
    assert.ok(hyphen.width>0 && letters.width>0 && hyphen.x>letters.x && Math.abs(hyphen.y-letters.y)<1,
      'Leading hyphen is on the visual right of its Arabic phrase at '+width);
    await openWord('آ');
    const pronunciation=article.locator('.paragraph > .body').filter({hasText:'/ʔaː/'});
    assert.equal(await pronunciation.innerText(),'أصد: /ʔaː/');
    const [label,colon,glottal,a]=await pronunciation.evaluate(positions,[
      ['أصد',0,3],[': ',0,1],['/ʔaː/',1,1],['/ʔaː/',2,1]]);
    assert.ok([label,colon,glottal,a].every(r=>r.width>0 && Math.abs(r.y-label.y)<1));
    assert.ok(label.x>colon.x && colon.x>a.x && a.x>glottal.x,
      'RTL label and separator precede an LTR pronunciation at '+width);
  }
});

test('same-spelling headwords keep the selected language in the stock and native route headings',async t=>{
  const owners=await greekMembers(), views=collections(owners), page=await readerPage(t);
  await page.evaluate(()=>{document.documentElement.lang='en';});
  for(const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,route=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>route.fulfill({contentType:'text/javascript',body})));
  const seen=[];
  for(const owner of owners){
    const entry=await readEntry(owners,exact(views,{title:'Wiktionary',context:owner.id}),(d,r)=>d.source.read(r.offset,r.length));
    const code=owner.metadata.language_code;
    assert.equal(entry.language_code,code);assert.equal(entry.title,'Wiktionary');
    await page.evaluate(async entry=>{
      const main=document.querySelector('main');main.replaceChildren((await import('/renderer.js')).renderEntry(entry,()=>{}));
      await document.fonts.ready;
    },entry);
    const heading=page.getByRole('heading',{name:entry.title,exact:true,level:1});
    const tagged=()=>heading.evaluate((h,code)=>h.lang===code && h.matches(':lang('+code+')') &&
      document.querySelector('main').matches(':lang(en)'),code);
    const reference=await heading.screenshot({animations:'disabled'});
    const stock=await tagged();
    await page.evaluate(async entry=>{
      const {createArticleRoute}=await import('/native-ui/article-route.mjs');
      const main=document.querySelector('main');main.replaceChildren();
      let rejectLoad; const route=createArticleRoute(()=>new Promise((_,reject)=>{rejectLoad=reject;}));
      const mounted=route.mount({entryView:main,entry,actions:document.createElement('button')});
      window.rejectHeadwordLoad=async()=>{rejectLoad(Error('controlled binding failure'));await mounted;};
    },entry);
    assert.equal(await page.locator('main').getAttribute('data-native-article'),'pending');
    const pending=await tagged();
    assert.ok((await heading.screenshot({animations:'disabled'})).equals(reference));
    await page.evaluate(()=>window.rejectHeadwordLoad());
    assert.equal(await page.locator('main').getAttribute('data-native-article'),'error');
    seen.push([code,stock,pending,await tagged()]);
  }
  assert.deepEqual(seen,[['nl',true,true,true],['en',true,true,true],['de',true,true,true]]);
});

test('native loading and error headers paint the retained Arabic title without reversing its punctuation',async t=>{
  const name='arabic-visual.wikblb', root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{size:4442,
    sha256:'e88272c938178f2a74a9c5ab0f96608bb6cb56d3524f27ae98d25c16545a016e'});
  const member={source,...index,id:name,name},views=collections([member]);
  const page=await readerPage(t);
  for(const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,route=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>route.fulfill({contentType:'text/javascript',body})));
  for(const width of [320,390]){
    await page.setViewportSize({width,height:780});
    for(const title of ['-هُم','آ']){
      const entry=await readEntry([member],exact(views,{context:name,title}),(m,r)=>m.source.read(r.offset,r.length));
      await page.evaluate(async entry=>{
        const {renderEntry}=await import('/renderer.js');
        document.querySelector('main').replaceChildren(renderEntry(entry,()=>{}));
        await document.fonts.ready;
      },entry);
      const heading=page.getByRole('heading',{level:1,name:title,exact:true});
      const ink=await heading.evaluate(el=>{
        const range=document.createRange();range.selectNodeContents(el);const r=range.getBoundingClientRect();
        return r.width>0 && r.height>0 && el.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2));
      });
      assert.ok(ink);
      const reference=await heading.screenshot({animations:'disabled'});
      await page.evaluate(async entry=>{
        const {createArticleRoute}=await import('/native-ui/article-route.mjs');
        const main=document.querySelector('main');main.replaceChildren();
        let rejectLoad;
        const route=createArticleRoute(()=>new Promise((_,reject)=>{rejectLoad=reject;}));
        const back=document.createElement('button');back.textContent='Back';
        const mounted=route.mount({entryView:main,entry,actions:back});
        const header=main.querySelector('header h1');
        window.finishTitleLoad=async()=>{
          rejectLoad(Error('controlled binding failure'));await mounted;
          return main.querySelector('header h1')===header && document.activeElement===back;
        };
      },entry);
      const main=page.locator('main');
      assert.equal(await main.getAttribute('data-native-article'),'pending');
      assert.ok((await heading.screenshot({animations:'disabled'})).equals(reference),'Pending title pixels: '+title+' at '+width);
      await page.getByRole('button',{name:'Back',exact:true}).focus();
      assert.ok(await page.evaluate(()=>window.finishTitleLoad()),'Failure replaced the title or stole focus');
      assert.equal(await main.getAttribute('data-native-article'),'error');
      assert.match(await page.getByRole('status').innerText(),/controlled binding failure/);
      assert.ok((await heading.screenshot({animations:'disabled'})).equals(reference),'Error title pixels: '+title+' at '+width);
      t.diagnostic(width+'px '+title+' retained title crop: '+createHash('sha256').update(reference).digest('hex'));
    }
  }
});

test('all thirteen unfragmented links between installed English development entries round-trip by keyboard',async t=>{
  const {page,article,member:{name},reads,lookups,openWord}=await installedEnglishPage(t);
  const matrix={January:['month','December'],April:['month'],June:['month','July'],July:['month','June'],
    September:['month','October'],October:['month','September'],December:['month','January']};
  for(const [origin,targets] of Object.entries(matrix)){
    await page.setViewportSize({width:origin==='April'?900:360,height:730});
    await openWord(origin);
    for(const target of targets){
      // A second link can show the same month but address a specific sense.
      const link=article.getByRole('link',{name:target,exact:true}).and(article.locator('a[href="#'+target+'"]'));
      assert.equal(await link.count(),1,origin+' → '+target);
      assert.equal(await link.getAttribute('href'),'#'+target);
      const before=reads.length;
      await link.press('Enter');
      await article.getByRole('heading',{name:target,exact:true,level:1}).waitFor();
      assert.deepEqual(lookups.at(-1),[name,target,undefined]);
      await article.getByRole('button',{name:'Back',exact:true}).press('Enter');
      await article.getByRole('heading',{name:origin,exact:true,level:1}).waitFor();
      await page.waitForFunction(href=>document.activeElement?.closest('#entry a')?.getAttribute('href')===href,'#'+target);
      assert.ok(await link.evaluate(a=>a===document.activeElement));
      assert.deepEqual(reads.slice(before),[target,origin]);
    }
  }
  assert.equal(lookups.length,13);
});

test('English Reader distinguishes installed sections from missing sense destinations in its credited dictionary',async t=>{
  const {page,article,member,lookups,openWord}=await installedEnglishPage(t);
  const views=collections([member]),keys=new Set(member.rows.map(row=>row.title));
  const {linkTargetParts}=await import('./validate.js');
  const incoming=new Map();
  function collect(value,origin){
    if(!value||typeof value!=='object')return;
    if(value.kind==='link'){
      const {title,fragment}=linkTargetParts(value.target,value.target_fragment);
      if(fragment && title!==origin && keys.has(title)){
        const address=title+'#'+fragment;
        let item=incoming.get(address);
        if(!item)incoming.set(address,item={title,fragment,origin,count:0});
        ++item.count;
      }
    }
    for(const child of Object.values(value))collect(child,origin);
  }
  for(const row of member.rows){
    const e=await readEntry([member],exact(views,{context:member.id,title:row.title}),(m,r)=>m.source.read(r.offset,r.length));
    assert.equal(e.presentation_version,'DPR2');
    collect(e.sections,e.title);
  }
  const months={January:'Q108',April:'Q118',June:'Q120',July:'Q121',September:'Q123',October:'Q124',December:'Q126'};
  const missing=new Set(Object.entries(months).map(([title,q])=>title+'#English: '+q));
  const expected=new Map([...missing].map(key=>[key,6]));
  for(const title of Object.keys(months))expected.set(title+'#English',7);
  for(const [key,count] of [['pie#English',2],['pies#English',7],['rain cats and dogs#English',1],['raven#English',2],['word#Noun',2]])expected.set(key,count);
  assert.deepEqual(new Map([...incoming].map(([key,item])=>[key,item.count])),expected);
  // Exercise one real activation per distinct requested destination. Multiple
  // mentions remain separately counted above, not claimed as separate UI runs.
  const status=page.locator('#status');
  for(const [address,{origin,title,fragment}] of incoming){
    await openWord(origin);
    const href='#'+encodeURIComponent(address);
    const link=article.locator('a[href="'+href+'"]:visible').first();
    await link.press('Enter');
    await article.getByRole('heading',{name:title,exact:true,level:1}).waitFor();
    assert.deepEqual(lookups.at(-1),[member.id,title,fragment],address);
    if(missing.has(address)){
      // These old member bytes carry the link, but not a destination for that sense.
      assert.equal(await status.innerText(),'Section could not be opened in this entry.',address);
      assert.ok(await article.evaluate(el=>el===document.activeElement));
    }else{
      assert.equal(await status.innerText(),'',address);
      assert.equal(await article.evaluate(el=>el.contains(document.activeElement)&&document.activeElement.id),fragment,address);
    }
  }
  t.diagnostic('105 fragment-bearing mentions; 12 distinct reachable destinations and 7 absent sense destinations');
});

test('edition link evidence cannot credit the plain December action for a requested December sense',async t=>{
  const {verifySourceLookup}=await import('./check-edition-record-owners.mjs');
  const name='English.wikblb',root=fileURLToPath(new URL('../../android/app/src/debug/assets/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{size:3365898,
    sha256:'1388760245fdfc7aaadebe1770415f44cf26e391811abae8d62b4044528b4ee3'});
  const member={source,...index,id:name,name},hit=exact(collections([member]),{context:name,title:'January'});
  const entry=await readEntry([member],hit,(m,r)=>m.source.read(r.offset,r.length));
  const plain={heading:'English',code:'en',section:'Proper_noun',name:'December',target:'December'};
  const fragment='English: Q126',sense={...plain,fragment};
  const page=await readerPage(t);
  async function mount(componentized){
    await page.evaluate(async({entry,fragment,componentized})=>{
      const {renderEntry}=await import('/renderer.js');
      window.Product=await import('/check-edition-text.js');window.auditActions=[];
      if(componentized){
        // Controlled alternate encoding of this one real legacy action.
        let changes=0;
        function convert(x){if(x&&typeof x==='object'){
          if(x.kind==='link'&&x.target==='December#'+fragment){x.target='December';x.target_fragment=fragment;++changes;}
          Object.values(x).forEach(convert);
        }}
        convert(entry.sections);if(changes!==1)throw Error('Expected one selected December sense');
      }
      const main=document.querySelector('main');
      main.replaceChildren(renderEntry(entry,(...args)=>auditActions.push(args)));
      Product.expandArticleForInspection(main);
    },{entry,fragment,componentized});
  }
  for(const componentized of [false,true]){
    await mount(componentized);
    await assert.rejects(verifySourceLookup(page,entry,{...sense,fragment:'not recorded'}),/observed 0/);
    assert.deepEqual(await page.evaluate(()=>auditActions),[]);
    assert.deepEqual(await verifySourceLookup(page,entry,plain),{owner:'English',name:'December',target:'December'});
    assert.deepEqual(await verifySourceLookup(page,entry,sense),{owner:'English',name:'December',target:'December',fragment});
    assert.deepEqual(await page.evaluate(()=>auditActions),[['December'],componentized?['December',fragment]:['December#'+fragment]]);
    // An authentic-looking href does not prove the keyboard callback preserved the destination.
    await page.evaluate(()=>document.activeElement.addEventListener('click',event=>{
      event.preventDefault();event.stopImmediatePropagation();auditActions.push(['December']);
    },{capture:true,once:true}));
    await assert.rejects(verifySourceLookup(page,entry,sense),/keyboard destination differs/);
    await page.evaluate(()=>{const a=document.activeElement;a.after(a.cloneNode(true));});
    await assert.rejects(verifySourceLookup(page,entry,sense),/observed 2/);
    for(const fragment of [null,'',42])await assert.rejects(verifySourceLookup(page,entry,{...plain,fragment}),/Invalid source lookup/);
  }
});

test('legacy language lookup stops at the visible owner in the retained English development dictionary',async t=>{
  const root=fileURLToPath(new URL('../../android/app/src/debug/assets/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,'English.wikblb',{size:3365898,
    sha256:'1388760245fdfc7aaadebe1770415f44cf26e391811abae8d62b4044528b4ee3'});
  const member={...index,id:'original',name:'English.wikblb'};
  const views=collections([member]);
  const {legacyFragmentRank}=await import('./heading-addresses.js');
  const read=hit=>readEntry([member],hit,(_,row)=>source.read(row.offset,row.length));
  const owners=[];
  let elephant;
  for(const row of index.rows){
    const entry=await read(exact(views,{context:member.id,title:row.title}));
    const sections=entry.sections.filter(s=>s.level===2&&s.title===entry.language);
    if(sections.length!==1||sections[0].blocks.length!==0)continue;
    assert.equal(entry.presentation_version,'DPR2');
    assert.equal(legacyFragmentRank(entry,id=>id==='English'),2,entry.title);
    owners.push(entry.title);
    if(entry.title==='elephant')elephant=entry;
  }
  assert.deepEqual(owners,['elephant','floccinaucinihilipilification','gratis','march','nonsense','pies','word']);
  // Controlled competing index only, not a second built edition. If the
  // selected record owns the destination no sibling body may be requested.
  const group='testwiktionary-20261001-';
  const local={...member,name:group+createHash('sha256').update('English').digest('hex')+'.wikblb'};
  const peer={id:'peer',name:group+createHash('sha256').update('peer').digest('hex')+'.wikblb',
    metadata:{kind:'language',language:'peer'},rows:[{title:'elephant'}]};
  const hit=await readingLink(collections([local,peer]),{title:'elephant',context:local.id,fragment:'English'},
    found=>{assert.equal(found.dictionary,local.id);return read(found);});
  assert.equal(hit.dictionary,local.id);
  const page=await readerPage(t);
  await page.emulateMedia({reducedMotion:'reduce'});
  const cdp=await page.context().newCDPSession(page);
  for(const width of [360,900]){
    await page.setViewportSize({width,height:600});
    const observed=await page.evaluate(async entry=>{
      const {renderEntry,revealFragment}=await import('/renderer.js'),root=document.querySelector('main');
      root.replaceChildren(renderEntry(entry,()=>{}));await document.fonts.ready;
      const label=root.querySelector('.entry-language');
      window.scrollTo(0,document.body.scrollHeight);
      const found=revealFragment(root,'English'),r=label.getBoundingClientRect();
      return {found,focused:document.activeElement===label,spelling:label.id,
        visible:r.width>0&&r.height>0&&r.bottom>0&&r.top<innerHeight,
        title:root.querySelector('h1').textContent,owners:root.querySelectorAll('[id="English"]').length};
    },elephant);
    assert.deepEqual(observed,{found:true,focused:true,spelling:'English',visible:true,title:'elephant',owners:1});
    const {nodes}=await cdp.send('Accessibility.getFullAXTree');
    assert.ok(nodes.some(n=>n.role?.value==='paragraph'&&!n.ignored&&n.properties?.some(p=>p.name==='focused'&&p.value.value)));
  }
});

test('Saved keeps the valid German member when stale labels share its exact lookup key',async t=>{
  const root=fileURLToPath(new URL('testdata/de-tiff/',import.meta.url)),file='p519864.wikblb';
  const {source,index}=await openPublicationIndex(root,file,{size:8982,sha256:'217f02b706024d06687f47cad03824ddfc474ea2a7f65688a4aac6a11fc013ec'});
  const member={...index,source,id:'german-swedish',name:'dewiktionary-20261001-'+createHash('sha256').update(index.metadata.language).digest('hex')+'.wikblb'};
  const title='vit som ett lakan',valid=exact(collections([member]),{context:member.id,title});
  assert.equal(valid.source_edition,'dewiktionary');assert.equal(valid.raw_key,title);
  const staleTitle={...valid,title:'kakophonisch'},staleEdition={...valid,source_edition:'svwiktionary'};
  const reads=[], load=(m,r)=>{reads.push(r.title);return m.source.read(r.offset,r.length);};
  for(const bad of [staleTitle,staleEdition])await assert.rejects(readEntry([member],bad,load),/Selected word differs/);
  assert.deepEqual(reads,[]);
  const page=await savedSelectionPage(t,[member],[staleTitle,staleEdition,valid],
    [{id:member.id,language:valid.language,count:1}],reads);
  await page.setViewportSize({width:360,height:680});
  await page.getByRole('button',{name:'Saved',exact:true}).click();
  for(const hit of [staleTitle,staleEdition]){
    const open=page.getByRole('button',{name:'Open '+hit.title,exact:true}).first();
    await open.press('Enter');
    await page.waitForFunction(()=>document.querySelector('#status').textContent.includes('Selected word differs'));
    assert.equal(await open.evaluate(b=>b===document.activeElement),true);
    assert.deepEqual(reads,[]);
    await page.keyboard.press('Tab');await page.keyboard.press('Enter');
    const count=hit===staleTitle?2:1;
    await page.waitForFunction(n=>document.querySelectorAll('.word-row').length===n && window.saves.at(-1)?.saved.length===n,count);
    assert.deepEqual(await page.evaluate(()=>window.saves.at(-1).saved.map(h=>[h.title,h.source_edition])),
      (hit===staleTitle?[staleEdition,valid]:[valid]).map(h=>[h.title,h.source_edition]));
  }
  await page.getByRole('button',{name:'Open '+title,exact:true}).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  await article.getByRole('heading',{name:title,exact:true}).waitFor();
  assert.deepEqual(reads,[[member.id,title]]);
  assert.equal(await article.evaluate(a=>a===document.activeElement),true);
});

test('Greek History refuses a different language or role on the same word and preserves the legitimate visit',async t=>{
  const members=await greekMembers(),views=collections(members);
  const [valid,other]=search(views,'Wiktionary');
  assert.notEqual(valid.language,other.language);
  const wrongLanguage={...valid,language:other.language},wrongRole={...valid,kind:'thesaurus'};
  const reads=[],listed=members.map(m=>({id:m.id,name:m.name,count:m.rows.length,...m.metadata}));
  const {language,kind,...legacy}=valid;
  const kept=[wrongLanguage,wrongRole,valid].map(h=>({...h,clue:'Old clue'}));
  const page=await savedSelectionPage(t,members,kept,listed,reads,[wrongLanguage,wrongRole,legacy]);
  const visits=()=>page.getByRole('button',{name:'Open Wiktionary',exact:true});
  const history=page.getByRole('button',{name:'History',exact:true});
  await history.click();
  assert.equal(await visits().count(),3);
  for(const i of [0,1]){
    const visit=visits().nth(i);
    await visit.press('Enter');
    await page.waitForFunction(()=>document.querySelector('#status').textContent.includes('Selected word differs'),null,{timeout:3000});
    assert.deepEqual(reads,[]);assert.ok(await visit.evaluate(b=>b===document.activeElement));
  }
  await visits().nth(2).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  assert.equal(await article.locator('.entry-language').textContent(),valid.language);
  const expectRows=[valid,wrongLanguage,wrongRole].map(h=>[h.language,h.kind]);
  assert.deepEqual(await page.evaluate(()=>window.saves.at(-1).history.map(h=>[h.language,h.kind])),expectRows);
  assert.deepEqual(reads,[[valid.dictionary,valid.raw_key]]);
  // The legacy History selection acquires the actual source labels. It must
  // recognize the genuine bookmark without overwriting either stale clue.
  assert.equal(await page.getByRole('button',{name:'Bookmark',exact:true}).getAttribute('aria-pressed'),'true');
  const clues=await page.evaluate(()=>window.saves.at(-1).saved.map(h=>h.clue));
  assert.deepEqual(clues.slice(0,2),['Old clue','Old clue']);assert.notEqual(clues[2],'Old clue');
});


test('recovered legacy Cherokee labels belong to the overlay word rather than its decoded destination',async()=>{
  const members=await retainedCherokeeMembers(),hit=exact(collections(members),{context:'english',title:'Abandon'});
  const {language,kind,source_edition,...legacy}=hit,reads=[];
  const load=(m,r)=>{reads.push([m.id,r.raw_key??r.title]);return m.source.read(r.offset,r.length);};
  const entry=await readEntry(members,legacy,load,{restoreSelection:true});
  assert.equal(entry.redirect.followed,true);assert.equal(entry.title,'abandon');
  assert.deepEqual(entry.selection_hit,hit);
  assert.deepEqual([entry.selection_hit.dictionary,entry.selection_hit.context,entry.selection_hit.title],['aliases','english','Abandon']);
  assert.deepEqual(reads,[['aliases','1\tAbandon'],['english','abandon']]);
  // Semantic-only API callers, and modern selections, gain no transport field.
  assert.ok(!Object.hasOwn(await readEntry(members,legacy,load),'selection_hit'));
  assert.ok(!Object.hasOwn(await readEntry(members,hit,load,{restoreSelection:true}),'selection_hit'));
});

test('a Cherokee alias without the cached kind still appears in English and reopens the exact Saved word',async t=>{
  const members=await retainedCherokeeMembers();
  const expected=exact(collections(members),{context:'english',title:'Abandon'});
  const aliases=members.find(m=>m.id==='aliases');
  // Only the optional index hint is removed. Keep the original DAL1 key,
  // offset, member, and payload exactly as the saved selection identifies them.
  aliases.rows=aliases.rows.map(({source_kind,...row})=>Object.freeze(row));
  const views=collections(members);
  assert.deepEqual(exact(views,{context:'english',title:'Abandon'}),expected);
  assert.deepEqual(search(views,'Abandon',1),[expected]);
  const reads=[], listed=members.map(m=>({id:m.id,count:m.rows.length,...m.metadata}));
  const page=await savedSelectionPage(t,members,[expected],listed,reads);
  await page.setViewportSize({width:360,height:700});
  await page.getByRole('button',{name:'Saved',exact:true}).click();
  await page.getByRole('button',{name:'Open Abandon',exact:true}).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  await article.getByRole('heading',{name:'abandon',exact:true}).waitFor({state:'visible',timeout:5000});
  assert.equal(await article.locator('.entry-redirect').innerText(),'Redirected from Abandon to abandon');
  assert.ok(await article.evaluate(a=>document.activeElement===a));
  assert.deepEqual(reads,[['aliases','1\tAbandon'],['english','abandon']]);
  assert.equal(await article.getByRole('button',{name:'Bookmark',exact:true}).getAttribute('aria-pressed'),'true');
  const history=await page.evaluate(()=>window.saves.at(-1).history[0]);
  assert.deepEqual([history.kind,history.title,history.context,history.raw_key],['language','Abandon','english','1\tAbandon']);
});

test('Scottish Gaelic cat opens the cited note in its owning language record', async t => {
  const records = new Map(), members = [];
  for (const [stem,hash,count] of [
    ['en','3afed8296ab1f110a9de50b9f238e92c2a4035ab9d816a829689eb72e0f6c95b',0],
    ['gd','487f43c307404b485cc06a637f5030310e389500aff526c34dab01f2bc8af365',1],
    ['support','fc3427a5a5651f26e2e50e0679fc9d3a20a5d2bce31b38fe6a36816db4772a81',3],
  ]) {
    const raw = await readFile(new URL('../../compiler/src/encoder/gd-cat-'+stem+'-reader.json',import.meta.url));
    assert.equal(createHash('sha256').update(raw).digest('hex'),hash);
    const {entries:[entry]} = JSON.parse(raw);
    assert.equal(entry.title,'cat'); assert.equal(entry.references.length,count);
    records.set(stem,entry);
    // Collection keys and import order are test inputs; the three reader replies are unchanged.
    const key = createHash('sha256').update(entry.language).digest('hex');
    members.push({id:stem,name:'gdwiktionary-20261001-'+key+'.wikblb',
      metadata:{kind:'language',language:entry.language},rows:[{title:entry.title}]});
  }
  const views=collections(members), page=await readerPage(t);
  for(const [fragment,owner,needle] of [
    ['reference-3','support','Erxleben, J. C. P. (1777)'],
    ['reference-1','gd','Am Faclair Beag'],
    ['reference-4','en',null],
  ]){
    const hit=await readingLink(views,{title:'cat',context:'en',fragment},h=>records.get(h.dictionary));
    assert.equal(hit.dictionary,owner);
    const seen=await page.evaluate(async ({entry,fragment})=>{
      const {renderEntry,revealFragment}=await import('/renderer.js');
      const main=document.querySelector('main');
      main.replaceChildren(renderEntry(entry,()=>{throw Error('Fragment focus activated a link');},{collapseOtherSections:true}));
      const note=main.querySelector('[id="'+fragment+'"]'),before=note?.closest('details')?.open;
      const opened=revealFragment(main,fragment);
      const r=note?.getBoundingClientRect();
      return {opened,before,focused:!!note&&note===document.activeElement,after:note?.closest('details')?.open,
        visible:!!r&&r.height>0&&r.top<innerHeight&&r.bottom>0,text:note?.textContent};
    },{entry:records.get(owner),fragment});
    if(needle){
      assert.deepEqual([seen.opened,seen.before,seen.focused,seen.after,seen.visible],[true,false,true,true,true]);
      assert.ok(seen.text.includes(needle));
    }else assert.deepEqual([seen.opened,seen.focused,seen.visible],[false,false,false]);
  }
});

test('Chinese estoire reports the missing site pair in each visible etymology',async t=>{
  const root=new URL('../../compiler/src/encoder/testdata/zh-estoire-etymology/',import.meta.url);
  const [raw,expanded]=await Promise.all(['reader.json','expanded.wikitext'].map(f=>readFile(new URL(f,root))));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'ccc129ac9f8412da13267fb1378640397d0bc66c60496cca85c46685acf867af');
  assert.equal(createHash('sha256').update(expanded).digest('hex'),'48bbadcde64d36556b4ccdb08fba228b77ba474e93368f610fdd69934875893c');
  const source=[...expanded.toString('utf8').matchAll(/<span class="scribunto-error">([^<]*Wikibase sitelink snapshot missing entity=(Q[0-9]+) site=(zhwiki))<\/span>/gu)];
  assert.deepEqual(source.map(m=>m[2]),['Q397','Q35497']);
  const page=await readerPage(t);
  const result=await page.evaluate(async reply=>{
    const {validate}=await import('/validate.js'), {renderEntry}=await import('/renderer.js');
    const {expandArticleForInspection,entryTextProblems}=await import('/check-edition-text.js');
    const [entry]=validate(reply).entries,main=document.querySelector('main');
    main.append(renderEntry(entry,()=>{}, {collapseEtymology:true}));
    const alt=expandArticleForInspection(main);
    const text=main.innerText, report=entryTextProblems(entry,text,main.querySelectorAll('p,td').length,alt);
    return {title:main.querySelector('h1').innerText, text,requests:report.missingBuildInputs};
  },JSON.parse(raw));
  assert.equal(result.title,'estoire');
  for(const m of source)assert.ok(result.text.includes(m[1]),'missing failure from the retained expansion: '+m[1]);
  assert.deepEqual(result.requests,source.map(m=>({operation:'sitelink',entity:m[2],site:m[3],occurrences:1})));
});

test('the Gaelic cù article folds its etymology and pronunciation independently',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/gd-cu-gd-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'27ba9dd484c92cc6c64f109d90846b4160efd7b1931432587571ce9f58ae96ff');
  const page=await readerPage(t), names=['Freumhachadh','Fuaimneachadh','Ainmear','Ceanglaichean-lìn leth a-mach'];
  async function show(settings){
    return page.evaluate(async ({reply,settings,names})=>{
      const {validate}=await import('/validate.js'),{renderEntry}=await import('/renderer.js');
      const [e]=validate(reply).entries,main=document.querySelector('main');
      main.replaceChildren(renderEntry(e,()=>{},settings));
      return names.map(id=>document.getElementById(id)?.open);
    },{reply:JSON.parse(raw),settings,names:names.map(s=>s.replaceAll(' ','_'))});
  }
  const message='Lua error in Mòideal:IPA/templates: Invalid IPA: replace B [U+0042] with ʙ [U+0299]';
  assert.deepEqual(await show({collapseEtymology:true,collapsePronunciation:false,collapseOtherSections:false}),
                   [false,true,true,true]);
  assert.equal(await page.getByText(message,{exact:true}).isVisible(),true);
  assert.deepEqual(await show({collapseEtymology:false,collapsePronunciation:true,collapseOtherSections:false}),
                   [true,false,true,true]);
  const toggle=page.locator('details#Fuaimneachadh > summary');
  assert.equal(await page.getByText(message,{exact:true}).isVisible(),false);
  await toggle.focus(); await page.keyboard.press('Enter');
  assert.equal(await page.getByText(message,{exact:true}).isVisible(),true);
  assert.equal(await toggle.evaluate(node=>node===document.activeElement),true);
  assert.equal(await page.locator('details#Freumhachadh').evaluate(node=>node.open),true);
});

test('Serbian 日 follows every authored Wikipedia route through the selected interwiki map',async t=>{
  const root=new URL('../../compiler/src/encoder/testdata/sr-ji-mul210/',import.meta.url);
  async function retained(name,sha) {
    const bytes=await readFile(new URL(name,root));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),sha);
    return bytes.toString('utf8');
  }
  const [source,map,reply]=await Promise.all([
    retained('page.expanded.wikitext','c042ac0556b81424befbc42f554eee90b2b549dfc59db9bf4116563b0a83bea0'),
    retained('interwiki-map.tsv','6acb804b7572f7118146979fca3d3c94753822034340d09315ed43dbece8b7e0'),
    retained('chinese-reader.json','6931dcefa5d048090138106d16855d9348b8b34f2e2022b94fc453267a938090')
  ]);
  const routes=map.split('\n').filter(s=>s.startsWith('w\t'));
  assert.equal(routes.length,1);
  const template=routes[0].split('\t')[5];
  assert.equal(template,'https://sr.wikipedia.org/wiki/$1');
  // This retained language record includes the international and Chinese sections,
  // not the later Japanese, Korean, Okinawan, Old Japanese and Vietnamese sections.
  const headings=[...source.matchAll(/^==(?!=).*?(?<!=)==[ \t]*$/gm)];
  assert.match(headings[0][0],/међународно/);
  assert.match(headings[1][0],/Кинески/);
  assert.match(headings[2][0],/Јапански/);
  const owned=source.slice(0,headings[2].index).replaceAll('&#x3A;',':');
  const expected=[...owned.matchAll(/\[\[:?w:([^\[\]|]+)(?:\|[^\]\n]*)?\]\]/gi)]
    .map(([,title])=>new URL(template.replace('$1',title.replaceAll(' ','_'))).href);
  assert.equal(expected.length,34);
  const page=await readerPage(t);
  const links=await page.evaluate(async reply=>{
    const {validate}=await import('/validate.js'),{renderEntry}=await import('/renderer.js');
    const [entry]=validate(JSON.parse(reply)).entries;
    const main=document.querySelector('main');
    main.append(renderEntry(entry,()=>{}));
    for(const d of main.querySelectorAll('details')) d.open=true;
    window.visits=[];
    main.addEventListener('click',e=>{e.preventDefault();window.visits.push(e.target.closest('a')?.href);});
    return [...main.querySelectorAll('a[href]')].filter(a=>new URL(a.href).hostname.endsWith('.wikipedia.org')).map(a=>a.href);
  },reply);
  assert.deepEqual(links.toSorted(),expected.toSorted()); // repeated destinations count too
  const fragment=page.getByRole('link',{name:'composition',exact:true});
  assert.ok(await fragment.isVisible());
  await fragment.focus();
  await page.keyboard.press('Enter');
  assert.deepEqual(await page.evaluate(()=>window.visits),[expected[0]]);
});

test('Malay 替える keeps all conjugated forms in their authored script columns and lines',async t=>{
  const base=new URL('../../compiler/',import.meta.url);
  const original=await readFile(new URL('tools/testdata/ms-kaeru136/expanded.wikitext',base));
  const record=await readFile(new URL('src/encoder/testdata/ms-kaeru-reader146/reader.ja.json',base));
  assert.deepEqual([original,record].map(b=>createHash('sha256').update(b).digest('hex')),[
    '8cca8a51e12c40f1451fb8db0ae6b692196c5c2912ad9c0ed9e8996c091129de',
    'ede3f721c256c40bf81af35815bf6658601b7403d2711fb028da190905932fdb']);
  const {entries:[entry]}=JSON.parse(record);
  assert.equal(entry.title,'替える');
  const section=original.toString().split('===Konjugasi===')[1].split('===Kata berkaitan===')[0];
  const expected=section.split(/^\|-\s*$/mu).flatMap(row=>{
    const cells=[...row.matchAll(/<span class="(?:Jpan|Latn)" lang="(ja-(?:Jpan|Latn))">([^\n]*?)<\/span>/gu)];
    if(!cells.length)return [];
    const label=/'''([^']+)'''/u.exec(row)[1];
    return [[label,cells.map(([,lang,text])=>[lang,text.replaceAll('<br/>','\n')
      .replace(/&sup([123]);/gu,(_,n)=>'¹²³'[Number(n)-1])])]];
  });
  assert.equal(expected.length,16);
  assert.ok(expected.every(([,cells])=>cells.length===3));
  const page=await readerPage(t);
  for(const width of [360,900]){
    await page.setViewportSize({width,height:720});
    await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js');
      document.querySelector('main').replaceChildren(renderEntry(entry,()=>{}));
    },entry);
    const table=page.locator('table').filter({has:page.getByText('Bentuk dasar',{exact:true})});
    const fold=page.locator('details').filter({has:page.locator(':scope > summary',{hasText:'Konjugasi'})});
    if(!await fold.evaluate(el=>el.open))await fold.locator(':scope > summary').press('Enter');
    await table.waitFor();
    const actual=await table.evaluate(el=>Array.from(el.rows).filter(r=>r.cells.length===4).map(row=>[
      row.cells[0].innerText.split(' (')[0],Array.from(row.cells).slice(1).map(cell=>{
        const langs=new Set();
        const walker=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT);
        while(walker.nextNode())if(walker.currentNode.data.trim())
          langs.add(walker.currentNode.parentElement.closest('[lang]')?.lang);
        return [Array.from(langs).join(','),cell.innerText];
      })]));
    assert.deepEqual(actual,expected);
    const notes=table.locator('tr').last().locator('td');
    assert.equal(await notes.innerText(),'¹ Perintah bertulis\n² Perintah lisan\n³ Potensi bahasa basahan');
    const roman=table.getByRole('row').filter({hasText:'Imperatif'}).getByRole('cell').last();
    // A visible line break must separate the written and spoken imperatives.
    const lines=await roman.evaluate(cell=>{
      const walker=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT),rects=[];
      while(walker.nextNode()){
        if(!['kaeyo','kaero'].includes(walker.currentNode.data))continue;
        const range=document.createRange();range.selectNodeContents(walker.currentNode);
        const box=range.getBoundingClientRect();rects.push([box.width,box.top,box.bottom]);
      }
      return rects;
    });
    const ink=await roman.screenshot({animations:'disabled'});
    const blank=await roman.screenshot({animations:'disabled',
      style:'td,td *{color:transparent!important;text-shadow:none!important}'});
    assert.ok(!ink.equals(blank),'the Roman forms must paint inside their own cell');
    assert.equal(lines.length,2);
    assert.ok(lines.every(([w,top,bottom])=>w>0&&top<bottom)&&lines[1][1]>=lines[0][2]-1);
  }
});

async function auditReaderPage(t) {
  const page=await readerPage(t);
  await page.evaluate(async()=>{
    window.Product=Object.assign({},...await Promise.all([
      import('/renderer.js'),import('/media.js'),import('/check-edition-text.js'),import('/check-edition-link-name.js')
    ]));
    await document.fonts.ready;
  });
  return page;
}

test('edition figure witness measures the actual upload label of both retained missing thumbnail layouts',async t=>{
  const serbian=await readFile(new URL('../../compiler/src/encoder/testdata/sr-fuhe-senses/reader.json',import.meta.url));
  const sindhi=await readFile(new URL('./testdata/sd-malh-missing.dpr',import.meta.url));
  assert.equal(createHash('sha256').update(serbian).digest('hex'),'4379aa83d54f857cdd571419dd38d698296476921b584c91c3779882b43697e6');
  assert.equal(createHash('sha256').update(sindhi).digest('hex'),'2f4cd974cd7b1b611e1cdeec461851449f1afd1ff384b8878ff986d4aba9bfda');
  const [sr]=JSON.parse(serbian).entries;
  const sd=decode(sindhi,{title:'مَلهَہ',kind:'language',language:'Sindhi',language_code:'sd',source_edition:'sdwiktionary'});
  const page=await auditReaderPage(t);
  for(const [edition,entry,caption,box] of [
    ['srwiktionary',sr,'Редослед писања карактера 符.',202],
    ['sdwiktionary',sd,'مَلھَہ مَلھَہ (راند)',182]
  ]) for(const width of [1000,640]) {
    await page.setViewportSize({width,height:800});
    const [row]=await page.evaluate(inspectBatch,{edition,entries:[{...entry,source_edition:edition}],measureFigure:true});
    assert.ifError(row.error);
    assert.ok(row.bodyNodes>0);
    assert.equal(row.figure?.caption,caption);
    assert.equal(row.figure.imageBoxWidth,box);
    assert.deepEqual(row.figure.words,Array.from(caption.matchAll(/[\p{L}\p{M}]+/gu),m=>({text:m[0],lines:1})));
  }
});

test('viewport parity refuses a genuine retained reader failure instead of comparing two blank views',async t=>{
  const {parityObservation}=await import('./check-edition-viewport.mjs');
  const bytes=await readFile(new URL('../../compiler/src/encoder/testdata/el-lekani-synonym/reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'b8caa414f8444e0ee84b70aa13fa7fd32fcdda994ca4af9c52c0e42265959e61');
  const [entry]=JSON.parse(bytes).entries;
  const page=await auditReaderPage(t);
  await assert.rejects(parityObservation(page,'elwiktionary',entry),/λεκάνη.*Invalid compiled container/u);
});

async function retainedDutchPronunciation() {
  const root=fileURLToPath(new URL('../tests/fixtures/',import.meta.url)), name='el-wiktionary-p855-dutch.wikblb';
  const {source,index}=await openPublicationIndex(root,name,{
    size:3371,sha256:'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736'
  });
  const member={source,...index,id:name,name};
  const hit=exact(collections([member]),{title:'Wiktionary',context:name});
  const entry=await readEntry([member],hit,(owner,row)=>owner.source.read(row.offset,row.length));
  return {entry,name};
}

test('viewport proof distinguishes paint-only changes and blocked keyboard dispatch on a compiled member',async t=>{
  const {parityObservation}=await import('./check-edition-viewport.mjs');
  const {entry}=await retainedDutchPronunciation();
  const page=await auditReaderPage(t);
  const observe=()=>parityObservation(page,'elwiktionary',entry);
  await page.setViewportSize({width:1000,height:800});
  const original=await observe();
  assert.match(original.viewportPngSha256,/^[0-9a-f]{64}$/);
  assert.equal(original.activation?.unconfirmed,false);
  await page.setViewportSize({width:640,height:800});
  const narrow=await observe();
  assert.notEqual(original.viewportPngSha256,narrow.viewportPngSha256);
  await page.setViewportSize({width:1000,height:800});
  assert.deepEqual(await observe(),original);
  await page.addStyleTag({content:'main h1 {color:rgb(211,0,119) !important}'});
  const {viewportPngSha256:before,...old}=original,{viewportPngSha256:after,...next}=await observe();
  assert.deepEqual(old,next);
  assert.notEqual(before,after);
  await page.evaluate(()=>document.addEventListener('keydown',e=>{if(e.key==='Enter')e.preventDefault();},true));
  await assert.rejects(observe(),/Keyboard activation unconfirmed.*Wiktionary/);
});

test('edition batch attributes unreachable column text to its own entry and width',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/li-medisch-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'7730d3d6c3394508bb7500d5ffb9ad972393ea63bf7295e2856cc251fbeec7b5');
  const [entry]=JSON.parse(raw).entries, page=await auditReaderPage(t);
  const control={title:'Control',kind:'language',language:'English',language_code:'en',sections:[],media:[],references:[]};
  const clip=await page.addStyleTag({content:'@media(max-width:640px) {.table-scroll { overflow-x:clip !important; overflow-y:visible !important }}'});
  const categories={};
  for(const width of [1000,640]) {
    await page.setViewportSize({width,height:800});
    const [table,next]=await page.evaluate(inspectBatch,{edition:'liwiktionary',entries:[entry,control]});
    assert.ifError(table.error);assert.ifError(next.error);
    if(width===640) {
      assert.ok(table.problems.outsideViewportCandidates>0);
      assert.ok(table.problems.unreachableTextNodes>0);
      assert.ok(table.problems.unreachableTextExamples.some(e=>e.text.trim()));
      categories.unreachableTextNodes=1;
    } else assert.equal(table.problems.unreachableTextNodes,undefined);
    assert.equal(next.problems.unreachableTextNodes,undefined);
  }
  const coverage=editionCoverage({indexed:2,decoded:2,views:[2,2],selectedStatus:'built',
    members:1,completedMembers:1,indexFailures:0,categories},{nativeComparison:'no-reader-row'},[['retained',{}]]);
  assert.equal(coverage.fullLayoutAtBothWidths,true);
  assert.equal(coverage.readerReviewPending,true);
  // The same overflowing Reader table scrolls normally without the controlled clip.
  await clip.evaluate(el=>el.remove());
  const [again]=await page.evaluate(inspectBatch,{edition:'liwiktionary',entries:[entry]});
  assert.ok(again.problems.outsideViewportCandidates>0);
  assert.equal(again.problems.unreachableTextNodes,undefined);
  assert.equal(await page.locator('.table-scroll').evaluateAll(nodes=>nodes.every(el=>el.scrollLeft===0)),true);
});

test('an offscreen text edge can be reached inside the visible part of a partially clipped scroller',async t=>{
  const page=await readerPage(t);
  const seen=await page.evaluate(async()=>{
    const {measureOutsideRange}=await import('/check-edition-text.js');
    const clip=document.createElement('div'), scroller=document.createElement('div'), line=document.createElement('div');
    clip.style.cssText='position:absolute;left:300px;top:0;width:140px;overflow:clip';
    scroller.style.cssText='width:210px;overflow-x:auto;scroll-behavior:smooth';
    line.style.cssText='box-sizing:border-box;width:620px;padding-right:90px;text-align:right;white-space:nowrap';
    line.append('end');scroller.append(line);clip.append(scroller);document.querySelector('main').append(clip);
    const range=document.createRange();range.selectNodeContents(line.firstChild);
    scroller.scrollTo({left:scroller.scrollWidth,behavior:'instant'});
    const atEnd=range.getBoundingClientRect(), clipBox=clip.getBoundingClientRect();
    const provenVisible=atEnd.left>=clipBox.left && atEnd.right<=Math.min(innerWidth,clipBox.right);
    scroller.scrollTo({left:18,behavior:'instant'});
    const before=Array.from(range.getClientRects());
    const measured=measureOutsideRange(range,before);
    return {measured,provenVisible,initialRight:before[0].right,window:innerWidth,scroll:scroller.scrollLeft};
  });
  assert.ok(seen.provenVisible && seen.initialRight>seen.window);
  assert.equal(seen.scroll,18);
  assert.equal(seen.measured.reachable,true);
});

test('a partially missing pronunciation row cannot pass whole-edition Reader review on body counts alone',async t=>{
  const {entry,name}=await retainedDutchPronunciation();
  const page=await auditReaderPage(t), views=[], categories={};
  await page.addStyleTag({content:'@media(max-width:640px){main a[href^="https://el.wikipedia.org/wiki/"]{display:none!important}}'});
  for(const width of [1000,640]) {
    await page.setViewportSize({width,height:800});
    const [row]=await page.evaluate(inspectBatch,{edition:'elwiktionary',entries:[entry]});
    assert.ifError(row.error);
    assert.ok(row.bodyNodes>0);
    assert.equal(await page.getByRole('link',{name:'αρχείο',exact:true}).count(),1);
    assert.equal(await page.getByRole('link',{name:'βοήθεια',exact:true}).count(),Number(width===1000));
    if(width===1000) assert.deepEqual(row.problems,{});
    else assert.deepEqual(row.problems,{missingTextCandidates:1,missingTextExamples:['βοήθεια']});
    for(const key of Object.keys(row.problems)) categories[key]=(categories[key]??0)+1;
    views.push(1);
  }
  const stat={indexed:1,decoded:1,views,selectedStatus:'built',members:1,completedMembers:1,indexFailures:0};
  const finish=categories=>editionCoverage({...stat,categories},{nativeComparison:'no-reader-row'},[[name,{}]]);
  assert.equal(finish({}).readerReviewPending,undefined);
  assert.equal(finish(categories).fullLayoutAtBothWidths,true);
  assert.equal(finish(categories).readerReviewPending,true);
});

test('edition review identifies unresolved local fragments in the retained Serbian entry for 日',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/testdata/sr-ji-mul210/chinese-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'6931dcefa5d048090138106d16855d9348b8b34f2e2022b94fc453267a938090');
  const [entry]=JSON.parse(raw).entries,page=await auditReaderPage(t);
  const expected=['Okinawan','Old Japanese','catlinks'];
  for(const width of [640,1000]){
    await page.setViewportSize({width,height:800});
    const [row]=await page.evaluate(inspectBatch,{edition:'srwiktionary',entries:[{...entry,source_edition:'srwiktionary'}]});
    assert.ifError(row.error);
    assert.equal(row.problems.unresolvedLocalFragments,3);
    assert.deepEqual(row.problems.localFragmentExamples,expected.map(fragment=>({fragment,reason:'missing'})));
    const unchanged=await page.evaluate(()=>({actions:auditActions.length,focus:document.activeElement.tagName,scroll:scrollY}));
    assert.deepEqual(unchanged,{actions:0,focus:'BODY',scroll:0});
    // Verify actual keyboard dispatch, not just the visible href (which an
    // ordinary word lookup can share). Missing in this mounted entry only.
    for(const fragment of expected){
      const link=page.locator('main a').and(page.locator('a[href="#'+encodeURIComponent(fragment)+'"]'));
      await link.press('Enter');
      assert.deepEqual(await page.evaluate(()=>auditActions.at(-1)),['#'+fragment]);
      assert.equal(await page.evaluate(f=>Product.revealFragment(document.querySelector('main'),f),fragment),false);
    }
    await page.evaluate(()=>{document.activeElement.blur();scrollTo(0,0)});
  }
  const verdict=editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,
    indexed:1,decoded:1,views:[1,1],categories:{unresolvedLocalFragments:1}},{nativeComparison:'no-reader-row'},[['member',{}]]);
  assert.equal(verdict.fullLayoutAtBothWidths,true);assert.equal(verdict.readerReviewPending,true);
});

test('a normalized section resolves unless its exact address is ambiguous',async t=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/li-medisch-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'7730d3d6c3394508bb7500d5ffb9ad972393ea63bf7295e2856cc251fbeec7b5');
  const [entry]=JSON.parse(raw).entries,page=await auditReaderPage(t);
  const [row]=await page.evaluate(inspectBatch,{edition:'liwiktionary',entries:[entry]});
  assert.ifError(row.error);assert.equal(row.problems.unresolvedLocalFragments,undefined);
  const fragment='Bieveugelik naamwaord';
  assert.equal(await page.locator('main a[data-local-fragment="'+fragment+'"]').count(),2);
  const result=await page.evaluate(fragment=>{
    const main=document.querySelector('main'),check=()=>Product.unresolvedLocalFragments(main,new Set([fragment]));
    const ids=[document.createElement('span'),document.createElement('span')];
    for(const el of ids) {el.id=fragment;main.append(el);}
    const ambiguous=check(),jump=Product.revealFragment(main,fragment);
    for(const el of ids) el.remove();
    const restored=check(),focus=document.activeElement.tagName;
    const resolved=Product.revealFragment(main,fragment);
    return {ambiguous,jump,restored,focus,resolved,id:document.activeElement.id};
  },fragment);
  assert.deepEqual(result,{ambiguous:{count:1,examples:[{fragment,reason:'ambiguous'}]},jump:false,
    restored:{count:0,examples:[]},focus:'BODY',resolved:true,id:'Bieveugelik_naamwaord'});
});

test('edition review distinguishes dictionary words from local addresses with identical hrefs',async t=>{
  const page=await auditReaderPage(t), plain={kind:'link',target:'Twin',text:'word'};
  const makeEntry=spans=>({title:'Control',kind:'language',sections:[{title:'Control',blocks:[{kind:'paragraph',spans}]}]});
  const [mixed]=await page.evaluate(inspectBatch,{edition:'testwiktionary',entries:[makeEntry([
    plain,{kind:'link',target:'#Twin',text:'legacy section'},{kind:'link',target:'',target_fragment:'Twin',text:'typed section'}
  ])]});
  assert.ifError(mixed.error);
  const links=await page.locator('main a[href="#Twin"]').evaluateAll(items=>items.map(a=>[a.textContent,a.dataset.localFragment??null]));
  assert.deepEqual(links,[['word',null],['legacy section','Twin'],['typed section','Twin']]);
  assert.equal(mixed.problems.unresolvedLocalFragments,1);
  assert.deepEqual(mixed.problems.localFragmentExamples,[{fragment:'Twin',reason:'missing'}]);
  const [onlyWord]=await page.evaluate(inspectBatch,{edition:'testwiktionary',entries:[makeEntry([plain])]});
  assert.ifError(onlyWord.error);assert.equal(onlyWord.problems.unresolvedLocalFragments,undefined);
});

test('keyboard sample cannot credit a word lookup as a section jump or vice versa',async t=>{
  const {activateLink}=await import('./check-edition-viewport.mjs');
  const page=await auditReaderPage(t);
  const raw=await readFile(new URL('../../compiler/src/encoder/li-medisch-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'7730d3d6c3394508bb7500d5ffb9ad972393ea63bf7295e2856cc251fbeec7b5');
  const [entry]=JSON.parse(raw).entries;
  const [row]=await page.evaluate(inspectBatch,{entries:[entry],edition:'liwiktionary'});assert.ifError(row.error);
  const fragment='Bieveugelik naamwaord';
  const real=page.locator('a[data-local-fragment="'+fragment+'"]').first();
  const correct=await activateLink(page,real);
  assert.equal(correct.confirmedBy,'matching dispatch');assert.deepEqual(correct.after.actions,[['#'+fragment]]);
  const redirect=(link,args)=>link.evaluate((a,args)=>{
    a.addEventListener('click',event=>{event.preventDefault();event.stopImmediatePropagation();auditActions.push(args);},{once:true,capture:true});
  },args);
  await redirect(real,[fragment]);
  assert.equal((await activateLink(page,real)).unconfirmed,true);

  const word={kind:'link',target:'Twin',text:'word'},local={kind:'link',target:'',target_fragment:'Twin',text:'section'};
  const control={kind:'language',title:'Trial',sections:[{title:'Trial',blocks:[{kind:'paragraph',spans:[word,local]}]}]};
  const [trial]=await page.evaluate(inspectBatch,{entries:[control],edition:'testwiktionary'});assert.ifError(trial.error);
  const ordinary=page.getByRole('link',{name:'word',exact:true}),typed=page.getByRole('link',{name:'section',exact:true});
  assert.equal(await ordinary.getAttribute('href'),await typed.getAttribute('href'));
  assert.equal((await activateLink(page,typed)).confirmedBy,'matching dispatch');
  await redirect(ordinary,['','Twin']);assert.equal((await activateLink(page,ordinary)).unconfirmed,true);
  // A matching DOM id is not evidence that a dictionary lookup occurred.
  await ordinary.evaluate(a=>{
    const other=document.createElement('button');other.id='Twin';a.after(other);
    a.addEventListener('click',e=>{e.preventDefault();e.stopImmediatePropagation();other.focus();},{once:true,capture:true});
  });
  assert.equal((await activateLink(page,ordinary)).unconfirmed,true);
  assert.equal((await activateLink(page,ordinary)).confirmedBy,'matching dispatch');
  await typed.evaluate(a=>a.addEventListener('focus',()=>auditActions.push(['','Twin']),{once:true}));
  assert.equal((await activateLink(page,typed)).unconfirmed,true,'Focus must not activate the sample before Enter');

  const noteBytes=await readFile(new URL('../../compiler/src/encoder/es-ataujia-reader56.json',import.meta.url));
  assert.equal(createHash('sha256').update(noteBytes).digest('hex'),'6072f76e44e4d3c29326a4a837f868dd6161731dd5385159b4326728103355f4');
  const [noteEntry]=JSON.parse(noteBytes).entries;
  const [noted]=await page.evaluate(inspectBatch,{entries:[noteEntry],edition:'eswiktionary'});assert.ifError(noted.error);
  const arrival=await activateLink(page,page.locator('a[data-local-fragment="reference-1"]'));
  assert.equal(arrival.confirmedBy,'focus moved to target');assert.equal(arrival.after.focused,'reference-1');
  assert.deepEqual(arrival.after.actions,[]);
  const gate=editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexed:1,decoded:1,indexFailures:0,
    views:[1,1],categories:{sample:1}},{nativeComparison:'no-reader-row'},[['member',{}]]);
  assert.equal(gate.fullLayoutAtBothWidths,true);assert.equal(gate.readerReviewPending,true);
});

async function compiledNavigationPage(t,members,views,read,settings={historyLimit:0,collapseOtherSections:false}){
  return readerPage(t,{app:true,setup:async p=>{
    await p.exposeFunction('memberRequest',async({type,args})=>{
      if(type==='list')return members.map(m=>({id:m.id,name:m.name,count:m.rows.length,...m.metadata}));
      if(type==='state')return {settings};
      if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
      if(type==='read')return read(args);
      assert.equal(type,'exact');return readingLink(views,args,read);
    });
    await p.addInitScript(()=>{window.Worker=class{
      async postMessage({id,type,args}){
        try{this.onmessage({data:{id,value:await window.memberRequest({type,args})}});}
        catch(e){this.onmessage({data:{id,error:e.message}});}
      }
    };});
  }});
}

test('Reader follows the German heading past a competing first sibling body and returns to the Greek link',async t=>{
  const [nl,,de]=await greekMembers(), origin=await verifiedGreekMember();
  origin.name='elwiktionary-20261001-'+origin.name;
  const members=[origin,nl,de],views=collections(members),reads=[];
  const title='Wiktionary',start='λέξη',heading='Κύριο_όνομα_2';
  const fragment='.CE.9A.CF.8D.CF.81.CE.B9.CE.BF_.CF.8C.CE.BD.CE.BF.CE.BC.CE.B1_2';
  assert.ok(!origin.rows.some(r=>r.title===title));
  const load=(m,r)=>m.source.read(r.offset,r.length);
  const read=async hit=>{
    const entry=await readEntry(members,hit,load);reads.push(hit.context);
    // Controlled dangling link and body-ID collision. The German destination
    // and all indexes are the unmodified retained Reader/Writer resources.
    if(hit.context===origin.id){
      const span=entry.sections.flatMap(s=>s.blocks).flatMap(b=>b.spans).find(s=>s?.kind==='link'&&s.text);
      span.target=title;span.target_fragment=fragment;
    }else if(hit.context===nl.id){
      const body=entry.sections.flatMap(s=>s.blocks).find(b=>b.kind==='paragraph');
      assert.ok(body && !body.anchor);body.anchor=fragment;
    }
    return entry;
  };
  const page=await compiledNavigationPage(t,members,views,read);
  await page.setViewportSize({width:420,height:720});
  await page.getByRole('searchbox',{name:'Find a word'}).fill(start);
  await page.getByRole('button',{name:'Open '+start,exact:true}).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  const link=article.locator('a[href*="Wiktionary"][href*="_2"]');
  await link.waitFor({state:'visible',timeout:4000});assert.equal(await link.count(),1);
  const href=await link.getAttribute('href');reads.length=0;
  await link.press('Enter');
  await article.getByRole('heading',{name:title,level:1,exact:true}).waitFor({timeout:4000});
  assert.equal(await article.locator('.entry-language').textContent(),de.metadata.language);
  assert.deepEqual(reads,[nl.id,de.id,de.id]);
  const focused=await article.evaluate((a,[heading,fragment])=>{
    const s=a.querySelector('details[id="'+heading+'"]'),target=document.activeElement,r=target.getBoundingClientRect();
    return [s?.open,target===s?.firstElementChild,target.id===fragment,r.height>0&&r.bottom>0&&r.top<innerHeight];
  },[heading,fragment]);
  assert.deepEqual(focused,[true,true,true,true]);
  await article.getByRole('button',{name:'Back',exact:true}).press('Enter');
  await page.waitForFunction(href=>document.activeElement?.closest('#entry a')?.getAttribute('href')===href,href,{timeout:4000});
  assert.equal(await article.locator('h1').textContent(),start);assert.equal(reads.at(-1),origin.id);
});

test('bound native Reader exports paint the same inline boxes and dictionary articles as the retained member bytes',async t=>{
  const {parityObservation}=await import('./check-edition-viewport.mjs'), page=await auditReaderPage(t);
  const sha=v=>createHash('sha256').update(v).digest('hex');
  const inputs=[
    ['elwiktionary','Wiktionary','el-wiktionary-p855-dutch','c7f755f36fa76205419fb3d78e5bc20b1a47d1d87e61504b4479844cb58123e4',
      '../tests/fixtures/','el-wiktionary-p855-dutch.wikblb',3371,'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736','DPRa'],
    ['elwiktionary','λέξη','el-wiktionary-p866-greek','ce2a5a82f4daff5269b48640d9b5d562b9330c25f9bdc7e1182eaaecb7cc9939',
      '../../android/app/src/test/resources/el-p866/','25d77ab928cd7341e3cc64455f93db51c365aeffb6b6558975b28dfac2010667.wikblb',136161,'0eb5dfd7d1f615bf1ff542402d913eb9a463616e999718fae64a24deda3433d9','DPRY'],
    ['zhwiktionary','거익심조','zh-geoyigsimjo-reader','4bec0ea7ebf5c5c089d21f4be9e34c781314d417c3fbd3e3e2166d82cc47d4b7',
      '../../android/app/src/test/resources/','zh-geoyigsimjo-c06.wikblb',935,'d52e17c8ce2d72029d3eedd6f77ac0d09f665f4906bcd8a2405ecdb6d85f5291','DPRY'],
  ];
  for(const [edition,title,stem,receiptSha,dir,name,size,sha256,version] of inputs){
    const qz=await readFile(new URL('../tests/fixtures/'+stem+'.qz',import.meta.url));
    assert.equal(sha(qz),receiptSha);
    const raw=inflateSync(qz.subarray(4));assert.equal(raw.length,qz.readUInt32BE(0));
    const ref=JSON.parse(raw);assert.equal(ref.schema,'dict.results.v1');assert.equal(ref.entries.length,1);
    const {source,index}=await openPublicationIndex(fileURLToPath(new URL(dir,import.meta.url)),name,{size,sha256});
    const row=index.rows.find(r=>r.title===title);assert.ok(row);
    const wire=decode(await source.read(row.offset,row.length),{...index.metadata,title});
    assert.equal(wire.presentation_version,version);const [receipt]=ref.entries;
    for(const key of ['kind','language','language_code','title'])assert.equal(receipt[key],wire[key]);
    // The native lookup JSON omits the wire tag. Bind it from the separately
    // pinned matching record; don't relax the version gates for general input.
    for(const width of [390,1000]){
      await page.setViewportSize({width,height:800});let reference;
      for(const entry of [wire,{...receipt,presentation_version:version}]){
        await page.evaluate(()=>scrollTo({top:0,behavior:'instant'}));
        const view=await parityObservation(page,edition,{...entry,source_edition:edition});
        assert.deepEqual(view.metrics.problems,{});
        const boxes=page.locator('main .compiled-inline-box');
        const count=await boxes.count();assert.ok(count>0);
        const paint=[];
        for(let i=0;i<count;i++)paint.push(sha(await boxes.nth(i).screenshot({animations:'disabled'})));
        const actions=await page.locator('main a').evaluateAll(nodes=>nodes.map(a=>[a.textContent,a.getAttribute('href')]));
        const result={view,paint,actions};
        if(reference)assert.deepEqual(result,reference,title+' at '+width);else reference=result;
      }
      t.diagnostic(title+' / '+width+'px / '+reference.paint.length+' inline boxes / '+reference.view.viewportPngSha256);
    }
  }
});

test('both Cherokee Reader selections open every shared redirect in its exact language context',async t=>{
  const members=await retainedCherokeeMembers(true),views=collections(members);
  const aliases=members.find(m=>m.id==='aliases'),ordinary=members.filter(m=>m!==aliases);
  const titles=new Map(ordinary.map(m=>[m.id,new Set(m.rows.map(r=>r.title))]));
  const sources=new Set(aliases.rows.map(r=>r.title)),reads=[];
  // Derive the expected result independently of readEntry: in these original
  // DAL1 records every target is a direct headword or absent in this view.
  const redirects=[];
  for(const row of aliases.rows){
    const {alias}=decodeAlias(await aliases.source.read(row.offset,row.length),row.raw_key);
    assert.deepEqual([alias.source_kind,alias.target_kind,alias.fragment,sources.has(alias.target_key)],['language','language','',false]);
    redirects.push({key:row.raw_key,source:alias.source_title,target:alias.target_title,targetKey:alias.target_key});
  }
  assert.equal(redirects.length,51);
  const page=await readerPage(t,{app:true,setup:async p=>{
    await p.exposeFunction('retainedReader',async({type,args})=>{
      if(type==='state')return {settings:{historyLimit:0}};
      if(type==='list')return members.map(m=>({id:m.id,name:m.name,kind:m.metadata.kind,language:m.metadata.language,count:m.rows.length}));
      if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
      assert.equal(type,'read');reads.push([args.context,args.raw_key]);
      return readEntry(members,args,(m,r)=>m.source.read(r.offset,r.length));
    });
    await p.addInitScript(()=>{window.Worker=class{
      async postMessage({id,type,args}){let value,error;try{value=await window.retainedReader({type,args});}catch(e){error=e.message;}
        this.onmessage({data:{id,value,error}});}
    };});
  }});
  const article=page.getByRole('article',{name:'Dictionary entry'}),query=page.getByRole('searchbox',{name:'Find a word'});
  for(const width of [640,1000]){
    await page.setViewportSize({width,height:780});const totals={};
    for(const m of ordinary){
      let followed=0;
      for(const r of redirects){
        await query.fill(r.source);
        const select=page.getByRole('button',{name:'Open '+r.source,exact:true}).filter({has:page.getByText(m.metadata.language+' · chr.wiktionary.org',{exact:true})});
        await select.press('Enter');
        const direct=titles.get(m.id).has(r.targetKey),shown=direct?r.targetKey:r.source;
        const notice=(direct?'Redirected from '+r.source+' to ':'Redirect to ')+r.target;
        const edge=article.locator('.entry-redirect');await edge.waitFor({state:'visible',timeout:5000});
        assert.equal(await edge.innerText(),notice);
        assert.deepEqual(reads.at(-1),[m.id,r.key]);
        assert.equal(await article.locator('.entry-language').textContent(),direct?m.metadata.language:'alias');
        if(r.source==='Abstinence'){
          // Both views have a direct lowercase target with the same heading.
          // Only the English record owns the Cherokee lexical text below.
          const text='ᎠᏑᎳᎪᎢᏍᏗ',section=article.locator('details').filter({hasText:text});
          if(m.id==='english'){
            assert.equal(await section.count(),1);
            if(!await section.evaluate(d=>d.open))await section.locator(':scope > summary').press('Enter');
            assert.ok((await section.innerText()).includes(text));
          }else assert.equal(await section.count(),0);
        }
        assert.equal(await article.getByRole('heading',{level:1,name:shown,exact:true}).count(),1,'rendered headword: '+shown);
        const credit=article.getByRole('link',{name:'Wiktionary contributors',exact:true});
        assert.equal(await credit.getAttribute('href'),'https://chr.wiktionary.org/wiki/'+encodeURIComponent(direct?r.target:r.source));
        if(direct)++followed;
        await page.getByRole('button',{name:'Search',exact:true}).press('Enter');
      }
      totals[m.id]=followed;
    }
    assert.deepEqual(totals,{english:44,unclassified:2});
    t.diagnostic(width+'px: 102 keyboard selections; 44 English and 2 Unclassified redirects followed');
  }
  assert.equal(reads.length,204);
});

test('native lookup comparison detects a different reading language on a single expanded inflection',async t=>{
  const {parityObservation}=await import('./check-edition-viewport.mjs');
  const {reviewedNativeLookup}=await import('./check-edition-record-owners.mjs');
  const root=fileURLToPath(new URL('../tests/fixtures/bew-pisany/',import.meta.url));
  const name='languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb';
  const {source,index}=await openPublicationIndex(root,name,{size:5616,sha256:'f837afb12a46307490464f8604acd56b68f8c81b6bb35c9e67c18de7a517f2e7'});
  const [row]=index.rows,edition='bewwiktionary',wire=decode(await source.read(row.offset,row.length),{...index.metadata,title:row.title});
  Object.assign(wire,{source_edition:edition,source_title:row.title});
  const native=reviewedNativeLookup(await readFile(root+'/lookup.expected.json'),'61dddeca2cd127ef498096682bd9f8f286a4c9e186ca3b932fc2d882a970b554',index,wire);
  const changed=structuredClone(native),endpoint=changed.sections[1].blocks[5].table.rows[7].cells[5].spans[0];
  assert.deepEqual([endpoint.text,endpoint.language],['pisanych','']);endpoint.language='fr';
  for(const width of [640,1000]){
    const page=await auditReaderPage(t);await page.setViewportSize({width,height:800});
    async function observe(entry){
      await page.evaluate(()=>{document.querySelector('main').replaceChildren();scrollTo(0,0);});
      return parityObservation(page,edition,entry,{reviewAllLinks:true});
    }
    const original=await observe(native);assert.deepEqual(await observe(wire),original);
    const altered=await observe(changed),word=page.getByText('pisanych',{exact:true}).last();
    assert.equal(await word.evaluate(e=>e.closest('[lang]')?.lang),'fr');
    const {readingLanguages:a,...before}=original,{readingLanguages:b,...after}=altered;
    assert.deepEqual(after,before,'default view, expanded text, pixels and link actions did not change');
    assert.notDeepEqual(a,b,'expanded reading-language observation lost the endpoint change');
    assert.match(a.sha256,/^[0-9a-f]{64}$/);assert.ok(a.textUnits>=8&&a.runs>0);
    await page.close();
  }
});

test('the historical Tswana French lookup paints a readable definition but exposes the wrong language selection',async t=>{
  const {sourcePartitionReview}=await import('./check-edition-record-owners.mjs');
  const root=new URL('../../compiler/tools/testdata/tn-project-equals/',import.meta.url);
  const bytes=await readFile(new URL('courant-reader.json',root)),source=await readFile(new URL('page.raw.wikitext',root));
  const pin=b=>createHash('sha256').update(b).digest('hex');
  assert.equal(pin(bytes),'218046dc3b1e3c9b0a54d1da4e4ba0a76ab657458b9a6317f9865b07229b93e2');
  assert.equal(pin(source),'ddef7bf73a6a379426ea6e514d48a383eee0ef0ad711c1c7528b4cdaf3d1b81b');
  const [entry]=JSON.parse(bytes).entries,raw=source.toString(),entryTitle=raw.match(/'''([^']+)'''/u)[1];
  const ipa=raw.match(/\/[^/]+\//u)[0],definition=raw.match(/^# (.+)$/mu)[1];
  const plan=sourcePartitionReview(JSON.parse(await readFile(new URL('./testdata/tn-20261001-source-partitions.json',import.meta.url))));
  const state=plan.start();plan.observe(state,entry,'retained native lookup');const failure=plan.finish(state,true).issues[0];
  const page=await auditReaderPage(t);
  for(const width of [640,1000]){
    await page.setViewportSize({width,height:800});
    await page.evaluate(({edition,entry})=>{
      const root=document.querySelector('main');Product.mountAuditEntry(root,entry,edition);
      Product.expandArticleForInspection(root);
    },{edition:'tnwiktionary',entry:{...entry,source_edition:'tnwiktionary',source_title:entry.title}});
    assert.ok(await page.getByRole('heading',{name:entryTitle,level:1,exact:true}).isVisible());
    assert.ok((await page.locator('main').innerText()).includes(ipa));
    const body=page.getByText(definition,{exact:true});assert.ok(await body.isVisible());
    assert.match(await page.locator('main').ariaSnapshot(),/courant électrique/);
    const label=page.locator('.entry-language');
    assert.ok(await label.isVisible());assert.equal(await label.textContent(),'Unclassified');
    const ink=await body.screenshot({animations:'disabled'}),masked=await body.screenshot({animations:'disabled',
      style:'main,main *{color:transparent!important;text-shadow:none!important}'});
    assert.ok(!ink.equals(masked),'the source definition itself must paint');
    assert.equal(failure.unresolved[0].heading,'Se Fora');
    assert.equal(failure.examples[0].reason,'unexpected-owner');
  }
});

test('Reader keeps the focused selection after a damaged alias and opens its intact case peer by keyboard',async t=>{
  const {buildIndex,RawSource}=await import('./blob.js');
  const alias='Annexe:École',direct='Annexe:école',members=[];
  for(const [id,file,pin] of [
    ['aliases','alias-cases/aliases.wikblb','6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6'],
    ['supplemental','supplemental.wikblb','65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c']]){
    const bytes=await readFile(new URL('../tests/fixtures/'+file,import.meta.url));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),pin);
    if(id==='aliases'){
      const original=new RawSource(new Blob([bytes]));
      const row=(await buildIndex(original)).rows.find(r=>r.title===alias);
      // Change only the DAL1 target in this in-memory copy. The index key,
      // both original presentation bodies, and all neighboring rows survive.
      const fields=[alias,alias,direct,direct,direct];
      let offset=row.offset+15;
      for(const [i,s] of fields.entries()){
        const length=bytes[offset++];assert.equal(bytes.toString('utf8',offset,offset+length),s);
        if(i>=2)assert.equal(bytes.write(alias,offset,length),length);
        offset+=length;
      }
      assert.equal(bytes.readUInt32LE(row.offset+10),100);bytes.writeUInt32LE(101,row.offset+10);
    }
    const source=new RawSource(new Blob([bytes]));
    members.push({id,name:'testwiktionary-20000101-'+id+'.wikblb',source,...await buildIndex(source)});
  }
  const views=collections(members),reads=[],writes=[];
  const page=await readerPage(t,{app:true,setup:async p=>{
    await p.exposeFunction('openLocalePeer',async({type,args})=>{
      if(type==='state')return {settings:{historyLimit:8,collapseOtherSections:false}};
      if(type==='list')return members.map(m=>({id:m.id,name:m.name,count:m.rows.length,...m.metadata}));
      if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
      if(type==='saveState'){writes.push(args.history.map(h=>h.raw_key));return;}
      assert.equal(type,'read');reads.push([args.dictionary,args.context,args.raw_key]);
      return readEntry(members,args,(m,r)=>m.source.read(r.offset,r.length));
    });
    await p.addInitScript(()=>{window.Worker=class{
      async postMessage({id,type,args}){let value,error;try{value=await window.openLocalePeer({type,args});}catch(e){error=e.message;}
        this.onmessage({data:{id,value,error}});}
    };});
  }});
  const query=page.getByRole('searchbox',{name:'Find a word'}),status=page.getByRole('status');
  await query.fill(alias);
  const bad=page.getByRole('button',{name:'Open '+alias,exact:true}),good=page.getByRole('button',{name:'Open '+direct,exact:true});
  await bad.waitFor({state:'visible'});await query.press('Tab');
  const focused=control=>control.evaluate(el=>document.activeElement===el);
  assert.equal(await focused(bad),true);await page.keyboard.press('Enter');
  await status.filter({hasText:'Invalid compiled alias target identity'}).waitFor();
  assert.equal(await query.inputValue(),alias);assert.equal(await focused(bad),true);
  assert.deepEqual(reads,[['aliases','supplemental','7\t'+alias]]);assert.deepEqual(writes,[]);
  const article=page.getByRole('article',{name:'Dictionary entry'});
  assert.equal(await article.getByRole('heading').count(),0);
  await page.keyboard.press('Tab');assert.equal(await focused(good),true);await page.keyboard.press('Enter');
  await article.getByRole('heading',{name:direct,exact:true}).waitFor();
  assert.equal(await article.locator('.block.paragraph').innerText(),direct);
  assert.equal(await focused(article),true);assert.equal(await page.locator('#status').textContent(),'');
  assert.deepEqual(reads[1],['supplemental','supplemental',direct]);assert.equal(reads.length,2);
  assert.deepEqual(writes,[[direct]]);
});

test('Malagasy Japanese pitch marks preserve nested and adjacent rings and the final drop stroke',async t=>{
  const {checkMalagasyPitch}=await import('./malagasy-pitch.browser-case.mjs');
  await checkMalagasyPitch(await readerPage(t));
});

test('Reader explains missing compiled language content without mistaking the title, redirect, or notice for a meaning',async t=>{
  const {aliasPayload,bodylessPresentation,dictionaryBlob}=await import('./alias-fixtures.mjs');
  const {buildIndex,RawSource}=await import('./blob.js');
  const word='czytać',from='Czytać',label='Czytać',notice='No entry content in this dictionary.';
  const heading='polski',stem=createHash('sha256').update(heading).digest('hex');
  const members=[];
  for(const [id,name,bytes] of [
    ['polski',stem,dictionaryBlob(1,[[word,bodylessPresentation(label)]],{language:heading,code:'pl'})],
    ['aliases','aliases',dictionaryBlob(8,[['1\t'+from,aliasPayload({source:from,target:word})],
      ['1\tUnresolved',aliasPayload({source:'Unresolved',target:'absent'})]])]
  ]){
    const source=new RawSource(new Blob([bytes]));
    members.push({id,name:'testwiktionary-20000101-'+name+'.wikblb',source,...await buildIndex(source)});
  }
  const views=collections(members);
  const page=await readerPage(t,{app:true,setup:async p=>{
    await p.exposeFunction('bodyRequest',({type,args})=>{
      if(type==='list')return members.map(m=>({id:m.id,name:m.name,count:m.rows.length,...m.metadata}));
      if(type==='state')return {settings:{historyLimit:0}};
      if(type==='search')return {hits:search(views,args.query),hasDictionaries:true};
      assert.equal(type,'read');
      return readEntry(members,args,(m,r)=>m.source.read(r.offset,r.length));
    });
    await p.addInitScript(()=>{window.Worker=class{
      async postMessage({id,type,args}){let value,error;try{value=await window.bodyRequest({type,args});}catch(e){error=e.message;}
        this.onmessage({data:{id,value,error}});}
    };});
  }});
  const query=page.getByRole('searchbox',{name:'Find a word'}),article=page.getByRole('article',{name:'Dictionary entry'});
  for(const [title,redirect] of [[word,false],[from,true],['Unresolved',false]]){
    await query.fill(title);await page.getByRole('button',{name:'Open '+title,exact:true}).press('Enter');
    const unresolved=title==='Unresolved';
    await article.getByRole('heading',{name:unresolved?title:label,exact:true}).waitFor();
    assert.equal(await article.getByText(notice,{exact:true}).count(),unresolved?0:1);
    if(!unresolved){
      assert.ok(await article.getByText(notice,{exact:true}).isVisible());
      assert.equal(await article.getByRole('heading').getAttribute('lang'),'pl');
      assert.equal(await article.getByRole('link',{name:'Wiktionary contributors'}).getAttribute('href'),
        'https://test.wiktionary.org/wiki/'+encodeURIComponent(word));
      const nodes=await article.evaluate(async el=>{
        const {articleGeometryText}=await import('/check-edition-text.js');
        return [...articleGeometryText(el)].map(n=>n.data);
      });
      assert.ok(!nodes.includes(notice));
    }
    if(redirect)assert.equal(await article.locator('.entry-redirect').textContent(),'Redirected from '+from+' to '+word);
    if(unresolved)assert.equal(await article.locator('.entry-redirect').textContent(),'Redirect to absent');
    assert.ok(await article.evaluate(el=>el===document.activeElement));
    await page.getByRole('button',{name:'Search',exact:true}).press('Enter');
  }
});

test('Reader pages through all 315 retained Cherokee hits without decoding off-screen articles',async t=>{
  const vm=await import('node:vm'),{searchPage,publicationGroup}=await import('./library.js');
  const members=await retainedCherokeeMembers(true),views=collections(members);
  const expected=views.flatMap(v=>v.hits),requests=[],byteReads=[];
  // Run the maintained worker action; only storage, message transport and the
  // already-open compressed sources are ports. Never install a dictionary.
  const catalog=members.map(m=>({...m,file:m.source}));
  const source=await readFile(new URL('./import-worker.js',import.meta.url),'utf8');
  const command=vm.runInNewContext(source.slice(source.indexOf('const loaded=new Map();'))+'\naction',{
    self:{},collections,search,searchPage,publicationGroup,readEntry,
    dbcall:async(store,mode,use)=>{
      assert.equal(mode,'readonly');
      if(store==='state')return {settings:{historyLimit:0}};
      return use({getAll:()=>catalog,get:id=>catalog.find(m=>m.id===id)});
    },
    openSource:async file=>({read(offset,length){byteReads.push([offset,length]);return file.read(offset,length);}}),
  });
  const page=await readerPage(t,{app:true,setup:async p=>{
    await p.exposeFunction('cherokeePage',async({type,args})=>{
      requests.push({type,args});return command(type,args);
    });
    await p.addInitScript(()=>{window.Worker=class{
      async postMessage({id,type,args}){let value,error;try{value=await window.cherokeePage({type,args});}catch(e){error=e.message;}
        this.onmessage({data:{id,value,error}});}
    };});
  }});
  const query=page.getByRole('searchbox',{name:'Find a word'}),rows=page.locator('#matches .word');
  const more=page.getByRole('button',{name:'Load more search results'}),status=page.locator('#status');
  await more.waitFor();assert.equal(expected.length,315);
  await query.evaluate(el=>{window.originalEditor=el;window.originalFirst=document.querySelector('#matches .word');});
  for(const shown of [80,160,240,315]){
    if(shown!==80)await more.press('Enter');
    await status.getByText(shown+' of 315 suggestions',{exact:true}).waitFor();
    const labels=await rows.evaluateAll(rows=>rows.map(r=>[r.getAttribute('aria-label'),r.querySelector('small').textContent]));
    assert.deepEqual(labels,expected.slice(0,shown).map(h=>['Open '+h.title,h.language+' · chr.wiktionary.org']));
    if(shown!==80)assert.equal(await rows.nth(shown===315?240:shown-80).evaluate(el=>el===document.activeElement),true);
    assert.equal(await query.evaluate(el=>el===window.originalEditor&&el.value===''&&window.originalFirst.isConnected),true);
  }
  assert.equal(await more.count(),0);assert.deepEqual(byteReads,[]);
  assert.deepEqual(requests.filter(r=>r.type==='search').map(r=>r.args.cursor?.offset??0),[0,80,160,240]);
  const i=expected.findIndex((h,n)=>n>=240&&h.dictionary===h.context);
  assert.ok(i>=240);const wanted=expected[i];
  await rows.nth(i).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  await article.getByRole('heading',{level:1,name:wanted.title,exact:true}).waitFor();
  assert.equal(await article.locator('.entry-language').textContent(),wanted.language);
  assert.equal(await article.getByRole('link',{name:'Wiktionary contributors'}).getAttribute('href'),'https://chr.wiktionary.org/wiki/'+encodeURIComponent(wanted.title));
  assert.ok(await article.evaluate(el=>el===document.activeElement));
  assert.deepEqual(requests.filter(r=>r.type==='read').map(r=>[r.args.context,r.args.raw_key]),[[wanted.context,wanted.raw_key]]);
  const row=members.find(m=>m.id===wanted.context).rows.find(r=>r.title===wanted.title);
  assert.deepEqual(byteReads,[[row.offset,row.length]]);
});

async function ukrainianTomatoEvidence(name,sha) {
  const root=new URL('../../compiler/src/encoder/testdata/uk-tomato/',import.meta.url);
  const bytes=await readFile(new URL(name,root));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),sha);
  return bytes.toString('utf8');
}

test('edition review finds the escaped Esperanto accusative plural after the Ukrainian inflection table',async t=>{
  const template=await ukrainianTomatoEvidence('imen-eo.xmlencoded.wikitext','7a21f8f7da976ce0ddc8ecb8f02b3888f09ece11cc764f11d41f57005088f99b');
  const lines=template.split('\n'),close=lines.indexOf('|}');
  assert.ok(close>0&&lines[close-2].includes('[[знахідний|З.]]'));
  assert.match(lines[close-1],/\|\| bgcolor=&quot;#FFFFFF&quot; \| .*\{\{PAGENAME\}\}.*jn$/u);
  const page=await readerPage(t);
  const cases=[['english-reader123.json','3a250492b52fba2156e80159ad98f016e189ce190027bac76ef73800e3f75065','English'],
    ['esperanto-reader123.json','c42e29ba9bc919451b88e8161c6fe98fb48575866ff2666c17010043193b6419','Esperanto']];
  for(const [file,pin,language] of cases){
    const reply=JSON.parse(await ukrainianTomatoEvidence(file,pin));assert.equal(reply.query,'tomato');assert.equal(reply.language,language);
    for(const width of [390,1000]){
      await page.setViewportSize({width,height:780});
      const seen=await page.evaluate(async reply=>{
        const {validate}=await import('/validate.js'),{renderEntry}=await import('/renderer.js');
        const {entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
        const entry=validate(reply).entries[0],main=document.querySelector('main');
        main.replaceChildren(renderEntry(entry,()=>{}));expandArticleForInspection(main);
        const fold=document.getElementById(entry.sections[1].anchor),wrap=fold.querySelector(':scope > .table-scroll'),table=wrap.querySelector('table');
        const cells=[...table.rows].map(r=>[...r.cells].map(c=>c.innerText.trim()));
        const audit=()=>entryTextProblems(entry,main.innerText,1,[],main).visibleTableTailExamples??[];
        const examples=audit(),row=wrap.nextElementSibling,close=row?.nextElementSibling;
        if(entry.language!=='Esperanto')return {cells,examples};
        const residue=[row.innerText.trim(),close.innerText.trim()];
        const body=row.querySelector('.body'),text=body.textContent;
        // Genuine literal mentions, a detached closing marker, and hidden text
        // cannot qualify a *painted* orphan cell; don't discard any user text.
        const code=document.createElement('code');code.textContent=text;body.replaceChildren(code);
        const quoted=audit();body.replaceChildren(text);
        close.hidden=true;const hidden=audit();close.hidden=false;
        row.before(document.createElement('hr'));const detached=audit();
        return {cells,examples,residue,quoted,hidden,detached};
      },reply);
      if(language==='English'){
        assert.deepEqual(seen.cells,[['однина','множина'],['tomato','tomatoes']]);assert.deepEqual(seen.examples,[]);
      }else{
        assert.deepEqual(seen.cells,[['відмінок','однина','множина'],['Наз.','tomato','tomatoj'],['З.','tomaton']]);
        assert.deepEqual(seen.residue,['|| bgcolor="#FFFFFF" | tomatojn','|}']);
        assert.deepEqual(seen.examples,[{section:'Морфосинтаксичні_ознаки_2',rows:3,lastRowCells:2,cellMarkup:seen.residue[0]}]);
        assert.deepEqual([seen.quoted,seen.hidden,seen.detached],[[],[],[]]);
      }
    }
  }
});

test('an inflected word painted outside its Ukrainian dictionary cell cannot satisfy the source cell witness', async t=>{
  const reply=JSON.parse(await ukrainianTomatoEvidence('esperanto-reader123.json','c42e29ba9bc919451b88e8161c6fe98fb48575866ff2666c17010043193b6419'));
  const page=await readerPage(t);
  const observed=await page.evaluate(async reply=>{
    const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
    const {observeSourceTableCell,expandArticleForInspection}=await import('/check-edition-text.js');
    const main=document.querySelector('main'),entry=validate(reply).entries[0],section='Морфосинтаксичні_ознаки_2';
    main.replaceChildren(renderEntry(entry,()=>{}));expandArticleForInspection(main);
    const observe=(r,c)=>observeSourceTableCell(main,section,[1,r,c]);
    const singular=observe(3,2),nominative=observe(2,3),accusative=observe(3,3);
    const table=document.getElementById(section).querySelector('table');
    // Distinguish a dropped cell from a complete table, even with the literal
    // form elsewhere in the article and with no dangling Wiki markup to detect.
    const leak=table.closest('.table-scroll').nextElementSibling;
    leak.nextElementSibling.remove();leak.querySelector('.body').textContent='tomatojn';
    const stillMissing=observe(3,3),cell=table.rows[2].insertCell(),child=document.createElement('table');
    cell.append(child);child.insertRow().insertCell().textContent='tomatojn';
    const nested=observe(3,3);const word=document.createElement('b');word.textContent='tomatojn';
    word.style.opacity='0';cell.prepend(word);const transparent=observe(3,3);
    word.style.opacity='1';const direct=observe(3,3);
    return {owner:singular.owner,singular:singular.cell.text,nominative:nominative.cell.text,accusative:accusative.cell,
      stillMissing:stillMissing.cell,nested:nested.cell.text,transparent:transparent.cell.text,direct:direct.cell};
  },reply);
  assert.deepEqual(observed,{owner:'Esperanto',singular:'tomaton',nominative:'tomatoj',accusative:null,stillMissing:null,
    nested:'',transparent:'',direct:{text:'tomatojn',rowspan:1,colspan:1,header:false}});
});

test('source cell review reads the alternate Marathi direct-case row without changing table preferences or taking focus',async t=>{
  const name='disclosure.wikblb.xz',root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/tl-society/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{size:2832,sha256:'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918'});
  const member={...index,name,id:name},hit=exact(collections([member]),{title:'समाज',context:name});
  const entry=await readEntry([member],hit,(_,r)=>source.read(r.offset,r.length));
  const page=await readerPage(t);
  const result=await page.evaluate(async entry=>{
    const {renderEntry,readingDisclosureState}=await import('/renderer.js');
    const {expandArticleForInspection,observeSourceTableCell}=await import('/check-edition-text.js');
    const main=document.querySelector('main'),actions=[],key='wikidict.visibility.'+JSON.stringify(['tlwiktionary','inflection']);
    localStorage.setItem(key,'false');
    main.replaceChildren(renderEntry({...entry,source_edition:'tlwiktionary'},(...a)=>actions.push(a)));
    expandArticleForInspection(main);
    const fold=document.getElementById('Paukulan_2'),[left,right]=fold.querySelectorAll('.table-disclosure button');
    right.click();right.focus(); // Deliberately mixed category state.
    const inspect=(row,cell)=>observeSourceTableCell(main,fold.id,[1,row,cell]).cell;
    const before=readingDisclosureState(main),hiddenBefore=left.closest('table').rows[1].hidden;
    const header=inspect(1,1),alternate=inspect(2,1),regular=inspect(5,1);
    return {header,alternate,regular,hiddenBefore,hiddenAfter:left.closest('table').rows[1].hidden,
      sameState:JSON.stringify(before)===JSON.stringify(readingDisclosureState(main)),
      preference:localStorage.getItem(key),focus:document.activeElement===right,actions};
  },entry);
  assert.deepEqual(result,{header:{text:'Declension of समाज (masc cons-stem)',header:true,rowspan:1,colspan:4},
    alternate:{text:'direct singular',header:true,rowspan:1,colspan:1},regular:{text:'nominative प्रथमा',header:true,rowspan:1,colspan:1},
    hiddenBefore:true,hiddenAfter:true,sameState:true,preference:'false',focus:true,actions:[]});
});

test('bulk review finds swapped or omitted Marathi grids within one section and a lost Ukrainian cell among prose blocks',async t=>{
  const root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/tl-society/',import.meta.url)),name='disclosure.wikblb.xz';
  const {source,index}=await openPublicationIndex(root,name,{size:2832,sha256:'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918'});
  const member={...index,id:name,name},hit=exact(collections([member]),{title:'समाज',context:name});
  const marathi=await readEntry([member],hit,(_,r)=>source.read(r.offset,r.length));
  const reply=JSON.parse(await ukrainianTomatoEvidence('english-reader123.json','3a250492b52fba2156e80159ad98f016e189ce190027bac76ef73800e3f75065'));
  const page=await readerPage(t);
  const observed=await page.evaluate(async ({marathi,reply})=>{
    const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
    const {entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
    const main=document.querySelector('main');
    const audit=entry=>entryTextProblems(entry,main.innerText,main.querySelectorAll('td,th,p').length,[],main).tableGridExamples??[];
    const mount=entry=>{main.replaceChildren(renderEntry(entry,()=>{}));expandArticleForInspection(main);};
    mount(marathi);const first=audit(marathi),section=document.getElementById('Paukulan_2');
    const [a,b]=section.querySelectorAll(':scope > .table-scroll');a.before(b);
    const swapped=audit(marathi);b.remove();const omitted=audit(marathi);
    const english=validate(reply).entries[0];mount(english);
    const healthy=audit(english),grid=main.querySelector('table'),row=grid.rows[1];
    const spelling=row.cells[1].textContent;
    // Keep its spelling on the page, under the same section but outside the grid.
    row.deleteCell(1);grid.closest('.table-scroll').after(document.createTextNode(spelling));
    return {first,swapped,omitted,healthy,spelling,damaged:audit(english),section:grid.closest('details').id};
  },{marathi,reply});
  assert.deepEqual(observed.first,[]);assert.deepEqual(observed.healthy,[]);assert.equal(observed.spelling,'tomatoes');
  assert.deepEqual(observed.swapped,[{section:'Paukulan_2',table:1,expectedRows:12,actualRows:6},
    {section:'Paukulan_2',table:2,expectedRows:6,actualRows:12}]);
  assert.deepEqual(observed.omitted,[{section:'Paukulan_2',expectedTables:2,actualTables:1}]);
  assert.deepEqual(observed.damaged,[{section:observed.section,row:2,expectedCells:2,actualCells:1}]);
});

test('legacy English edition grids stay bound to their unique Reader section, never a repeated heading label',async t=>{
  const name='English-extreme.wikblb.xz',root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{size:305804,sha256:'90a581c7a87a985818d62c0a10300aa8f7153ab5c14a755a4e5d513ef72f3fde'});
  const member={...index,id:name,name},hit=exact(collections([member]),{title:'elephant',context:name});
  const entry=await readEntry([member],hit,(_,r)=>source.read(r.offset,r.length));
  assert.equal(entry.presentation_version,'DPR2');
  const section=entry.sections.find(s=>s.title==='See also');assert.ok(section&&!section.anchor);
  assert.equal(section.blocks.find(b=>b.table).table.rows[2].cells[6].spans[0].text,'soldier');
  const page=await readerPage(t);
  const result=await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js'),{entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
    const main=document.querySelector('main');
    const mount=()=>{main.replaceChildren(renderEntry(entry,()=>{}));expandArticleForInspection(main);};
    const issues=()=>entryTextProblems(entry,main.innerText,main.querySelectorAll('p,td,th').length,[],main).tableGridExamples??[];
    mount();const good=issues(),section=document.getElementById('See_also'),cell=section.querySelector('table').rows[2].cells[6];
    const spelling=cell.textContent;cell.remove();section.append(spelling);const dropped=issues();
    // DPR2 has no recorded section id. A second section with the same title
    // makes this compatibility address ineligible; do not credit either by name.
    const model=entry.sections.find(s=>s.title==='See also');entry.sections.push({...model,blocks:[]});
    mount();const ambiguousId=main.querySelector('[id="See_also"]');return {good,dropped,ambiguousId:!!ambiguousId,ambiguous:issues()};
  },entry);
  assert.deepEqual(result,{good:[],dropped:[{section:'See_also',row:3,expectedCells:7,actualCells:6}],ambiguousId:false,ambiguous:[]});
});

test('Reader Back restores the chess table column visited before following an outside elephant link',async t=>{
  const name='English-extreme.wikblb.xz',root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,name,{size:305804,sha256:'90a581c7a87a985818d62c0a10300aa8f7153ab5c14a755a4e5d513ef72f3fde'});
  const {page,article,reads,lookups}=await compiledMemberVisit(t,source,{...index,id:name,name},'elephant',
    {historyLimit:0,collapseOtherSections:false,collapseEtymology:false});
  await page.setViewportSize({width:360,height:720});
  const port=article.locator('#See_also > .table-scroll');
  const outside=article.locator('#Etymology a').filter({hasText:/^elephant$/u}).first();
  const offset=()=>port.evaluate(p=>p.scrollLeft);
  assert.equal(await offset(),0);
  await port.hover();await page.mouse.wheel(1100,0);
  await page.waitForFunction(()=>{const p=document.querySelector('#See_also > .table-scroll');return p.scrollLeft>0 && p.scrollLeft+p.clientWidth>=p.scrollWidth-1;});
  const right=await offset();await page.mouse.move(0,0);
  // Match focus as well as geometry: the article's own focus ring paints
  // over the table's two outermost pixels when the article has focus.
  await outside.focus();
  const painted=()=>port.screenshot({animations:'disabled'});
  const expected=await painted();
  await outside.press('Enter');
  const back=article.getByRole('button',{name:'Back',exact:true});await back.waitFor();
  assert.equal(await offset(),0,'new visit must start at its own initial column');
  await back.press('Enter');await back.waitFor({state:'detached'});
  await page.waitForFunction(()=>document.activeElement?.closest('#Etymology'));
  assert.deepEqual(lookups,[['elephant','Middle French']]);
  assert.deepEqual(reads,['elephant','elephant','elephant']);
  assert.equal(await outside.evaluate(a=>a===document.activeElement),true);
  assert.equal(await offset(),right,'Back lost the independently scrolled last column');
  assert.equal(createHash('sha256').update(await painted()).digest('hex'),createHash('sha256').update(expected).digest('hex'));
});

async function romanianTranslationEvidence(){
  const base=new URL('../../compiler/src/encoder/testdata/ro-casa-etymology83/',import.meta.url);
  const [source,reader]=await Promise.all(['page.raw.wikitext','reader.json'].map(name=>readFile(new URL(name,base))));
  assert.equal(createHash('sha256').update(source).digest('hex'),'38ea070097ee1026b33e25336d9611820d4c9a005cb61f13989f4065e9d2dc4d');
  assert.equal(createHash('sha256').update(reader).digest('hex'),'d7086f12204989b8d122111342b81d86c398dfedc8cd9ba1ab101cab03ad8a0e');
  const sections=source.toString().split('{{-trans-}}');assert.equal(sections.length,3);
  const translated=s=>[...s.split('{{)}}')[0].matchAll(/\{\{trad\|([^|}]+)\|([^|}]+)\}\}/gu)].map(([,code,word])=>({code,word}));
  assert.deepEqual(translated(sections[2]),[]);
  const words=translated(sections[1]);assert.equal(words.length,18);
  return {reply:JSON.parse(reader),words};
}

test('Romanian translations retain their own keyboard language and sense even when the spellings agree',async t=>{
  const {reply,words}=await romanianTranslationEvidence(),page=await readerPage(t);
  const labels={ar:'arabă',hr:'croată',en:'engleză',eo:'esperanto',fi:'finlandeză',fr:'franceză',da:'daneză',
    de:'germană',he:'ebraică',hu:'maghiară',it:'italiană',ja:'japoneză',nl:'neerlandeză',pl:'poloneză',ru:'rusă',es:'spaniolă',sv:'suedeză'};
  await page.evaluate(async reply=>{
    const {validate}=await import('/validate.js'),{renderEntry}=await import('/renderer.js');
    document.documentElement.lang='ro';window.actions=[];
    document.querySelector('main').replaceChildren(renderEntry(validate(reply).entries[0],(...a)=>actions.push(a)));
  },reply);
  const section=page.locator('#Traduceri'),terms=section.locator('td a[href^="#"]');
  assert.equal(await terms.count(),words.length);assert.equal(await page.locator('#Traduceri_2 td a').count(),0);
  for(let i=0;i<words.length;i++){
    const {code,word}=words[i],link=terms.nth(i),target=word+'#'+labels[code];
    assert.equal(await link.and(section.getByRole('link',{name:word,exact:true})).count(),1);
    assert.equal(await link.getAttribute('href'),'#'+encodeURIComponent(target));
    await link.focus();
    assert.equal(await link.evaluate((a,code)=>a===document.activeElement && a.matches(':lang('+code+')'),code),true,word+' ('+code+')');
    assert.deepEqual(await page.evaluate(()=>actions.splice(0)),[]);
    await page.keyboard.press('Enter');assert.deepEqual(await page.evaluate(()=>actions.splice(0)),[[target]]);
  }
});

test('bulk review distinguishes same-spelling translation languages, lookup fragments and edition links inside a physical column',async t=>{
  const {reply}=await romanianTranslationEvidence(),page=await readerPage(t);
  await page.evaluate(async reply=>{
    const {renderEntry}=await import('/renderer.js'),{validate}=await import('/validate.js');
    const {entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
    const main=document.querySelector('main'),entry=validate(reply).entries[0];
    window.probe=fault=>{
      main.replaceChildren(renderEntry(entry,()=>{}));expandArticleForInspection(main);
      const cell=document.getElementById('Traduceri').querySelector('table').rows[0].cells[2];
      const [it,es]=Array.from(cell.querySelectorAll('a[href^="#"]')).filter(a=>a.textContent==='casa');
      if(fault==='lookup')it.href=es.href;
      if(fault==='language')it.lang='es';
      if(fault==='edition')cell.querySelector('a[href^="https://it."]').href=cell.querySelector('a[href^="https://es."]').href;
      if(fault==='label'){
        const walk=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT);
        while(walk.nextNode())if(walk.currentNode.data==='italiană: '){walk.currentNode.data='spaniolă: ';break;}
      }
      return entryTextProblems(entry,main.innerText,main.querySelectorAll('td,th,p').length,[],main).tableGridExamples??[];
    };
  },reply);
  for(const width of [390,1000]){
    await page.setViewportSize({width,height:760});
    assert.deepEqual(await page.evaluate(()=>probe()),[]);
    for(const [fault,reason] of [['lookup','bullet-line-links'],['language','bullet-line-language'],
      ['edition','bullet-line-links'],['label','bullet-line-text']])
      assert.deepEqual(await page.evaluate(f=>probe(f),fault),[{section:'Traduceri',row:1,cell:3,reason,line:2}],fault);
  }
});

test('dated Greek siblings open the addressed language, not a same-headword record with inert body metadata',async t=>{
  const page=await readerPage(t),members=await greekMembers();
  const id=name=>members.find(m=>m.metadata.language===name).id;
  const views=collections(members),read=hit=>readEntry(members,hit,(m,r)=>m.source.read(r.offset,r.length));
  const follow=(context,fragment,fetch=read)=>readingLink(views,{context,fragment,title:'Wiktionary'},fetch);
  const mount=entry=>page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    window.jumps=[];document.querySelector('main').replaceChildren(renderEntry(entry,(...args)=>window.jumps.push(args)));
  },entry);
  const reveal=fragment=>page.evaluate(async fragment=>{
    const {revealFragment}=await import('/renderer.js'),main=document.querySelector('main');
    const reached=revealFragment(main,fragment),focus=document.activeElement;
    const box=(focus.querySelector(':scope > summary')??focus).getBoundingClientRect();
    return {reached,id:focus.id,visible:main.contains(focus)&&box.height>0&&box.bottom>0&&box.top<innerHeight};
  },fragment);
  const german=await read(exact(views,{context:id('Γερμανικά'),title:'Wiktionary'}));await mount(german);
  const link=page.locator('a[href="#'+encodeURIComponent('Wiktionary#Αγγλικά (en)')+'"]');
  assert.equal(await link.count(),1);await link.focus();
  assert.ok(await link.evaluate(a=>a===document.activeElement));assert.deepEqual(await page.evaluate(()=>window.jumps),[]);
  await page.keyboard.press('Enter');
  assert.deepEqual(await page.evaluate(()=>window.jumps),[['Wiktionary#Αγγλικά (en)']]);
  const englishHit=await follow(id('Γερμανικά'),'Αγγλικά (en)');assert.equal(englishHit.context,id('Αγγλικά'));
  const english=await read(englishHit);await mount(english);
  assert.deepEqual(await reveal('Αγγλικά (en)'),{reached:true,id:'Αγγλικά_(en)',visible:true});

  // Controlled change to the decoded older record only. DPRH can store an ID
  // on a paragraph, but does not expose it as a destination in the Reader.
  assert.equal(english.presentation_version,'DPRH');
  const paragraph=english.sections.flatMap(s=>s.blocks).find(b=>b.kind==='paragraph');
  assert.ok(paragraph);paragraph.anchor='Γερμανικά_(de)';
  await mount(english);assert.equal((await reveal('Γερμανικά (de)')).reached,false);
  const back=await follow(id('Αγγλικά'),'Γερμανικά (de)',h=>h.context===id('Αγγλικά')?english:read(h));
  assert.equal(back.context,id('Γερμανικά'));await mount(await read(back));
  assert.deepEqual(await reveal('Γερμανικά (de)'),{reached:true,id:'Γερμανικά_(de)',visible:true});
});

test('all ten EL855 source headings and their fallback IDs stay with their language after splitting the page',async t=>{
  const page=await readerPage(t),reference=await greekReference(page);
  const original=await reference.evaluate(()=>{
    const editions=[];
    for(const el of document.querySelectorAll('.mw-parser-output :is(h2,h3,h4,h5,h6)[id]')){
      const level=Number(el.tagName[1]),title=el.textContent.trim();
      if(level===2) editions.push({heading:title.replace(/ \([a-z]+\)$/u,''),sections:[]});
      editions.at(-1).sections.push({level,title,id:el.id,fallback:el.querySelector('[typeof="mw:FallbackId"]')?.id});
    }
    return editions;
  });
  const originalLink=reference.locator('.mw-parser-output a.mw-selflink-fragment').and(reference.getByRole('link',{name:'Wiktionary',exact:true}));
  assert.equal(await originalLink.count(),1);
  const sourceRoute=await originalLink.evaluate(a=>({section:a.closest('section').getAttribute('aria-labelledby'),href:a.getAttribute('href')}));
  assert.deepEqual(sourceRoute,{section:'Ετυμολογία_2',href:'#Αγγλικά_(en)'});
  await originalLink.press('Enter');
  await reference.waitForFunction(id=>decodeURIComponent(location.hash.slice(1))===id,sourceRoute.href.slice(1));
  assert.equal(await reference.locator(':target').textContent(),'Αγγλικά (en)');
  await reference.close();

  const members=await greekMembers(),views=collections(members);
  const read=hit=>readEntry(members,hit,(m,r)=>m.source.read(r.offset,r.length));
  assert.deepEqual(original.map(v=>[v.heading,v.sections.length]),[['Αγγλικά',4],['Γερμανικά',3],['Ολλανδικά',3]]);
  const unique=new Set();
  for(const {heading,sections} of original){
    const owner=members.find(m=>m.metadata.language===heading);assert.ok(owner,heading);
    const value=await read(exact(views,{context:owner.id,title:'Wiktionary'}));
    assert.deepEqual(value.sections.map(s=>({level:s.level,title:s.title,id:s.anchor,fallback:s.anchor_fallback})),sections);
    for(const {id,fallback} of sections)for(const fragment of [id,fallback]){
      assert.ok(fragment && !unique.has(fragment));unique.add(fragment);
      for(const other of members.filter(m=>m!==owner)){
        const hit=await readingLink(views,{context:other.id,title:'Wiktionary',fragment},read);
        assert.equal(hit?.dictionary,owner.id,other.metadata.language+' -> '+fragment);
      }
    }
    for(const width of [390,1000]){
      await page.setViewportSize({width,height:760});
      const observed=await page.evaluate(async({value,sections})=>{
        const {renderEntry,revealFragment}=await import('/renderer.js'),main=document.querySelector('main');
        return sections.flatMap(({id,fallback})=>[id,fallback].map(fragment=>{
          main.replaceChildren(renderEntry(value,()=>{}));
          const reached=revealFragment(main,fragment),focus=document.activeElement;
          const label=focus.querySelector(':scope > summary')??focus,box=label.getBoundingClientRect();
          return {fragment,reached,id:focus.id,section:focus.closest('details')?.id,visible:main.contains(focus)&&label.checkVisibility()&&box.width>0&&box.height>0&&
            box.top<innerHeight&&box.bottom>0&&box.left<innerWidth&&box.right>0};
        }));
      },{value,sections});
      assert.deepEqual(observed,sections.flatMap(({id,fallback})=>[id,fallback].map(fragment=>({fragment,reached:true,id:fragment,section:id,visible:true}))));
    }
  }
  assert.equal(unique.size,20);
});

test('Back restores the German source link when the addressed English record has the identical headword',async t=>{
  const members=await greekMembers(),views=collections(members);
  const read=hit=>readEntry(members,hit,(m,r)=>m.source.read(r.offset,r.length));
  const page=await compiledNavigationPage(t,members,views,read,{historyLimit:0,collapseEtymology:true,collapseOtherSections:true});
  await page.setViewportSize({width:390,height:740});
  const title='Wiktionary',german='Γερμανικά',english='Αγγλικά';
  await page.getByRole('searchbox',{name:'Find a word'}).fill(title);
  const result=page.getByRole('button',{name:'Open '+title,exact:true}).filter({has:page.getByText(german+' · el.wiktionary.org',{exact:true})});
  await result.press('Enter',{timeout:5000});
  const article=page.getByRole('article',{name:'Dictionary entry'}),source=article.locator('details[id="Ετυμολογία_2"]');
  assert.equal(await article.locator('.entry-language').textContent(),german);
  assert.equal(await source.evaluate(d=>d.open),false);
  await source.locator(':scope > summary').press('Enter');
  const href='#'+encodeURIComponent(title+'#Αγγλικά (en)');
  const link=source.getByRole('link',{name:title,exact:true}).and(page.locator('a[href="'+href+'"]'));
  await link.focus();assert.ok(await link.evaluate(a=>a===document.activeElement));
  await link.press('Enter');
  await page.waitForFunction(english=>document.querySelector('#entry .entry-language')?.textContent===english,english,{timeout:5000});
  assert.equal(await article.locator('h1').textContent(),title);
  assert.deepEqual(await article.evaluate(a=>[document.activeElement.id,a.contains(document.activeElement),document.activeElement.open]),
    ['Αγγλικά_(en)',true,true]);
  await page.setViewportSize({width:1000,height:740});
  await article.getByRole('button',{name:'Back',exact:true}).press('Enter');
  await page.waitForFunction(href=>document.activeElement?.getAttribute('href')===href,href,{timeout:5000});
  assert.equal(await article.locator('h1').textContent(),title);
  assert.equal(await article.locator('.entry-language').textContent(),german);
  assert.ok(await link.evaluate(a=>{
    const r=a.getBoundingClientRect();
    return a===document.activeElement && a.closest('details').open && a.checkVisibility() &&
      r.width>0&&r.height>0&&r.bottom>0&&r.top<innerHeight&&r.right>0&&r.left<innerWidth;
  }));
});

test('sibling review keeps the Cherokee direct destination distinct from its capitalized DAL1 alias',async()=>{
  const {siblingCatalogFor}=await import('./check-edition-record-owners.mjs');
  const members=await retainedCherokeeMembers(true),files=new Map(members.map(m=>[
    (m.metadata.kind==='language'?'languages/':'')+m.name.slice('chrwiktionary-20261001-'.length),m]));
  const origin=[...files.keys()].find(id=>files.get(id).id==='unclassified');
  const visits=[],reads=[];
  const catalogFor=siblingCatalogFor(origin,{edition:'chrwiktionary',date:'20261001',members:files,openIndex:id=>{
    visits.push(id);const m=files.get(id);
    return {index:m,source:{read(offset,length){reads.push([m.id,offset,length]);return m.source.read(offset,length);}}};
  }});
  const catalog=await catalogFor('abandon');
  assert.equal(visits.length,3);assert.deepEqual(reads,[['english',5786,1430]]);
  assert.equal(catalog.find(d=>d.id===origin).rows.length,0);
  const target=catalog.find(d=>d.rows.length);
  assert.equal(createHash('sha256').update(target.bytes).digest('hex'),'55f3fabedd5abe31c2520b76a39485c5aed518951b43a95b298fcc97d2e610b7');
  const hit=await readingLink(collections(catalog),{context:origin,title:'abandon'},()=>assert.fail('No fragment requested'));
  assert.equal(hit.dictionary,target.id);assert.equal(hit.source_edition,'chrwiktionary');
  assert.equal(await catalogFor('abandon'),catalog);assert.equal(visits.length,3);
  // This is a different source page, not a second spelling of the direct row.
  await assert.rejects(catalogFor('Abandon'),/requires an alias-aware review for Abandon/);
  assert.deepEqual(reads,[['english',5786,1430]]);
});

test('Saved and History keep both Cherokee arrivals when the redirect key and displayed target are identical',async t=>{
  const members=await retainedCherokeeMembers(true),views=collections(members),reads=[];
  const owners=members.filter(m=>m.metadata.kind==='language'),title='Abstinence',target='abstinence';
  const saved=owners.map(m=>({...exact(views,{context:m.id,title}),clue:'Old clue: '+m.metadata.language}));
  assert.deepEqual(saved.map(h=>[h.dictionary,h.raw_key]),[['aliases','1\tAbstinence'],['aliases','1\tAbstinence']]);
  const listed=members.map(m=>({id:m.id,name:m.name,...m.metadata,count:m.rows.length}));
  const page=await savedSelectionPage(t,members,saved,listed,reads);
  await page.setViewportSize({width:390,height:740});
  const article=page.getByRole('article',{name:'Dictionary entry'}),cdp=await page.context().newCDPSession(page);
  const go=name=>page.getByRole('button',{name,exact:true}).press('Enter');
  const controls=(action,owner)=>page.getByRole('button',{name:action+' '+title,exact:true})
    .and(page.locator('[aria-description^="'+owner.metadata.language+' · chr.wiktionary.org"]'));
  await go('Saved');
  const open=page.getByRole('button',{name:'Open '+title,exact:true});await open.first().waitFor();
  const ax=await cdp.send('Accessibility.getFullAXTree');
  assert.deepEqual(ax.nodes.filter(n=>n.role?.value==='button'&&n.name?.value==='Open '+title)
    .map(n=>n.description?.value).sort(),owners.map(m=>m.metadata.language+' · chr.wiktionary.org. Old clue: '+m.metadata.language).sort());
  for(const owner of owners){
    const prior=reads.length;
    await controls('Open',owner).press('Enter');
    await article.getByRole('heading',{name:target,exact:true,level:1}).waitFor();
    assert.equal(await article.locator('.entry-language').textContent(),owner.metadata.language);
    assert.deepEqual(reads.slice(prior),[['aliases','1\tAbstinence'],[owner.id,target]]);
    assert.equal(await article.getByRole('button',{name:'Bookmark'}).getAttribute('aria-pressed'),'true');
    const sense=article.locator('details').filter({hasText:'ᎠᏑᎳᎪᎢᏍᏗ'});
    assert.equal(await sense.count(),owner.id==='english'?1:0);
    if(owner.id==='english'){
      if(!await sense.evaluate(d=>d.open))await sense.locator(':scope > summary').press('Enter');
      assert.match(await sense.innerText(),/ᎠᏑᎳᎪᎢᏍᏗ/u);
    }
    await go('Saved');
  }
  const state=await page.evaluate(()=>window.saves.at(-1));
  assert.deepEqual(state.saved.map(h=>h.context),owners.map(m=>m.id));
  assert.deepEqual(state.history.map(h=>h.context),owners.map(m=>m.id).reverse());
  assert.ok(state.saved.every(h=>!h.clue.startsWith('Old clue:')));
  assert.notEqual(state.saved[0].clue,state.saved[1].clue);
  await controls('Remove',owners[0]).press('Enter');
  await page.waitForFunction(()=>document.activeElement?.getAttribute('aria-label')==='Remove Abstinence');
  assert.ok(await controls('Remove',owners[1]).evaluate(b=>b===document.activeElement));
  await go('History');assert.equal(await open.count(),2);
  await controls('Open',owners[0]).press('Enter');await article.getByRole('heading',{name:target,exact:true,level:1}).waitFor();
  assert.equal(await article.locator('.entry-language').textContent(),owners[0].metadata.language);
  assert.equal(await article.getByRole('button',{name:'Bookmark'}).getAttribute('aria-pressed'),'false');
  assert.deepEqual(await page.evaluate(()=>window.saves.at(-1).saved.map(h=>h.context)),[owners[1].id]);
});

test('removing a saved redirect survives a Reader reload without removing its other language or History',async t=>{
  const members=await retainedCherokeeMembers(true),views=collections(members),owners=members.filter(m=>m.metadata.kind==='language');
  const hits=owners.map(m=>exact(views,{context:m.id,title:'Abstinence'}));
  const {build}=await import('esbuild');
  const {outputFiles:[worker]}=await build({entryPoints:[fileURLToPath(new URL('./import-worker.js',import.meta.url))],
    platform:'browser',format:'esm',bundle:true,write:false});
  const reads=[],page=await savedSelectionPage(t,members,hits,members.map(m=>({id:m.id,name:m.name,...m.metadata,count:m.rows.length})),reads,hits,
    p=>p.addInitScript(code=>{
      // Only state/saveState reach the actual worker. All dictionary reads use
      // the retained members in place; no dictionary is inserted or imported.
      let port;
      window.statePort=async(type,initial,StateWorker)=>{
        if(!port){
          const url=URL.createObjectURL(new Blob([code],{type:'text/javascript'}));
          const w=new StateWorker(url,{type:'module'}),pending=new Map();let id=0;
          w.onerror=e=>{for(const {reject} of pending.values())reject(Error(e.message));pending.clear();};
          w.onmessage=({data})=>{URL.revokeObjectURL(url);const {resolve,reject}=pending.get(data.id);pending.delete(data.id);
            data.error?reject(Error(data.error)):resolve(data.value);};
          port=(type,args)=>new Promise((resolve,reject)=>{pending.set(++id,{resolve,reject});w.postMessage({id,type,args});});
        }
        if(type==='state' && !sessionStorage.getItem('seeded')){
          await port('saveState',initial);sessionStorage.setItem('seeded','yes');
        }
        if(type==='saveState' && window.holdWrite){window.writeEntered=true;await window.holdWrite;}
        return port(type,type==='state'?{}:initial);
      };
    },worker.text));
  const open=page.getByRole('button',{name:'Open Abstinence',exact:true});
  const go=name=>page.getByRole('button',{name,exact:true}).press('Enter');
  await page.locator('#query').waitFor();await go('Saved');await open.first().waitFor();assert.equal(await open.count(),2);
  const remove=page.getByRole('button',{name:'Remove Abstinence',exact:true}).and(
    page.locator('[aria-description^="'+owners[0].metadata.language+' ·"]'));
  const sibling=open.and(page.locator('[aria-description^="'+owners[1].metadata.language+' ·"]'));
  const hold=()=>page.evaluate(()=>{window.writeEntered=false;window.holdWrite=new Promise((ok,no)=>{
    window.settleWrite=fail=>{window.holdWrite=null;fail?no(Error('Save rejected')):ok();};
  });});
  const start=async()=>{
    await remove.evaluate(b=>{const original=b.onclick;b.onclick=e=>{b.onclick=original;return window.removing=original.call(b,e);};});
    await remove.press('Enter');await page.waitForFunction(()=>window.writeEntered);
  };
  const settle=failed=>page.evaluate(async fail=>{window.settleWrite(fail);await window.removing;},failed);
  // Failed storage must not lose the selected row or move another control's focus.
  await hold();await start();await sibling.focus();await settle(true);
  assert.equal(await open.count(),2);assert.equal(await page.locator('#status').textContent(),'Save rejected');
  assert.ok(await sibling.evaluate(b=>b===document.activeElement));
  // Completion of the normal action, not a timeout waiting for autosave.
  await hold();await start();assert.equal(await open.count(),2);await sibling.focus();await settle(false);
  assert.equal(await open.count(),1);assert.ok(await sibling.evaluate(b=>b===document.activeElement));
  assert.equal(await page.locator('#status').textContent(),'');
  const byOwner=rows=>rows.map(r=>r.context);
  const after=await page.evaluate(()=>window.statePort('state'));
  assert.deepEqual(byOwner(after.saved),[owners[1].id]);assert.deepEqual(byOwner(after.history),byOwner(hits));
  await page.reload();await page.locator('#query').waitFor();await go('Saved');await open.waitFor();
  assert.equal(await open.getAttribute('aria-description'),owners[1].metadata.language+' · chr.wiktionary.org');
  await go('History');assert.equal(await open.count(),2);
  await open.and(page.locator('[aria-description^="'+owners[0].metadata.language+' ·"]')).press('Enter');
  const article=page.getByRole('article',{name:'Dictionary entry'});
  await article.getByRole('heading',{name:'abstinence',exact:true}).waitFor();
  assert.equal(await article.locator('.entry-language').textContent(),owners[0].metadata.language);
  assert.equal(await article.getByRole('button',{name:'Bookmark'}).getAttribute('aria-pressed'),'false');
  assert.deepEqual(reads,[['aliases','1\tAbstinence'],[owners[0].id,'abstinence']]);
});

test('Cherokee retained definitions display and activate the links authored in their dated first senses',async t=>{
  const raw=await readFile(new URL('../../compiler/tools/testdata/chr-terminal-doc/source-senses.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'31ae675f6ca176a4236b90d7af0148ad80b4497b3795d7a9864ead362d099c81');
  const {providers,pages}=JSON.parse(raw);
  const page=await readerPage(t),byTitle=new Map(pages.map(p=>[p[2],p]));
  const records=[];
  for(const member of await retainedCherokeeMembers(true)){
    if(member.metadata.kind!=='language')continue;
    const views=collections([member]);
    for(const row of member.rows){
      const witness=byTitle.get(row.title);if(!witness)continue;
      const entry=await readEntry([member],exact(views,{context:member.id,title:row.title}),(d,r)=>{
        assert.equal(r,row);return d.source.read(r.offset,r.length);
      });
      records.push([entry,witness]);
    }
  }
  assert.equal(records.length,29);assert.equal(new Set(records.map(([e])=>e.title)).size,29);
  for(const width of [390,900]){
    await page.setViewportSize({width,height:760});
    for(const [entry,[id,revision,title,code,label,roman,italicGap]] of records){
      const where=title+' (p'+id+'/r'+revision+')';
      await page.evaluate(async entry=>{
        const {renderEntry}=await import('/renderer.js');
        window.actions=[];
        document.querySelector('main').replaceChildren(renderEntry(entry,(...args)=>window.actions.push(args),{}));
      },entry);
      assert.equal(await page.locator('main h1').first().innerText(),title,where);
      const summaries=page.locator('main details:not([open]) > summary:visible');
      while(await summaries.count())await summaries.first().press('Enter');
      const tag=providers[code].label+' ('+code+')';
      assert.ok((await page.locator('main').innerText()).includes(tag),where);
      const sense=page.locator('.block:visible').filter({hasText:/^\s*\[1\]/u});
      assert.equal(await sense.count(),1,where);
      const clean=s=>s.replace(/\s+/gu,' ').trim(), target=label.trim();
      assert.equal(clean(await sense.innerText()),'[1] '+target+(roman?' ('+roman+')':''),where);
      const observed=await sense.locator(':scope > .body').evaluate(body=>{
        const nodes=document.createTreeWalker(body,NodeFilter.SHOW_TEXT);
        let italic='';
        for(let n=nodes.nextNode();n;n=nodes.nextNode())
          if(getComputedStyle(n.parentElement).fontStyle==='italic')italic+=n.data;
        return {text:body.textContent,italic};
      });
      const tail=roman ? (italicGap??' ')+'('+roman+')' : '';
      assert.deepEqual(observed,{text:'[1] '+label+tail,italic:italicGap===undefined?'':roman},where);
      const link=sense.getByRole('link',{name:target,exact:true});
      assert.equal(await link.textContent(),label,where);
      assert.equal(await link.getAttribute('href'),'#'+encodeURIComponent(target),where);
      await link.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.actions),[[target]],where);
    }
  }
});

test('Cherokee symbol tables open the original template’s image destinations with the keyboard',async t=>{
  const raw=await readFile(new URL('../../compiler/tools/testdata/chr-terminal-doc/symbol-table.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'c2b21f5a37f7c6ec3ef72479564511d3200dae0b8e3fb9533685fa89ecff8345');
  const {header,cells,callers}=JSON.parse(raw);
  const {directMembers,serveActions}=await import('./native-ui/tests/direct-reader.browser-fixture.mjs');
  const member=(await directMembers()).find(m=>m.id==='unclassified'),reads=[],lookups=[];
  const view=collections([member]);
  const page=await readerPage(t,{app:true,setup:p=>serveActions(p,[member],reads,{
    onAction(type,args){if(type==='exact')lookups.push(args.title);}
  })});
  page.setDefaultTimeout(7000);
  const article=page.getByRole('article',{name:'Dictionary entry'});
  const links=cells.filter(Array.isArray), cycle=links.map(([,title])=>title);
  async function search(title) {
    await page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name:'Search',exact:true}).press('Enter');
    await page.getByRole('searchbox',{name:'Find a word'}).fill(title);
    await page.getByRole('button',{name:'Open '+title,exact:true}).press('Enter');
  }
  async function check(title,width) {
    await article.getByRole('heading',{name:title,exact:true,level:1}).waitFor();
    await page.setViewportSize({width,height:760});
    const row=member.rows.find(r=>r.title===title);
    const e=await readEntry([member],exact(view,{context:member.id,title}),(m,r)=>m.file.source.read(r.offset,r.length));
    const tables=e.sections.flatMap(s=>s.blocks).filter(b=>b.kind==='table');
    assert.equal(tables.length,1,title);
    const [[h],[content]]=tables[0].table.rows.map(r=>r.cells);
    assert.equal(h.spans.map(s=>s.text+s.trail).join(''),header,title);
    assert.deepEqual(content.spans.map(s=>s.image?[s.image.file,s.target]:s.text),cells,title);
    assert.deepEqual(reads.at(-1),[member.id,row.offset,row.length]);
    const table=article.locator('table').filter({has:page.locator('th',{hasText:header.replace(/ +/g,' ')})});
    assert.equal(await table.count(),1,title);
    // Open just the real section(s) that enclose the authored table.
    for(const owner of await table.locator('xpath=ancestor::details').all())
      if(!await owner.evaluate(d=>d.open))await owner.locator(':scope > summary').press('Enter');
    const body=table.locator('td');
    const actions=body.getByRole('link');
    assert.deepEqual(await actions.evaluateAll(as=>as.map(a=>[
      a.querySelector('img')?.dataset.mediaState,decodeURIComponent(a.getAttribute('href').slice(1)),
      a.getAttribute('aria-label'),a.getBoundingClientRect().width>0])),links.map(([,dest])=>['disabled',dest,dest,true]));
    assert.equal(await body.textContent(),cells.filter(x=>typeof x==='string').join(''));
    return body;
  }
  await search(cycle[0]);
  for(const [i,title] of cycle.entries()){
    const body=await check(title,i%2?900:390),next=cycle[(i+1)%cycle.length];
    await body.getByRole('link',{name:next,exact:true}).press('Enter');
  }
  await article.getByRole('heading',{name:cycle[0],exact:true,level:1}).waitFor();
  assert.deepEqual(lookups,cycle.slice(1).concat(cycle[0]));
  for(const [, ,title] of callers)if(!cycle.includes(title)){
    await search(title);await check(title,390);
  }
  assert.equal(reads.length,callers.length+1);
});

test('direct native section requests use mounted IDs, not equal labels, empty aliases or a detached page', async t=>{
  const page=await readerPage(t);
  for(const file of ['article-route.mjs','direct-entry.mjs','entry.mjs','bindings.mjs'])
    await page.route('https://reader.test/native-ui/'+file,r=>readFile(new URL('./native-ui/'+file,import.meta.url))
      .then(body=>r.fulfill({contentType:'text/javascript',body})));
  const read=name=>readFile(new URL('../../renderer/native-ui/tests/fixtures/chr-direct/'+name+'.json',import.meta.url),'utf8').then(JSON.parse);
  const result=await page.evaluate(async ([entry,hit])=>{
    const {createArticleRoute}=await import('/native-ui/article-route.mjs');
    const view=document.querySelector('main'),action=document.createElement('button');
    // Controlled document binding with the archive's two real, same-label
    // section addresses. This tests route ownership, not WASM layout.
    class MountedDirectLexical {free(){}}
    const route=createArticleRoute(async()=>({MountedDirectLexical,mountDirectLexical(host,raw,selection){
      const e=JSON.parse(raw);if(JSON.parse(selection).raw_key!==hit.raw_key)throw Error('changed selection');
      const h=document.createElement('h1');h.textContent=e.title;host.append(h);
      for(const s of e.sections.filter(s=>s.anchor)){
        const d=document.createElement('details'),summary=document.createElement('summary'),alt=document.createElement('span');
        d.id=s.anchor;summary.textContent=s.title;alt.id=s.anchor_fallback;alt.className='compiled-fragment-alias';
        summary.append(alt);d.append(summary);host.append(d);
      }
      return new MountedDirectLexical();
    }}));
    const [one,two]=entry.sections.filter(s=>s.anchor);
    await route.mount({entryView:view,entry,hit,actions:action,fragment:two.anchor});
    const [first,second]=view.querySelectorAll('details');
    action.focus();
    const passive=route.revealFragment(two.anchor,false)&&second.open&&document.activeElement===action&&!first.open;
    const fallback=route.revealFragment(two.anchor_fallback)&&document.activeElement===second.firstElementChild;
    const primary=route.revealFragment(one.anchor.replaceAll('_',' '))&&first.open&&document.activeElement===first;
    const unknown=route.revealFragment(one.title+'-not-authored');
    const extra=document.createElement('div');extra.id=two.anchor;second.after(extra);
    const ambiguous=route.revealFragment(two.anchor);
    const moved=second.firstElementChild.firstElementChild;
    first.firstElementChild.append(moved);
    const foreign=route.revealFragment(two.anchor_fallback);
    route.dispose();
    return {passive,fallback,primary,unknown,ambiguous,foreign,retired:route.revealFragment(one.anchor)};
  },await Promise.all([read('entry'),read('hit')]));
  assert.deepEqual(result,{passive:true,fallback:true,primary:true,unknown:false,ambiguous:false,foreign:false,retired:false});
});

test('return to the activated Cherokee link even when a different occurrence kept DOM focus',async t=>{
  const {directMembers,serveActions}=await import('./native-ui/tests/direct-reader.browser-fixture.mjs');
  const books=await directMembers(), reads=[], lookups=[];
  const page=await readerPage(t,{app:true,setup:p=>serveActions(p,books,reads,{onAction(type,args){
    if(type==='exact')lookups.push(args.title);
  }})});
  const entry=page.getByRole('article',{name:'Dictionary entry'});
  const links=entry.getByRole('link',{name:'ᏗᏲᎯᏍᏗ',exact:true});
  const extent=title=>{
    const book=books.find(b=>b.id==='english'),row=book.rows.find(r=>r.title===title);
    return [book.id,row.offset,row.length];
  };
  await page.getByRole('searchbox',{name:'Find a word'}).fill('abandon');
  await page.getByRole('button',{name:'Open abandon',exact:true}).press('Enter');
  for(const width of [390,900]){
    await page.setViewportSize({width,height:760});
    assert.equal(await links.count(),2);
    const first=links.first(),activated=links.last();
    assert.notEqual(await first.getAttribute('href'),await activated.getAttribute('href'));
    await first.focus();
    // A pointer click need not focus its anchor; make that browser behavior
    // deterministic without synthesizing the click or the Reader lookup.
    await activated.evaluate(a=>a.addEventListener('mousedown',e=>e.preventDefault(),{once:true}));
    await activated.click();
    await entry.getByRole('heading',{name:'abuse',exact:true,level:1}).waitFor();
    await entry.getByRole('button',{name:'Back',exact:true}).press('Enter');
    await entry.getByRole('heading',{name:'abandon',exact:true,level:1}).waitFor();
    await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))));
    assert.equal(await activated.evaluate(a=>document.activeElement===a),true,'Back selected the focused link rather than the activated link');
  }
  assert.deepEqual(lookups,['abuse','abuse']);
  assert.deepEqual(reads,['abandon','abuse','abandon','abuse','abandon'].map(extent));
});

test('edition grid review keeps Betawi forms in their original cells below a disclosure caption',async t=>{
  const {entry}=await betawiPisanyRecord(),page=await readerPage(t);
  const result=await page.evaluate(async entry=>{
    const {renderEntry}=await import('/renderer.js');
    const {entryTextProblems,expandArticleForInspection}=await import('/check-edition-text.js');
    const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,()=>{}));
    expandArticleForInspection(main);
    const table=main.querySelector('table'),cell=(r,c)=>table.rows[r].cells[c];
    const issues=()=>entryTextProblems(entry,main.innerText,main.querySelectorAll('p,td,th').length,[],main).tableGridExamples??[];
    const intact=issues(),from=cell(3,1),to=cell(4,1);
    // Change only which grammatical case owns each form. Row sizes, spans,
    // every link target and the table-wide inventory of words remain intact.
    const words=[from.textContent,to.textContent];[from.textContent,to.textContent]=[words[1],words[0]];
    const swapped=issues();[from.textContent,to.textContent]=words;
    const link=cell(2,3).querySelector('a');link.textContent='pisani';
    return {words,intact,swapped,wrongLabel:issues()};
  },entry);
  assert.deepEqual(result.words,['pisanego','pisanemu']);
  assert.deepEqual(result.intact,[]);
  assert.deepEqual(result.swapped,[{section:'pisany_[pl]',row:4,cell:2,reason:'cell-text'}]);
  assert.deepEqual(result.wrongLabel,[{section:'pisany_[pl]',row:3,cell:4,reason:'link-label'}]);
});
