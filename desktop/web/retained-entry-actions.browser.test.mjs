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

test('a blank media caption names and draws the same keyboard disclosure as the retained filename',async()=>{
  const web=fileURLToPath(new URL('./',import.meta.url));
  const bytes=await readFile(new URL('../../compiler/src/encoder/testdata/an-decimal-noun/badina-current-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'8f4649a91c20f85a22115d98fe7215e5ac1391512526447adfe001d7c08046fe');
  const source=await readFile(new URL('../../compiler/src/encoder/testdata/an-decimal-noun/badina-source.wikitext',import.meta.url));
  assert.equal(createHash('sha256').update(source).digest('hex'),'f46e1738a61857fe91d4700dfa51ca557f6c12a86d50a2dd91b980dae861d7fb');
  const sense=source.toString().split('\n').find(line=>line.startsWith('1. '))
    .replace('[[augua]]','augua').replace('[[tierra]]','tierra');
  const pkg=JSON.parse(bytes), file=pkg.entries[0].media[0].file;
  assert.equal(file,'Flag of Aragon.svg');assert.equal(pkg.entries[0].media[0].caption,file);
  const js=await build({stdin:{resolveDir:web,contents:"import {renderEntry,revealFragment} from './renderer.js';import {mediaView} from './media.js';import {validate} from './validate.js';window.reader={renderEntry,revealFragment,mediaView,validate};"},
    bundle:true,format:'iife',write:false});
  const css=await readFile(new URL('./style.css',import.meta.url),'utf8');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',args:['--no-sandbox']});
  try{
    for(const width of [390,900]){
      const page=await browser.newPage({viewport:{width,height:760},offline:true});
      await page.setContent('<main class="entry" id="entry"></main>');await page.addStyleTag({content:css});
      await page.addScriptTag({content:js.outputFiles[0].text});
      const cdp=await page.context().newCDPSession(page);
      let reference;
      for(const caption of [file,' \t\u00a0 ','  Authored label  ']){
        // Only the first run is the unmodified Reader payload. The other
        // two change one caption and leave all seven media identities intact.
        await page.evaluate(({pkg,caption})=>{
          pkg.entries[0].media[0].caption=caption;
          reader.validate(pkg);const settings={allowImages:false,allowAudio:false};
          window.arrivals=[];entry.replaceChildren(reader.renderEntry(pkg.entries[0],target=>arrivals.push(target),settings,
            (media,canonical)=>reader.mediaView(media,settings,'anwiktionary',canonical)));
        },{pkg,caption});
        if(caption===file){
          // The native record stores the numbered definition after an inline
          // figure in the same paragraph. Neither its caption nor a translation
          // table elsewhere on the page is the dictionary sense.
          assert.equal(await page.evaluate(()=>reader.revealFragment(entry,'Sustantivo_femenín')),true);
          const pos=page.locator('details[id="Sustantivo_femenín"]');
          assert.ok((await pos.innerText()).replace(/\s+/g,' ').includes(sense),'lost original definition after the figure');
          for(const target of ['augua','tierra']){
            const action=pos.getByRole('link',{name:target,exact:true});
            assert.equal(await action.count(),1);await action.focus();await action.press('Enter');
          }
          assert.deepEqual(await page.evaluate(()=>arrivals),['augua','tierra']);
        }
        const group=page.locator('details').filter({has:page.locator(':scope > summary',{hasText:'Images & sound'})}).last();
        const card=group.locator(':scope > details').first(),summary=card.locator(':scope > summary');
        const expected=caption.trim()?caption:file;
        assert.equal(await summary.textContent(),expected);
        await summary.scrollIntoViewIfNeeded();
        const pixels=await summary.screenshot({animations:'disabled'});
        if(caption===file)reference=pixels;else if(!caption.trim())assert.ok(pixels.equals(reference),'caption fallback changed the rendered disclosure');
        await summary.focus();await summary.press('Enter');
        assert.equal(await card.evaluate(el=>el.open && el.firstElementChild===document.activeElement),true);
        assert.equal(await card.locator('small').innerText(),'Enable online images in Settings.');
        const {root}=await cdp.send('DOM.getDocument');
        const {nodeId}=await cdp.send('DOM.querySelector',{nodeId:root.nodeId,selector:'summary:focus'});
        const {nodes}=await cdp.send('Accessibility.getPartialAXTree',{nodeId,fetchRelatives:false});
        assert.equal(nodes[0].name.value,expected.trim());
        assert.equal(nodes[0].properties.find(p=>p.name==='expanded').value.value,true);
        await summary.press('Space');assert.equal(await card.evaluate(el=>el.open),false);
      }
      await page.close();
    }
  }finally{await browser.close();}
});

test('whitespace-only Cherokee records explain the current selection without hiding a sibling definition', async()=>{
  const {openPublicationIndex}=await import('./check-edition-publication.mjs');
  const {collections,exact,readEntry}=await import('./library.js');
  const web=fileURLToPath(new URL('./',import.meta.url)),root=web+'testdata/chr-redirect/';
  const members=[];
  for(const [id,stem,size,sha256] of [
    ['unclassified','1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6',8928,'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a'],
    ['english','a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf',4100,'02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171']]){
    const name=stem+'.wikblb.xz';
    const {source,index}=await openPublicationIndex(root,name,{size,sha256});
    members.push({...index,id,name:'chrwiktionary-20261001-'+name,source});
  }
  const views=collections(members),cases=[];
  const add=async(id,title,blank)=>{
    const hit=exact(views,{context:id,title});assert.equal(hit.dictionary,id);
    const word=await readEntry(members,hit,(owner,row)=>owner.source.read(row.offset,row.length));
    assert.equal(word.source_title,title);
    if(blank){
      const [section]=word.sections;assert.equal(word.sections.length,1);
      assert.deepEqual(section.blocks.map(b=>b.spans.map(s=>[s.kind,s.text])),[[['text',' '],['line_break','\n']]]);
    }
    cases.push({word,blank});
  };
  for(const title of ['abstinence','book','fogo','gato','libro','pedra','poker','water'])await add('unclassified',title,true);
  await add('unclassified','C',false);await add('english','book',false);
  const js=await build({stdin:{resolveDir:web,contents:"import {renderEntry} from './renderer.js';import {articleGeometryText} from './check-edition-text.js';window.render=renderEntry;window.geometryText=articleGeometryText;"},bundle:true,format:'iife',write:false});
  const css=await readFile(new URL('./style.css',import.meta.url),'utf8');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',args:['--no-sandbox']});
  try{
    for(const width of [390,900]){
      const p=await browser.newPage({viewport:{width,height:760},offline:true});await p.setContent('<main id="entry" class="entry"></main>');
      await p.addStyleTag({content:css});await p.addScriptTag({content:js.outputFiles[0].text});
      for(const {word,blank} of cases){
        await p.evaluate(word=>entry.replaceChildren(render(word,()=>{})),word);
        assert.equal(await p.locator('h1[lang]').innerText(),word.title);
        const notice=p.locator('.entry-empty-notice');assert.equal(await notice.count(),blank?1:0,word.title);
        if(blank){
          assert.equal(await notice.innerText(),'No visible entry content in this dictionary selection.');
          assert.ok(await notice.isVisible());assert.equal(await p.locator('details').count(),0);
          assert.deepEqual(await p.locator('#entry').evaluate(el=>[...geometryText(el)].map(n=>n.data)),[]);
        }else{
          assert.ok(await p.locator('details').count()>0);
          assert.ok((await p.locator('#entry').innerText()).includes(word.title==='C'?'cow':'ᎪᏪᎵ'));
        }
      }
      await p.close();
    }
  }finally{await browser.close();}
});

test('aasiak preserves the directional marks in the heading but resolves both stored fragment spellings', async()=>{
  const dir=new URL('../../compiler/src/encoder/testdata/ik-aasiak-lrm/',import.meta.url);
  async function pinned(file,pin){
    const data=await readFile(new URL(file,dir));
    assert.equal(createHash('sha256').update(data).digest('hex'),pin);return data.toString();
  }
  const pkg=JSON.parse(await pinned('reader-current100.json','8348e7c8b21b1ed021a3b8d81a64eb06371cec0689b952e2eee40a2ea663a98a'));
  const source=await pinned('page.raw.wikitext','4eb523b3ef67be0a2c844ce1183a375be9c4f85d14644b4550c74b138e43734c');
  const template=await pinned('page.template.wikitext','a2b4eccfea54b87f48115c3b6e03e88264a8f296f91dec24639a43c13ae9f13b');
  assert.ok(source.startsWith('{{-kl-}}\n'));const sense=source.split('\n').find(s=>s.startsWith(':[1]'));
  const targets=[...sense.matchAll(/\[\[([^\]]+)\]\]/g)].map(m=>m[1]);
  assert.deepEqual(targets,['aasivak','aarsivak']);
  const external=template.match(/\[(http:[^\s]+) here\]/)[1];
  const label='Kalaallisut\u200e (Please translate "Kalaallisut\u200e" here)';
  assert.equal(pkg.entries[0].sections[0].title,label);
  const web=fileURLToPath(new URL('./',import.meta.url));
  const js=await build({stdin:{resolveDir:web,contents:"import {renderEntry,revealFragment} from './renderer.js';import {validate} from './validate.js';window.reader={renderEntry,revealFragment,validate};"},bundle:true,format:'iife',write:false});
  const css=await readFile(new URL('./style.css',import.meta.url),'utf8');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',args:['--no-sandbox']});
  try{
    for(const width of [390,900]){
      const p=await browser.newPage({viewport:{width,height:760},offline:true});await p.setContent('<main class="entry" id="entry"></main>');
      await p.addStyleTag({content:css});await p.addScriptTag({content:js.outputFiles[0].text});
      await p.evaluate(pkg=>{reader.validate(pkg);window.calls=[];entry.replaceChildren(reader.renderEntry(pkg.entries[0],t=>calls.push(t)));},pkg);
      // This is the retained Reader result, not a freshly compiled language assignment.
      assert.equal(await p.locator('.entry-language').textContent(),'Unclassified');assert.equal(await p.locator('h1').innerText(),'aasiak');
      const section=p.locator('details').filter({has:p.getByRole('link',{name:'here',exact:true})}),summary=section.locator(':scope > summary');
      const heading=summary.getByRole('heading',{level:2});assert.equal((await heading.innerText()).trim(),label);
      const edit=summary.getByRole('link',{name:'here',exact:true});assert.equal(await edit.getAttribute('href'),external);
      assert.equal(await edit.getAttribute('target'),'_blank');
      for(const id of ['Kalaallisut_(Please_translate_"Kalaallisut"_here)','Kalaallisut_.28Please_translate_.22Kalaallisut.22_here.29']){
        if(await section.evaluate(el=>el.open))await summary.press('Space');
        assert.ok(!await section.evaluate(el=>el.open));
        assert.ok(await p.evaluate(id=>reader.revealFragment(entry,id),id));
        assert.deepEqual(await section.evaluate(el=>{
          const focus=document.activeElement;
          return [el.open,focus.id,focus===el || focus===el.querySelector(':scope > summary')];
        }),[true,id,true]);
      }
      const line=section.locator('.block.indent .body');
      assert.equal(await line.innerText(),sense.slice(1).replace(/\[\[([^\]]+)\]\]/g,'$1'));
      for(const title of targets){const link=line.getByRole('link',{name:title,exact:true});await link.focus();await link.press('Enter');}
      assert.deepEqual(await p.evaluate(()=>calls),targets);
      await p.close();
    }
  }finally{await browser.close();}
});

