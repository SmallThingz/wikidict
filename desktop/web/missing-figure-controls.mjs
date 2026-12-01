import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {decode} from './blob.js';
import {validateMissingFigure} from './missing-figure.js';

export async function verifyMissingFigure(page) {
  const bytes=await readFile(new URL('testdata/sd-malh-missing.dpr',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'2f4cd974cd7b1b611e1cdeec461851449f1afd1ff384b8878ff986d4aba9bfda');
  const entry=decode(bytes,{title:'مَلهَہ',kind:'language',language:'Sindhi',language_code:'sd',source_edition:'sdwiktionary'});
  const figure=entry.sections.flatMap(s=>s.blocks).map(b=>b.figure).find(Boolean);
  const missing=figure.missing_content,layout=figure.table_caption_layout;
  assert.equal(missing.label.text,'فائل:Malh.jpg');
  assert.equal(missing.width.value,180);
  assert.equal(layout.media.strut.direction,'rtl');
  for(const alter of [
    v=>{v.missing_content.width.value=0;},
    v=>{v.missing_content.label.kind='text';},
    v=>{v.table_caption_layout.wrapper.margin_values.top={auto:{}};},
    v=>{v.table_caption_layout.viewport_states.push(v.table_caption_layout.viewport_states[0]);},
    v=>{v.table_caption_layout.missing_link_paint.normal.foreground='#000000';},
    v=>{v.table_caption_layout.media.after={};}
  ]) {
    const invalid=structuredClone(figure);alter(invalid);
    assert.throws(()=>validateMissingFigure(invalid));
  }

  await page.addStyleTag({path:new URL('style.css',import.meta.url).pathname});
  await page.addStyleTag({content:':root{--wikidict-normal-body-size:16px}'});
  await page.setViewportSize({width:1000,height:900});
  await page.evaluate(entry=>{
    const root=document.querySelector('main');
    root.className='entry';root.dir='rtl';
    root.replaceChildren(Renderer.renderEntry(entry,()=>{},{allowImages:false,allowAudio:false}));
    window.missingFigureIdentity=root.querySelector('.compiled-missing-figure');
  },entry);
  const frame=page.locator('.compiled-missing-figure'),link=frame.getByRole('link',{name:missing.label.text,exact:true});
  assert.equal(await frame.locator('img').count(),0);
  assert.equal(await link.getAttribute('href'),'https://commons.wikimedia.org/wiki/Special:UploadWizard?uselang=sd&wpDestFile=Malh.jpg');
  const child=link.locator('.compiled-missing-label');
  assert.equal(await child.innerText(),missing.label.text);
  assert.equal(await frame.locator('figcaption').innerText(),'مَلھَہ مَلھَہ (راند)');
  for(const width of [1000,639,640]) {
    await page.setViewportSize({width,height:900});
    await page.waitForFunction(w=>getComputedStyle(window.missingFigureIdentity).float===(w<640?'none':'left'),width);
    const box=await frame.evaluate(el=>{
      const label=el.querySelector('.compiled-missing-label'),caption=el.querySelector('figcaption');
      const r=label.getBoundingClientRect(),c=caption.getBoundingClientRect(),f=el.getBoundingClientRect();
      return {same:el===window.missingFigureIdentity,frameWidth:f.width,labelWidth:r.width,labelOffset:r.left-f.left,
        captionWidth:c.width,below:c.top>=r.bottom,captionEnd:f.bottom-c.bottom,spacing:caption.firstElementChild.getBoundingClientRect().width};
    });
    assert.equal(box.same,true);assert.equal(box.frameWidth,190);assert.equal(box.labelWidth,182);
    assert.equal(box.labelOffset,4);assert.equal(box.captionWidth,190);assert.equal(box.below,true);
    assert.equal(box.captionEnd,0);assert.equal(box.spacing,width<640?0:15);
  }
  await page.mouse.move(0,0);
  const color=()=>child.evaluate(el=>getComputedStyle(el).color);
  assert.equal(await color(),'rgb(191, 60, 44)');
  await child.hover();assert.equal(await color(),'rgb(159, 53, 38)');
  await page.mouse.down();
  try{assert.equal(await color(),'rgb(97, 36, 25)');}
  finally{await page.mouse.move(0,0);await page.mouse.up();}
  await page.keyboard.press('Tab');await link.focus();
  assert.equal(await link.evaluate(el=>getComputedStyle(el).outlineWidth),'2px');
  assert.equal(await link.evaluate(el=>getComputedStyle(el).outlineColor),'rgb(51, 102, 204)');
  await link.evaluate(el=>el.addEventListener('click',event=>{event.preventDefault();el.dataset.activated=el.href;},{once:true}));
  await page.keyboard.press('Enter');
  assert.equal(await link.getAttribute('data-activated'),await link.getAttribute('href'));
}
