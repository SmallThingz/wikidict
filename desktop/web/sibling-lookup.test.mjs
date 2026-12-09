import test from 'node:test';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {collections, exact, exactWithFragment, readingLink, search} from './library.js';

// Every member and row below is synthetic. Publication basenames are computed
// from those language labels to exercise the normal collection validation.
function member(id, rows, {edition = 'aywiktionary', date = '20261001', language = 'English', name} = {}) {
  const languageKey = createHash('sha256').update(language).digest('hex');
  return {
    id,
    name: name ?? edition + '-' + date + '-' + languageKey + '.wikblb',
    metadata: {kind: 'language', language},
    rows
  };
}

test("synthetic AY k'iläru resolves from origin 1 to sibling member 3", () => {
  const origin = member(1, [{title: 'origin only'}], {language: 'Unclassified'});
  const other = member(2, [{title: 'other member'}]);
  const sibling = member(3, [{title: "k'iläru", raw_key: "k'iläru"}], {language: 'Aymara'});
  const hit = exact(collections([origin, other, sibling]), {title: "k'iläru", context: 1});
  assert.deepEqual(hit, {
    dictionary: 3,
    context: 3,
    raw_key: "k'iläru",
    title: "k'iläru",
    language: 'Aymara',
    kind: 'language',
    source_edition: 'aywiktionary'
  });
});

test('origin wins even when a matching sibling precedes it', () => {
  const origin = member('origin', [{title: 'shared'}]);
  const sibling = member('sibling', [{title: 'shared'}], {language: 'Aymara'});
  const hit = exact(collections([sibling, origin]), {context: 'origin', title: 'shared'});
  assert.deepEqual([hit.dictionary, hit.context], ['origin', 'origin']);
});

test('fallback skips other editions, dates and unnamed imports before the eligible sibling', () => {
  const origin = member('origin', [{title: 'origin only'}]);
  const foreign = member('foreign', [{title: 'target'}], {edition: 'amwiktionary'});
  const newer = member('newer', [{title: 'target'}], {date: '20261002'});
  const unnamed = member('unnamed', [{title: 'target'}], {name: 'Dictionary.wikblb'});
  const sibling = member('sibling', [{title: 'target'}], {language: 'Aymara'});
  const all = [foreign, newer, unnamed, sibling, origin];
  const hit = exact(collections(all), {context: 'origin', title: 'target'});
  assert.deepEqual([hit?.dictionary, hit?.context], ['sibling', 'sibling']);
  assert.equal(exact(collections(all.filter(value => value !== sibling)),
    {context: 'origin', title: 'target'}), null);
});

test('missing or unnamed origins stay isolated and unnamed local matches still resolve', () => {
  const sibling = member('sibling', [{title: 'target'}]);
  const unnamed = member('unnamed', [{title: 'local'}], {name: 'Dictionary.wikblb'});
  const views = collections([sibling, unnamed]);
  assert.equal(exact(views, {context: 'removed', title: 'target'}), null);
  assert.equal(exact(views, {context: 'unnamed', title: 'target'}), null);
  assert.equal(exact(views, {context: 'unnamed', title: 'local'}).dictionary, 'unnamed');
});

test('invalid publication dates cannot establish a sibling group', () => {
  const origin = member('origin', [], {date: '20260230'});
  const sibling = member('sibling', [{title: 'target'}], {date: '20260230'});
  assert.equal(exact(collections([origin, sibling]), {context: 'origin', title: 'target'}), null);
});

test('context-free ordering and exact Unicode title matching remain consistent', () => {
  const first = member('first', [{title: "k'iläru"}], {edition: 'amwiktionary'});
  const second = member('second', [{title: "k'iläru"}]);
  const views = collections([first, second]);
  assert.equal(exact(views, {title: "k'iläru"}).dictionary, 'first');
  for (const title of ["K'iläru", "k'ila\u0308ru", 'k’iläru', "k'iläru "]) {
    assert.equal(exact(views, {context: 'second', title}), null);
  }
  assert.equal(exact(views, {context: 'second', title: 'missing'}), null);
});