test('Cungzcoj preserves each translation action when navigating from its authored heading destination',async()=>{
  // Original Zhuang page 8549, revision 11170. Two source rows link to
  // Chongzuo; matching a set of distinct targets would miss a dropped row.
  const raw=await readFile(new URL('../../android/app/src/test/resources/za-cungzcoj.dpra',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'22b6d17adefbdb2f10d9720fc37605eff4fe7d016834daa15046c3c51e5e6cde');
  const {decode}=await import('./blob.js');
  const entry=decode(raw,{kind:'language',title:'Cungzcoj',language:'Vahcuengh',language_code:'za'});
  const web=fileURLToPath(new URL('./',import.meta.url));
  const js=await build({stdin:{resolveDir:web,contents:"import {renderEntry,revealFragment} from './renderer.js';window.reader={renderEntry,revealFragment};"},bundle:true,format:'iife',write:false});
  const css=await readFile(new URL('./style.css',import.meta.url),'utf8');
  const rows=[['Vahgun','崇左'],['Fazyij','Chongzuo'],['Yinghyij','Chongzuo']];
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave',args:['--no-sandbox']});
  try{
    for(const width of [390,900]){
      const p=await browser.newPage({viewport:{width,height:760},offline:true});
      await p.setContent('<main class="entry" id="entry"></main>');await p.addStyleTag({content:css});await p.addScriptTag({content:js.outputFiles[0].text});
      await p.evaluate(word=>{window.actions=[];entry.replaceChildren(reader.renderEntry(word,(...args)=>actions.push(args)));},entry);
      const section=p.locator('details[id="Vahcuengh_(za)"]'), items=section.locator('ul').getByRole('listitem');
      assert.equal(await items.count(),rows.length);
      assert.equal(await section.locator('ol').getByRole('listitem').innerText(),'.');
      // Start with the disclosure shut: the real fragment has to open its
      // owner and focus the inner heading target, without activating a link.
      await section.locator(':scope > summary').click({position:{x:2,y:2}});
      assert.equal(await section.evaluate(el=>el.open),false);
      assert.deepEqual(await p.evaluate(()=>[reader.revealFragment(entry,'toc'),document.activeElement.id,entry.querySelector('details').open]),[true,'toc',true]);
      const ordered=[[section.locator('#toc').getByRole('link',{name:'Vahcuengh',exact:true}),'Vahcuengh']];
      for(const [i,[language,term]] of rows.entries()){
        const row=items.nth(i);assert.equal(await row.locator('.body').innerText(),language+': '+term);
        for(const name of [language,term])ordered.push([row.getByRole('link',{name,exact:true}),name]);
      }
      const sent=[];
      for(const [link,target] of ordered){
        await p.keyboard.press('Tab');
        assert.deepEqual(await link.evaluate(el=>{const r=el.getBoundingClientRect();return [document.activeElement===el,
          el.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2)),decodeURIComponent(el.hash.slice(1))];}),[true,true,target]);
        assert.deepEqual(await p.evaluate(()=>actions),sent,'focus must not navigate');
        await p.keyboard.press('Enter');sent.push([target]);
        assert.deepEqual(await p.evaluate(()=>actions),sent,'one action per key press');
        assert.equal(await section.evaluate(el=>el.open),true);
      }
      await p.close();
    }
  }finally{await browser.close();}
});

