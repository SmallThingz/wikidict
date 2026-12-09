// Inject an asynchronous local engine failure after the real word has been read.
// This measures app feedback and recovery, not synthesized audio.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {findRecord} from '../../library.js';
import {directMembers,indexURL,serveActions} from './direct-reader.browser-fixture.mjs';

export async function comparePronunciationFailure(browser,stock,native) {
  const members=await directMembers(), en=members.find(m=>m.id==='english'), word=findRecord(en.rows,'abandon');
  const result={};
  for(const width of [390,900])for(const [role,url] of [['stock',indexURL(stock)],['native',indexURL(native)]]){
    const ctx=await browser.newContext({viewport:{width,height:760},locale:'en-US',deviceScaleFactor:1,
      reducedMotion:'reduce',colorScheme:'light',serviceWorkers:'block'});
    try{
      await ctx.route('**/*',r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
      const reads=[],errors=[],page=await ctx.newPage();page.setDefaultTimeout(6000);page.on('pageerror',e=>errors.push(e.message));
      await serveActions(page,members,reads);
      await page.addInitScript(()=>{
        const voice={name:'Local English',lang:'en-US',localService:true};
        window.sent=[];
        Object.defineProperty(window,'SpeechSynthesisUtterance',{value:class{constructor(text){this.text=text;}}});
        Object.defineProperty(window,'speechSynthesis',{value:{cancel(){},getVoices:()=>[voice],speak:u=>window.sent.push(u)}});
      });
      await page.goto(url.href);
      const open=page.getByRole('button',{name:'Open abandon',exact:true});
      const entry=page.getByRole('article',{name:'Dictionary entry'});
      async function enter(){
        await open.press('Enter');await entry.locator('h1').first().waitFor({state:'attached'});
        if(role==='native')await page.waitForFunction(()=>['native','unsupported','error'].includes(document.querySelector('#entry').dataset.nativeArticle));
      }
      await enter();
      const listen=entry.getByRole('button',{name:'Pronounce word offline'}),status=page.locator('#status');
      const fail=i=>page.evaluate(i=>window.sent[i].onerror?.({error:'synthesis-failed'}),i);
      await listen.press('Enter');await listen.press('Space');await fail(0);
      assert.equal(await status.textContent(),'','retired utterance overwrote current reader');
      await fail(1);assert.equal(await status.textContent(),'Offline pronunciation failed. You can try again.');
      assert.ok(await status.evaluate(el=>el.classList.contains('error')));
      assert.ok(await listen.evaluate(el=>el===document.activeElement));
      await page.evaluate(()=>document.fonts.ready.then(()=>{}));
      const feedback={box:await status.boundingBox(),sha256:createHash('sha256').update(await status.screenshot({animations:'disabled'})).digest('hex')};
      await listen.press('Enter');
      assert.equal(await status.textContent(),'');
      assert.deepEqual(await page.evaluate(()=>window.sent.map(u=>[u.text,u.lang])),Array(3).fill(['abandon','en-US']));
      await page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name:'Search',exact:true}).press('Enter');
      await enter();await fail(2);assert.equal(await status.textContent(),'','late error affected a new visit to the same word');
      assert.deepEqual(reads,Array(2).fill([en.id,word.offset,word.length]));assert.deepEqual(errors,[]);
      result[width+'/'+role]={feedback,state:await entry.getAttribute('data-native-article')};
      if(role==='native')assert.deepEqual(feedback,result[width+'/stock'].feedback);
    }finally{await ctx.close();}
  }
  return result;
}
