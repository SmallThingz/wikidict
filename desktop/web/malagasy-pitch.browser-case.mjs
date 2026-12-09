// Real native lookup receipts used by the retained desktop Reader tests.
// These are not generation manifests or reference screenshots.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';

export async function checkMalagasyPitch(page){
  for(const [name,sha,title,pitch,ring,nested,drop] of [
    ['horoscope','f5ae3abe999dad944b070b02af1f9665022e8c5a6f993eda4d5ed566d562cd58','ホロスコープ','ロスコ','ス',true,true],
    ['pegasus','958321f32501ee952e530231ac47db08f6764bad7d488f38794d7fa7b213d87b','ペガスス座','ガススざ','ス',true,false],
    ['tsukkomi','8ab54fcaa02cdbb71d7e3a1a937fc6f37240a328b64902ade016b2ab5e571600','突っ込み','っこみ','つ',false,false],
  ]){
    const bytes=await readFile(new URL('../tests/fixtures/mg-'+name+'-reader.json',import.meta.url));
    assert.equal(createHash('sha256').update(bytes).digest('hex'),sha);
    const reply=JSON.parse(bytes);assert.equal(reply.entries.length,1);
    const [entry]=reply.entries;assert.deepEqual([reply.query,entry.title,entry.language_code],[title,title,'ja']);
    for(const width of [390,1000]){
      await page.setViewportSize({width,height:780});
      await page.evaluate(async entry=>{
        const {renderEntry}=await import('/renderer.js');window.actions=[];
        document.querySelector('main').replaceChildren(renderEntry(entry,(...args)=>window.actions.push(args),
          {collapseOtherSections:false,collapsePronunciation:false}));
        await document.fonts.ready;
      },entry);
      const row=page.getByRole('cell').filter({has:page.getByRole('link',{name:drop?'Nakadaka':'Heiban',exact:true})});
      assert.equal(await row.count(),1);
      const boxes=row.locator('.compiled-inline-box');
      assert.equal(await boxes.count(),2);
      const high=boxes.filter({hasText:pitch}),dotted=boxes.filter({hasText:ring}).last();
      assert.equal(await dotted.textContent(),ring);
      const observed=await high.evaluate((el,ring)=>{
        const circle=[...el.closest('td').querySelectorAll('.compiled-inline-box')].find(b=>b.textContent===ring);
        const s=getComputedStyle(el),cs=getComputedStyle(circle),stroke=el.querySelector(':scope > .compiled-inline-box-overlay');
        const a=el.getBoundingClientRect(),b=circle.getBoundingClientRect(),r=stroke?.getBoundingClientRect();
        return {nested:el.contains(circle),top:s.borderTop,round:[cs.borderTopStyle,cs.borderTopWidth,cs.borderRadius],
          inlineOrder:el.contains(circle)?(b.left>a.left&&b.right<a.right):b.right<=a.left+.1,
          drop:r?{end:r.right-a.right,width:r.width,height:r.height,boxHeight:a.height-parseFloat(s.borderTopWidth),
            pointer:getComputedStyle(stroke).pointerEvents}:null};
      },ring);
      assert.equal(observed.nested,nested);assert.equal(observed.inlineOrder,true);
      assert.match(observed.top,/1px solid/);assert.deepEqual(observed.round,['dotted','1px','50%']);
      if(drop){
        assert.ok(Math.abs(observed.drop.end)<.1);assert.equal(observed.drop.width,1);
        assert.ok(Math.abs(observed.drop.height-.33*observed.drop.boxHeight)<1);
        assert.equal(observed.drop.pointer,'none');
      }else assert.equal(observed.drop,null);
      // Keep every glyph and box dimension. Isolate the ink of each mark
      // against its own unchanged crop; do not mistake text for a painted mark.
      async function expectInk(control,property,crop,label){
        const before=await crop.screenshot({animations:'disabled'});
        const saved=await control.evaluate((el,p)=>{const old=el.style[p];el.style[p]='transparent';return old;},property);
        try{assert.ok(!before.equals(await crop.screenshot({animations:'disabled'})),label+': '+title+' / '+width);}
        finally{await control.evaluate((el,[p,v])=>el.style[p]=v,[property,saved]);}
      }
      await expectInk(dotted,'borderColor',dotted,'missing devoicing ring');
      await expectInk(high,'borderTopColor',high,'missing high pitch');
      if(drop)await expectInk(high.locator(':scope > .compiled-inline-box-overlay'),'borderRightColor',high,'missing pitch drop');
      const accent=row.getByRole('link',{name:drop?'Nakadaka':'Heiban',exact:true});
      await accent.press('Enter');
      assert.deepEqual(await page.evaluate(()=>window.actions),[[drop?'中高型':'平板型']]);
    }
  }
}
