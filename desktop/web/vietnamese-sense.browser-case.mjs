import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {zstdDecompressSync} from 'node:zlib';
import {buildIndex, decode} from './blob.js';
import {openSource} from './xz.js';
import {inspectBatch} from './check-edition-batch.js';

const sha=bytes=>createHash('sha256').update(bytes).digest('hex');
async function vietnameseSource() {
  const bytes=await readFile(new URL('../../android/app/src/androidTest/assets/vi626/preferred-columns.wikblb.xz',import.meta.url));
  assert.equal(sha(bytes),'2f3de04e810c639772d5b06f4fda606819b6a86822714d56df80a5ace237b7ff');
  const source=await openSource(new Blob([bytes])),{metadata,rows}=await buildIndex(source,{publication:true});
  assert.deepEqual(metadata,{kind:'language',language_code:'vi',language:'Tiếng Việt'});
  assert.deepEqual(rows,[{title:'tiếng Việt',offset:45,length:47129}]);
  const payload=await source.read(rows[0].offset,rows[0].length);
  await source.verifyAllBlocks();
  assert.equal(sha(payload),'925a9af31967ffe2360126d18c0f5c1e69d6b5a702571ed33015fd0dc790bc27');
  const edition='viwiktionary',entry=decode(payload,{...metadata,title:rows[0].title,source_edition:edition});
  const capture=JSON.parse(zstdDecompressSync(await readFile(new URL('../../compiler/tools/testdata/vi-ready-anchor626/observation.json.zst',import.meta.url))));
  const [obs]=capture.pages;
  assert.deepEqual([capture.wiki,capture.date,obs.page_id,obs.title,obs.revision_id],[edition,'20261001',626,entry.title,2333787]);
  assert.equal(sha(obs.response),'f988e4d2bc70592697829ee797d95e88f678cbb4980e3c887fc26a6a30be92fb');
  return {entry,edition,html:JSON.parse(obs.response).parse.text};
}

export async function checkVietnameseSense(page) {
  const {entry,edition,html}=await vietnameseSource();
  const ref=await page.evaluate(async html=>{
    window.Product=Object.assign({},...await Promise.all(['/renderer.js','/media.js','/check-edition-text.js','/check-edition-link-name.js'].map(f=>import(f))));
    const template=document.createElement('template');template.innerHTML=html;
    const li=template.content.querySelector('li.senseid[data-id="Q9199"]');
    const lines=[...template.content.querySelectorAll('.translations-cell li,.translations-cell dd')].map(row=>{
      const own=row.cloneNode(true);for(const sub of own.querySelectorAll('ul,ol,dl'))sub.remove();
      return [Product.normalizeVisibleText(own.textContent),[...own.querySelectorAll('a')].map(a=>a.textContent)];
    });
    return {sense:Product.normalizeVisibleText(li.textContent),links:[...li.querySelectorAll('a')].map(a=>a.title),lines};
  },html);
  assert.equal(ref.links.length,8);
  assert.equal(ref.lines.length,51); // 47 language rows plus four owned detail rows
  assert.equal(ref.lines.reduce((n,[,links])=>n+links.length,0),115);

  for(const width of [390,960]){
    await page.setViewportSize({width,height:800});
    const [seen]=await page.evaluate(inspectBatch,{edition,entries:[entry]});assert.ifError(seen.error);
    const drawn=await page.evaluate(()=>{
      const body=document.querySelector('#Danh_từ .definition > .body');
      return {sense:Product.normalizeVisibleText(body.innerText),links:[...body.querySelectorAll('a')].map(a=>decodeURIComponent(a.hash.slice(1))),
        lines:[...document.querySelectorAll('#Dịch td :is(.list_item,.list_detail) > .body')].map(b=>[
          Product.normalizeVisibleText(b.innerText),[...b.querySelectorAll('a')].map(a=>a.textContent)
        ])};
    });
    assert.deepEqual(drawn,ref);
    assert.equal(seen.problems.missingSectionSenses,undefined,width+'px noun sense');
  }

  // Force the legitimate soft wrap regardless of the host font's exact advances.
  // Changing available width is not a change to the words or the stored links.
  const checks=await page.evaluate(entry=>{
    const main=document.querySelector('main'),body=main.querySelector('#Danh_từ .definition > .body');
    const links=[...body.querySelectorAll('a')],left=links.find(a=>a.textContent==='thanh điệu'),right=links.find(a=>a.textContent==='đơn âm');
    const measure=()=>Product.entryTextProblems(entry,main.innerText,1,[],main);
    const range=document.createRange();range.setStartAfter(left);range.setEndBefore(right);
    if(range.toString()!==' ')throw Error('Missing stored word separator');
    body.style.whiteSpace='nowrap';
    const width=left.getBoundingClientRect().right-body.getBoundingClientRect().left;
    body.style.whiteSpace='normal';body.style.width=Math.ceil(width)+'px';
    const wrapped=left.getBoundingClientRect().bottom<=right.getBoundingClientRect().top;
    const ok=measure(),href=right.getAttribute('href');right.href=left.href;
    const wrongLink=measure();right.setAttribute('href',href);right.style.opacity='0';
    const hidden=measure();right.style.removeProperty('opacity');
    // A visible but genuinely joined pair of words is still a different sense.
    range.deleteContents();
    const joined=measure();
    body.style.whiteSpace='nowrap'; // no wrap; a clipped space between touching links isn't drawn
    const gap=document.createElement('span');gap.textContent=' ';gap.style.cssText='display:inline-block;width:0;overflow:hidden;white-space:normal';
    range.insertNode(gap);
    const touching=Math.abs(left.getBoundingClientRect().right-right.getBoundingClientRect().left)<1;
    return {wrapped,ok,wrongLink,hidden,joined,touching,clipped:measure()};
  },entry);
  assert.equal(checks.wrapped,true);
  assert.equal(checks.ok.missingSectionSenses,undefined);
  assert.equal(checks.wrongLink.sectionLinkMismatches,1);
  assert.equal(checks.hidden.missingSectionSenses,1);
  assert.equal(checks.joined.missingSectionSenses,1);
  assert.equal(checks.touching,true);
  assert.equal(checks.clipped.missingSectionSenses,1);
}