test('origin alias overlays retain their owner, raw key and selected context', () => {
  const origin = member('origin', []);
  const sibling = member('sibling', [], {language: 'Aymara'});
  const aliases = {
    id: 'aliases', name: 'aywiktionary-20261001-aliases.wikblb', metadata: {kind: 'alias'},
    rows: [{title: 'alias', raw_key: '1\talias', source_title: 'Authored alias', source_kind: 'language'}]
  };
  const hit = exact(collections([sibling, origin, aliases]), {context: 'origin', title: 'Authored alias'});
  assert.deepEqual([hit.dictionary, hit.context, hit.raw_key, hit.kind],
    ['aliases', 'origin', '1\talias', 'language']);
});

test('an authored section fragment selects the same-publication language that owns it', async () => {
  const shared = [{title: 'shared'}];
  const origin = member('origin', shared, {language: 'Amharic'});
  const sibling = member('sibling', shared, {language: 'Tigrinya'});
  const foreign = member('foreign', shared, {edition: 'amwiktionary'});
  const newer = member('newer', shared, {date: '20261002'});
  const views = collections([foreign, newer, sibling, origin]);
  const requests = [];
  const read = async hit => {
    requests.push(hit.dictionary);
    return {sections: hit.dictionary === 'origin'
      ? [{anchor: 'Amharic', blocks: [{kind: 'heading', anchor: 'sense-1'}]}]
      : [{anchor: 'Tigrinya_(ti)'}, {anchor: 'sense-1'}]};
  };
  const args = {context: 'origin', title: 'shared'};
  assert.equal((await exactWithFragment(views, {...args, fragment: 'Tigrinya (ti)'}, read)).dictionary, 'sibling');
  assert.deepEqual(requests.splice(0), ['origin', 'sibling']);
  assert.equal((await exactWithFragment(views, {...args, fragment: 'Amharic'}, read)).dictionary, 'origin');
  assert.deepEqual(requests.splice(0), ['origin']);
  assert.equal((await exactWithFragment(views, {...args, fragment: 'sense-1'}, read)).dictionary, 'origin');
  assert.deepEqual(requests.splice(0), ['origin']);
  assert.equal((await exactWithFragment(views, {...args, fragment: 'unknown'}, read)).dictionary, 'origin');
  assert.deepEqual(requests.splice(0), ['origin', 'sibling']);
  assert.equal((await exactWithFragment(views, args, read)).dictionary, 'origin');
  assert.deepEqual(requests, []);
});

test('prefix search uses Unicode default lowercase across reader locales', t => {
  // Model the default locale of a Turkish browser while using the real ICU mapping.
  const localeLower = String.prototype.toLocaleLowerCase;
  t.mock.method(String.prototype, 'toLocaleLowerCase', function (locales) {
    return localeLower.call(this, locales ?? 'tr');
  });
  const memberRows = ['IÑĠIQ', 'iñġiq', 'ıñġıq'].map(title => ({title}));
  const views = collections([member('ik', memberRows, {edition: 'ikwiktionary'})]);
  for (const prefix of ['IÑĠ', 'iñġ']) {
    assert.deepEqual(search(views, prefix).map(hit => hit.title), ['IÑĠIQ', 'iñġiq']);
  }
  assert.deepEqual(search(views, 'ı').map(hit => hit.title), ['ıñġıq']);
  assert.equal(exact(views, {title: 'Iñġiq'}), null);
  assert.equal(exact(views, {title: 'iñġiq'}).title, 'iñġiq');
});

