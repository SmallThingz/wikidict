// Exercise the maintained CLI, not an alternate renderer or corpus compiler.
// The envelope below is a test selection, not an English edition generation.
import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {createHash} from 'node:crypto';
import {link,mkdir,mkdtemp,readFile,rm,symlink,writeFile} from 'node:fs/promises';
import path from 'node:path';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {promisify} from 'node:util';
import {cherokeePins} from './cherokee-fixtures.mjs';

const web=fileURLToPath(new URL('./',import.meta.url)), repo=path.resolve(web,'../..');
const hash=b=>createHash('sha256').update(b).digest('hex');
const member='English-extreme.wikblb.xz', edition='testwiktionary';
const december={ordinal:2,offset:142479,length:103241,focusedId:'English'};
const origin={ordinal:5,title:'January',offset:273960,length:124397};

test('edition review follows the dispatched same-member fragment or refuses its proof',async t=>{
  const tmp=await mkdtemp(path.join(repo,'.tmp','r-'));
  t.after(()=>rm(tmp,{recursive:true,force:true}));
  const root=path.join(tmp,'member');await mkdir(root);
  const size=305804,sha256='90a581c7a87a985818d62c0a10300aa8f7153ab5c14a755a4e5d513ef72f3fde';
  await link(path.join(repo,'android/app/src/androidTest/assets',member),path.join(root,member));
  const manifest=JSON.stringify({edition,date:'20000101',status:'built',blobs:1,publication_files:{[member]:{size,sha256}}});
  const seal=hash(manifest);
  await writeFile(path.join(root,'complete.json'),manifest);
  const list=path.join(tmp,'editions.tsv');
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[edition,'built',root,seal].join('\t')+'\n');
  await writeFile(path.join(tmp,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\n');
  const lookup={heading:'English',code:'en',section:'See_also',name:'December',target:'December',fragment:'English',destination:december};
  async function run(id,memberLookup,widths) {
    const review=path.join(tmp,id+'.json'),out=path.join(tmp,id);
    await writeFile(review,JSON.stringify([{edition,completeHash:seal,members:{[member]:widths.map(width=>({...origin,width,memberLookup}))}}]));
    const result=await promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,
      '--scroll-review',review,'--checkpoint-rows','1','--pause-after-rows','1'],{env:{...process.env,
        TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'config'),XDG_CACHE_HOME:path.join(tmp,'cache'),XDG_DATA_HOME:path.join(tmp,'data')}})
      .then(()=>({code:0}),e=>({code:e.code,stderr:e.stderr}));
    const lines=await readFile(path.join(out,'scroll-review.jsonl'),'utf8');
    const checkpoint=JSON.parse(await readFile(path.join(out,'checkpoint.json'),'utf8')).state;
    return {...result,lines,checkpoint};
  }
  for(const [id,spec,message] of [
    ['missing',{...lookup,section:'Proper_noun',fragment:'English: Q126'},/Member lookup did not reach.*December#English: Q126/],
    ['wrong-row',{...lookup,destination:{...december,length:103240}},/Member lookup destination row differs/],
    ['wrong-focus',{...lookup,destination:{...december,focusedId:'Proper_noun'}},/Member lookup focused owner differs/]
  ]) {
    const r=await run(id,spec,[640]);
    assert.equal(r.code,1,r.stderr);
    assert.match(r.stderr,message);
    assert.equal(r.checkpoint.scrollDigest,null);assert.equal(r.lines,'');
  }
  const r=await run('success',lookup,[640,1000]);
  assert.equal(r.code,75,r.stderr);assert.equal(hash(r.lines),r.checkpoint.scrollDigest);
  const rows=r.lines.trimEnd().split('\n').map(s=>JSON.parse(s));
  assert.deepEqual(rows.map(x=>x.width),[640,1000]);
  for(const row of rows){
    assert.equal(row.completeHash,seal);assert.equal(row.member,member);
    assert.equal(row.memberSha256,sha256);
    assert.equal(row.title,origin.title);assert.equal(row.ordinal,origin.ordinal);
    assert.deepEqual(row.seen.lookup,{owner:'English',target:'December',name:'December',fragment:'English'});
    assert.deepEqual(row.seen.destination,{...december,title:'December',visible:true});
  }
});

const greek855Pins={nl:'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736',
    en:'def554892d541c98b58f51e6c64de548a0da00ff49b70649d7849311e708f266',de:'9fb88cc9a50ab5e9ef3de92e861222a8e8cecf24d0108ae5df05e816811e4bb2'};

test('edition scan notices an absent language even when every supplied Greek record renders',async t=>{
  const {gunzipSync}=await import('node:zlib');
  const bytes=gunzipSync(await readFile(path.join(repo,'compiler/tools/testdata/el-wiktionary855/paired-phonos-source.json.gz')));
  assert.equal(hash(bytes),'d1652f0848fcb9b7303157d4eb5521cab2e890eaaa4f5b8c9f2d8e1042f97538');
  const {html}=JSON.parse(bytes);
  const owners=[...html.matchAll(/<h2\b[^>]*>([\s\S]*?)<\/h2>/gu)].flatMap(([,content])=>{
    const section=content.replace(/<[^>]+>/gu,'').trim(),code=section.match(/ \(([a-z]+)\)$/u)?.[1];
    return code?[{code,section}]:[];
  });
  assert.deepEqual(owners.map(o=>o.code),['en','de','nl']);
  const cases=[{title:'Wiktionary',owners,exhaustive:true}];
  const edition='elwiktionary', date='20261001';
  // Private selection envelope for the CLI test, not a Writer generation or a dump.
  const input='<test-selection revision="5601861"/>';
  const rows=[[edition,date,'selection.xml',Buffer.byteLength(input),createHash('sha1').update(input).digest('hex')]];
  const sourceHash=hash(JSON.stringify(rows));

  const tmp=await mkdtemp(path.join(repo,'.tmp','p-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  for (const omit of [true,false]){
    const dir=path.join(tmp,omit?'omit':'full'),root=path.join(dir,'generation');await mkdir(root,{recursive:true});
    const files={};
    for(const {code,section} of owners){
      if(omit && code==='de') continue;
      const name=hash(section.slice(0,section.lastIndexOf(' (')))+'.wikblb';
      const file=path.join(repo,'android/app/src/test/resources/el-p855',name);
      const content=await readFile(file),sha256=hash(content);
      assert.equal(sha256,greek855Pins[code]);
      await link(file,path.join(root,name));files[name]={size:content.length,sha256};
    }
    const manifest=JSON.stringify({edition,date,status:'built',blobs:Object.keys(files).length,publication_files:files,build_inputs:{files:rows}});
    const seal=hash(manifest),inventory=path.join(dir,'inventory.tsv'),spec=path.join(dir,'partitions.json'),out=path.join(dir,'check');
    await writeFile(path.join(root,'complete.json'),manifest);
    await writeFile(inventory,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+[edition,'built',root,seal,sourceHash].join('\t')+'\n');
    await writeFile(path.join(dir,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\n');
    const plan={edition,completeHash:seal,sourceInventorySha256:sourceHash,titles:cases};
    const save=group=>writeFile(spec,JSON.stringify([group]));
    async function run(extra=[]){
      return promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),inventory,out,edition,'--source-partitions',spec,...extra],
        {env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}})
        .then(()=>({code:0}),e=>({code:e.code,stderr:e.stderr}));
    }
    if (!omit) {
      await save({...plan,sourceInventorySha256:'0'.repeat(64)});
      assert.match((await run()).stderr,/Source partition inventory differs/);
      await save({...plan,completeHash:'0'.repeat(64)});
      assert.match((await run()).stderr,/Source partition publication differs/);
    }
    await save(plan);
    if (!omit) {
      const paused=await run(['--pause-after-members','1']);assert.equal(paused.code,75,paused.stderr);
      const checkpoint=path.join(out,'checkpoint.json'), before=await readFile(checkpoint);
      const state=JSON.parse(before).state;
      assert.equal(state.stat.partitionRows[0].owners.reduce((n,v)=>n+v.intact,0),1);
      await save({...plan,titles:[{...cases[0],owners:owners.slice(1)}]});
      const changed=await run(['--resume']);assert.notEqual(changed.code,0);
      assert.match(changed.stderr,/Resume input or renderer changed/);
      assert.deepEqual(await readFile(checkpoint),before);
      await save(plan);
    }
    const done=await run(omit?[]:['--resume']);assert.equal(done.code,2,done.stderr); // intentionally no matching native scan
    const stat=JSON.parse(await readFile(path.join(out,'editions.jsonl'),'utf8'));
    assert.equal(stat.fullLayoutAtBothWidths,true);
    assert.equal(JSON.parse(await readFile(path.join(out,'run.json'))).sourcePartitionsSha256,hash(JSON.stringify([plan])));
    assert.deepEqual(stat.sourcePartitions,{casesSha256:hash(JSON.stringify(cases)),titles:1,expected:3,matched:omit?2:3,status:omit?'different':'matched'});
    if(omit){
      assert.equal(stat.readerReviewPending,true);
      const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
      const missing=issues.find(row=>row.problems.sourcePartitions);
      assert.equal(missing.completeHash,seal);assert.equal(missing.sourceInventorySha256,sourceHash);
      assert.deepEqual(missing.problems.sourcePartitions.issues,[{title:'Wiktionary',unresolved:[{...owners[1],rows:0,intact:0}],unexpected:0,examples:[]}]);
    }
  }
});

