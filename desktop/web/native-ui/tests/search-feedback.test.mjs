// Fixture-free wire and caller control. The actual Worker dispatcher runs in a VM.
// Storage, hit generation, delivery and mounts are controlled ports.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

function readSource(name) {
  return readFileSync(new URL('../../' + name, import.meta.url), 'utf8');
}
function between(source, start, end) {
  const i = source.indexOf(start), j = source.indexOf(end, i + start.length);
  assert.ok(i >= 0 && i === source.lastIndexOf(start) && j > i);
  return source.slice(i, j);
}
const raw = " \uFEFF's-Gravenhage ", operand = raw.slice(1, -1);
const hit = key => Object.freeze({title:'same caption', dictionary:'owner-' + key,
  context:'context-' + key, raw_key:key, kind:'language', source_edition:'afwiktionary'});
const ordered = [hit('second'), hit('first')];

function workerPort(source, members) {
  let reads = 0, serial = 0;
  const waiting = new Map(), terms = [];
  const self = {postMessage(reply) { waiting.get(reply.id)(reply); waiting.delete(reply.id); }};
  function search(views, query) {
    terms.push({query, views:views.length});
    if (query === 'failure') throw Error('controlled search failure');
    return query === 'ordered' && views.length ? ordered : [];
  }
  const context = vm.createContext({self,
    crypto:{randomUUID:()=> 'controlled-'+(++serial)},
    openSource:async file=>file, buildIndex:async src=>src.name==='empty-alias'
      ? {metadata:{kind:'alias'}, rows:[]} : {metadata:{kind:'language'}, rows:[{}]},
    validatePublicationName() {}, publicationGroup:()=>null,
    dbcall(store, mode, use) {
      assert.equal(store, 'dictionaries');
      return use({
        getAll() {assert.equal(mode,'readonly'); reads++; return members.slice();},
        put(record) {assert.equal(mode,'readwrite'); members.push(record);},
        delete(id) {assert.equal(mode,'readwrite'); const i=members.findIndex(d=>d.id===id);
          assert.ok(i>=0); members.splice(i,1);},
      });
    },
    collections:ds=>ds.filter(d=>d.rows.length), // one empty alias produces no view
    search, searchPage(views,query){const hits=search(views,query);return {hits,total:hits.length};},
  });
  vm.runInContext(source.slice(source.indexOf('const loaded=new Map();')), context);
  return {terms, get reads(){return reads;}, send(type,args) {
    const id = ++serial;
    return new Promise(resolve => {
      waiting.set(id,resolve);
      self.onmessage({data:{id,type,args}});
    });
  }};
}

