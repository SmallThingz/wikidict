import assert from 'node:assert/strict';
import test from 'node:test';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {decode} from './blob.js';
import {sectionHeadingCompanion} from './renderer.js';
import {linkNameCandidate} from './check-edition-link-name.js';
import {expectedTextFragments,normalizeVisibleText,expectedBodyTextFragments,entryTextProblems} from './check-edition-text.js';

function element(text, attributes = {}, images = []) {
  return {textContent:text, getAttribute:name => attributes[name] ?? null, querySelectorAll:() => images};
}

test('visible compiler failures remain reviewable when the rendered article contains all expected prose', () => {
  const messages = ['Lua error in Modul:0Italic title: NotCallable', 'Expression error: UnrecognisedPunctuation'];
  const entry = {sections:[{blocks:[{spans:messages.map(text => ({kind:'text', text}))}]}]};
  const result = entryTextProblems(entry, messages.join(' '), 2);
  assert.deepEqual(result, {
    visibleCompilerDiagnosticCandidates:2,
    visibleCompilerDiagnosticExamples:['Lua error in Modul:0Italic title:', messages[1]]
  });
  assert.deepEqual(entryTextProblems({sections:[]}, 'A time error estimate and an expression error in the proof', 1), {});
});

test('inline Writer diagnostics survive adjacent text and stand-alone recovery markers', async () => {
  const src = new URL('../../compiler/src/encoder/testdata/sr-ji-affix210/reader.json', import.meta.url);
  const {entries:[native]} = JSON.parse(await readFile(src));
  const spans = native.sections[23].blocks[0].spans;
  const text = spans.map(s => s.text + (s.trail || '')).join('');
  assert.ok(text.endsWith('[malformed link]'));
  const screen = value => entryTextProblems({sections:[]}, value, 1);
  assert.deepEqual(screen(text), {
    visibleCompilerDiagnosticCandidates:1, visibleCompilerDiagnosticExamples:['[malformed link]']
  });
  const message = 'Lua error in Module:Links/templates:';
  assert.deepEqual(screen('A' + message + ' NotCallable'), {
    visibleCompilerDiagnosticCandidates:1, visibleCompilerDiagnosticExamples:[message]
  });
  assert.deepEqual(screen('a malformed link or missing parameter'), {});
});

test('screening recognizes explicit labels and leaves unlabeled whitespace as a candidate', () => {
  assert.equal(linkNameCandidate(element(' ', {'aria-label':'File:Sugar-485057.jpg'})), 'File:Sugar-485057.jpg');
  assert.equal(linkNameCandidate(element('caption', {'aria-label':'  explicit   label '})), 'explicit label');
  assert.equal(linkNameCandidate(element('\u00a0', {'aria-label':'  '})), '');
});

test('screening falls back to normalized text, image labels and tooltip', () => {
  assert.equal(linkNameCandidate(element(' a  caption ', {'aria-label':'  ', title:'tip'})), 'a caption');
  assert.equal(linkNameCandidate(element(' ', {title:'tip'}, [element('', {alt:' image label '})])), 'image label');
  assert.equal(linkNameCandidate(element(' ', {title:' Authored tooltip '})), 'Authored tooltip');
});

test('Upper Sorbian transliteration keeps the combining dot on the preceding text span', () => {
  const text = value => ({kind:'text',text:value});
  const spans = [{kind:'link',text:'أبيض'}, text(' (abyad'), text('\u0323'), text(')')];
  const fragments = expectedTextFragments([{blocks:[{table:{rows:[{cells:[{spans}]}]}}]}]);
  assert.deepEqual([...fragments], ['أبيض', '(abyaḍ']);
  const missing = visible => [...fragments].filter(fragment => !normalizeVisibleText(visible).includes(fragment));
  assert.deepEqual(missing('أبيض (abyad\u0323)'), []);
  assert.deepEqual(missing('أبيض (abyad)'), ['(abyaḍ']);
  assert.deepEqual(missing('أبيض (abyad\u0301)'), ['(abyaḍ']);
});

test('independent cells, line breaks and hidden spans preserve their own text boundaries', () => {
  const base = {kind:'link',text:'lin',trail:'ked'};
  const mark = {kind:'text',text:'\u0323'};
  assert.deepEqual([...expectedTextFragments([{spans:[base]}, {spans:[mark]}])], ['linked']);
  assert.deepEqual([...expectedTextFragments([base,{kind:'line_break'},mark])], ['linked']);
  assert.deepEqual([...expectedTextFragments([base,{...mark,font_scale:0}])], ['linked']);
});