async function nativePisanySelection(t){
  const base=path.join(repo,'desktop/tests/fixtures');
  const contract=JSON.parse(await readFile(path.join(base,'bew-pisany-contract01.json')));
  const tmp=await mkdtemp(path.join(repo,'.tmp','n-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const root=path.join(tmp,'generation');await mkdir(path.join(root,'languages'),{recursive:true});
  const member=contract.member_relative, edition='bewwiktionary';
  const files={};
  for(const [name,pin] of [[member,contract.member],['languages.tsv',contract.catalogue]]){
    await link(path.join(base,pin.path),path.join(root,name));
    files[name]={size:pin.bytes,sha256:pin.sha256};
  }
  // Private test inventory. Only the member, catalogue and exact native
  // response are genuine; no claim that this is a complete edition build.
  const rows=[[edition,'20261001','selection.xml',1,createHash('sha1').update('x').digest('hex')]];
  const manifest=JSON.stringify({edition,date:'20261001',status:'built',blobs:1,publication_files:files,build_inputs:{files:rows}});
  const seal=hash(manifest),sourceHash=hash(JSON.stringify(rows));
  await writeFile(path.join(root,'complete.json'),manifest);
  const list=path.join(tmp,'editions.tsv'),review=path.join(tmp,'review.json'),receipt=path.join(tmp,'native.json');
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+[edition,'built',root,seal,sourceHash].join('\t')+'\n');
  await writeFile(path.join(tmp,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\n');
  const native=await readFile(path.join(base,contract.reference_response.path));
  assert.equal(hash(native),contract.reference_response.sha256);
  const record={title:'pisany',ordinal:0,offset:25,length:5591};
  async function select(sha256,widths=[640]){
    await writeFile(review,JSON.stringify([{edition,completeHash:seal,sourceInventorySha256:sourceHash,members:{
      [member]:widths.map(width=>({...record,width,nativeLookup:{file:'native.json',sha256,memberSha256:files[member].sha256}}))
    }}]));
  }
  const run=(id,args=[])=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,path.join(tmp,id),
    edition,'--scroll-review',review,...args],{env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),
      XDG_DATA_HOME:path.join(tmp,'d'),XDG_CACHE_HOME:path.join(tmp,'k')}}).then(()=>({code:0}),e=>({code:e.code,stderr:e.stderr}));
  return {tmp,receipt,native,select,run,seal,sourceHash,files,member};
}

test('edition intake binds the native pisany lookup and rejects a retargeted duplicate table link',async t=>{
  const {tmp,receipt,native,select,run,seal,sourceHash,files,member}=await nativePisanySelection(t);
  const bad=JSON.parse(native),links=bad.entries[0].sections[1].blocks[5].table.rows[2].cells[6].spans;
  const word=links.find(s=>s.kind==='link');assert.deepEqual([word.text,word.target],['pisane','pisane']);
  word.target='pisana';
  const altered=JSON.stringify(bad);await writeFile(receipt,altered);await select(hash(altered));
  const mismatch=await run('drift');assert.equal(mismatch.code,1,mismatch.stderr);
  assert.match(mismatch.stderr,/Native lookup ordered link destinations or keyboard actions differ/);
  assert.equal(JSON.parse(await readFile(path.join(tmp,'drift/checkpoint.json'))).state.scrollDigest,null);
  // Expanding both articles for inspection can conceal a changed initial
  // disclosure state. Keep every cell, label, body and link target intact.
  const opened=JSON.parse(native),caption=opened.entries[0].sections[1].blocks[5].table.caption_disclosure;
  assert.equal(caption.initially_collapsed,true);caption.initially_collapsed=false;
  const changedOpening=JSON.stringify(opened);await writeFile(receipt,changedOpening);await select(hash(changedOpening));
  const wrongOpening=await run('opening');assert.equal(wrongOpening.code,1,wrongOpening.stderr);
  assert.match(wrongOpening.stderr,/Native lookup initial reading state differs/);
  assert.equal(JSON.parse(await readFile(path.join(tmp,'opening/checkpoint.json'))).state.scrollDigest,null);
  await writeFile(receipt,native);await select(hash(native),[640,1000]);
  const ok=await run('match',['--pause-after-members','1']);assert.equal(ok.code,75,ok.stderr);
  const journal=await readFile(path.join(tmp,'match/scroll-review.jsonl'),'utf8'),check=path.join(tmp,'match/checkpoint.json');
  const before=await readFile(check);assert.equal(JSON.parse(before).state.scrollDigest,hash(journal));
  const seen=journal.trimEnd().split('\n').map(JSON.parse);assert.deepEqual(seen.map(r=>r.width),[640,1000]);
  for(const r of seen){
    assert.deepEqual([r.completeHash,r.sourceInventorySha256,r.memberSha256,r.nativeLookupSha256,r.member,r.ordinal,r.offset,r.length],
      [seal,sourceHash,files[member].sha256,hash(native),member,0,25,5591]);
    const v=r.webComparison;assert.ok(v.opening.disclosures>0);assert.match(v.opening.accessibilitySha256,/^[a-f0-9]{64}$/);assert.ok(v.links>=4&&v.keyboardLinks>=4);assert.match(v.viewportPngSha256,/^[a-f0-9]{64}$/);
    t.diagnostic(r.width+'px: '+v.links+' links, '+v.keyboardLinks+' internal keyboard actions, '+v.linksSha256);
  }
  await writeFile(receipt,altered);const stale=await run('match',['--resume']);
  assert.equal(stale.code,1,stale.stderr);assert.match(stale.stderr,/Committed native lookup receipt changed/);
  assert.deepEqual(await readFile(check),before);
  await writeFile(receipt,native);const done=await run('match',['--resume']);
  assert.equal(done.code,2,done.stderr); // no authenticated whole-edition native scan in this envelope
});