test('an exact Amharic edition title survives prefix aliases in earlier language views', () => {
  const edition = 'amwiktionary';
  const languages = ['Arabic', 'English', 'French', 'German', 'Unclassified'];
  const dictionaries = languages.map(language => member(language,
    language === 'Unclassified' ? [{title: 'edit'}] : [], {edition, language}));
  const aliases = {
    id: 'aliases', name: edition + '-20261001-aliases.wikblb', metadata: {kind: 'alias'},
    rows: Array.from('ABCDEFGLMNOPQRSTUVWXYZ', letter => {
      const title = 'Editing computer glossary ' + letter;
      return {title, raw_key: '1\t' + title, source_kind: 'language'};
    })
  };
  const views = collections([...dictionaries, aliases]);
  const hits = search(views, 'EDIT');
  assert.equal(hits.length, 80);
  assert.deepEqual([hits[0].title, hits[0].context], ['edit', 'Unclassified']);
  assert.deepEqual([hits[1].title, hits[1].context], ['Editing computer glossary A', 'Arabic']);
  assert.deepEqual(search(views, 'edit', 1), hits.slice(0, 1));
  assert.equal(search(views, 'Editing computer glossary', 1)[0].raw_key, '1\tEditing computer glossary A');
});

test('reading links offer distinct same-edition language owners independently of catalog order', async () => {
  const origin = member('za', [{title:'Bahsih'}], {language:'Vahcuengh'});
  const pt = member('pt', [{title:'Brasil'}], {language:'Portuguese'});
  const es = member('es', [{title:'Brasil'}], {language:'Spanish'});
  const copy = {...es, id:'es-copy'};
  const foreign = member('other', [{title:'Brasil'}], {edition:'ptwiktionary'});
  const read = () => assert.fail('Fragmentless lookup must use the installed title index');
  for (const catalog of [[origin, copy, pt, es, foreign], [foreign, pt, es, copy, origin]]) {
    const views = collections(catalog);
    const lookup = (context, title) => readingLink(views, {context, title}, read);
    const {choices} = await lookup('za', 'Brasil');
    assert.deepEqual(choices.map(h => h.language), ['Portuguese','Spanish']);
    assert.ok(choices.every(h => h.dictionary === h.context && h.title === 'Brasil'));
    assert.equal((await lookup('es', 'Brasil')).dictionary, 'es');
    assert.equal((await lookup('pt', 'Bahsih')).dictionary, 'za');
    assert.equal(await lookup('za', 'missing'), null);
  }
});

test('fragment lookup falls back to the first nested owner without displacing an existing section owner', async () => {
  const members = ['local','body','section','last'].map(language =>
    member(language,[{title:'shared'}],{language}));
  const views = collections(members), args = {context:'local',title:'shared'};
  const reads = [];
  const entries = {
    local:{sections:[]},
    body:{sections:[],references:[{blocks:[{kind:'heading',anchor:'both'}, {kind:'heading',anchor:'body_only'},
      {kind:'heading', inline_destinations:[{id:'inline_only'}]}]}]},
    section:{sections:[{anchor:'both'}]},
    last:{sections:[{blocks:[{kind:'heading',anchor:'body_only'}]}]}
  };
  const follow = fragment => readingLink(views,{...args,fragment},hit => {
    reads.push(hit.dictionary); return entries[hit.dictionary];
  });
  assert.equal((await follow('body only')).dictionary,'body');
  assert.deepEqual(reads.splice(0),['local','body','section','last']);
  assert.equal((await follow('both')).dictionary,'section');
  assert.deepEqual(reads.splice(0),['local','body','section']);
  assert.equal((await follow('inline_only')).dictionary,'body');
  // The DOM reader's space-to-underscore fallback applies to element IDs,
  // not a virtual destination inside a heading text run.
  assert.equal((await follow('inline only')).dictionary,'local');
});

