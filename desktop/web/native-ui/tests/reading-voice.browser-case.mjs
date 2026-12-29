// The actual app and Reader choose a voice; a controlled speech sink never emits audio.
import assert from 'node:assert/strict';
import {resolve} from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
import {openPublicationIndex} from '../../check-edition-publication.mjs';
import {comparePronunciationFailure} from './reading-pronunciation-error.browser-case.mjs';
import {findRecord,publicationMemberStem} from '../../library.js';
import {directMembers,serveActions,indexURL} from './direct-reader.browser-fixture.mjs';

const voiceMembers=[
  ['tl','tl-society','disclosure',2832,'e0939f8fe55bb31f92ffa4b5ad2b25d9d593e3d8e83983dfa166bcbf52d89918','समाज','mr'],
  ['vi','vi626','preferred-columns',5500,'2f3de04e810c639772d5b06f4fda606819b6a86822714d56df80a5ace237b7ff','tiếng Việt','vi'],
  ['hu','hu-klavulansav','article-exterior',6664,'9430388199d6cc1c9ea8a48fba5123aaf5021fc1a3c4482416357b6aa87ac67c','klavulánsav',''],
];

async function returnedLanguages(browser,stock,native) {
  const members=[];
  for(const [id,dir,stem,size,sha256,title,code] of voiceMembers) {
    const root=fileURLToPath(new URL('../../../../android/app/src/androidTest/assets/'+dir+'/',import.meta.url));
    const {index,source}=await openPublicationIndex(root,stem+'.wikblb.xz',{size,sha256});
    assert.equal(index.rows.length,1);assert.equal(index.rows[0].title,title);assert.equal(index.metadata.language_code,code);
    // Names identify the test library slots, not evidence of a complete generation.
    members.push({...index,id,name:id+'wiktionary-20261001-'+publicationMemberStem(index.metadata)+'.wikblb.xz',file:{id,size,source}});
  }
  const results={};
  for(const [role,root] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const ctx=await browser.newContext({viewport:{width:390,height:760},locale:'en-US',serviceWorkers:'block'});
    try {
      await ctx.route('**/*',r=>new URL(r.request().url()).origin===root.origin?r.continue():r.abort());
      const page=await ctx.newPage(),reads=[],errors=[];page.setDefaultTimeout(10000);page.on('pageerror',e=>errors.push(e.message));
      await serveActions(page,members,reads);
      await page.addInitScript(()=>{
        const voices=['en-US','tl-PH','hu-HU','vi-VN','MR-in'].map(lang=>({lang,localService:true,default:lang==='en-US'}));
        window.utterances=[];
        Object.defineProperty(window,'SpeechSynthesisUtterance',{value:class {constructor(text){this.text=text;}}});
        Object.defineProperty(window,'speechSynthesis',{value:{getVoices:()=>voices,cancel(){},
          speak:u=>window.utterances.push([u.text,u.voice.lang])}});
      });
      await page.goto(root.href);
      const entry=page.getByRole('article',{name:'Dictionary entry'}),chosen=[];
      for(const member of members) {
        const row=member.rows[0],code=member.metadata.language_code;
        await page.getByRole('button',{name:'Open '+row.title,exact:true}).press('Enter');
        await entry.locator('h1').waitFor();
        if(role==='native')await page.waitForFunction(()=>['native','error','unsupported'].includes(document.querySelector('#entry').dataset.nativeArticle));
        else assert.ok(await entry.locator('details').count()>0,'stock article must display its sections');
        const listen=entry.getByRole('button',{name:'Pronounce word offline'});
        await listen.press('Space');
        if(code)chosen.push([row.title,code==='mr'?'MR-in':'vi-VN']);
        else assert.equal(await page.locator('#status').textContent(),'No language is identified for offline pronunciation.');
        assert.deepEqual(await page.evaluate(()=>window.utterances),chosen);
        results[role+'/'+member.id]={title:row.title,language:code,article:await entry.getAttribute('data-native-article'),
          sections:await entry.locator('details').count(),reason:await entry.getByRole('status').allTextContents()};
        await page.getByRole('button',{name:'Search',exact:true}).press('Enter');
      }
      assert.deepEqual(reads,members.map(m=>[m.id,m.rows[0].offset,m.rows[0].length]));
      assert.deepEqual(errors,[]);
    } finally {await ctx.close();}
  }
  return results;
}