test('a private Web scan survives an absent native reader table without granting paired acceptance',async t=>{
  const tmp=await mkdtemp(path.join(repo,'.tmp','w-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const root=path.join(tmp,'selection'),out=path.join(tmp,'result'),list=path.join(tmp,'editions.tsv');
  await mkdir(root);
  const edition='dewiktionary',files={};
  // Unchanged original Writer members; a two-page test envelope, not the full edition.
  for(const [name,size,sha256] of [
    ['p3289.wikblb',25824,'ca4bdbbdbac2c17d96610f0a34b7d75206b38a75306364f34898a8c687b734e0'],
    ['p519864.wikblb',8982,'217f02b706024d06687f47cad03824ddfc474ea2a7f65688a4aac6a11fc013ec']]){
    await link(path.join(web,'testdata/de-tiff',name),path.join(root,name));files[name]={size,sha256};
  }
  const seal=JSON.stringify({edition,date:'20261001',status:'built',blobs:2,publication_files:files});
  await writeFile(path.join(root,'complete.json'),seal);
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[edition,'built',root,hash(seal)].join('\t')+'\n');
  const run=(...args)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,...args],
    {env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}})
    .then(()=>({code:0}),e=>({code:e.code,stderr:e.stderr}));
  const paused=await run('--pause-after-members','1');assert.equal(paused.code,75,paused.stderr);
  const ck=path.join(out,'checkpoint.json'),saved=await readFile(ck),state=JSON.parse(saved).state;
  assert.equal(state.binding.reader,null);assert.equal(state.nextMember,1);
  const reader=path.join(tmp,'local-edition-reader-checks.tsv');
  // A configured but broken companion must not silently become Web-only.
  await symlink('missing-reader-table.tsv',reader);
  const dangling=await run('--resume');assert.equal(dangling.code,1);assert.match(dangling.stderr,/ENOENT.*local-edition-reader-checks/);
  assert.deepEqual(await readFile(ck),saved);await rm(reader);
  await writeFile(reader,'edition\tselected_complete_sha256\trecords\n');
  const changed=await run('--resume');assert.equal(changed.code,1);assert.match(changed.stderr,/Resume edition input changed: reader/);
  assert.deepEqual(await readFile(ck),saved);
  await rm(reader);
  const finished=await run('--resume');assert.equal(finished.code,2,finished.stderr);
  const totals=JSON.parse(await readFile(path.join(out,'run.json'))),row=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
  assert.equal(totals.readerTableSha256,null);assert.equal(totals.incompleteEditions,1);
  assert.deepEqual([row.indexed,row.decoded,row.views,row.fullLayoutAtBothWidths],[2,2,[2,2],true]);
  assert.equal(row.nativeComparison,'no-reader-table');assert.equal(row.nativeScanEvidenceMissing,true);
});

test('edition intake detects a Reader alias collision that standalone record renders miss',async t=>{
  const {buildIndex,RawSource}=await import('./blob.js'),{collections}=await import('./library.js');
  const base=path.join(repo,'desktop/tests/fixtures'),tmp=await mkdtemp(path.join(repo,'.tmp','overlay-'));
  t.after(()=>rm(tmp,{recursive:true,force:true}));
  const aliases='aliases.wikblb',ordinary='supplemental.wikblb',edition='testwiktionary';
  const a=await readFile(path.join(base,'alias-cases',aliases)),s=await readFile(path.join(base,ordinary));
  assert.equal(hash(a),'6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6');
  assert.equal(hash(s),'65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c');
  const index=bytes=>buildIndex(new RawSource(new Blob([bytes])),{publication:true});
  const aliasIndex=await index(a),unchanged=await index(s),title='Annexe:École';
  assert.deepEqual([aliasIndex.rows[5].title,unchanged.rows[0].title],[title,'Annexe:école']);
  const model=(index,name)=>({...index,id:name,name:edition+'-20000101-'+name});
  const aliasModel=model(aliasIndex,aliases),changed=Buffer.from(s);
  assert.equal(changed.indexOf('Annexe:école'),9);changed.write(title,9,'utf8');
  assert.deepEqual(changed.subarray(24),s.subarray(24),'both original presentations unchanged');
  assert.doesNotThrow(()=>collections([aliasModel,model(unchanged,ordinary)]));
  const collision=await index(changed);
  assert.throws(()=>collections([aliasModel,model(collision,ordinary)]),/alias collides with a definition/);
  for(const [name,body] of [['collision',changed],['distinct',s]]){
    const root=path.join(tmp,name);await mkdir(root);
    await link(path.join(base,'alias-cases',aliases),path.join(root,aliases));
    await writeFile(path.join(root,ordinary),body);
    const files={[ordinary]:{size:body.length,sha256:hash(body)},[aliases]:{size:a.length,sha256:hash(a)}};
    const manifest=JSON.stringify({edition,date:'20000101',status:'built',blobs:2,publication_files:files});
    const list=path.join(tmp,name+'.tsv'),out=path.join(tmp,name+'-report');
    await writeFile(path.join(root,'complete.json'),manifest);
    await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[edition,'built',root,hash(manifest)].join('\t')+'\n');
    const run=(...args)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,...args],
      {env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}})
      .then(()=>({code:0}),e=>({code:e.code,stderr:e.stderr}));
    const pause=await run('--pause-after-members','1');assert.equal(pause.code,75,pause.stderr);
    const done=await run('--resume');assert.equal(done.code,2,done.stderr); // no native results table
    const result=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
    assert.equal(result.fullLayoutAtBothWidths,true);assert.deepEqual(result.views,[8,8]);
    const conflicted=name==='collision';
    assert.deepEqual(result.aliasOverlay,{member:aliases,sha256:hash(a),checked:2,collisions:Number(conflicted)});
    const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
    const errors=issues.filter(v=>v.problems.aliasOverlayCollision);
    assert.equal(errors.length,Number(conflicted));
    if(conflicted){
      assert.equal(result.readerReviewPending,true);
      const [row]=errors;assert.deepEqual([row.completeHash,row.member,row.memberSha256,row.problems.aliasOverlayCollision],
        [hash(manifest),ordinary,hash(body),{count:1,examples:[{title,kind:'supplemental',ordinal:0,aliasOrdinal:5}]}]);
    }
  }
});

test('generation-bound intake distinguishes a missing native feature view from wrong redirect or destination totals',async t=>{
  const {buildIndex,RawSource}=await import('./blob.js'),{collections}=await import('./library.js');
  const tmp=await mkdtemp(path.join(repo,'.tmp','alias-views-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const aliases='aliases.wikblb',feature='supplemental.wikblb',base=path.join(repo,'desktop/tests/fixtures');
  const files=new Map();
  for(const [name,file,pin] of [[aliases,path.join(base,'alias-cases',aliases),'6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6'],
      [feature,path.join(base,feature),'65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c']]){
    const bytes=await readFile(file);assert.equal(hash(bytes),pin);
    files.set(name,{file,metadata:{size:bytes.length,sha256:pin},model:{...await buildIndex(new RawSource(new Blob([bytes])),{publication:true}),
      id:name,name:edition+'-20000101-'+name}});
  }
  for(const orphan of [false,true]){
    const selection=path.join(tmp,orphan?'without-feature':'with-feature'),root=path.join(selection,'members');await mkdir(root,{recursive:true});
    const selected=orphan?[aliases]:[aliases,feature],models=[],members={};
    for(const name of selected){
      const {file,metadata,model}=files.get(name);models.push(model);members[name]=metadata;await link(file,path.join(root,name));
    }
    const hits=collections(models).flatMap(v=>v.hits),aliasViews=hits.filter(hit=>hit.dictionary===aliases).length;
    assert.equal(aliasViews,6);assert.equal(hits.length,orphan?6:8);
    const manifest=JSON.stringify({edition,date:'20000101',status:'built',blobs:selected.length,publication_files:members}),seal=hash(manifest);
    const list=path.join(selection,'editions.tsv'),out=path.join(selection,'report');
    // Deliberately inconsistent compact native receipt. Neither selection is a real native scan.
    const records=orphan?5:9,alias_views=orphan?6:5;
    const receipt=JSON.stringify({publication_manifest_sha256:seal,status:'passed',scan_complete:true,records,alias_views});
    await writeFile(path.join(root,'complete.json'),manifest);await writeFile(path.join(selection,'receipt.json'),receipt);
    await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[edition,'built',root,seal].join('\t')+'\n');
    await writeFile(path.join(selection,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+
      [edition,seal,records,'receipt.json',hash(receipt)].join('\t')+'\n');
    const run=await promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition],{env:{...process.env,
      TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}}).then(()=>({code:0}),e=>e);
    assert.equal(run.code,2,run.stderr);
    const row=JSON.parse(await readFile(path.join(out,'editions.jsonl'))),issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
    assert.equal(row.fullLayoutAtBothWidths,true);assert.equal(row.nativeComparison,'matched');assert.equal(row.readerReviewPending,true);
    const reason=orphan?'unselectable-redirect-kind':'different',issue=issues.find(x=>x.problems.nativeAliasSelectionComparison);
    assert.equal(issue.completeHash,seal);
    assert.deepEqual(issue.problems,{nativeAliasSelectionComparison:reason,nativeAliasViews:alias_views,webAliasSelections:aliasViews,
      ...(orphan?{nativeUnselectableKind:'supplemental'}:{})});
    if(!orphan){
      const bounds=issues.find(x=>x.problems.nativeDestinationBoundsMismatch);
      assert.equal(bounds.completeHash,seal);assert.deepEqual(bounds.problems.nativeDestinationBoundsMismatch,{minimum:2,maximum:8,nativeDistinct:9});
    }
  }
});


