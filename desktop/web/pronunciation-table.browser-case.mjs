import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';

const icon='Loudspeaker.svg', recording='En-us-acceleration.ogg';
const owner=file=>'wikidict-media-file-'+Buffer.from(file).toString('hex');
const cell=spans=>({header:false,colspan:1,rowspan:1,spans});
// The table subtree checked by the native Vietnamese acceleration compiler regression,
// not a replacement edition or a claim that the whole page was compiled here.
function pronunciationTable() {
  const speaker={kind:'text',text:'',target:'',image:{file:icon}};
  const audio={kind:'link',text:recording,target:'File:'+recording,explanation:'noicon',
    classes:'wikidict-media '+owner(recording)};
  const table={style:{display:'inline_block',vertical_align:'top',line_height:{value:1,font_scale_basis:'context'}},
    caption:[],rows:[{cells:[cell([speaker,{kind:'text',text:' Hoa Kỳ'}]),cell([audio])]}]};
  return {title:'acceleration',source_edition:'viwiktionary',kind:'language',language:'Tiếng Anh',presentation_version:'DPRM',
    sections:[{title:'Cách phát âm',level:3,blocks:[{kind:'list_item',path:'*',depth:1,spans:[],table}]}],
    media:[{file:icon,kind:'image'},{file:recording,kind:'audio'}]};
}

export async function checkPronunciationTable(page) {
  const record=JSON.parse(await readFile(new URL('../../compiler/tools/testdata/vi-acceleration-resolved-context/figure-page-observations.json',import.meta.url)));
  const [p]=record.pages;
  assert.deepEqual([record.wiki,record.date,p.title,p.page_id,p.revision_id],['viwiktionary','20261001','acceleration',95796,2449849]);
  const digest=createHash('sha256').update(p.response).digest('hex');
  assert.equal(digest,'98b8d67a3e51c4c74a49e26c3be61b7b1b9c6e31e7f37a6362248dcd0124ff23');
  assert.equal(JSON.parse(p.receipt).response.sha256,digest);
  const ref=await page.evaluate(html=>{
    const tpl=document.createElement('template');tpl.innerHTML=html; // inert: never load reference media
    const tables=tpl.content.querySelectorAll('table.audiotable'),t=tables[0],cells=t.rows[0].cells;
    return [tables.length,t.rows.length,cells.length,t.style.display,t.style.verticalAlign,t.style.lineHeight,
      cells[0].textContent,cells[0].querySelectorAll('a').length,
      cells[0].querySelector('img').getAttribute('src').includes('/Loudspeaker.svg/'),
      cells[1].querySelector('audio[controls]').getAttribute('data-mwtitle')];
  },JSON.parse(p.response).parse.text);
  assert.deepEqual(ref,[1,1,2,'inline-block','top','1em',' Hoa Kỳ',0,true,recording]);

  for (const width of [390,960]) {
    await page.setViewportSize({width,height:780});
    const geometry=await page.evaluate(async entry=>{
      const {renderEntry}=await import('/renderer.js'),{loadInlineImage}=await import('/media.js');
      const main=document.querySelector('main'),settings={allowImages:false,allowAudio:false};
      window.tableActions=[];
      main.replaceChildren(renderEntry(entry,t=>window.tableActions.push(t),settings,undefined,
        (el,spec,options)=>loadInlineImage(el,spec,settings,entry.source_edition,options)));
      await document.fonts.ready;
      const t=main.querySelector('.table-scroll table'),cells=t.rows[0].cells,img=cells[0].querySelector('img');
      const style=getComputedStyle(t),box=t.getBoundingClientRect();
      return [t.rows.length,cells.length,style.display,style.verticalAlign,style.lineHeight===style.fontSize,
        cells[0].textContent,cells[0].querySelectorAll('a').length,img.dataset.mediaState,img.style.width,img.style.height,
        main.querySelector('.prefix').textContent,box.width>0 && box.right<=innerWidth];
    },pronunciationTable());
    assert.deepEqual(geometry,[ref[1],ref[2],ref[3],ref[4],true,ref[6],0,'disabled','','','•',true]);
    const link=page.locator('td').nth(1).getByRole('link',{name:recording,exact:true});
    await link.focus();assert.ok(await link.evaluate(el=>document.activeElement===el));
    await link.press('Enter');assert.deepEqual(await page.evaluate(()=>window.tableActions),['File:'+recording]);
  }
}

export async function checkPronunciationTableOwners(page) {
  const variants=[];
  const add=(name,accept,mutate)=>{
    const entry=pronunciationTable(),table=entry.sections[0].blocks[0].table,cells=table.rows[0].cells;
    mutate(entry,cells[0].spans[0],cells[1].spans[0],table);
    variants.push({name,entry,accept});
  };
  for(const version of ['DPRK','DPRL','DPRN',null])
    add('no M image domain: '+version,false,e=>e.presentation_version=version);
  add('missing image',false,e=>e.media.shift());
  add('wrong kind',false,e=>e.media[0].kind='audio');
  add('duplicate image',false,e=>e.media.push(e.media[0]));
  add('filtered image',false,(e,s)=>s.image.dark_mode_filter='invert_hue_rotate_180');
  add('mapped image',false,(e,s)=>s.image.map={regions:[],description:'none'});
  add('linked identity on nonlink',false,(e,s)=>s.target='File:'+icon);
  add('unconsumed image trail',false,(e,s)=>s.trail='x');
  add('exact image owner',true,(e,s)=>s.classes='wikidict-media '+owner(icon));
  add('wrong image owner',false,(e,s)=>s.classes='wikidict-media '+owner(recording));
  add('duplicate owner token',false,(e,s)=>s.classes=['wikidict-media',owner(icon),owner(icon)].join(' '));
  add('File fallback',true,(e,s)=>{
    s.image.file=e.media[0].file='Loud speaker.svg';s.kind='link';s.target='File:Loud_speaker.svg';s.classes='wikidict-media';
  });
  for(const exact of [true,false])add('literal audio filename '+exact,exact,(e,s,a,t)=>{
    t.rows[0].cells.shift();const filename='\uFEFF'+recording;
    if(exact)e.media[1].file=filename;
    a.target='File:'+filename;a.text=filename;a.classes='wikidict-media '+owner(filename);
  });
  const actual=await page.evaluate(async variants=>{
    const {renderEntry}=await import('/renderer.js');
    return variants.map(({name,entry})=>{try{renderEntry(entry,()=>{});return [name,true];}
      catch(error){if(error.message!=='Invalid compiled rich content')throw error;return [name,false];}});
  },variants);
  assert.deepEqual(actual,variants.map(({name,accept})=>[name,accept]));
}