async function scenario(app, command, mode, mutation) {
  const removing = mutation === 'remove';
  const prior = removing ? [{id:'old', name:'old', file:{size:0}, metadata:{kind:'alias'}, rows:[{}]}] : [];
  const worker = workerPort(command, prior.slice());
  const firstRequest = Promise.withResolvers(), mutationSent = Promise.withResolvers();
  const releaseManager = Promise.withResolvers();
  const requests = [], publications = [], statuses = [], managerEvents = [], wireTypes = [];
  const field = {value:'', setAttribute() {}, focus(){focusCalls++;}};
  const statusPort = {textContent:'', classList:{toggle(name, error) {
    assert.equal(name,'error'); statuses.push([statusPort.textContent,error]);
  }}};
  let onQuery, focusCalls = 0, mounts = 0, managerOwns = true;
  const unplanned = () => assert.fail('unexpected retired manager UI operation');
  const context = vm.createContext({
    page:'dictionaries', searchVersion:0, renderVersion:0, searchMount:null, libraries:prior.slice(),
    panel:{append(...nodes){for(const node of nodes)node.parentNode=this;}}, location:{origin:'https://fixture.invalid'}, __WIKIDICT_NATIVE_MODE__:mode==='native',
    __WIKIDICT_SEARCH_API__:{loadBindings:async()=>({}), bindSearch(_w,_p,handlers) {
      mounts++; onQuery=handlers.onQuery;
      return {replace(hits,labels) {publications.push({hits:Array.from(hits),labels:Array.from(labels)});}};
    }},
    title(){}, $(id){assert.equal(id,'status');return statusPort;},
    wordButton:h=>({hit:h}), node(tag) {
      if(tag==='input'){mounts++;return field;}
      assert.equal(tag,'div');return {replaceChildren(...rows){publications.push({hits:rows.map(r=>r.hit)});}};
    },
    owns:()=>managerOwns && context.page==='dictionaries', busy:false, view:{setBusy:v=>managerEvents.push(v),focus:unplanned},
    publish:unplanned, drainInstalled:unplanned, report:unplanned,
    async call(type,args={}) {
      wireTypes.push(type);
      const evaluated=worker.send(type,args);
      if(type===mutation) {
        const result=await evaluated; assert.ok(!result.error);
        mutationSent.resolve(); await releaseManager.promise; return result.value;
      }
      if(type==='list') {const result=await evaluated;assert.ok(!result.error);return result.value;}
      assert.equal(type,'search'); assert.deepEqual(Object.keys(args).sort(),['includeCollectionState','query']);
      assert.equal(args.includeCollectionState,true);
      const delivery=Promise.withResolvers();
      requests.push({args,evaluated,delivery});firstRequest.resolve();
      const result=await evaluated, override=await delivery.promise;
      if(result.error) throw Error(result.error);
      return override ? override.value : result.value;
    },
  });
  const source=between(app,'const status=','let readingTrail=')+
    between(app,'function trimSearchQuery(','function wordButton(')+
    between(app,'let libraryReads=','async function importFile(')+
    between(app,' async function mutate(action,args,position,restore){','\n}\nfunction dictionaries()');
  vm.runInContext(source,context);
  // Start an ordinary manager mutation while owned. Deliver its successful reply
  // after Search has published. No fake chooser, browser event or storage fixture.
  context.mutation=mutation;
  context.args=removing ? {id:'old'} : {file:{name:'empty-alias',size:0}};
  const retired=vm.runInContext('mutate(mutation,args,-1,false)',context);
  await Promise.race([mutationSent.promise,retired.then(()=>assert.fail('mutation was never accepted'))]);
  managerOwns=false; context.page='search'; statuses.length=0; // discard only the original import's indexing notice
  const opening=vm.runInContext('search()',context);
  await Promise.race([firstRequest.promise,opening.then(()=>assert.fail('initial search absent'))]);
  assert.equal(requests[0].args.query,''); requests[0].delivery.resolve(); await opening;
  const feedback=removing?'Add a dictionary in Settings.':'No matches.';
  assert.deepEqual(statuses,[[feedback,false]]); assert.equal(mounts,1);
  const initialFocus=focusCalls;
  function input(text,expected) {
    const at=requests.length, shown=publications.length;
    let done;
    if(mode==='legacy'){field.value=text;done=field.oninput();}
    else done=onQuery(text);
    assert.equal(requests.length,at+1);assert.equal(requests[at].args.query,expected);
    assert.equal(publications.length,shown+1);assert.deepEqual(publications.at(-1).hits,[]);
    assert.deepEqual(statuses.at(-1),['Searching…',false]);
    return {...requests[at],done};
  }
  const reads=worker.reads;
  const selected=input(raw,operand);
  const reply=await selected.evaluated;
  assert.deepEqual(Object.keys(reply.value).sort(),['hasDictionaries','hits']);
  assert.equal(reply.value.hasDictionaries,!removing);assert.deepEqual(reply.value.hits,[]);
  assert.deepEqual(worker.terms.at(-1),{query:operand,views:0});
  selected.delivery.resolve(); await selected.done;
  assert.equal(publications.length,3);assert.deepEqual(publications[1].hits,[]);assert.deepEqual(publications[2].hits,[]);
  assert.deepEqual(statuses,[[feedback,false],['Searching…',false],[feedback,false]]);
  assert.equal(worker.reads,reads);assert.deepEqual(wireTypes,[mutation,'search','search']);
  if(mode==='legacy') assert.equal(field.value,raw);
  releaseManager.resolve();await retired;
  assert.deepEqual(wireTypes,[mutation,'search','search','list']);
  assert.deepEqual(managerEvents,[true]);assert.equal(context.libraries.length,Number(!removing));
  assert.equal(mounts,1);assert.equal(focusCalls,initialFocus);assert.equal(publications.length,3);
  assert.deepEqual(statuses,[[feedback,false],['Searching…',false],[feedback,false]]);
  if(mode==='legacy') assert.equal(field.value,raw);

  // Current misses already establish both contradictory caches. Now add one
  // populated controlled member to exercise positive order and obsolete replies.
  const added=await worker.send('import',{file:{name:'populated',size:0}});
  assert.ok(added.value);assert.equal(added.error,undefined);
  const beforeWarm=worker.reads;
  const plain=await worker.send('search',{query:'ordered'});
  assert.equal(plain.value,ordered); // original non-opted-in wire stays an array
  const declined=await worker.send('search',{query:'ordered',includeCollectionState:false});
  assert.equal(declined.value,ordered); assert.equal(worker.reads,beforeWarm);
  for(const oldTerm of [operand,'failure']) {
    const before=publications.length, statusCount=statuses.length;
    const a=input(oldTerm,oldTerm), b=input('ordered','ordered');
    const positive=(await b.evaluated).value;
    assert.equal(positive.hits,ordered);assert.equal(positive.hasDictionaries,true);
    b.delivery.resolve();await b.done;
    const newest=publications.at(-1);
    assert.equal(newest.hits.length,2); assert.equal(newest.hits[0],ordered[0]);assert.equal(newest.hits[1],ordered[1]);
    if(mode==='native')assert.deepEqual(newest.labels,[' · af.wiktionary.org',' · af.wiktionary.org']);
    a.delivery.resolve();await a.done;
    assert.equal(publications.at(-1),newest);assert.equal(publications.length,before+3);
    assert.deepEqual(statuses.slice(statusCount),[['Searching…',false],['Searching…',false],['',false]]);
  }
  for(const invalid of [[],{hits:[],hasDictionaries:1},{hits:ordered,hasDictionaries:false}]) {
    const before=publications.length, statusCount=statuses.length;
    const c=input('malformed','malformed');c.delivery.resolve({value:invalid});await c.done;
    assert.equal(publications.length,before+1);assert.deepEqual(publications.at(-1).hits,[]);assert.deepEqual(statuses.slice(statusCount),[['Searching…',false],['Invalid search response',true]]);
  }
  const before=publications.length, statusCount=statuses.length;
  const c=input('failure','failure');c.delivery.resolve();await c.done;
  assert.equal(publications.length,before+1);assert.deepEqual(publications.at(-1).hits,[]);assert.deepEqual(statuses.slice(statusCount),[['Searching…',false],['controlled search failure',true]]);
  for (const [text, expected] of [
    ['\uFEFF', '\uFEFF'], [' \t\n', ''], ['\u00a0\uFEFF\u00a0', '\uFEFF'],
    [' \uFEFF x \uFEFF ', '\uFEFF x \uFEFF'], ['x\uFEFF', 'x\uFEFF'],
    ['\u0085', '\u0085'], ['\u200b', '\u200b'], [' \u2028x\u2029 ', 'x'],
  ]) {
    const before = publications.length, count = statuses.length;
    const current = input(text, expected); current.delivery.resolve(); await current.done;
    assert.equal(publications.length, before + 2);
    assert.deepEqual(publications.at(-1).hits, []);
    assert.deepEqual(statuses.slice(count), [['Searching…',false],['No matches.', false]]);
    if (mode === 'legacy') assert.equal(field.value, text);
  }
  assert.equal(focusCalls,initialFocus);assert.equal(mounts,1);
}
test('Search publishes empty feedback from the same Worker evaluation', {timeout:3000}, async()=>{
  const app=readSource('app.js');
  const worker=readSource('import-worker.js');
  for (const mode of ['native','legacy']) for (const mutation of ['remove','import'])
    await scenario(app,worker,mode,mutation);
});

// Each production caller must preserve the literal independently; setup failures
// and errors in the sibling branch are not evidence that a trim mutant was caught.
test('each Search callback independently preserves a literal FEFF', {timeout:3000}, async()=>{
  const app=readSource('app.js'), worker=readSource('import-worker.js');
  for (const [mode, site, replacement] of [
    ['native', 'const query=trimSearchQuery(value)', 'const query=value.trim()'],
    ['legacy', 'const query=trimSearchQuery(input.value)', 'const query=input.value.trim()'],
  ]) {
    assert.equal(app.split(site).length, 2);
    const mutant=app.replace(site,replacement);
    await scenario(mutant,worker,mode==='native'?'legacy':'native','remove');
    await assert.rejects(scenario(mutant,worker,mode,'remove'), error=>
      error.code==='ERR_ASSERTION' && error.actual==="'s-Gravenhage" && error.expected===operand);
  }
});