test('edition intake denies a good-looking receipt whose final inflection speaks a different language',async t=>{
  const {tmp,receipt,native,select,run}=await nativePisanySelection(t);
  const altered=JSON.parse(native),span=altered.entries[0].sections[1].blocks[5].table.rows[7].cells[5].spans[0];
  assert.deepEqual([span.text,span.language],['pisanych','']);span.language='fr';
  const bytes=JSON.stringify(altered);await writeFile(receipt,bytes);await select(hash(bytes));
  const wrong=await run('language');assert.equal(wrong.code,1,wrong.stderr);
  assert.match(wrong.stderr,/Native lookup expanded reading languages differ/);
  assert.equal(JSON.parse(await readFile(path.join(tmp,'language/checkpoint.json'))).state.scrollDigest,null);
  assert.equal(await readFile(path.join(tmp,'language/scroll-review.jsonl'),'utf8'),'');
});

test('source partition heading mismatch is reported even when the pinned native and Web lookup agree',async t=>{
  const {tmp,receipt,native,select,run,seal,sourceHash}=await nativePisanySelection(t);
  await writeFile(receipt,native);await select(hash(native));
  const spec=path.join(tmp,'owners.json'),edition='bewwiktionary';
  // Deliberately wrong expected catalogue label. Body, H2 and language code match.
  const expected={code:'pl',section:'Basa Pol',heading:'Basa Pol'};
  await writeFile(spec,JSON.stringify([{edition,completeHash:seal,sourceInventorySha256:sourceHash,
    titles:[{title:'pisany',exhaustive:true,owners:[expected]}]}]));
  const done=await run('labels',['--source-partitions',spec]);assert.equal(done.code,2,done.stderr);
  const result=JSON.parse(await readFile(path.join(tmp,'labels/editions.jsonl')));
  assert.ok(result.fullLayoutAtBothWidths);assert.ok(result.readerReviewPending);assert.equal(result.sourcePartitions.status,'different');
  const evidence=JSON.parse(await readFile(path.join(tmp,'labels/scroll-review.jsonl')));
  assert.equal(evidence.nativeLookupSha256,hash(native));
  const issue=(await readFile(path.join(tmp,'labels/issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse).find(x=>x.problems.sourcePartitions);
  assert.deepEqual([issue.completeHash,issue.sourceInventorySha256],[seal,sourceHash]);
  const [bad]=issue.problems.sourcePartitions.issues;
  assert.deepEqual(bad.unresolved,[{...expected,rows:1,intact:0}]);
  assert.deepEqual(bad.examples,[{member:evidence.member,code:'pl',matching:1,foreign:0,reason:'different-heading',heading:'Pol'}]);
});

test('paired intake rejects an in-range count when two Reader selections return the same alias destination',async t=>{
  const {buildIndex,RawSource}=await import('./blob.js'),{collections,readEntry}=await import('./library.js');
  const tmp=await mkdtemp(path.join(repo,'.tmp','routes-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const root=path.join(tmp,'members'),out=path.join(tmp,'report'),list=path.join(tmp,'editions.tsv');
  await mkdir(root);const files={},models=[];
  for(const [name,rel,pin] of [
    ['aliases.wikblb','alias-cases/aliases.wikblb','6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6'],
    ['supplemental.wikblb','supplemental.wikblb','65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c']]){
    const f=path.join(repo,'desktop/tests/fixtures',rel),b=await readFile(f);assert.equal(hash(b),pin);
    const source=new RawSource(new Blob([b]));models.push({...await buildIndex(source,{publication:true}),source,id:name,name:edition+'-20000101-'+name});
    await link(f,path.join(root,name));files[name]={size:b.length,sha256:pin};
  }
  const destinations=new Set();let selections=0;
  for(const {hits} of collections(models))for(const hit of hits){
    const e=await readEntry(models,hit,(m,r)=>m.source.read(r.offset,r.length));++selections;
    destinations.add(JSON.stringify([e.kind,e.language,e.title]));
  }
  assert.deepEqual([selections,destinations.size],[8,6]);
  // Controlled selection and compact receipt; both source blobs are unchanged.
  const raw=JSON.stringify({edition,date:'20000101',status:'built',blobs:2,publication_files:files}),seal=hash(raw);
  const report=JSON.stringify({status:'passed',scan_complete:true,publication_manifest_sha256:seal,records:7,alias_views:6});
  await writeFile(path.join(root,'complete.json'),raw);await writeFile(path.join(tmp,'native.json'),report);
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[edition,'built',root,seal].join('\t')+'\n');
  await writeFile(path.join(tmp,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+
    [edition,seal,7,'native.json',hash(report)].join('\t')+'\n');
  async function run(...args){return promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,...args],{
    env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}})
    .then(()=>({code:0}),e=>e);}
  const pause=await run('--pause-after-members','1');assert.equal(pause.code,75,pause.stderr);
  const done=await run('--resume');
  const result=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
  assert.equal(result.fullLayoutAtBothWidths,true);assert.equal(result.nativeAliasSelectionComparison,'matched');
  assert.equal(result.nativeDestinationBoundsMismatch,undefined);
  assert.equal(result.webDistinctDestinations,destinations.size);
  assert.equal(result.nativeDestinationCountComparison,'different');assert.equal(done.code,2,done.stderr);
  const issue=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trimEnd().split('\n').map(JSON.parse).find(x=>x.problems.nativeDestinationCountMismatch);
  assert.deepEqual([issue.completeHash,issue.problems.nativeDestinationCountMismatch],[seal,{web:6,native:7}]);
});

test('source-bound Reader example must appear as a drawn definition of the named record, not in its table',async t=>{
  const {tmp,seal,sourceHash,native}=await nativePisanySelection(t);
  const [entry]=JSON.parse(native).entries;
  const meaning='ragem dumanan penyipat mandaan lanangan deri pisać';
  assert.ok(entry.sections.some(s=>s.blocks.some(b=>b.kind==='definition' &&
    b.spans.map(s=>s.text+s.trail).join('')===meaning)));
  for(const [label,owner,text,expected] of [
    ['direct','Pol',meaning,true],['table','Pol','pisanych',false],['other-owner','French',meaning,false],
  ]){
    // Controlled compact scan: the member and native lookup above are retained
    // Writer/Reader bytes, not a new source audit or edition compilation.
    const edition='bewwiktionary',example={owner_heading:owner,exact_title:'pisany',visible_definition_witness:text,
      page:'5351',revision:'57725',line:1};
    const summary=JSON.stringify({status:'passed',scan_complete:true,records:1,eligible:1,matched:1,unmatched:0,
      language_catalog_sha256:hash(JSON.stringify([[entry.language,entry.language_code,1]])),
      matched_example:example,publication_manifest_sha256:seal,source_inventory_sha256:sourceHash});
    await writeFile(path.join(tmp,'summary.json'),summary);
    await writeFile(path.join(tmp,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+
      [edition,seal,1,'summary.json',hash(summary)].join('\t')+'\n');
    const out=path.join(tmp,label);
    const run=(...args)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),path.join(tmp,'editions.tsv'),out,edition,...args],{
      env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}})
      .then(()=>({code:0}),e=>e);
    if(expected){const pause=await run('--pause-after-members','1');assert.equal(pause.code,75,pause.stderr);}
    const result=expected?await run('--resume'):await run();
    const stat=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
    assert.equal(stat.fullLayoutAtBothWidths,true);
    assert.equal(stat.nativeDefinitionExampleComparison,expected?'matched':'not-observed',label);
    assert.deepEqual(stat.definitionExampleViews,expected?[1,1]:[0,0]);
    if(!expected){
      assert.equal(result.code,2);assert.equal(stat.readerReviewPending,true);
      const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
      const issue=issues.find(x=>x.problems.nativeDefinitionExample);
      assert.deepEqual([issue.completeHash,issue.sourceInventorySha256],[seal,sourceHash]);
    }else assert.equal(result.code,0,(await readFile(path.join(out,'issues.jsonl'),'utf8')).slice(0,600));
  }
});