export async function compareReadingVoice(browser,stock,native) {
  const members=await directMembers(), english=members.find(m=>m.id==='english');
  assert.equal(english.metadata.language_code,'en');
  const row=findRecord(english.rows,'abandon'), result={};
  for(const [role,root] of [['stock',indexURL(stock)],['native',indexURL(native)]]) {
    const context=await browser.newContext({viewport:{width:390,height:760},locale:'en-US',serviceWorkers:'block'});
    try {
      await context.route('**/*',r=>new URL(r.request().url()).origin===root.origin?r.continue():r.abort());
      const page=await context.newPage(),reads=[],errors=[];
      page.setDefaultTimeout(10000);page.on('pageerror',e=>errors.push(e.message));
      await serveActions(page,members,reads);
      await page.addInitScript(()=>{
        const voice=(name,lang,localService,preferred=false)=>({name,lang,localService,default:preferred});
        const voices=[voice('remote','en-US',false,true),voice('other language','de',true,true),
          voice('other region','en-GB',true),voice('device region','EN-us',true)];
        window.voiceTest={voices,spoken:[]};
        Object.defineProperty(window,'SpeechSynthesisUtterance',{value:class {constructor(text){this.text=text;}}});
        Object.defineProperty(window,'speechSynthesis',{value:{
          getVoices:()=>voices,cancel(){},speak(u){window.voiceTest.spoken.push([u.text,u.voice.name,u.lang]);}
        }});
      });
      await page.goto(root.href);
      await page.getByRole('button',{name:'Open abandon',exact:true}).press('Enter');
      const entry=page.getByRole('article',{name:'Dictionary entry'}),listen=entry.getByRole('button',{name:'Pronounce word offline'});
      await entry.getByRole('heading',{name:'abandon',exact:true,level:1}).waitFor();
      if(role==='native')await page.waitForFunction(()=>['unsupported','error','native'].includes(document.querySelector('#entry').dataset.nativeArticle));
      const heard=()=>page.evaluate(()=>window.voiceTest.spoken);
      await listen.press('Enter');
      assert.deepEqual(await heard(),[['abandon','device region','EN-us']]);
      // Preserve a user's local default for the same dictionary language.
      await page.evaluate(()=>{window.voiceTest.voices[2].default=true;});
      await listen.press('Space');
      assert.deepEqual((await heard())[1],['abandon','other region','en-GB']);
      // No network or unrelated-language fallback, even on a second attempt.
      await page.evaluate(()=>window.voiceTest.voices.splice(2));
      await listen.press('Enter');
      assert.equal((await heard()).length,2);
      assert.equal(await page.locator('#status').textContent(),'No offline voice for this language is installed.');
      // Browser engines can populate or refresh voices after the first request.
      await page.evaluate(()=>window.voiceTest.voices.push({name:'newly available',lang:'en_US',localService:true}));
      await listen.press('Enter');
      assert.deepEqual((await heard())[2],['abandon','newly available','en_US']);
      assert.equal(await page.locator('#status').textContent(),'');
      assert.ok(await listen.evaluate(el=>el===document.activeElement));
      assert.deepEqual(reads,[[english.id,row.offset,row.length]]);assert.deepEqual(errors,[]);
      result[role]={dispatches:await heard(),nativeBody:await entry.getAttribute('data-native-article')};
    } finally {await context.close();}
  }
  return {...result,returnedLanguages:await returnedLanguages(browser,stock,native)};
}

if(process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
  assert.equal(process.argv.length,4,'usage: node reading-voice.browser-case.mjs STOCK_URL NATIVE_URL');
  const {chromium}=await import('playwright');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM,headless:true});
  try{console.log(await compareReadingVoice(browser,...process.argv.slice(2)));
    console.log(await comparePronunciationFailure(browser,...process.argv.slice(2)));}
  finally{await browser.close();}
}