test('PS heading-only screening preserves heading coverage and detects genuinely missing body text', async () => {
  const fixture = JSON.parse(await readFile(new URL('./testdata/ps-heading-only.json', import.meta.url), 'utf8'));
  const sha = value => createHash('sha256').update(value).digest('hex');
  assert.equal(sha(fixture.source.text), fixture.source.text_sha256);
  const bytes = Buffer.from(fixture.record.payload_hex, 'hex');
  assert.equal(bytes.length, fixture.record.length);
  assert.equal(sha(bytes), fixture.record.sha256);
  const entry = decode(bytes, {title:fixture.title,kind:'language',language:'Unclassified',source_edition:fixture.edition});
  const section = entry.sections[0], heading = 'انگرېزي';
  assert.equal(entry.sections.length, 1);
  assert.equal(section.blocks.length, 1);
  assert.equal(sectionHeadingCompanion(section), section.blocks[0]);
  assert.deepEqual([...expectedTextFragments(entry.sections)], [heading]);
  assert.equal(expectedBodyTextFragments(entry).size, 0);
  assert.deepEqual(entryTextProblems(entry, fixture.title+'\n'+heading, 0), {});
  // Removing the heading is still a defect; we have not dropped it from the oracle.
  assert.deepEqual(entryTextProblems(entry, fixture.title, 0), {
    missingTextExamples:[heading],missingTextCandidates:1
  });

  const text = value => ({kind:'text',text:value});
  const withBody = block => ({...entry,sections:[{...section,blocks:[section.blocks[0],block]}]});
  const definition = {kind:'definition',spans:[text('actual definition')]};
  const populated = withBody(definition);
  assert.deepEqual(entryTextProblems(populated, fixture.title+' '+heading, 0), {
    missingTextExamples:['actual definition'],missingTextCandidates:1,emptyVisibleBody:true
  });
  assert.deepEqual(entryTextProblems(populated, fixture.title+' '+heading+' actual definition', 1), {});
  // Repeated heading text and one-character definitions must not mask an absent body.
  for (const value of [heading, 'x']) {
    assert.equal(entryTextProblems(withBody({kind:'definition',spans:[text(value)]}), heading, 0).emptyVisibleBody, true);
  }
  const standalone = {...entry,sections:[{...section,title:'Another section'}]};
  assert.equal(sectionHeadingCompanion(standalone.sections[0]), null);
  assert.equal(entryTextProblems(standalone, heading, 0).emptyVisibleBody, true);
  const aligned = {...entry,sections:[{...section,blocks:[{...section.blocks[0],text_align:'left'}]}]};
  assert.equal(sectionHeadingCompanion(aligned.sections[0]), null);
  assert.equal(entryTextProblems(aligned, heading, 0).emptyVisibleBody, true);

  // Do not lose recursive content or content outside the ordinary section body.
  for (const block of [
    {kind:'container',container:{blocks:[definition]}},
    {kind:'table',table:{rows:[{cells:[{spans:[text('table cell')]}]}]}}
  ]) assert.equal(entryTextProblems(withBody(block), heading, 0).emptyVisibleBody, true);
  for (const extra of [
    {preamble_spans:[text('preamble')]},
    {references:[{spans:[text('reference')]}]},
    {references:[{blocks:[definition]}]}
  ]) assert.equal(entryTextProblems({...entry,...extra}, heading, 0).emptyVisibleBody, true);
  assert.equal(expectedBodyTextFragments(withBody({kind:'paragraph',spans:[{...text('hidden'),font_scale:0}]})).size, 0);
  // A styled title remains in overall coverage, never in the body predicate.
  const styledTitle = {...entry,display_title:[text('Styled title')]};
  assert.deepEqual(entryTextProblems(styledTitle, heading, 0), {
    missingTextExamples:['Styled title'],missingTextCandidates:1
  });
});