test('an edition with title-only language results cannot pass as readable, even with a passed native count',async t=>{
  const {dictionaryBlob,aliasPayload,bodylessPresentation}=await import('./alias-fixtures.mjs');
  const {openPublicationIndex}=await import('./check-edition-publication.mjs');
  const {tmp,member,files,sourceHash}=await nativePisanySelection(t);
  const root=path.join(tmp,'generation'),list=path.join(tmp,'editions.tsv'),edition='bewwiktionary';
  const {index,source}=await openPublicationIndex(root,member,files[member]);
  const [row]=index.rows;assert.equal(row.title,'pisany');
  const healthy=await source.read(row.offset,row.length);
  // A distinct test generation. Never write through the original fixture's hard link.
  const clean=await mkdtemp(path.join(tmp,'contrast-'));await mkdir(path.join(clean,'languages'));
  const catalog='languages.tsv';await link(path.join(root,catalog),path.join(clean,catalog));
  const inventory={[catalog]:files[catalog]};
  for(const [name,bytes] of [
    [member,dictionaryBlob(1,[['Bare',bodylessPresentation()],['Fancy',bodylessPresentation('Fancy title')],['pisany',healthy]],{language:'Pol',code:'pl'})],
    ['aliases.wikblb',dictionaryBlob(8,[['1\tEarlier',aliasPayload({source:'Earlier',target:'Bare'})]])],
  ]){await writeFile(path.join(clean,name),bytes);inventory[name]={sha256:hash(bytes),size:bytes.length};}
  const manifest=JSON.parse(await readFile(path.join(root,'complete.json')));manifest.blobs=2;manifest.publication_files=inventory;
  const bytes=JSON.stringify(manifest),seal=hash(bytes);
  await writeFile(path.join(clean,'complete.json'),bytes);
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+[edition,'built',clean,seal,sourceHash].join('\t')+'\n');
  for(const count of [0,1]){
    // The native scan counts records WITHOUT a display title. The terminal
    // warns about both variants, but neither the alias nor the credit footer
    // is a second physical language body.
    const report=JSON.stringify({status:count?'failed':'passed',scan_complete:true,records:3,alias_views:1,
      review_fields:count,empty_language_records:count,publication_manifest_sha256:seal,source_inventory_sha256:sourceHash,
      language_catalog_sha256:hash(JSON.stringify([['Pol','pl',3]]))});
    await writeFile(path.join(tmp,'native-summary.json'),report);
    await writeFile(path.join(tmp,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+
      [edition,seal,3,'native-summary.json',hash(report)].join('\t')+'\n');
    const out=path.join(tmp,'out-'+count);
    const run=(...args)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,...args],
      {env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}}).then(()=>({code:0}),e=>e);
    if(!count){const mid=await run('--checkpoint-rows','1','--pause-after-rows','2');assert.equal(mid.code,75,mid.stderr);}
    const done=count?await run():await run('--resume','--checkpoint-rows','1');assert.equal(done.code,2,done.stderr);
    const stat=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
    assert.equal(stat.fullLayoutAtBothWidths,true);assert.deepEqual(stat.views,[4,4]);
    assert.deepEqual(stat.bodylessLanguageRecords,{count:2,displayTitleOnly:1,first:{member,ordinal:0,title:'Bare',offset:22,length:32}});
    assert.equal(stat.nativeEmptyLanguageComparison,count?'matched':'different');assert.equal(stat.readerReviewPending,true);
    const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
    const [sample]=issues.filter(i=>i.problems.bodylessLanguageRecords);
    assert.equal(sample.completeHash,seal);assert.equal(sample.memberSha256,inventory[member].sha256);
    assert.equal(sample.title,'Bare');
    assert.equal(issues.filter(i=>i.problems.nativeEmptyLanguageMismatch).length,count?0:1);
  }
});

test('three rendered language records of the same original headword cannot qualify three distinct main titles',async t=>{
  const {buildIndex,RawSource}=await import('./blob.js'),{readdir}=await import('node:fs/promises');
  const dir=await mkdtemp(path.join(repo,'.tmp','title-union-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const root=path.join(dir,'generation'),original=path.join(repo,'android/app/src/test/resources/el-p855');
  const catalog=[],files={},date='20261001',edition='elwiktionary';
  await mkdir(path.join(root,'languages'),{recursive:true});
  for(const file of (await readdir(original)).filter(n=>n.endsWith('.wikblb'))){
    const bytes=await readFile(path.join(original,file)),{rows,metadata}=await buildIndex(new RawSource(new Blob([bytes])));
    assert.deepEqual(rows.map(r=>r.title),['Wiktionary']);assert.equal(hash(bytes),greek855Pins[metadata.language_code]);
    catalog.push([metadata.language,metadata.language_code,1]);
    const member='languages/'+file;await link(path.join(original,file),path.join(root,member));
    files[member]={size:bytes.length,sha256:hash(bytes)};
  }
  assert.equal(catalog.length,3);catalog.sort(([a],[b])=>Buffer.compare(Buffer.from(a),Buffer.from(b)));
  const headings=['heading',...catalog.map(([n])=>n),''].join('\n');await writeFile(path.join(root,'languages.tsv'),headings);
  files['languages.tsv']={size:Buffer.byteLength(headings),sha256:hash(headings)};
  // Original bytes and three real headwords; generation, source envelope and
  // the two alternative compact native summaries are controlled test inputs.
  const inputs=[[edition,date,'scope.xml',1,createHash('sha1').update('x').digest('hex')]],src=hash(JSON.stringify(inputs));
  const raw=JSON.stringify({edition,date,status:'built',blobs:3,publication_files:files,build_inputs:{files:inputs}}),seal=hash(raw);
  await writeFile(path.join(root,'complete.json'),raw);
  const list=path.join(dir,'editions.tsv');await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+[edition,'built',root,seal,src].join('\t')+'\n');
  for(const count of [3,1]){
    const report=JSON.stringify({records:3,scan_complete:true,status:'passed',publication_manifest_sha256:seal,
      source_inventory_sha256:src,language_catalog_sha256:hash(JSON.stringify(catalog)),
      main_title_counts:{expected_distinct:count,observed_distinct:count},main_title_count_mismatch:false});
    await writeFile(path.join(dir,'summary'),report);
    await writeFile(path.join(dir,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+[edition,seal,3,'summary',hash(report)].join('\t')+'\n');
    const out=path.join(dir,'out-'+count);
    const run=(...flags)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,...flags],
      {env:{...process.env,TMPDIR:dir,XDG_CONFIG_HOME:path.join(dir,'c'),XDG_DATA_HOME:path.join(dir,'d'),XDG_CACHE_HOME:path.join(dir,'k')}})
      .then(()=>({code:0}),e=>e);
    if(count===3){const mid=await run('--pause-after-members','1');assert.equal(mid.code,75,mid.stderr);}
    const done=count===3?await run('--resume'):await run();
    const stat=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
    assert.equal(stat.nativeMainTitleComparison,count===1?'matched':'different');assert.deepEqual(stat.webMainTitleBounds,{minimum:1,maximum:1});
    assert.deepEqual(stat.views,[3,3]);assert.equal(stat.fullLayoutAtBothWidths,true);
    const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').filter(Boolean).map(JSON.parse);
    assert.deepEqual(issues.filter(i=>i.problems.nativeMainTitles).map(i=>[i.completeHash,i.sourceInventorySha256]),count===1?[]:[[seal,src]]);
    if(count===3)assert.equal(done.code,2,done.stderr);
    // Native-title agreement does not excuse unrelated rendering findings.
    else assert.equal(done.code,issues.length?2:0,done.stderr);
  }
});

