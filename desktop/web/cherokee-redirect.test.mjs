import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {buildIndex} from './blob.js';
import {openSource} from './xz.js';
import {collections, exact, readEntry, search} from './library.js';

const fixtures = [
  ['unclassified', '1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6', 'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a'],
  ['english', 'a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf', '02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171'],
  ['aliases', 'aliases', 'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3'],
];
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
async function dictionaries() {
  return Promise.all(fixtures.map(async ([id, stem, digest]) => {
    const bytes = await readFile(new URL(`./testdata/chr-redirect/${stem}.wikblb.xz`, import.meta.url));
    assert.equal(sha(bytes), digest);
    const source = await openSource(new Blob([bytes]));
    return {id, name: `chrwiktionary-20261001-${stem}.wikblb.xz`, source, ...await buildIndex(source)};
  }));
}
const read = (all, hit) => readEntry(all, hit, (d, row) => d.source.read(row.offset, row.length));
function links(value, out = []) {
  if (!value || typeof value !== 'object') return out;
  if (value.kind === 'link') out.push(value);
  for (const child of Object.values(value)) if (child && typeof child === 'object') links(child, out);
  return out;
}

test('authentic Cherokee redirect link opens the exact lowercase English sibling', async () => {
  const all = await dictionaries(), views = collections(all);
  const hit = exact(views, {title: 'Abandon', context: 'unclassified'});
  assert.deepEqual([hit.dictionary, hit.context, hit.raw_key], ['aliases', 'unclassified', '1\tAbandon']);
  const alias = await read(all, hit);
  assert.equal(alias.title, 'Abandon');
  assert.equal(alias.navigation_context, 'unclassified');
  assert.equal(alias.redirect.followed, false);
  assert.equal(alias.alias.target_title, 'abandon');
  const link = links(alias).find(value => value.text === 'abandon');
  assert.equal(link?.target, 'abandon');

  // This is the same exact lookup the app issues when the authored link is
  // activated. The selected language has no target; the sibling does.
  const target = exact(views, {title: link.target, context: alias.navigation_context});
  assert.deepEqual([target.dictionary, target.context, target.title], ['english', 'english', 'abandon']);
  const entry = await readEntry(all, target, async (owner, row) => {
    assert.equal(owner.id, 'english');
    assert.deepEqual([row.offset, row.length], [5786, 1430]);
    const bytes = await owner.source.read(row.offset, row.length);
    assert.equal(sha(bytes), '55f3fabedd5abe31c2520b76a39485c5aed518951b43a95b298fcc97d2e610b7');
    return bytes;
  });
  assert.equal(entry.language_code, 'en');
  assert.equal(entry.source_title, 'abandon');
  assert.ok(links(entry).some(value => value.target === 'ᏗᏲᎯᏍᏗ'));
  assert.ok(links(entry).some(value => value.target === 'abuse' && value.text === 'ᏗᏲᎯᏍᏗ'));
});

test('authentic Cherokee redirect does not invent a missing or differently dated target', async () => {
  const all = await dictionaries();
  for (const members of [all.filter(d => d.id !== 'english'), all.map(d => d.id === 'english'
    ? {...d, name: d.name.replace('20261001', '20261002')} : d)]) {
    const views = collections(members);
    const alias = await read(members, exact(views, {title: 'Abandon', context: 'unclassified'}));
    assert.equal(alias.title, 'Abandon');
    assert.equal(alias.redirect.followed, false);
    assert.equal(exact(views, {title: 'abandon', context: alias.navigation_context}), null);
  }
  assert.equal(exact(collections(all), {title: 'ABANDON', context: 'unclassified'}), null);
});

test('the same Cherokee source redirect keeps its destination across resolved and unresolved language views',async()=>{
  const all = await dictionaries(), views = collections(all);
  const observed = [];
  for (const context of ['unclassified','english']) {
    const hit = exact(views,{context,title:'Abandon'});
    assert.deepEqual([hit.context,hit.dictionary,hit.raw_key],[context,'aliases','1\tAbandon']);
    const entry = await read(all,hit);
    const {source_title,target_title,fragment,followed} = entry.redirect;
    // Dated source page 2288, revision 4843, is exactly one redirect with no fragment.
    assert.equal(sha('#REDIRECT [[' + target_title + ']]'),
      '5f8c2f877ad3f7ac7c7874e97f07c9897daade1e56143996db39a7e3ac2e1345');
    assert.deepEqual([source_title,fragment],['Abandon','']);
    observed.push([entry.kind,entry.title,entry.navigation_context,followed]);
  }
  assert.deepEqual(observed,[['alias','Abandon','unclassified',false],['language','abandon','english',true]]);
});