test('both fragment spellings of each repeated Estonian heading open its own word list',async()=>{
  const dir=new URL('../../compiler/src/encoder/testdata/et-contraction/',import.meta.url);
  const [source,bytes]=await Promise.all(['source.raw.wikitext','reader83.json'].map(f=>readFile(new URL(f,dir))));
  const sha=b=>createHash('sha256').update(b).digest('hex');
  assert.equal(sha(source),'d2b8076f92369f678708d1687a899cb0fd7c99cc5b281e6c9b8f109b78685a73');
  assert.equal(sha(bytes),'2c2c607ee58d2c4e323cd31da3d2f1413c531b2978a3e591ea6b6e0912086f3e');
  const lists=source.toString().split(/^====Sõnad====\s*$/m).slice(1).map(part=>
    [...part.split(/^=/m)[0].matchAll(/^\*\[\[([^\]]+)\]\]/gm)].map(m=>m[1]));
  assert.deepEqual(lists.map(x=>x.length),[4,1,4,2]);
  const pkg=JSON.parse(bytes),sections=pkg.entries[0].sections.filter(s=>s.title==='Sõnad');
  assert.equal(sections.length,lists.length);
  const web=fileURLToPath(new URL('./',import.meta.url));
  const js=await build({stdin:{resolveDir:web,contents:"export {renderEntry,revealFragment} from './renderer.js'; export {validate} from './validate.js';"},bundle:true,format:'iife',globalName:'Reader',write:false});
  const css=await readFile(new URL('./style.css',import.meta.url),'utf8');
  const browser=await chromium.launch({executablePath:process.env.CHROMIUM||'/opt/brave-bin/brave'});
  try{
    for(const width of [390,900]){
      const p=await browser.newPage({viewport:{width,height:760},offline:true});
      await p.setContent('<main class="entry"></main>');await p.addStyleTag({content:css});
      await p.addScriptTag({content:js.outputFiles[0].text});
      await p.evaluate(pkg=>{
        Reader.validate(pkg);window.calls=[];
        document.querySelector('main').append(Reader.renderEntry(pkg.entries[0],title=>calls.push(title)));
      },pkg);
      for(const [n,s] of sections.entries()){
        const suffix=n?'_'+(n+1):'';
        assert.deepEqual([s.anchor,s.anchor_fallback],['Sõnad'+suffix,'S.C3.B5nad'+suffix]);
        for(const key of [s.anchor,s.anchor_fallback]){
          const state=await p.evaluate(key=>{
            const main=document.querySelector('main'),groups=[...main.querySelectorAll('details')];
            groups.forEach(d=>{d.open=false;});
            const revealed=Reader.revealFragment(main,key),active=document.activeElement,owner=active.closest('details');
            return {revealed,focusedId:active.id,open:owner?.open,
              ordinal:groups.filter(d=>d.querySelector(':scope > summary')?.textContent.trim()==='Sõnad').indexOf(owner),
              links:[...(owner?.querySelectorAll('.block a')??[])].map(a=>a.textContent)};
          },key);
          assert.deepEqual(state,{revealed:true,focusedId:key,open:true,ordinal:n,links:lists[n]});
        }
        for(const title of lists[n]){
          const link=p.locator('details[open]').getByRole('link',{name:title,exact:true});
          await link.focus();await link.press('Enter');
        }
      }
      assert.deepEqual(await p.evaluate(()=>calls),lists.flat());await p.close();
    }
  }finally{await browser.close();}
});