test('an overlapping main-title union beyond the checkpoint budget is counted exactly on resume',async t=>{
  const {dictionaryBlob,presentation}=await import('./alias-fixtures.mjs');
  const dir=await mkdtemp(path.join(repo,'.tmp','title-spill-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const root=path.join(dir,'gen'),out=path.join(dir,'out'),list=path.join(dir,'editions.tsv');
  await mkdir(path.join(root,'languages'),{recursive:true});
  // Large keys, tiny payloads; two headings are identical and the two
  // other sets intersect them. Five is plausible from sizes alone, but wrong.
  const titles=['a','b','c','d'].map(s=>s+'界'.repeat(5600)),files={},groups=[[0,1],[1,2],[1,3],[1,3]];
  for(const [i,indexes] of groups.entries()){
    const language='Group '+i,name='languages/'+hash(language)+'.wikblb';
    const bytes=dictionaryBlob(1,indexes.map(k=>[titles[k],presentation('A definition.')]),{language,code:'en'});
    await writeFile(path.join(root,name),bytes);files[name]={size:bytes.length,sha256:hash(bytes)};
  }
  const headings='heading\n'+groups.map((_,i)=>'Group '+i).join('\n')+'\n';
  await writeFile(path.join(root,'languages.tsv'),headings);files['languages.tsv']={size:headings.length,sha256:hash(headings)};
  const raw=JSON.stringify({edition,date:'20261001',status:'built',blobs:4,publication_files:files}),seal=hash(raw);
  await writeFile(path.join(root,'complete.json'),raw);
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[edition,'built',root,seal].join('\t')+'\n');
  const report=JSON.stringify({status:'passed',scan_complete:true,records:8,publication_manifest_sha256:seal,
    main_title_counts:{expected_distinct:5,observed_distinct:5},main_title_count_mismatch:false});
  await writeFile(path.join(dir,'summary'),report);
  await writeFile(path.join(dir,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+[edition,seal,8,'summary',hash(report)].join('\t')+'\n');
  const run=(...flags)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,...flags],
    {env:{...process.env,TMPDIR:dir,XDG_CONFIG_HOME:path.join(dir,'c'),XDG_CACHE_HOME:path.join(dir,'k'),XDG_DATA_HOME:path.join(dir,'d')}})
    .then(()=>({code:0}),e=>e);
  const paused=await run('--pause-after-members','3');assert.equal(paused.code,75,paused.stderr);
  const done=await run('--resume');assert.equal(done.code,2,done.stderr);
  const stat=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
  assert.deepEqual(stat.views,[8,8]);assert.deepEqual(stat.mainTitleOverflow,{ordinary:4,distinctKeySets:3});
  assert.deepEqual(stat.webMainTitleBounds,{minimum:4,maximum:4});assert.equal(stat.nativeMainTitleComparison,'different');
  assert.equal(Object.hasOwn(stat,'mainTitleUnion'),false);assert.equal(stat.readerReviewPending,true);
});

test('source table review binds a plain inflection to its physical cell, not a repeated neighboring form', async t=>{
  const {tmp,seal,sourceHash,member,files,run}=await nativePisanySelection(t);
  const edition='bewwiktionary',base={ordinal:0,title:'pisany',offset:25,length:5591,width:390};
  const expected={heading:'Pol',code:'pl',section:'pisany_[pl]',tableCell:[1,8,6],text:'pisanych',header:false,rowspan:1,colspan:2};
  for(const [id,change,message] of [
    ['owned',{},null],['neighbor',{text:'pisanym'},'Source table cell text differs'],
    ['span-slot',{tableCell:[1,8,7]},'Missing drawn source table cell'],['shape',{colspan:1},'Source table cell colspan differs'],
  ]){
    const sourceTableCell={...expected,...change},selection={...base,sourceTableCell};
    await writeFile(path.join(tmp,'review.json'),JSON.stringify([{edition,completeHash:seal,sourceInventorySha256:sourceHash,members:{[member]:[selection]}}]));
    const result=await run(id);
    if(message){
      assert.notEqual(result.code,0);assert.ok(result.stderr?.includes(message),result.stderr);
    }else{
      // Real retained member, controlled source inventory. No complete native scan provided.
      assert.equal(result.code,2,result.stderr);
      const proof=JSON.parse(await readFile(path.join(tmp,id,'scroll-review.jsonl'),'utf8'));
      assert.deepEqual(proof,{edition,completeHash:seal,sourceInventorySha256:sourceHash,member,memberSha256:files[member].sha256,
        ...selection,seen:{owner:'Pol',text:'pisanych',header:false,rowspan:1,colspan:2}});
    }
  }
});

test('edition CLI resumes a real Japanese table member and reports wrong native link languages despite matching grids',async t=>{
  // One retained Serbian member in a private selection, not a built edition.
  const dir=await mkdtemp(path.join(repo,'.tmp','table-lang-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const root=path.join(dir,'generation');await mkdir(path.join(root,'languages'),{recursive:true});
  const heading='Јапански', ed='srwiktionary', member='languages/'+hash(heading)+'.wikblb.xz';
  const pin={size:9988,sha256:'87f98c982729ab8d8b58e563ec2dd1895984119bacb740eca721e4084865a617'};
  await link(path.join(repo,'android/app/src/androidTest/assets/sr-empty/original-ja.wikblb.xz'),path.join(root,member));
  const catalog='heading\n'+heading+'\n';await writeFile(path.join(root,'languages.tsv'),catalog);
  const manifest=JSON.stringify({edition:ed,date:'20000101',status:'built',blobs:1,
    publication_files:{[member]:pin,'languages.tsv':{size:Buffer.byteLength(catalog),sha256:hash(catalog)}}}),seal=hash(manifest);
  await writeFile(path.join(root,'complete.json'),manifest);
  const list=path.join(dir,'editions.tsv'),out=path.join(dir,'result');
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[ed,'built',root,seal].join('\t')+'\n');
  const expected={count:337,sha256:'934ee866825709d9eb2224f8085bc11d329d740b542bc9622bf593364c8240f1'};
  // Only the language digest is deliberately wrong; text, targets, grid and count match.
  const direct_tables={count:7,sha256:'c6a66f0764cb3fe0503473f48d729e32b25e095b1845bdeb404bf86864a96a0d',
    link_languages:{...expected,sha256:hash('different tags')}};
  const receipt=JSON.stringify({status:'passed',scan_complete:true,records:1,publication_manifest_sha256:seal,direct_tables});
  await writeFile(path.join(dir,'scan.json'),receipt);
  await writeFile(path.join(dir,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+
    [ed,seal,1,'scan.json',hash(receipt)].join('\t')+'\n');
  const run=(...flags)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,ed,...flags],
    {env:{...process.env,TMPDIR:dir,XDG_CONFIG_HOME:path.join(dir,'c'),XDG_DATA_HOME:path.join(dir,'d'),XDG_CACHE_HOME:path.join(dir,'k')}})
    .then(()=>({code:0}),e=>e);
  const paused=await run('--pause-after-members','1');assert.equal(paused.code,75,paused.stderr);
  const done=await run('--resume');assert.equal(done.code,2,done.stderr);
  const stats=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
  assert.deepEqual(stats.views,[1,1]);assert.equal(stats.nativeDirectTableComparison,'matched');
  assert.deepEqual(stats.webTableLinkLanguages,expected);
  assert.equal(stats.nativeTableLinkLanguageComparison,'different');assert.equal(stats.readerReviewPending,true);
  const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
  assert.ok(issues.some(i=>i.completeHash===seal && i.problems.nativeTableLinkLanguages==='different'));
});