test('the exact Cherokee headword wins a capped search before a different-case redirect', async () => {
  const all=await dictionaries();
  for(const order of [all,[all[1],all[2],all[0]]]) {
    const views=collections(order);
    const lower=search(views,'abandon',1), upper=search(views,'Abandon',1);
    assert.deepEqual(lower.map(h=>[h.title,h.dictionary,h.context,h.raw_key]),[['abandon','english','english','abandon']]);
    assert.equal(upper.length,1);
    assert.deepEqual([upper[0].title,upper[0].dictionary,upper[0].raw_key],['Abandon','aliases','1\tAbandon']);
    assert.equal((await read(order,lower[0])).title,'abandon');
    const variants=search(views,'abandon').filter(h=>h.title.toLowerCase()==='abandon');
    assert.deepEqual(variants.map(h=>h.title),['abandon','Abandon','Abandon']);
    assert.deepEqual(search(views,'abandon',2),variants.slice(0,2));
    assert.deepEqual(search(views,'Abandon').slice(0,3).map(h=>h.title),['Abandon','Abandon','abandon']);
    // When neither source spells the query exactly, keep the existing view/index ordering.
    const folded=views.flatMap(v=>v.hits.filter(h=>h.normalized==='abandon'));
    assert.deepEqual(search(views,'ABANDON',3).map(h=>[h.context,h.raw_key]),folded.map(h=>[h.context,h.raw_key]));
    assert.deepEqual(search(views,'abandon',0),[]);
  }
});

test('Cherokee letter cards keep the authored example after the repeated headword',async()=>{
  const {entryClue}=await import('./preview.js');
  const all=await dictionaries(),views=collections(all);
  for(const [letter,example] of [['C','cow'],['D','dog'],['T','Thanks']]){
    const hit=exact(views,{title:letter,context:'unclassified'});
    const word=await read(all,hit);
    assert.deepEqual(word.sections.flatMap(s=>s.blocks.map(b=>[b.kind,b.spans.map(x=>x.text).join('')])),
      [['paragraph',letter],['list_item',example]]);
    assert.equal(entryClue(word),letter+' · '+example);
  }
  // Do not fabricate a gloss for a record with only whitespace.
  assert.equal(entryClue(await read(all,exact(views,{title:'book',context:'unclassified'}))),'book');
});

test('saved alias selections reject a foreign generation or indexed kind before body I/O',async()=>{
  const all=await dictionaries(), aliases=all.find(d=>d.id==='aliases'), english=all.find(d=>d.id==='english');
  const hit=exact(collections(all),{title:'Abandon',context:english.id});
  // Only the selection metadata is varied; these are not other edition files.
  for(const context of [
    {...english,id:'stale',name:english.name.replace('20261001','20261002')},
    {...english,id:'stale',name:'loose.wikblb'},
    {...english,id:'stale',name:'chrwiktionary-20261001-citations.wikblb',metadata:{kind:'citations'}},
  ]){
    let reads=0;
    await assert.rejects(readEntry([aliases,context],{...hit,context:context.id},async()=>{
      reads++;throw Error('unavailable body');
    }),/Alias selection belongs to a different dictionary/);
    assert.equal(reads,0);
  }
  // An older index may omit the kind. Keep the check on the decoded alias
  // rather than trusting a missing hint or rejecting a valid saved result.
  const legacy={...aliases,rows:aliases.rows.map(({source_kind,...rest})=>rest)};
  assert.equal((await read([english,legacy],hit)).title,'abandon');
});

test('only the verified neutral DAL1 key restores an obsolete alias label; a stale cached title cannot follow', async()=>{
  const members=await dictionaries(),aliases=members.find(m=>m.id==='aliases'),english=members.find(m=>m.id==='english');
  const cached={...aliases,rows:aliases.rows.map(({source_kind,...row})=>row)};
  const base=exact(collections([cached]),{title:'Abandon'}), reads=[];
  const load=(owner,row)=>{reads.push([owner.id,row.raw_key??row.title]);return owner.source.read(row.offset,row.length);};
  const obsolete={...base,kind:'alias'};
  for(const [list,hit] of [[[aliases],obsolete],[[english,cached],{...obsolete,context:'english',language:english.metadata.language}]]){
    await assert.rejects(readEntry(list,hit,load,{restoreSelection:true}),/Selected word differs/);
    assert.deepEqual(reads,[]);
  }
  const stale={...cached,rows:cached.rows.map(r=>r.raw_key===base.raw_key?{...r,source_title:'Other source'}:r)};
  const hit=exact(collections([stale,english]),{context:'english',title:'Abandon'});
  await assert.rejects(readEntry([stale,english],hit,load,{restoreSelection:true}),/alias differs from its dictionary index/);
  assert.deepEqual(reads,[['aliases','1\tAbandon']]);
});
