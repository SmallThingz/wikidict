// Check actual retained native lookup payloads in the Web reader. No blob
// rebuild, online navigation or inference about the rest of either edition.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {build} from 'esbuild';
import {chromium} from 'playwright';

const cases=[
  // One link in each of two independently numbered parts of speech.
  ['as-source-pos/assamese-normal-reader01.json','c6381519bc8ee787848723a956c146dc7aebe0c4267d254e99024faeda2c340a',
    'assamese',[['নাম','অসমীয়া'],['বিশেষণ','অসমীয়া']]],
  // The native lookup followed unvaba -> unwabu. Navigation below uses the
  // two internal translations, not their adjacent external dictionary links.
  ['zu-ibizo-organization/reader125.json','f912bb6fa29e8370e7d5024a18846487d8905481b13314a3f1db50415ebba234',
    'unwabu',[['Ukuhunyushwa','chameleon'],['Ukuhunyushwa','bukalemun']]]
];

test('retained Assamese and Zulu article links keep their section, visible label and keyboard target',async()=>{
  const web=fileURLToPath(new URL('./',import.meta.url));
  const js=await build({stdin:{resolveDir:web,contents:"import {renderEntry,revealFragment} from './renderer.js';import {validate} from './validate.js';window.reader={renderEntry,revealFragment,validate};"},
    bundle:true,format:'iife',write:false});
  const css=await readFile(new URL('./style.css',import.meta.url),'utf8');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',args:['--no-sandbox']});
  try{
    for(const width of [390,900]){
      const page=await browser.newPage({viewport:{width,height:760},offline:true});
      await page.setContent('<main class="entry" id="entry" tabindex="-1"></main>');
      await page.addStyleTag({content:css});await page.addScriptTag({content:js.outputFiles[0].text});
      for(const [file,pin,title,actions] of cases){
        const bytes=await readFile(new URL('../../compiler/src/encoder/testdata/'+file,import.meta.url));
        assert.equal(createHash('sha256').update(bytes).digest('hex'),pin);
        await page.evaluate(pkg=>{
          reader.validate(pkg);window.calls=[];
          document.querySelector('#entry').replaceChildren(reader.renderEntry(pkg.entries[0],(...args)=>calls.push(args)));
        },JSON.parse(bytes));
        assert.equal(await page.locator('#entry h1').innerText(),title);
        if(title==='unwabu'){
          assert.equal(await page.evaluate(()=>reader.revealFragment(document.querySelector('#entry'),'Ibizo')),true);
          assert.match(await page.locator('#entry').innerText(),/ubuningi\s+izinwabu/);
        }
        for(const [id,label] of actions){
          assert.equal(await page.evaluate(id=>reader.revealFragment(document.querySelector('#entry'),id),id),true);
          const link=page.locator('details[id="'+id+'"]').getByRole('link',{name:label,exact:true});
          assert.equal(await link.count(),1);
          // Start on the real revealed heading, not programmatic link focus.
          for(let i=0;i<8 && !await link.evaluate(el=>el===document.activeElement);++i)await page.keyboard.press('Tab');
          assert.deepEqual(await link.evaluate(el=>{
            const r=el.getBoundingClientRect();return [document.activeElement===el,el.closest('details[id]')?.id,
              !!el.closest('li'),r.width>0 && r.height>0 && r.left>=0 && r.right<=innerWidth &&
              el.contains(document.elementFromPoint((r.left+r.right)/2,(r.top+r.bottom)/2))];
          }),[true,id,true,true]);
          await page.keyboard.press('Enter');
        }
        assert.deepEqual(await page.evaluate(()=>calls.map(([target])=>target)),actions.map(([,label])=>label));
      }
      await page.close();
    }
  }finally{await browser.close();}
});