test('collapsed row text counts on its own surface without joining unrelated fragments', () => {
  const entry = {sections:[{blocks:[{spans:[{kind:'text', text:'two halves'}]}]}]};
  const marker = '[malformed link]';
  const split = entryTextProblems(entry, 'two', 0, ['halves', marker]);
  assert.deepEqual(split, {
    missingTextCandidates:1, missingTextExamples:['two halves'],
    visibleCompilerDiagnosticCandidates:1, visibleCompilerDiagnosticExamples:[marker]
  });
  assert.deepEqual(entryTextProblems(entry, 'heading', 0, ['two halves']), {});
  assert.equal(entryTextProblems(entry, 'heading', 0, [' \n ']).emptyVisibleBody, true);
});

test('linked Scottish Gaelic error fragments count as one decoded field, not five screen errors', async () => {
  const src = new URL('../../compiler/src/encoder/gd-cat-gd-reader.json',import.meta.url);
  const {entries:[entry]} = JSON.parse(await readFile(src));
  const section = entry.sections[2], spans = section.blocks[0].spans;
  assert.equal(section.title,'Fuaimneachadh');
  assert.deepEqual(spans.map(s=>s.kind),['text','link','text','link','text']);
  assert.deepEqual(spans.filter(s=>s.kind==='link').map(s=>s.target),['WT:LOL','WT:LOL/E']);
  const visible = spans.map(s=>s.text).join('');
  const inspect = spans => entryTextProblems({sections:[{blocks:[{spans}]}]},visible,1);
  const {decodedScriptErrorFields,decodedScriptErrorExamples} = inspect(spans);
  assert.equal(decodedScriptErrorFields,1);
  assert.deepEqual(decodedScriptErrorExamples,[spans[0].text]);
  assert.equal(inspect(spans.map(s=>({...s,classes:'not-scribunto-error',tooltip:'scribunto-error'}))).decodedScriptErrorFields,undefined);
});

test('visible property calls are counted per disclosure state without reconstructing quoted fragments',()=>{
  const inspect=(text,other=[])=>entryTextProblems({sections:[]},text,0,other);
  const call='{{#property:P3117}}';
  const reported=inspect(call.repeat(3),[call,call]);
  assert.equal(reported.visiblePropertyInvocationCandidates,5);
  assert.deepEqual(reported.visiblePropertyInvocationExamples,Array(4).fill(call));
  for (const [text,other] of [['{{#property:', ['P3117}}']],['{{#property: P 31 17}}',[]],
    ['#property:P3117',[]],['&#123;&#123;#property:P3117&#125;&#125;',[]]])
    assert.equal(inspect(text,other).visiblePropertyInvocationCandidates,undefined);
});

test('visible citation markup is a bounded review candidate within one displayed state',()=>{
  const entry={sections:[]};
  const inspect=(text,alternate=[])=>entryTextProblems(entry,text,1,alternate);
  assert.deepEqual(inspect('<',['/references>']),{});
  assert.deepEqual(inspect('references [1] </reference> </referral> &lt;/references&gt;'),{});
  assert.deepEqual(inspect('example: </REF>',Array(4).fill('</references>')),{
    visibleCitationMarkupCandidates:5,
    visibleCitationMarkupExamples:['</REF>','</references>','</references>','</references>'],
  });
});

test('literal positional parameters are review candidates only within one visible state',()=>{
  const check=(text,other=[])=>entryTextProblems({sections:[]},text,1,other);
  const observed=check('{{{1}}} '.repeat(4),['значење: {{{ 12 }}}']);
  assert.equal(observed.visiblePositionalParameterCandidates,5);
  assert.deepEqual(observed.visiblePositionalParameterExamples,Array(4).fill('{{{1}}}'));
  for(const [text,other] of [['{{{1',['}}}']],['{{1}}',[]],['{{{{1}}}}',[]],['{{{word}}}',[]],
    ['&#123;&#123;&#123;1&#125;&#125;&#125;',[]]])
    assert.equal(check(text,other).visiblePositionalParameterCandidates,undefined);
});