test('a first sibling body match is not a local hit when the origin lacks the headword',async()=>{
  const [origin,body,section,last]=['origin','body','section','last'].map(language=>
    member(language,[{title:language==='origin'?'another word':'shared'}],{language}));
  const reads=[],entries={body:{sections:[{blocks:[{kind:'heading',anchor:'shared_id'}]}]},
    section:{sections:[{anchor:'shared_id'}]},last:{sections:[]}};
  const follow=async(context,order,fragment)=>{
    reads.length=0;
    return (await readingLink(collections([origin,...order]),{context,title:'shared',fragment},
      async hit=>{reads.push(hit.context);return entries[hit.context];})).dictionary;
  };
  assert.equal(await follow('origin',[body,section,last],'shared id'),'section');
  assert.deepEqual(reads,['body','section']);
  assert.equal(await follow('origin',[section,body,last],'shared id'),'section');
  assert.deepEqual(reads,['section']);
  assert.equal(await follow('body',[section,body,last],'shared id'),'body');
  assert.deepEqual(reads,['body']);
  entries.section.sections=[];
  assert.equal(await follow('origin',[last,body,section],'shared id'),'body');
  assert.deepEqual(reads,['last','body','section']);
  assert.equal(await follow('origin',[last,body,section],'missing'),'last');
});

test('fragment lookup uses the same unique, visible pre-DPR5 headings as the reading view', async()=>{
  const title='shared',rows=[{title}];
  const views=collections(['Here','Older','Later'].map(language=>member(language,rows,{language})));
  const para={kind:'paragraph',spans:[{kind:'text',text:'body'}]};
  const section=(title,blocks=[para],extra={})=>({level:3,title,blocks,...extra});
  const heading=title=>({kind:'heading',level:4,spans:[{kind:'text',text:title}]});
  const entry=(version,...sections)=>({presentation_version:version,sections,references:[]});
  const entries={
    Here: entry('DPRP',section('Old section')),
    Older: entry('DPR2',section('Old section'),section('Body',[heading('Old subheading')]),
      section('Hidden',[]),section('Duplicate'),section('Duplicate')),
    Later: entry('DPR5',section('Here'),section('Later', [para], {anchor:'Old_subheading'}))
  };
  const reach=async fragment=>(await readingLink(views,{title,fragment,context:'Here'},async hit=>entries[hit.dictionary])).dictionary;
  assert.equal(await reach('Old section'),'Older'); // DPRP must not steal the legacy destination.
  assert.equal(await reach('Old_subheading'),'Later'); // A sibling section precedes a sibling body heading.
  entries.Later=entry('DPR5',section('Other'));
  assert.equal(await reach('Old subheading'),'Older');
  for(const fragment of ['Hidden','Duplicate','old section']) assert.equal(await reach(fragment),'Here');
});

test('a citation selects only a language that owns its generated note address', async () => {
  const rows = [{title:'shared'}];
  const views = collections(['local','notes','third'].map(language => member(language,rows,{language})));
  const section = anchor => ({level:2,title:'Section',anchor,blocks:[]});
  const record = (sections,references=[]) => ({presentation_version:'DPR5',sections,references});
  const entries = {
    local:record([], [{kind:'fragment', number:3}]),
    notes:record([section('reference-3'), section('citation-reference-3')], [{number:3}]),
    third:record([]),
  };
  const find = async fragment => (await readingLink(views,{title:'shared',context:'local',fragment},
    hit => entries[hit.dictionary])).dictionary;
  const displaced = 'citation-citation-reference-3';
  assert.equal(await find(displaced),'notes');
  for (const key of ['citation-' + displaced,'reference-03','reference-30','Reference-3'])
    assert.equal(await find(key),'local',key);
  entries.third.sections.push(section(displaced)); // Sibling authored heading before a sibling body.
  assert.equal(await find(displaced),'third');
  entries.local.references = [{kind:'note',number:3}];
  assert.equal(await find('reference-3'),'local'); // Local note before either sibling.
  entries.local.references = [];
  entries.notes.sections = [];
  assert.equal(await find('reference-3'),'notes');
  assert.equal(await find('citation-reference-3'),'local'); // No displacement in this record.
});