test('edition review checks every drawn same-member fragment of selected records without counting absent titles as failures',async t=>{
  const {openPublicationIndex}=await import('./check-edition-publication.mjs');
  const dir=await mkdtemp(path.join(repo,'.tmp','mf-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const root=path.join(dir,'selection');await mkdir(root);
  const pin={size:305804,sha256:'90a581c7a87a985818d62c0a10300aa8f7153ab5c14a755a4e5d513ef72f3fde'};
  await link(path.join(repo,'android/app/src/androidTest/assets',member),path.join(root,member));
  const {index}=await openPublicationIndex(root,member,pin);
  const manifest=JSON.stringify({edition,date:'20000101',status:'built',blobs:1,publication_files:{[member]:pin}}),seal=hash(manifest);
  await writeFile(path.join(root,'complete.json'),manifest);
  const list=path.join(dir,'editions.tsv'),review=path.join(dir,'review.json'),out=path.join(dir,'report');
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n'+[edition,'built',root,seal].join('\t')+'\n');
  const cases=['month','April','GNU FDL'].map(title=>{
    const ordinal=index.rows.findIndex(r=>r.title===title),{offset,length}=index.rows[ordinal];
    return {ordinal,title,offset,length,width:600,memberFragments:true};
  });
  await writeFile(review,JSON.stringify([{edition,completeHash:seal,members:{[member]:cases}}]));
  const run=(...flags)=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),list,out,edition,'--scroll-review',review,'--checkpoint-rows','1',...flags],
    {env:{...process.env,TMPDIR:dir,XDG_CONFIG_HOME:path.join(dir,'c'),XDG_DATA_HOME:path.join(dir,'d'),XDG_CACHE_HOME:path.join(dir,'k')}})
    .then(()=>({code:0}),e=>e);
  const pause=await run('--pause-after-rows','1');assert.equal(pause.code,75,pause.stderr);
  const lines=(await readFile(path.join(out,'scroll-review.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
  assert.deepEqual(lines.map(({title,memberSha256,completeHash})=>[title,memberSha256,completeHash]),cases.map(c=>[c.title,pin.sha256,seal]));
  const [month,april,none]=lines.map(x=>x.seen);
  assert.deepEqual([month.activated,month.destinations,month.reached,month.unreached],[7,7,7,0]);
  assert.ok(month.outsideMember>0);
  assert.equal(april.unreached,6);assert.equal(april.reached,6);
  assert.ok(april.examples.some(e=>e.title==='June' && e.fragment==='English: Q120' && e.reason==='missing'));
  assert.equal(none.destinations,0);
  const receipt=await readFile(path.join(out,'scroll-review.jsonl'));
  assert.equal(JSON.parse(await readFile(path.join(out,'checkpoint.json'))).state.scrollDigest,hash(receipt));
  const done=await run('--resume');assert.equal(done.code,2,done.stderr);
  assert.deepEqual(await readFile(path.join(out,'scroll-review.jsonl')),receipt);
  const stat=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
  assert.equal(stat.indexed,30);assert.equal(stat.completedMembers,1);assert.equal(stat.readerReviewPending,true);
  const survey={rows:3,rowsWithoutTargets:1,destinations:19,reached:13,unreached:6};
  assert.deepEqual(stat.memberFragmentSurvey,survey);
  assert.deepEqual(JSON.parse(await readFile(path.join(out,'run.json'))).memberFragmentSurveys[edition],survey);
  const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
  assert.ok(issues.some(i=>i.completeHash===seal && i.problems.memberFragmentSurvey?.unreached===6));
});

test('sibling lookup credits only a keyboard-selected Greek member from the sealed selection',async t=>{
  const tmp=await mkdtemp(path.join(repo,'.tmp','sibling-'));
  t.after(()=>rm(tmp,{recursive:true,force:true}));
  const root=path.join(tmp,'selection'),edition='elwiktionary',files={},names={};
  await mkdir(path.join(root,'languages'),{recursive:true});
  for(const [code,heading,size] of [['de','Γερμανικά',2616],['en','Αγγλικά',3041],['nl','Ολλανδικά',3371]]){
    const filename=hash(heading)+'.wikblb',name='languages/'+filename;
    names[code]=name;files[name]={size,sha256:greek855Pins[code]};
    await link(path.join(repo,'android/app/src/test/resources/el-p855',filename),path.join(root,name));
  }
  // Private test envelope; the historical per-language bytes are unchanged.
  const input='<test-selection revision="5601861"/>',date='20261001';
  const rowsIn=[[edition,date,'selection.xml',Buffer.byteLength(input),createHash('sha1').update(input).digest('hex')]];
  const sourceHash=hash(JSON.stringify(rowsIn));
  const manifest=JSON.stringify({edition,date,status:'built',blobs:3,publication_files:files,build_inputs:{files:rowsIn}}),seal=hash(manifest);
  const inventory=path.join(tmp,'editions.tsv');
  await writeFile(path.join(root,'complete.json'),manifest);
  await writeFile(inventory,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+[edition,'built',root,seal,sourceHash].join('\t')+'\n');
  await writeFile(path.join(tmp,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\n');
  const dest={member:names.en,ordinal:0,offset:40,length:3001,focusedId:'Αγγλικά_(en)'};
  const witness={heading:'Γερμανικά',code:'de',section:'Ετυμολογία_2',name:'Wiktionary',
    target:'Wiktionary',fragment:'Αγγλικά (en)',destination:dest};
  const widths=[390,1000];
  const run=async(id,destination,extra=[])=>{
    const plan=path.join(tmp,id+'.json'),out=path.join(tmp,id);
    const members={[names.de]:widths.map(width=>({ordinal:0,title:'Wiktionary',offset:44,length:2572,
      width,siblingLookup:{...witness,destination}}))};
    await writeFile(plan,JSON.stringify([{edition,completeHash:seal,members}]));
    return promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),inventory,out,edition,
      '--scroll-review',plan,...(extra.length?extra:['--pause-after-members','1'])],{env:{...process.env,TMPDIR:tmp,
        XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}})
      .then(()=>({code:0}),e=>({code:e.code,stderr:e.stderr}));
  };
  for(const [id,override,message] of [
    ['wrong-sibling',{member:names.nl},/Reader selected a different sibling/],
    ['wrong-bytes',{offset:41},/Sibling lookup destination row differs/],
    ['wrong-owner',{focusedId:'Κύριο_όνομα'},/Member lookup focused owner differs/],
  ]){
    const result=await run(id,{...dest,...override});assert.equal(result.code,1,result.stderr);
    assert.match(result.stderr,message);
    assert.equal(await readFile(path.join(tmp,id,'scroll-review.jsonl'),'utf8'),'');
    assert.equal(JSON.parse(await readFile(path.join(tmp,id,'checkpoint.json'))).state.scrollDigest,null);
  }
  const result=await run('correct',dest);assert.equal(result.code,75,result.stderr);
  const journal=await readFile(path.join(tmp,'correct','scroll-review.jsonl'),'utf8');
  const checkpoint=path.join(tmp,'correct','checkpoint.json'),before=await readFile(checkpoint);
  assert.equal(JSON.parse(before).state.scrollDigest,hash(journal));
  const rows=journal.trimEnd().split('\n').map(s=>JSON.parse(s));
  assert.deepEqual(rows.map(r=>r.width),widths);
  for(const row of rows){
    assert.equal(row.completeHash,seal);assert.equal(row.member,names.de);assert.equal(row.memberSha256,greek855Pins.de);
    assert.deepEqual(row.seen,{lookup:{owner:'Γερμανικά',name:'Wiktionary',target:'Wiktionary',fragment:'Αγγλικά (en)'},
      destination:{...dest,title:'Wiktionary',memberSha256:greek855Pins.en,heading:'Αγγλικά',code:'en',visible:true},matchedMembers:3});
  }
  // Even a third candidate is part of route selection. Replace only the test
  // directory entry, never modify the retained fixture through its hard link.
  const third=path.join(root,names.nl);await rm(third);await writeFile(third,Buffer.alloc(files[names.nl].size));
  const resumed=await run('correct',dest,['--resume']);assert.equal(resumed.code,1,resumed.stderr);
  assert.match(resumed.stderr,/digest|hash|SHA-256/i);
  assert.deepEqual(await readFile(checkpoint),before);
  assert.equal(await readFile(path.join(tmp,'correct','scroll-review.jsonl'),'utf8'),journal);
  await rm(third);await link(path.join(repo,'android/app/src/test/resources/el-p855',path.basename(names.nl)),third);
  const finished=await run('correct',dest,['--resume']);assert.equal(finished.code,2,finished.stderr);
  const stat=JSON.parse(await readFile(path.join(tmp,'correct','editions.jsonl'),'utf8'));
  assert.equal(stat.fullLayoutAtBothWidths,true);assert.equal(stat.nativeScanEvidenceMissing,true);assert.equal(stat.nativeComparison,'no-reader-row');
  assert.equal(await readFile(path.join(tmp,'correct','scroll-review.jsonl'),'utf8'),journal);
});

test('edition intake distinguishes equal-count Cherokee redirects followed in different language views',async t=>{
  const {openPublicationIndex}=await import('./check-edition-publication.mjs');
  const {collections,readEntry}=await import('./library.js');
  const tmp=await mkdtemp(path.join(repo,'.tmp','follow-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const root=path.join(tmp,'selection'),edition='chrwiktionary',sourceRoot=path.join(web,'testdata','chr-redirect');
  await mkdir(path.join(root,'languages'),{recursive:true});
  const files={},models=[];
  for(const [,stem,size,sha256] of cherokeePins){
    const name=stem+'.wikblb.xz',member=(stem==='aliases'?'':'languages/')+name;
    const pin={size,sha256};files[member]=pin;await link(path.join(sourceRoot,name),path.join(root,member));
    const {source,index}=await openPublicationIndex(root,member,pin);
    models.push({...index,source,id:member,name:edition+'-20261001-'+name});
  }
  const heads=[],distinct=new Set();let aliasViews=0;
  for(const view of collections(models)){
    let edges=Buffer.alloc(32),follows=Buffer.alloc(32),count=0,selections=0;
    const hits=[...view.hits].sort((a,b)=>Buffer.compare(Buffer.from(a.raw_key),Buffer.from(b.raw_key)));
    for(const hit of hits){
      const e=await readEntry(models,hit,(m,r)=>m.source.read(r.offset,r.length));
      distinct.add(JSON.stringify([e.kind,e.language,e.title]));
      if(!e.redirect)continue;
      ++aliasViews;++selections;
      const a=e.redirect,frame=[a.source_title,a.target_title,a.fragment].join('\0');
      edges=createHash('sha256').update(edges).update(frame).digest();
      if(e.kind==='language'&&a.followed){
        assert.equal(e.language,view.context.metadata.language);
        follows=createHash('sha256').update(follows).update(frame).digest();++count;
      }
    }
    heads.push({heading:view.context.metadata.language,follows,edges,count,selections});
  }
  heads.sort((a,b)=>Buffer.compare(Buffer.from(a.heading),Buffer.from(b.heading)));
  assert.equal(aliasViews,102);assert.equal(heads[0].heading,'Unclassified');assert.equal(heads[0].count,2);
  assert.ok(heads[1].count>heads[0].count);assert.deepEqual(heads[0].edges,heads[1].edges);
  const fingerprint=(key,swap=false)=>{
    const h=createHash('sha256');
    heads.forEach((v,i)=>h.update('language\0'+v.heading+'\0').update(heads[swap?1-i:i][key]));
    return h.digest('hex');
  };
  const proof={count:heads[0].count+heads[1].count,sha256:fingerprint('follows')};
  // Private test selection and compact receipts, not a new Writer generation
  // or native execution. Actual expected arrivals above came from readEntry.
  t.diagnostic('Observed direct arrivals: '+heads.map(v=>v.heading+'='+v.count).join(', ')+' of '+aliasViews+' alias selections');
  const date='20261001',input='<test-selection lang="chr"/>',inputs=[[edition,date,'selection.xml',Buffer.byteLength(input),
    createHash('sha1').update(input).digest('hex')]],sourceHash=hash(JSON.stringify(inputs));
  const manifest=JSON.stringify({edition,date,status:'built',blobs:3,publication_files:files,build_inputs:{files:inputs}}),seal=hash(manifest);
  const inventory=path.join(tmp,'inventory.tsv'),reader=path.join(tmp,'local-edition-reader-checks.tsv');
  await writeFile(path.join(root,'complete.json'),manifest);
  await writeFile(inventory,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+[edition,'built',root,seal,sourceHash].join('\t')+'\n');
  const run=async(out,extra=[])=>promisify(execFile)(process.execPath,[path.join(web,'check-edition-layout.mjs'),inventory,out,edition,'--require-source-pages',...extra],{
    env:{...process.env,TMPDIR:tmp,XDG_CONFIG_HOME:path.join(tmp,'c'),XDG_CACHE_HOME:path.join(tmp,'k'),XDG_DATA_HOME:path.join(tmp,'d')}})
    .then(()=>({code:0}),e=>({code:e.code,stderr:e.stderr}));
  for(const mode of ['bad-total','matched','swapped-follows','swapped-counts']){
    const swapped=mode==='swapped-follows', skew=mode==='swapped-counts';
    const comparison={...proof,sha256:fingerprint('follows',swapped)},out=path.join(tmp,'out-'+mode);
    const views=heads.map((v,i)=>({kind:'language',language:v.heading,neutral:false,
      alias_matches:v.selections+(skew ? (i===0?-1:1) : mode==='bad-total' && !i ? -1 : 0),
      direct_language_follows:heads[swapped?1-i:i].count,language_follows_sha256:heads[swapped?1-i:i].follows.toString('hex')}));
    const counts=createHash('sha256');
    for(const v of views){
      const n=Buffer.alloc(8);n.writeBigUInt64BE(BigInt(v.alias_matches));
      counts.update('language\0'+v.language+'\0').update(n);
    }
    const receipt=JSON.stringify({status:'passed',scan_complete:true,publication_manifest_sha256:seal,records:distinct.size,
      source_inventory_sha256:sourceHash,alias_views:aliasViews,alias_view_counts_sha256:counts.digest('hex'),
      redirect_edges_sha256:fingerprint('edges'),direct_language_redirects:comparison,...(mode!=='matched' && {views})});
    await writeFile(path.join(tmp,'native.json'),receipt);
    await writeFile(reader,'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+
      [edition,seal,distinct.size,'native.json',hash(receipt)].join('\t')+'\n');
    if(mode==='bad-total'){
      const bad=await run(out);assert.equal(bad.code,1,bad.stderr);assert.match(bad.stderr,/disagree with total selections/);
      for(const f of ['checkpoint.json','editions.jsonl'])await assert.rejects(readFile(path.join(out,f)),{code:'ENOENT'});
      continue;
    }
    if(mode==='matched'){
      const paused=await run(out,['--pause-after-members','2']);assert.equal(paused.code,75,paused.stderr);
      const {state}=JSON.parse(await readFile(path.join(out,'checkpoint.json'),'utf8'));
      assert.deepEqual(state.stat.languageFollows,[[heads[1].heading,heads[1].count,heads[1].follows.toString('hex')]]);
    }
    const result=await run(out,mode==='matched'?['--resume']:[]);
    // All cases lack the actual XML page/revision membership; no route match
    // is whole-edition acceptance, even if every physical row was rendered.
    assert.equal(result.code,2,result.stderr);
    const stat=JSON.parse(await readFile(path.join(out,'editions.jsonl'),'utf8'));
    assert.equal(stat.sourceInventorySha256,sourceHash);assert.equal(stat.sourcePageIdentities,'missing-namespace-comparison');
    assert.equal(stat.completeHash,seal);assert.equal(stat.fullLayoutAtBothWidths,true);
    assert.equal(stat.nativeAliasSelectionComparison,'matched');assert.equal(stat.nativeRedirectEdgeComparison,'matched');
    assert.deepEqual(stat.webDirectLanguageRedirects,proof);assert.deepEqual(stat.nativeDirectLanguageRedirects,comparison);
    assert.equal(stat.nativeDirectLanguageRedirectComparison,swapped?'different':'matched');
    assert.equal(stat.nativeAliasViewCountComparison,skew?'different':'matched');
    const issues=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(JSON.parse);
    assert.ok(issues.some(x=>x.problems.sourcePageIdentities==='missing-namespace-comparison'));
    if(skew){
      assert.equal(stat.readerReviewPending,true);
      const diff=issues.find(x=>x.completeHash===seal && x.sourceInventorySha256===sourceHash && x.problems.aliasViewCounts)?.problems.aliasViewCounts;
      assert.equal(diff?.comparison,'different');assert.equal(diff.differences.views,2);
      const byName=new Map(diff.differences.examples.map(v=>[v.heading,v]));
      for(const [i,h] of heads.entries())assert.deepEqual(byName.get(h.heading),{
        kind:'language',heading:h.heading,web:h.selections,native:views[i].alias_matches});
    }
    if(swapped){
      assert.equal(stat.readerReviewPending,true);
      const issue=issues.find(x=>x.completeHash===seal && x.sourceInventorySha256===sourceHash && x.problems.directLanguageRedirects?.comparison==='different');
      const diff=issue?.problems.directLanguageRedirects.differences;
      assert.equal(diff?.headings,2);
      for(const {heading,native,web} of diff.examples){
        const i=heads.findIndex(h=>h.heading===heading);assert.ok(i>=0);
        assert.deepEqual(native,{count:heads[1-i].count,sha256:heads[1-i].follows.toString('hex')});
        assert.deepEqual(web,{count:heads[i].count,sha256:heads[i].follows.toString('hex')});
      }
      assert.equal(stat.nativeDirectLanguageRedirectViews,undefined);
    }
  }
});