test('Serbian glyph demand identifies a missing expansion input without guessing the file',async()=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/testdata/sr-ji-mul210/chinese-reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'6931dcefa5d048090138106d16855d9348b8b34f2e2022b94fc453267a938090');
  const [entry]=JSON.parse(raw).entries;
  assert.deepEqual([entry.title,entry.language],['日','Кинески']);
  const glyph=entry.sections[8].blocks[0].spans[0];
  const expected={operation:'expansion',error:'FileMetadataSnapshotMissing',occurrences:1};
  assert.deepEqual(entryTextProblems(entry,'',1).missingBuildInputs.filter(n=>n.operation==='expansion'),[expected]);
  const check=span=>entryTextProblems({preamble_spans:[span]},'',0).missingBuildInputs;
  assert.equal(check({...glyph,classes:''}),undefined);
  for(const suffix of [' (example)','Extra',' '])assert.equal(check({...glyph,text:glyph.text+suffix}),undefined);
  const page='Example: FileMetadataSnapshotMissing';
  assert.deepEqual(check({...glyph,text:'Lua error in Module:Example: Wikibase page-link snapshot missing title='+page}),
    [{operation:'page-link',title:page,occurrences:1}]);
});

test('Serbian Reader dependency counts retain both sitelinks in one marked run list',async()=>{
  const raw=await readFile(new URL('../../compiler/src/encoder/testdata/sr-ji-affix210/reader.json',import.meta.url));
  assert.equal(createHash('sha256').update(raw).digest('hex'),'edc6a9c827c0e53c3bb27a749dd9571609a1e5ffeba34687704776cf426e09be');
  const [e]=JSON.parse(raw).entries;
  assert.deepEqual([e.title,e.language],['日','Јапански']);
  const requests=entryTextProblems(e,'',1).missingBuildInputs;
  assert.deepEqual(requests,[
    {operation:'sitelink',entity:'Q2016252',site:'enwiki',occurrences:4},
    {operation:'sitelink',entity:'Q36495',site:'enwiki',occurrences:1},
    {operation:'sitelink',entity:'Q5736700',site:'enwiki',occurrences:2},
  ]);
  const span=e.sections[13].blocks[2].spans[17], control={kind:'text',text:span.text};
  const inputs=spans=>entryTextProblems({preamble_spans:spans},'',0);
  assert.equal(inputs([control,{...span,classes:'not-scribunto-error'}]).missingBuildInputs,undefined);
  assert.equal(inputs([{...span,text:span.text+' (example)'}]).missingBuildInputs,undefined);
  const mixed=inputs([span,{...span,text:'Lua error in Module:Citation/CS1: Wikibase entity snapshot missing entity=Q190593'}]);
  assert.equal(mixed.decodedScriptErrorFields,1);
  assert.deepEqual(mixed.missingBuildInputs,[{...requests[0],occurrences:1},{operation:'entity',entity:'Q190593',occurrences:1}]);
});

test('dated Aymara banner requires the direct headword, not a matching total, alias or other owner', async () => {
  const {datedDirectTitles}=await import('./check-edition-record-owners.mjs');
  const {reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const edition='aywiktionary',date='20261001',name=edition+'-'+date+'-pages-meta-current.xml.bz2';
  const row=[edition,date,name,174446,'bac21a1a119e97734b6ed7bacf9c469aebfe16f9'];
  const census=files=>reviewedXmlMember({edition,date,build_inputs:{files}});
  for(const files of [[],[row,row],[[...row.slice(0,-1),'0'.repeat(40)]]])
    assert.equal(await datedDirectTitles(census(files)),null);
  const spec=census([row]),plan=await datedDirectTitles(spec);
  const roster=(await readFile(new URL('../../compiler/tools/testdata/'+spec.required_direct_titles.file,import.meta.url),'utf8')).trimEnd().split('\n');
  const state=plan.start(),entry={kind:'language',language_code:'ay',title:'achachila'};
  for(const title of roster) if(title!==entry.title) plan.observe(state,{...entry,title});
  for(const changed of [{title:'Portada'}, {kind:'alias'}, {redirect:{followed:true}}, {language_code:'ru'}])
    plan.observe(state,{...entry,...changed});
  const missing=plan.finish(state,true);
  assert.deepEqual([missing.expected,missing.matched,missing.status,missing.issues],
    [795,794,'different',[{title:'achachila',observed:0}]]);
  const resumed=JSON.parse(JSON.stringify(state));
  plan.validate(resumed,794);
  assert.throws(()=>plan.validate([...resumed,795],800));
  assert.throws(()=>plan.validate(resumed,793));
  plan.observe(resumed,entry);
  assert.equal(plan.finish(resumed,false).status,'incomplete-scan');
  assert.equal(plan.finish(resumed,true).status,'matched');
  plan.observe(resumed,entry);
  assert.deepEqual(plan.finish(resumed,true).issues,[{title:'achachila',observed:2}]);
});