// Compare destinations to the saved parse, not to the link labels. The
// red-link edit URL supplies a title but makes no language-fragment claim.
export async function checkVietnameseTranslationRoutes(page) {
  const {entry,html}=await vietnameseSource();
  await page.setViewportSize({width:390,height:800});
  const reference=await page.evaluate(async ({entry,html})=>{
    const {renderEntry}=await import('/renderer.js'),{linkTargetParts}=await import('/validate.js');
    window.routes=[];
    const navigate=(target,fragment)=>routes.push(linkTargetParts(target,fragment));
    document.querySelector('main').replaceChildren(renderEntry(entry,navigate));
    const template=document.createElement('template');
    template.innerHTML=html;
    return [...template.content.querySelectorAll('.translations-cell a')].map(a=>{
      const url=new URL(a.getAttribute('href'),'https://vi.wiktionary.org');
      if(url.hostname!=='vi.wiktionary.org') return {label:a.textContent,url:url.href};
      if(url.pathname.startsWith('/wiki/')) return {label:a.textContent,
        title:decodeURIComponent(url.pathname.slice(6)).replaceAll('_',' '),
        fragment:decodeURIComponent(url.hash.slice(1)).replaceAll('_',' ')};
      if(url.pathname!=='/w/index.php'||url.searchParams.get('action')!=='edit'||url.searchParams.get('redlink')!=='1'
          ||!url.searchParams.get('title')) throw Error('Unexpected original translation destination: '+url);
      return {label:a.textContent,title:url.searchParams.get('title').replaceAll('_',' ')};
    });
  },{entry,html});
  const links=page.locator('#Dịch td :is(.list_item,.list_detail) > .body a');
  const drawn=await links.evaluateAll(links=>links.map(a=>({label:a.textContent,href:a.getAttribute('href'),
    target:a.target,rel:a.rel,visible:a.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})})));
  assert.deepEqual([reference.length,drawn.length],[115,115]);
  const local=[];
  for(const [i,ref] of reference.entries()){
    const a=drawn[i];
    assert.equal(a.label,ref.label);
    assert.ok(a.visible,ref.label);
    if(ref.url){
      assert.equal(a.href,ref.url);
      assert.equal(a.target,'_blank');
      assert.ok(a.rel.split(/\s+/).includes('noopener'));
    }else{
      assert.ok(a.href.startsWith('#'));
      const [title,...parts]=decodeURIComponent(a.href.slice(1)).split('#');
      assert.equal(title,ref.title);
      if(ref.fragment!==undefined) assert.equal(parts.join('#'),ref.fragment);
      local.push({title,fragment:parts.join('#')});
      await links.nth(i).press('Enter');
    }
  }
  assert.deepEqual([reference.filter(x=>x.url).length,reference.filter(x=>x.fragment).length,local.length],[54,18,61]);
  assert.deepEqual(await page.evaluate(()=>window.routes),local);
}

export async function checkReviewedVietnameseDefinition(page) {
  const {verifySourceSense}=await import('./check-edition-record-owners.mjs');
  const {entry,html}=await vietnameseSource();
  const witness=await page.evaluate(async ({entry,html})=>{
    const template=document.createElement('template');template.innerHTML=html;
    const ref=template.content.querySelector('li.senseid[data-id="Q9199"]');
    const {renderEntry}=await import('/renderer.js');
    window.Product=await import('/check-edition-text.js');
    const main=document.querySelector('main');main.replaceChildren(renderEntry(entry,()=>{}));
    Product.expandArticleForInspection(main);
    return {heading:'Tiếng Việt',code:'vi',section:'Danh_từ',text:ref.textContent};
  },{entry,html});
  assert.deepEqual(await verifySourceSense(page,entry,witness),{owner:witness.heading,sectionFound:true,matches:1});
  const heading=page.locator('main h1');
  const previous=await heading.evaluate(h=>{const old=h.textContent;h.textContent='wrong entry';return old;});
  await assert.rejects(verifySourceSense(page,entry,witness),/Rendered source sense title differs/);
  await heading.evaluate((h,text)=>{h.textContent=text;},previous);
  // Two simultaneously mounted records cannot supply one another's proof.
  await page.evaluate(()=>{
    const label=document.querySelector('main .entry-language');label.after(label.cloneNode(true));
  });
  await assert.rejects(verifySourceSense(page,entry,witness),/Rendered source sense language differs/);
}
