import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {decode} from './blob.js';

// Independent 20261001 gvwiktionary XML (compressed SHA1 f624470195b8747f3bd499deed8eb619bafc277c).
// Per page/revision: SHA256 of UTF-8 JSON [leftColumn,rightColumn]. Each source
// bullet gives [visible line with expanded language name, ordered [[targets]]],
// including repeated translations and self-links. The {{-}} divider fixes the
// column. Language names come from this dump's Clowan, with no argument.
const cases = [
  ["Corinthianee", 3619, 13693, 45, 47, "459d1b3ba682df235b87483163385caf872cea1b01ea8197922d312fce401b70"],
  ["Juan", 3614, 13686, 60, 84, "a77ccbc7d3576709df889441106cf3d071b7990af3d96807b711ab469ac7c028"],
  ["Peddyr", 3630, 13705, 69, 80, "1d4d0e7f6cdb252e4c4eb024e1684df36a3ad665f5f974102e416440cc10b2cc"],
  ["Psalmyn", 3580, 13710, 45, 47, "75a0a22585245999dee9397737293837eca3e3e7f87fa21a8fab81e1a343b0c5"],
  ["Recortyssyn", 3571, 13635, 45, 51, "ddf0fe14795437d707ef672b67bcafe1f1cde296b467ce3f4a18e03cb329ce31"],
  ["Reeaghyn", 3570, 13634, 45, 52, "506c183b86d389d74a07388ccf16f791f22b93232d8081ed8e448d24e1249227"],
  ["Samuel", 3569, 13632, 45, 46, "4f3befc31390acd61e354e7885c3f94e6ad7abdb533dc6a6f752c1d9b3812ef8"],
  ["Thessalonianee", 3624, 13699, 45, 45, "68dd96c0e8b46166daa87327ca0f76206886f035b422712e7336691c5ba06cf0"],
  ["Timothy", 3625, 13700, 57, 58, "13a5466d863bf06e0f99c622b6a9a7aefce07a4476235d819bb5e61c1bf319b4"],
];

export async function checkManxTranslations(page) {
  const files = new URL('../../renderer/src/frontend/testdata/gv-quotation-list/',import.meta.url);
  for (const [title,pageId,revision,rows,terms,expected] of cases) {
    const entry=decode(await readFile(new URL(title+'.dpr',files)),{kind:'language',title,language:'Gaelg',language_code:'gv'});
    for (const width of [390,960]) {
      await page.setViewportSize({width,height:780});
      const actual=await page.evaluate(async entry=>{
        const {renderEntry}=await import('/renderer.js');
        const {expandArticleForInspection,entryTextProblems}=await import('/check-edition-text.js');
        const calls=[], main=document.querySelector('main');
        main.replaceChildren(renderEntry(entry,(...args)=>calls.push(args)));
        const section=main.querySelector('details#Çhyndaaghyn');
        const extra=expandArticleForInspection(main);
        await document.fonts.ready;
        const checked=entryTextProblems(entry,main.innerText,main.querySelectorAll('.block').length,extra,main);
        if(checked.tableGridMismatches)throw Error('Grid review: '+JSON.stringify(checked.tableGridExamples));
        const table=section.querySelector('table');
        if(table.rows.length!==1) throw Error('Expected both translation columns in the same table row');
        const cells=table.rows[0].cells;
        if(cells.length!==3 || cells[1].innerText.trim()) throw Error('Missing translation column separator');
        return [cells[0],cells[2]].map(cell=>{
          const lines=cell.innerText.split('\n'), targets=lines.map(()=>[]);
          let row=0;
          for(const el of cell.querySelectorAll('br,a,strong')) {
            if(el.tagName==='BR'){row++;continue;}
            if(el.tagName==='STRONG' && el.closest('a')) continue;
            const word=el.innerText;
            if(!el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) || !el.getBoundingClientRect().width)
              throw Error('Hidden translation: '+word);
            if(el.tagName==='A'){
              if(word===entry.title || el.getAttribute('href')!=='#'+encodeURIComponent(word))
                throw Error('Wrong lookup address: '+word);
              el.click();
              if(calls.length!==1 || calls[0].length!==1 || calls.pop()[0]!==word) throw Error('Wrong lookup action: '+word);
            } else if(word!==entry.title || Number(getComputedStyle(el).fontWeight)<600) throw Error('Expected a bold self-reference');
            targets[row].push(word);
          }
          if(row!==lines.length-1)throw Error('Translation line count differs from its authored breaks');
          return lines.map((line,i)=>[line,targets[i]]);
        });
      },entry);
      const label=title+' p'+pageId+' r'+revision+' at '+width;
      assert.equal(actual.flat().length,rows,label);
      assert.equal(actual.flat().reduce((n,[,t])=>n+t.length,0),terms,label);
      assert.equal(createHash('sha256').update(JSON.stringify(actual)).digest('hex'),expected,label);
    }
  }
}
