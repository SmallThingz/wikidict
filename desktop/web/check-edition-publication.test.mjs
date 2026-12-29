import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {openAsBlob} from 'node:fs';
import {gunzipSync, gzipSync, inflateSync} from 'node:zlib';
import {execFile} from 'node:child_process';
import {mkdir, mkdtemp, readFile, readdir, rename, rm, symlink, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {promisify} from 'node:util';
import {dictionaryBlob, presentation} from './alias-fixtures.mjs';
import {RawSource, buildIndex, decode, decodeAlias} from './blob.js';
import {collections, exact, publicationGroup, readEntry, search} from './library.js';
import {extendMainTitleUnion,resolveMainTitleOverflow,recordLanguageMember, openPublicationIndex, checkLanguageMembers, verifiedPublicationBlob, verifyPublicationEvidence, verifyPublicationMetadata, verifyCreditedMembers, publicationMembers, nativeScan, countAliasSource, recordIndexSearchKeys, extendSectionDestinations, extendDirectBlockProofs, extendDefinitionRuns, extendSenseOwners, extendDirectTables, recordRedirectEdge, extendXmlMainTargets, editionCoverage, validViewportCounts} from './check-edition-publication.mjs';

const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const edition = 'testwiktionary';
const files = {'languages.tsv': {size: 8, sha256: sha('heading\n')}, 'aliases.wikblb.xz': {size: 3, sha256: sha('one')}};
const manifest = {edition, date: '20261001', status: 'built', blobs: 1, publication_files: files};

test('selection binds the exact generation, edition, status and declared member count', () => {
  function members(value, expectedStatus = 'built', selected = sha(JSON.stringify(value))) {
    return publicationMembers(Buffer.from(JSON.stringify(value)), edition, expectedStatus, selected);
  }
  assert.deepEqual(members(manifest), [['aliases.wikblb.xz', files['aliases.wikblb.xz']]]);
  assert.throws(() => members({...manifest, date: '20261101'}, 'built', sha(JSON.stringify(manifest))), /manifest changed/);
  assert.throws(() => members({...manifest, edition:'otherwiktionary'}), /edition differs/);
  assert.throws(() => members({...manifest, status:'empty'}), /status differs/);
  assert.throws(() => members({...manifest, publication_files:{'languages.tsv': files['languages.tsv']}}), /blob count differs/);
  assert.throws(() => members({...manifest, blobs:0, publication_files:{}}), /contradicts status/);
  assert.deepEqual(members({...manifest, status:'empty', blobs:0, publication_files:{}}, 'empty'), []);
});

test('Web intake rejects mixed or incomplete Wikibase capture pins before reading members', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'reader-wikibase-'));
  t.after(() => rm(root,{recursive:true,force:true}));
  const full='wikibase-entities', terms='wikibase-entity-terms';
  const rows = [[edition,'20261001','dump.xml.bz2',10,'a'.repeat(40)]];
  const pair = (a,b) => ({[full]:sha(a),[terms]:sha(b)});
  const pins = {auxiliary_snapshot_sha256:pair('entities','terms'), auxiliary_capture_sha256:pair('first','second'),
    auxiliary_capture_artifact_sha256:pair('inventory','inventory')};
  async function verify(tables, withSource=false, published={}) {
    const bytes=JSON.stringify({edition,date:'20261001',status:'empty',blobs:0,publication_files:{},
      ...published,build_inputs:{files:rows,...tables}});
    await writeFile(path.join(root,'complete.json'),bytes);
    return verifyPublicationMetadata(root,edition,'empty',sha(bytes),withSource ? sha(JSON.stringify(rows)) : undefined);
  }
  assert.deepEqual(await verify(pins,true,{auxiliary_snapshot_sha256:pins.auxiliary_snapshot_sha256}),[]);
  await assert.rejects(verify(pins,true,{auxiliary_snapshot_sha256:pair('entities','other terms')}),/Published Wikibase output differs/);
  assert.deepEqual(await verify(Object.fromEntries(Object.entries(pins).map(([k,v])=>[k,{[terms]:v[terms]}]))),[]);
  assert.deepEqual(await verify({auxiliary_snapshot_sha256:pins.auxiliary_snapshot_sha256}),[]);
  for (const changes of [{auxiliary_capture_artifact_sha256:pair('old','new')},
    {auxiliary_capture_sha256:{[terms]:sha('second')}}, {auxiliary_snapshot_sha256:{[full]:sha('entities')}},
    {auxiliary_capture_artifact_sha256:{[full]:null,[terms]:null}}]) {
    for (const withSource of [false,true]) await assert.rejects(verify({...pins,...changes},withSource),/Wikibase/);
  }
});

test('Web intake binds each captured role to its inventory and its published output',async t=>{
  const data=new URL('../../compiler/tools/testdata/',import.meta.url);
  const load=async f=>JSON.parse(await readFile(new URL(f,data)));
  const own=await load('ab-site-statistics/normal-site-info/site-info.manifest.json');
  const peer=await load('dv-site-statistics/site/site-info.manifest.json');
  const role='site-info',outputs={ [role]:own.output_sha256, 'namespace-registry':own.namespace_registry_sha256 };
  assert.notEqual(own.output_sha256,peer.output_sha256);
  const c='auxiliary_capture_sha256',i='auxiliary_capture_artifact_sha256',k='auxiliary_snapshot_sha256';
  const recipe={ [c]:{[role]:sha('manifest')},[i]:{[role]:sha('inventory')},[k]:outputs };
  const root=await mkdtemp(path.join(tmpdir(),'publication-aux-'));t.after(()=>rm(root,{recursive:true,force:true}));
  async function inspect(inputs,published){
    const bytes=JSON.stringify({edition:own.wiki,date:own.date,status:'empty',blobs:0,publication_files:{},
      [k]:published,build_inputs:inputs});
    await writeFile(path.join(root,'complete.json'),bytes);
    return verifyPublicationMetadata(root,own.wiki,'empty',sha(bytes));
  }
  assert.deepEqual(await inspect(recipe,outputs),[]);
  assert.deepEqual(await inspect({[k]:outputs},outputs),[]); // legacy, output hashes only
  for(const [inputs,published] of [
    [recipe,{...outputs,[role]:peer.output_sha256}],[{[k]:outputs},{...outputs,[role]:peer.output_sha256}],
    [{...recipe,[k]:{}},{}],[{...recipe,[c]:{}},outputs],[{...recipe,[i]:{}},outputs],
    [{...recipe,[i]:{[role]:true}},outputs],[{[k]:outputs,[c]:recipe[c]},outputs],
  ])await assert.rejects(inspect(inputs,published),/auxiliary/i);
});

test('Web intake compares the exact Writer build clock including adjacent i64 seconds',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'edition-clock-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const name='.build-now-unix.json', capture=new URL('../../compiler/tools/testdata/ms-february/capture.json',import.meta.url);
  const {input:{now_unix:epoch}}=JSON.parse(await readFile(capture));
  assert.equal(epoch,1791731560);
  async function verify(token,published){
    const raw=token+'\n';
    await writeFile(path.join(root,name),raw);
    const manifest={edition:'mswiktionary',date:'20261001',status:'empty',blobs:0,
      publication_files:{[name]:{size:Buffer.byteLength(raw),sha256:sha(raw)}}};
    // Supply the original JSON number lexeme, not a rounded JS Number.
    const bytes=JSON.stringify(manifest).slice(0,-1)+(published===undefined?'':',"now_unix":'+published)+'}';
    await writeFile(path.join(root,'complete.json'),bytes);
    return verifyPublicationMetadata(root,manifest.edition,'empty',sha(bytes));
  }
  for(const [a,b] of [[epoch,epoch+86400],[epoch,undefined],['null',epoch],['true','1'],['1','true'],
    ['1.0','1'],['1','1e0'],['1','"1"'],['0','0'],['9007199254740992','9007199254740993'],
    ['9223372036854775808','9223372036854775808']])
    await assert.rejects(verify(a,b),/build time/);
  for(const value of [epoch,'9223372036854775807']) assert.deepEqual(await verify(value,value),[name]);
  assert.deepEqual(await verify('null',undefined),[name]);
});

test('Web intake binds sealed routing inputs even when all selected file hashes match', async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'routing-inputs-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const fixtures=new URL('../../compiler/src/encoder/testdata/',import.meta.url);
  async function pins(caseName) {
    const read=name=>readFile(new URL(caseName+'/'+name+'.tsv',fixtures)).then(sha);
    return {interwiki_map_sha256:await read('interwiki-map'),auxiliary_snapshot_sha256:{'namespace-registry':await read('namespace-registry')}};
  }
  const [sr,el]=await Promise.all(['sr-ji-mul210','el-lekani-hash-border'].map(pins));
  const imap='.interwiki-map.sha256',amap='.auxiliary-snapshots.sha256.json';
  async function verify(routing,outer,inner,changeFile) {
    const inventory={};
    for(const [name,bytes] of [[imap,routing.interwiki_map_sha256+'\n'],[amap,JSON.stringify(routing.auxiliary_snapshot_sha256,null,2)]]) {
      inventory[name]={size:Buffer.byteLength(bytes),sha256:sha(bytes)};
      await writeFile(path.join(root,name),name===changeFile ? bytes.replace(/[a-f0-9]/,'!') : bytes);
    }
    const raw=JSON.stringify({edition:'srwiktionary',date:'20261001',status:'empty',blobs:0,publication_files:inventory,
      build_inputs:inner,...outer});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,'srwiktionary','empty',sha(raw));
  }
  assert.deepEqual((await verify(sr,sr,sr)).sort(),[amap,imap]);
  for(const field of Object.keys(sr)){
    const other={...sr,[field]:el[field]};
    for(const args of [[other,sr,sr],[sr,other,sr],[sr,sr,other]]) await assert.rejects(verify(...args),/routing input/);
  }
  for(const name of [imap,amap]) await assert.rejects(verify(sr,sr,sr,name),/metadata differs/);
});

test('source-bound Web intake cannot ignore a present unlisted Writer identity file',async t=>{
  const {edition,date,inputs,pin}=await manxSelection(new URL('../../compiler/tools/testdata/',import.meta.url));
  const root=await mkdtemp(path.join(tmpdir(),'unlisted-writer-'));t.after(()=>rm(root,{recursive:true,force:true}));
  const raw=JSON.stringify({edition,date,status:'empty',blobs:0,build_inputs:{files:inputs},publication_files:{}});
  await writeFile(path.join(root,'complete.json'),raw);
  const check=()=>verifyPublicationMetadata(root,edition,'empty',sha(raw),pin);
  await mkdir(path.join(root,'.dict-cache'));
  await writeFile(path.join(root,'.dict-cache','.build-inputs.json'),'not an edition record');
  assert.deepEqual(await check(),[]);
  for(const name of ['.build-inputs.json','.build-now-unix.json','.auxiliary-snapshots.sha256.json',
                     '.interwiki-map.sha256','.native-tool-roles.json.gz']){
    const file=path.join(root,name);await writeFile(file,'not declared');
    await assert.rejects(check(),/Unlisted Writer identity file/);await rm(file);
  }
});

test('source-bound Web intake authenticates the compact role member and its decoded summary',async t=>{
  const {edition,date,inputs,pin}=await manxSelection(new URL('../../compiler/tools/testdata/',import.meta.url));
  const root=await mkdtemp(path.join(tmpdir(),'compact-role-'));t.after(()=>rm(root,{recursive:true,force:true}));
  const envelope='.build-inputs.json',detail='.native-tool-roles.json.gz';
  const descriptor=data=>({size:Buffer.byteLength(data),sha256:sha(data)});
  const source=descriptor(await readFile(new URL('../../compiler/tools/testdata/hsb-figure242/modules/5847.lua',import.meta.url)));
  const summary={compiler:{source,mtime_ns:JSON.rawJSON('9007199254740992')}};
  const role={...summary.compiler,source_paths:['5847.lua'],source_payload_files:{'5847.lua':source}};
  const decoded=JSON.stringify({compiler:role}),encoded=gzipSync(decoded);
  const ref={version:1,member:detail,...descriptor(encoded),decoded_size:Buffer.byteLength(decoded),decoded_sha256:sha(decoded)};
  async function check({reference=ref,compact=summary,member=true,saved=true,content=encoded}={}){
    const files={},recipe={files:inputs,native_tool_roles:compact};
    if(reference!==null)recipe.native_tool_roles_details=reference;
    for(const [name,data] of [[envelope,saved?JSON.stringify(recipe):null],[detail,member?content:null]]){
      const p=path.join(root,name);
      if(data===null){await rm(p,{force:true});continue;}
      files[name]=descriptor(data);await writeFile(p,data);
    }
    const raw=JSON.stringify({edition,date,status:'empty',blobs:0,publication_files:files,build_inputs:recipe});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,edition,'empty',sha(raw),pin);
  }
  for(const opts of [{compact:{compiler:{...summary.compiler,mtime_ns:JSON.rawJSON('9007199254740993')}}},
      {reference:null},{member:false},{saved:false},{content:gzipSync('{}')},
      {reference:{...ref,decoded_sha256:'0'.repeat(64)}},{reference:{...ref,decoded_size:ref.decoded_size+1}},
      {reference:{...ref,version:JSON.rawJSON('1.0')}}])
    await assert.rejects(check(opts),/native role detail/i);
  assert.deepEqual(await check(),[envelope,detail]);
  assert.deepEqual(await check({reference:null,member:false,compact:{compiler:role}}),[envelope]);
});

test('source-bound Reader intake compares the whole saved execution recipe, including precise native stamps',async t=>{
  const {edition,date,inputs,pin}=await manxSelection(new URL('../../compiler/tools/testdata/',import.meta.url));
  const root=await mkdtemp(path.join(tmpdir(),'source-recipe-'));t.after(()=>rm(root,{recursive:true,force:true}));
  const name='.build-inputs.json';
  const role={ordered:['a','b'],mtime_ns:JSON.rawJSON('9007199254740992')};
  const recipe={expansion_timeout_ms:1000,shard_pages:64,python_tooling:role};
  async function verify(saved){
    const body=JSON.stringify({files:inputs.toReversed(),...saved});
    await writeFile(path.join(root,name),body);
    const raw=JSON.stringify({edition,date,status:'empty',blobs:0,build_inputs:{files:inputs,...recipe},
      publication_files:{[name]:{size:Buffer.byteLength(body),sha256:sha(body)}}});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,edition,'empty',sha(raw),pin);
  }
  assert.deepEqual(await verify({...recipe,python_tooling:{mtime_ns:role.mtime_ns,ordered:role.ordered}}),[name]);
  for(const altered of [{...recipe,expansion_timeout_ms:2000},{...recipe,shard_pages:true},{...recipe,shard_pages:JSON.rawJSON('64.0')},
      {expansion_timeout_ms:1000,python_tooling:role},{...recipe,retained_runtime_source:null},
      {...recipe,python_tooling:{...role,ordered:['b','a']}},
      {...recipe,python_tooling:{...role,mtime_ns:JSON.rawJSON('9007199254740993')}}])
    await assert.rejects(verify(altered),/execution recipe/);
});

test('a source-bound Manx Web generation rejects a saved compiler envelope with different routing tables',async t=>{
  const data=new URL('../../compiler/tools/testdata/',import.meta.url);
  const {edition,date,inputs,pin}=await manxSelection(data);
  const digest=async(name)=>sha(await readFile(new URL(name,data)));
  const ns=await digest('gv-current-figure/namespace-registry.tsv'),lang=await digest('gv-bitw/language-registry.tsv');
  const map=await digest('gv-regional-plurals/interwiki-map.tsv');
  const routing={interwiki_map_sha256:map,auxiliary_snapshot_sha256:{'namespace-registry':ns,'language-registry':lang}};
  const root=await mkdtemp(path.join(tmpdir(),'edition-routing-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const name='.build-inputs.json';
  async function verify(published,stored){
    const body=JSON.stringify({files:inputs,...stored});
    await writeFile(path.join(root,name),body);
    const raw=JSON.stringify({edition,date,status:'empty',blobs:0,build_inputs:{files:inputs,...published},
      publication_files:{[name]:{size:Buffer.byteLength(body),sha256:sha(body)}}});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,edition,'empty',sha(raw),pin);
  }
  assert.deepEqual(await verify(routing,{...routing,auxiliary_snapshot_sha256:{'language-registry':lang,'namespace-registry':ns}}),[name]);
  assert.deepEqual(await verify({interwiki_map_sha256:null},{interwiki_map_sha256:null}),[name]);
  for(const altered of [
    {...routing,auxiliary_snapshot_sha256:{'language-registry':lang,'namespace-registry':await digest('ig-current-figure-defaults/namespace-registry.tsv')}},
    {...routing,interwiki_map_sha256:await digest('../../src/encoder/testdata/el-lekani-hash-border/interwiki-map.tsv')},
    {...routing,auxiliary_snapshot_sha256:{'namespace-registry':ns}},{}
  ])await assert.rejects(verify(routing,altered),/routing input/);
  for(const invalid of [{interwiki_map_sha256:0},{auxiliary_snapshot_sha256:[]},
                        {auxiliary_snapshot_sha256:{'namespace-registry':'not a digest'}}])
    await assert.rejects(verify(invalid,invalid),/routing input/);
  await assert.rejects(verify({},{interwiki_map_sha256:null}),/routing input/);
});

test('Web binds the saved compiler source rows independently of the complete manifest rows',async t=>{
  const {edition,date,inputs,pin}=await manxSelection(new URL('../../compiler/tools/testdata/',import.meta.url));
  const root=await mkdtemp(path.join(tmpdir(),'source-envelope-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const name='.build-inputs.json';
  const identity={source:sha('source'),zig_sha256:sha('compiler')};
  async function verify(saved,changes={}){
    const record=JSON.stringify({...identity,files:saved,...changes});
    await writeFile(path.join(root,name),record);
    const raw=JSON.stringify({edition,date,status:'empty',blobs:0,build_inputs:{...identity,files:inputs},
      publication_files:{[name]:{size:Buffer.byteLength(record),sha256:sha(record)}}});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,edition,'empty',sha(raw),pin);
  }
  const prop=inputs.find(r=>r[2].endsWith('-page_props.sql.gz'));
  assert.ok(prop);
  for(const saved of [inputs.filter(r=>r!==prop),inputs.map(r=>r===prop?[...r.slice(0,4),'f'.repeat(40)]:r)])
    await assert.rejects(verify(saved),/source inventory/);
  for(const field of Object.keys(identity)) await assert.rejects(verify(inputs,{[field]:sha('other')}),/compiler identity/);
  assert.deepEqual(await verify(inputs.toReversed()),[name]);
});

test('reviewed whole XML counts reject a self-consistent short or long Web publication', async t => {
  const root=await mkdtemp(path.join(tmpdir(),'xml-count-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const date='20261001',file='page-coverage.json';
  for (const [code,n,size,hash,sqlSize,sqlHash] of [
    ['ik',606,155688,'a65e804514b93b99207d8a7b170c16d53a6f5237',18012,'bc952468778b7688f5e82e3d59250433cea6a5ff'],
    ['bew',10410,985638,'620644544efed6404de42ceae1b9ddec594edc99',265933,'3cb539d225618edb6165a04e456490eb12adabff']]) {
    const wiki=code+'wiktionary',prefix=wiki+'-'+date+'-';
    const xml=[wiki,date,prefix+'pages-meta-current.xml.bz2',size,hash];
    const sql=[wiki,date,prefix+'page.sql.gz',sqlSize,sqlHash];
    async function verify(files, count) {
      const manifest={edition:wiki,date,status:'empty',blobs:0,publication_files:{},build_inputs:{files}};
      if (count!==undefined) {
        const bytes=JSON.stringify({version:1,start_page:0,index_byte_offset:0,requested_limit:null,
          pages_seen:count,expected_input_pages:count,page_index_rows:count,
          page_index_identity:{device_major:0,device_minor:0,inode:1,size:100,mtime_ns:0}});
        manifest.input_pages=count;
        manifest.publication_files[file]={size:Buffer.byteLength(bytes),sha256:sha(bytes)};
        await writeFile(path.join(root,file),bytes);
      } else await rm(path.join(root,file),{force:true});
      const bytes=JSON.stringify(manifest);
      await writeFile(path.join(root,'complete.json'),bytes);
      const pin=sha(JSON.stringify([...files].sort((a,b)=>a[2]<b[2]?-1:1)));
      return verifyPublicationEvidence(root,wiki,'empty',sha(bytes),pin,true);
    }
    for (const rows of [[xml],[sql,xml]]) {
      assert.equal((await verify(rows)).pageCounts,undefined);
      const evidence=await verify(rows,n);
      assert.equal(evidence.pageCounts.inputPages,n);
      assert.equal(evidence.sourcePageCoverage,undefined); // There is no reviewed index.
      for (const bad of [n-1,n+1]) await assert.rejects(verify(rows,bad),/input pages differ from reviewed XML/);
    }
    for (const rows of [[[...xml.slice(0,3),size+1,hash]],[[...xml.slice(0,4),'0'.repeat(40)]],
      [xml,[wiki,date,'legacy.xml.bz2',size,hash]]])
      assert.equal((await verify(rows,n+1)).sourcePageCoverage,undefined);
  }
});

test('Web source intake rejects overlapping and reversed declared XML page ranges', async t => {
  const file = new URL('../../compiler/tools/testdata/category-tree-siteinfo-element/capture.complete.json', import.meta.url);
  const {source_xml:s} = JSON.parse(await readFile(file));
  const root = await mkdtemp(path.join(tmpdir(),'edition-ranges-'));
  t.after(() => rm(root,{recursive:true,force:true}));
  async function verify(span,rename=name=>name) {
    const other = rename(s.name.replace('p3000001p3541108',span));
    const rows = [s.name,other].sort().map(name => [s.wiki,s.date,name,s.size,s.sha1]);
    const raw = JSON.stringify({edition:s.wiki,date:s.date,status:'empty',blobs:0,publication_files:{},
      build_inputs:{files:[...rows].reverse()}});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,s.wiki,'empty',sha(raw),sha(JSON.stringify(rows)));
  }
  assert.deepEqual(await verify('p1p2999999'),[]);
  assert.deepEqual(await verify('p3541109p3541109'),[]);
  for (const span of ['p1p3000001','p3000002p3000002','p4000001p4000000'])
    await assert.rejects(verify(span),/XML page ranges/);
  for (const [from,to] of [[s.wiki,'itwiktionary'],[s.date,'20260901']])
    await assert.rejects(verify('p1p2999999',name=>name.replace(from,to)),/filename differs.*generation/);

});

test('an Igbo input pin cannot turn another project’s dated SQL into a local image table',async t=>{
  const data=new URL('../../compiler/tools/testdata/ig-selected-figure-png/',import.meta.url);
  const {jobs}=JSON.parse(gunzipSync(await readFile(new URL('dumpstatus.json.gz',data))));
  const edition='igwiktionary',date='20261001';
  const tables=['metacurrentdump','imagetable','imagelinkstable','linktargettable'];
  const rows=tables.flatMap(job=>Object.entries(jobs[job].files).map(([n,f])=>[edition,date,n,f.size,f.sha1]));
  const root=await mkdtemp(path.join(tmpdir(),'sql-project-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  async function verify(selected){
    const raw=JSON.stringify({edition,date,status:'empty',blobs:0,publication_files:{},build_inputs:{files:selected}});
    await writeFile(path.join(root,'complete.json'),raw);
    const sorted=selected.toSorted((a,b)=>a[2]<b[2]?-1:1);
    return verifyPublicationMetadata(root,edition,'empty',sha(raw),sha(JSON.stringify(sorted)));
  }
  assert.deepEqual(await verify(rows),[]);
  for(const [role,project] of [['image','commonswiki'],['linktarget','enwikibooks'],['imagelinks','zh-min-nanwiktionary']]){
    const crossed=rows.map(row=>row[2].endsWith('-'+role+'.sql.gz')?
      [edition,date,row[2].replace(edition,project),row[3],row[4]]:row);
    await assert.rejects(verify(crossed),/filename differs/);
  }
});

test('foreign Wikimedia page XML cannot supply a legacy Wiktionary source', async t => {
  const data=new URL('../../compiler/tools/testdata/category-tree-siteinfo-element/capture.complete.json',import.meta.url);
  const {source_xml:s}=JSON.parse(await readFile(data));
  const root=await mkdtemp(path.join(tmpdir(),'xml-project-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  async function verify(names) {
    const rows=names.toSorted().map(name=>[s.wiki,s.date,name,s.size,s.sha1]);
    const raw=JSON.stringify({edition:s.wiki,date:s.date,status:'empty',blobs:0,publication_files:{},build_inputs:{files:rows}});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,s.wiki,'empty',sha(raw),sha(JSON.stringify(rows)));
  }
  for(const name of [s.name,'archive-20261001-selected.xml.bz2']) assert.deepEqual(await verify([name]),[]);
  for(const other of ['commonswiki-20261101-pages-meta-current.xml.bz2','enwiki-20261001-pages-articles.xml.bz2',
    s.name.replace(s.wiki,'enwikibooks')]) {
    for(const names of [[other],[s.name,other]]) await assert.rejects(verify(names),/filename differs/);
  }
});

test('whole current XML cannot also contribute its partitions to the Web inventory', async t => {
  const data = new URL('../../compiler/tools/testdata/',import.meta.url);
  const {dumpstatus_raw:rawStatus} = JSON.parse(await readFile(new URL('rw-current-figure-source/inventory.json',data)));
  assert.equal(sha(rawStatus),'8849670c6b3adeae4637e308b203ff91b26a45ae4e14dec82629ff608de04577');
  const jobs = JSON.parse(rawStatus).jobs;
  const [[whole,xml]] = Object.entries(jobs.metacurrentdump.files);
  const [[sql,table]] = Object.entries(jobs.pagetable.files);
  const wiki='rwwiktionary', date='20261001', stem=whole.slice(0,-'.xml.bz2'.length);
  const root=await mkdtemp(path.join(tmpdir(),'xml-selection-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  async function verify(names) {
    const rows=names.map(name=>[wiki,date,name,xml.size,xml.sha1]);
    rows.push([wiki,date,sql,table.size,table.sha1]);
    const manifest=JSON.stringify({edition:wiki,date,status:'empty',blobs:0,publication_files:{},build_inputs:{files:rows}});
    await writeFile(path.join(root,'complete.json'),manifest);
    return verifyPublicationMetadata(root,wiki,'empty',sha(manifest),sha(JSON.stringify(rows.sort((a,b)=>a[2]<b[2]?-1:1))));
  }
  const part=stem+'1.xml.bz2', ranged=stem+'1.xml-p120p189.bz2';
  for(const names of [[whole],[stem+'1.xml-p1p118.bz2',ranged],[part,stem+'2.xml.bz2']])
    assert.deepEqual(await verify(names),[]);
  for(const [left,right] of [[whole,part],[whole,ranged],[whole,stem+'.xml-p1p8.bz2'],[part,ranged]])
    for(const names of [[left,right],[right,left]]) await assert.rejects(verify(names),/XML.*partition/);
});

test('Web intake compares the published inputs with the independent Manx discovery digest', async t => {
  const fixture = new URL('../../compiler/tools/testdata/gv-current-figure/dumpstatus.json.gz', import.meta.url);
  const {jobs} = JSON.parse(gunzipSync(await readFile(fixture)));
  const selected = ['metacurrentdump','pagetable','categorytable','categorylinkstable','pagepropstable',
    'redirecttable','sitestatstable','linktargettable','imagetable','imagelinkstable'];
  const rows = selected.flatMap(job => Object.entries(jobs[job].files)
    .map(([name, info]) => ['gvwiktionary','20261001',name,info.size,info.sha1]));
  const pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-sources-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'edition');
  await mkdir(root);
  async function verify(files, sourceHash = pin) {
    const publication = {edition:'gvwiktionary', date:'20261001', status:'empty', blobs:0, publication_files:{},
      build_inputs:{files}};
    const raw = JSON.stringify(publication);
    await writeFile(path.join(root, 'complete.json'), raw);
    return verifyPublicationMetadata(root, publication.edition, 'empty', sha(raw), sourceHash);
  }
  assert.deepEqual(await verify([...rows].reverse()), []);
  await assert.rejects(verify(rows.slice(1)), /source inventory differs from discovery/);
  await assert.rejects(verify(rows, '0'.repeat(64)), /source inventory differs from discovery/);
  await assert.rejects(verify([]), /no source inventory/);
  await assert.rejects(verify([...rows, rows[0]]), /Invalid publication source inventory/);
  await assert.rejects(verify([['igwiktionary', ...rows[0].slice(1)], ...rows.slice(1)]), /Invalid publication source inventory/);

  await verify(rows);
  const selectedSha = sha(await readFile(path.join(root, 'complete.json')));
  const inventory = path.join(dir, 'editions.tsv');
  const out = path.join(dir, 'existing-audit');
  // An existing output directory stops even a valid selection before any build.
  await mkdir(out);
  await writeFile(path.join(dir,'local-edition-reader-checks.tsv'), 'edition\tselected_complete_sha256\trecords\n');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  for (const [value, expected] of [[pin, /EEXIST.*existing-audit/],
    ['', /Missing source inventory digest/], ['0'.repeat(64), /source inventory differs from discovery/]]) {
    await writeFile(inventory, 'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n' +
      ['gvwiktionary','empty',root,selectedSha,value].join('\t') + '\n');
    await assert.rejects(promisify(execFile)(process.execPath, [script, inventory, out, 'gvwiktionary']),
      error => error.code === 1 && expected.test(error.stderr));
    assert.deepEqual(await readdir(out), []);
  }
});

test('a source-bound Web edition needs a current XML input even if every companion table is sealed', async t => {
  const archive = new URL('../../compiler/tools/testdata/gv-current-figure/dumpstatus.json.gz',import.meta.url);
  const {jobs}=JSON.parse(gunzipSync(await readFile(archive)));
  const wiki='gvwiktionary',date='20261001';
  const rows=role=>Object.entries(jobs[role].files).map(([name,file])=>[wiki,date,name,file.size,file.sha1]);
  const xml=rows('metacurrentdump'), tables=['pagetable','categorytable','redirecttable'].flatMap(rows);
  const root=await mkdtemp(path.join(tmpdir(),'edition-page-role-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  async function select(files) {
    const raw=JSON.stringify({edition:wiki,date,status:'empty',blobs:0,publication_files:{},build_inputs:{files}});
    await writeFile(path.join(root,'complete.json'),raw);
    return verifyPublicationMetadata(root,wiki,'empty',sha(raw),sha(JSON.stringify([...files].sort((a,b)=>a[2]<b[2]?-1:1))));
  }
  assert.deepEqual(await select(xml),[]);
  assert.deepEqual(await select([...tables,...xml]),[]);
  for(const legacy of ['selected.xml','dump.xml.bz2']){
    const direct=[...xml[0]]; direct[2]=legacy;
    assert.deepEqual(await select([...tables,direct]),[]);
  }
  const articles=[...xml[0]]; articles[2]=articles[2].replace('pages-meta-current','pages-articles');
  for(const files of [tables,[articles,...tables]]) await assert.rejects(select(files),/no current XML/);
});

async function sourceReviewSelection(t,key,witness) {
  const root=await mkdtemp(path.join(tmpdir(),'source-sense-selection-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  // Real XML selection; an empty metadata control, not a published Manx edition.
  const {jobs}=JSON.parse(gunzipSync(await readFile(new URL('../../compiler/tools/testdata/gv-current-figure/dumpstatus.json.gz',import.meta.url))));
  const wiki='gvwiktionary',date='20261001';
  const files=Object.entries(jobs.metacurrentdump.files).map(([name,m])=>[wiki,date,name,m.size,m.sha1]);
  const pin=sha(JSON.stringify(files)), meta=JSON.stringify({edition:wiki,date,status:'empty',blobs:0,publication_files:{},build_inputs:{files}});
  const inventory=path.join(root,'selection.tsv'),cases=path.join(root,'cases.json'),out=path.join(root,'existing');
  await writeFile(path.join(root,'complete.json'),meta);
  await writeFile(inventory,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+
    [wiki,'empty',root,sha(meta),pin].join('\t')+'\n');
  await writeFile(path.join(root,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\n');
  await mkdir(out); // Even an erroneous selection cannot reach a build or browser.
  const script=fileURLToPath(new URL('./check-edition-layout.mjs',import.meta.url));
  for(const [sourceInventorySha256,expected] of [
    [undefined,/requires its discovery digest/], [sha('other'),/differs from discovery/], [pin,/Review edition selection differs/]
  ]){
    await writeFile(cases,JSON.stringify([{edition:wiki,completeHash:sha(meta),sourceInventorySha256,
      members:{'aliases.wikblb':[{[key]:witness}]}}]));
    await assert.rejects(promisify(execFile)(process.execPath,[script,inventory,out,wiki,'--scroll-review',cases]),
      error=>error.code===1 && expected.test(error.stderr));
    assert.deepEqual(await readdir(out),[]);
  }
}
test('visible source definition reviews require a matching discovery and nonempty edition',
  t=>sourceReviewSelection(t,'sourceSense',{heading:'Amharic',code:'am',section:'sense',text:'word'}));
test('single source lookup reviews require a matching discovery and nonempty edition',
  t=>sourceReviewSelection(t,'sourceLookup',{heading:'Greek',code:'el',section:'origin',name:'label',target:'target'}));

test('native comparison requires the source selection requested by the Web auditor', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-source-scan-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const selectedSha = sha('compiled publication');
  const pin = sha('selected source inventory');
  const report = {status:'passed', scan_complete:true, records:7, publication_manifest_sha256:selectedSha};
  for (const sourceHash of [undefined, sha('different source inventory'), pin]) {
    const bytes = JSON.stringify({...report, source_inventory_sha256:sourceHash});
    await writeFile(path.join(dir,'reader.json'), bytes);
    const row = {sha:selectedSha, count:'7', summary:'reader.json', summarySha:sha(bytes)};
    const result = await nativeScan(row, selectedSha, dir, pin);
    if (sourceHash === pin) assert.equal(result.nativeDistinctDestinations, 7);
    else assert.deepEqual(result, {nativeComparison:'unbound-native-sources'});
    assert.equal((await nativeScan(row, selectedSha, dir)).nativeComparison, 'matched');
  }
});

test('whole-edition page counts reject resealed shards, short reads and inconsistent index totals', async t => {
  const root = await mkdtemp(path.join(tmpdir(),'edition-page-count-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  const name = 'page-coverage.json';
  const full = {version:1, start_page:0, requested_limit:null, index_byte_offset:0, pages_seen:500,
    expected_input_pages:500, page_index_rows:500, page_index_identity:{device_major:1,device_minor:0,inode:2,size:100,mtime_ns:1}};
  async function select(report, changes = {}) {
    const data = JSON.stringify(report);
    const files = {[name]:{size:Buffer.byteLength(data), sha256:sha(data)}};
    await writeFile(path.join(root,name), data);
    const seal = JSON.stringify({...manifest, status:'empty', blobs:0, publication_files:files,
      input_pages:500, page_coverage_report:name, ...changes});
    await writeFile(path.join(root,'complete.json'), seal);
    return verifyPublicationMetadata(root, edition, 'empty', sha(seal));
  }
  assert.deepEqual(await select(full), [name]);
  assert.deepEqual(await select({...full, page_index_rows:undefined}), [name]);
  assert.deepEqual(await select({...full, pages_seen:0, page_index_rows:0, expected_input_pages:0}, {input_pages:0}), [name]);
  for (const changes of [{start_page:430, requested_limit:10, pages_seen:10}, {requested_limit:500}, {index_byte_offset:1}])
    await assert.rejects(select({...full, ...changes}), /whole-edition page selection/);
  for (const changes of [{pages_seen:499}, {page_index_rows:501}, {expected_input_pages:undefined}])
    await assert.rejects(select({...full, ...changes}), /Incomplete whole-edition page coverage/);
  for (const changes of [{page_coverage_report:'other.json'}, {input_pages:true}, {publication_files:{}}])
    await assert.rejects(select(full, changes), /no matching whole-edition page coverage/);
  await assert.rejects(select({...full, page_index_identity:{}}), /Invalid page index identity/);
  await assert.rejects(select({...full, padding:'x'.repeat(65536)}), /metadata exceeds size limit/);
});

test('compiled members cannot reintroduce reviewed main source keys', async () => {
  const root = fileURLToPath(new URL('../tests/fixtures/',import.meta.url));
  const aliases = {size:916,sha256:'6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6'};
  const english = {size:262092,sha256:'db3c875bf3f4415ccd2df7bf174bddbd8df188071f4e4c38df2aa28ddbb49fd4'};
  // The review operand is supplied; the Writer output, headers and DAL1 sources are real.
  for (const [dir,name,authority,title] of [
    [root,'languages/'+sha('English')+'.wikblb',english,'cat'],
    [path.join(root,'alias-cases'),'aliases.wikblb',aliases,'Loop A']
  ]) {
    const stamps = new Map();
    await assert.rejects(openPublicationIndex(dir,name,authority,stamps,new Set([title])),
      new RegExp('Reviewed exclusion.*search source.*'+title));
    assert.equal(stamps.size,0,'do not credit a contradictory index');
    // cat is a DAL1 destination; the Unicode Annexe source is not namespace zero.
    const allowed = new Set(name==='aliases.wikblb' ? ['loop A','cat','Annexe:École'] : ['Cat']);
    const {index} = await openPublicationIndex(dir,name,authority,stamps,allowed);
    assert.ok(stamps.has(name));
    assert.equal(index.rows.length,name==='aliases.wikblb' ? 6 : 182);
  }
});

async function dispositionSelection(t) {
  const root = await mkdtemp(path.join(tmpdir(), 'edition-dispositions-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  const primary = {input_rows:5, compile_only_rows:0, source_unavailable_rows:1, reviewed_nonlexical_rows:2,
    dispatched_rows:2, expanded_pages:1, fallback_pages:1, duplicate_rows:0, alias_pages:1, site_metadata_rows:0};
  const template = Object.fromEntries(Object.keys(primary).map(key => [key, 0]));
  Object.assign(template, {input_rows:2, compile_only_rows:2});
  const rows = [{...primary,id:0,name:'',kind:'language'}, {...template,id:10,name:'Template',kind:null}];
  const totals = {...primary, input_rows:7, compile_only_rows:2};
  const page = {version:1,start_page:0,requested_limit:null,index_byte_offset:0,pages_seen:7,expected_input_pages:7,
    page_index_identity:{device_major:1,device_minor:1,inode:2,size:80,mtime_ns:1}};
  const registry = sha('test registry');
  const sourceReview = sha('test source review');
  const reviewName = 'reviewed-nonlexical.json';
  const execution = {schema:'wikidict.reviewed-nonlexical.v1', wiki:edition, date:'20261001',
    dump_sha256:sha('test dump'), page_index_sha256:sha('test index'),
    namespace_registry_sha256:registry, source_review_sha256:sourceReview,
    rows:[18,12].map(page_id => ({page_id, namespace:0, revision_id:page_id+1,
      title:'Test ' + page_id, decoded_source_sha256:sha(String(page_id))}))};
  async function check(reportRows, changes = {}, version = 2, ids = [12,18], record = execution, physical, options) {
    const review = Buffer.isBuffer(record) ? record : JSON.stringify(record);
    const hash = sha(review);
    const inventory = {};
    for (const [name, value] of Object.entries({'page-coverage.json':page,'namespace-coverage.json':{version,namespaces:reportRows,registry_sha256:registry,reviewed_nonlexical_sha256:hash,reviewed_nonlexical_page_ids:ids}})) {
      const data = JSON.stringify(value);
      inventory[name] = {size:Buffer.byteLength(data),sha256:sha(data)};
      await writeFile(path.join(root,name), data);
    }
    inventory[reviewName] = {size:Buffer.byteLength(review),sha256:hash};
    await writeFile(path.join(root,reviewName), physical ?? review);
    const data = JSON.stringify({...manifest,status:'empty',blobs:0,publication_files:inventory,input_pages:7,
      build_inputs:{reviewed_nonlexical_sha256:hash, reviewed_nonlexical_source_review_sha256:sourceReview,
        files:[[edition,'20261001','test.xml',1,'a'.repeat(40)]]},
      fallback_pages:1,namespace_coverage_report:'namespace-coverage.json',namespace_coverage_totals:totals,...changes});
    await writeFile(path.join(root,'complete.json'),data);
    return verifyPublicationEvidence(root,edition,'empty',sha(data),undefined,options);
  }
  return {root,rows,totals,page,execution,reviewName,check};
}

test('edition intake never repairs malformed bytes into an excluded headword', async t => {
  const {rows,execution,check} = await dispositionSelection(t);
  const literal = 'A\uFFFDB';
  const record = {...execution, rows:[{...execution.rows[0], title:literal}, execution.rows[1]]};
  const valid = Buffer.from(JSON.stringify(record));
  const select = bytes => check(rows,{},2,[12,18],bytes,undefined,{includeExcludedTitles:true});
  const good = await select(valid);
  assert.ok(good.excludedTitles.has(literal));
  const i = valid.indexOf(Buffer.from(literal)) + 1;
  assert.deepEqual(valid.subarray(i,i+3), Buffer.from('\uFFFD'));
  // Same lossy JS string, but different bytes. Reseal the entire selection so
  // a stale SHA or length cannot account for rejection.
  const invalid = Buffer.concat([valid.subarray(0,i), Buffer.from([0xff]), valid.subarray(i+3)]);
  assert.equal(invalid.toString('utf8'), valid.toString('utf8'));
  await assert.rejects(select(invalid), /Invalid UTF-8.*reviewed-nonlexical/);
});

test('edition evidence reconciles unavailable, fallback and reviewed source rows before scanning', async t => {
  const {root,rows,totals,page,execution,reviewName,check} = await dispositionSelection(t);
  page.page_index_sha256 = execution.page_index_sha256;
  await assert.rejects(check(rows,{},2,[12,18],{...execution,page_index_sha256:sha('different index')}), /Reviewed page index differs/);
  for (const invalid of [null, 'A'.repeat(64)]) {
    page.page_index_sha256 = invalid;
    await assert.rejects(check(rows), /Invalid page index digest/);
  }
  page.page_index_sha256 = execution.page_index_sha256;
  const admitted = await check(rows, {}, 2, [12,18], execution, undefined, {includeExcludedTitles:true});
  delete page.page_index_sha256; // Legacy coverage need not declare an index hash.
  assert.deepEqual(admitted.excludedTitles, new Set(execution.rows.map(row=>row.title)));
  await assert.rejects(check(rows, {}, 2, [12,19]), /Reviewed coverage IDs differ from execution/);
  await assert.rejects(check(rows, {}, 2, [12,18], execution, '{}'), /metadata differs/);
  for (const change of [{wiki:'otherwiktionary'}, {date:'20261101'}, {namespace_registry_sha256:sha('other')},
    {source_review_sha256:sha('other')}, {page_index_sha256:''}])
    await assert.rejects(check(rows, {}, 2, [12,18], {...execution, ...change}), /Invalid execution review/);
  for (const change of [{namespace:1}, {revision_id:0}, {decoded_source_sha256:''}, {reason:'extra field'}])
    await assert.rejects(check(rows, {}, 2, [12,18], {...execution, rows:[{...execution.rows[0],...change},execution.rows[1]]}), /Invalid reviewed row/);
  for (const title of [execution.rows[0].title,'Test\t12','Test\n12','Test\r12']) {
    const changed={...execution,rows:[execution.rows[0],{...execution.rows[1],title}]};
    await assert.rejects(check(rows,{},2,[12,18],changed),/Invalid reviewed title/);
  }
  const noReview = rows.map(({reviewed_nonlexical_rows, ...row}) =>
    ({...row, source_unavailable_rows:row.source_unavailable_rows + reviewed_nonlexical_rows}));
  const {reviewed_nonlexical_rows, ...oldTotals} = totals;
  oldTotals.source_unavailable_rows += reviewed_nonlexical_rows;
  await assert.rejects(check(noReview, {namespace_coverage_totals:oldTotals}, 1), /Unexpected reviewed publication/);
  assert.deepEqual(await check(rows), {verifiedMetadata:['page-coverage.json','namespace-coverage.json',reviewName],
    namespaceCoverageTotals:totals,expectedNamespaceRecords:{alias:1,language:1},expectedAliasSources:{'0/language':1}});
  // Bind the XML check to the selected execution file, not to a free-standing
  // count of exclusions. Old scans still allow independent Web enumeration.
  const seal=sha(await readFile(path.join(root,'complete.json'))), inputs=sha('selected source inventory');
  const evidence=await verifyPublicationEvidence(root,edition,'empty',seal,undefined,{includePageCounts:true});
  const proof={pages:2,review_sha256:sha(JSON.stringify(execution))};
  assert.deepEqual(evidence.pageCounts.reviewedExclusions,proof);
  const census={input_pages:7,namespace_rows:{0:5,10:2},namespaces_checked:true};
  async function compare(proof, xml=census, selected=inputs) {
    const raw=JSON.stringify({publication_manifest_sha256:seal,source_inventory_sha256:selected,status:'passed',
      records:0,scan_complete:true,source_xml_page_coverage:xml,source_xml_reviewed_exclusions:proof});
    await writeFile(path.join(root,'native-summary.json'),raw);
    return nativeScan({sha:seal,count:'0',summary:'native-summary.json',summarySha:sha(raw)},seal,root,inputs,totals,evidence.pageCounts);
  }
  const stored={...proof,stored_main_source_pages:2};
  const observed=await compare(stored);
  assert.equal(observed.nativeXmlReviewedExclusions,2);
  const layout={members:0,completedMembers:0,indexFailures:0,selectedStatus:'empty',indexed:0,decoded:0,views:[0,0],
    byKind:{},namespaceCoverageTotals:{reviewed_nonlexical_rows:2},expectedNamespaceRecords:{}};
  assert.equal(editionCoverage(layout,observed,[]).reviewedExclusionSources,'matched');
  assert.equal(editionCoverage(layout,await compare(proof),[]).reviewedExclusionSources,'not-verified');
  assert.equal(editionCoverage(layout,await compare(undefined),[]).reviewedExclusionSources,'not-verified');
  for (const bad of [1,true,null]) await assert.rejects(compare({...stored,stored_main_source_pages:bad}),/stored exclusion/);
  assert.equal((await compare(proof,census,sha('other sources'))).nativeXmlReviewedExclusions,undefined);
  for (const field of [null,{...proof,pages:1},{...proof,pages:true},{...proof,review_sha256:sha('other review')}])
    await assert.rejects(compare(field),/Native XML exclusion evidence differs/);
  await assert.rejects(compare(proof,null),/Native XML page count differs/);
  await rm(path.join(root,'native-summary.json'));
  const wrong = {...totals,source_unavailable_rows:0,expanded_pages:2,dispatched_rows:3};
  await assert.rejects(check(rows, {namespace_coverage_totals:wrong}), /Namespace totals differ/);
  await assert.rejects(check(rows, {namespace_coverage_totals:{...totals,fallback_pages:true}}), /Namespace totals differ/);
  await assert.rejects(check(rows, {fallback_pages:0}), /Namespace fallback total differs/);
  await assert.rejects(check([{...rows[0],input_rows:4},{...rows[1],input_rows:3}]), /Incomplete namespace coverage/);
  await assert.rejects(check(rows, {namespace_coverage_report:'other.json'}), /Missing publication namespace coverage/);
  await assert.rejects(check(rows, {}, 1), /Unexpected reviewed coverage/);
  await assert.rejects(check(rows, {build_inputs:{}}), /Reviewed namespace coverage identity differs/);
  await assert.rejects(check(rows, {}, 2, [12,12]), /Reviewed namespace coverage page IDs differ/);
  await assert.rejects(check(rows,{namespace_coverage_report:undefined,namespace_coverage_totals:undefined}),
    /Reviewed publication requires namespace coverage/);
  // Only a generation with no review claim can take the legacy path.
  const old = JSON.parse(await readFile(path.join(root,'complete.json')));
  delete old.build_inputs.reviewed_nonlexical_sha256;
  delete old.build_inputs.reviewed_nonlexical_source_review_sha256;
  for (const name of [reviewName,'namespace-coverage.json']) {
    delete old.publication_files[name];
    await rm(path.join(root,name));
  }
  const oldBytes = JSON.stringify(old);
  await writeFile(path.join(root,'complete.json'),oldBytes);
  const legacy = await verifyPublicationEvidence(root,edition,'empty',sha(oldBytes));
  assert.equal(Object.hasOwn(legacy,'namespaceCoverageTotals'),false);
  await check(rows);
  const base=JSON.parse(await readFile(path.join(root,'complete.json')));
  const fallback='fallback-pages.jsonl';
  async function bindFallback(title) {
    const bytes=Buffer.from(JSON.stringify({namespace:0,title,reasons:['notice']})+'\n');
    await writeFile(path.join(root,fallback),bytes);
    const seal=JSON.stringify({...base,fallback_report:fallback,publication_files:{...base.publication_files,
      [fallback]:{size:bytes.length,sha256:sha(bytes)}}});
    await writeFile(path.join(root,'complete.json'),seal);
    return verifyPublicationEvidence(root,edition,'empty',sha(seal));
  }
  assert.ok((await bindFallback('test 18')).verifiedMetadata.includes(fallback));
  await assert.rejects(bindFallback('Test 18'),/Reviewed exclusion also appears in fallback/);
});

test('namespace registry and used site metadata agree with the selected routing inputs', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'edition-routing-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  const fixture = dir => new URL('../../compiler/tools/testdata/' + dir + '/namespace-registry.tsv', import.meta.url);
  const ti = sha(await readFile(fixture('ti-heading-owners')));
  const rw = sha(await readFile(fixture('rw-current-figure-source')));
  assert.notEqual(ti, rw);
  const site = sha('test site info');
  const pins = {'namespace-registry':ti, 'site-info':site};
  const page = JSON.stringify({version:1, start_page:0, requested_limit:null, index_byte_offset:0,
    pages_seen:1, expected_input_pages:1, page_index_identity:{device_major:0,device_minor:1,inode:2,size:1,mtime_ns:1}});
  await writeFile(path.join(root, 'page-coverage.json'), page);
  async function check(reportInputs, {outer, nested, used=0} = {}) {
    const counts = {input_rows:1, compile_only_rows:0, source_unavailable_rows:1-used, dispatched_rows:0,
      expanded_pages:0, fallback_pages:0, duplicate_rows:0, site_metadata_rows:used};
    const name = 'namespace-coverage.json';
    const data = JSON.stringify({version:1, namespaces:[{id:0,name:'',kind:'language',...counts}], ...reportInputs});
    await writeFile(path.join(root, name), data);
    const files = {[name]:{size:Buffer.byteLength(data),sha256:sha(data)}, 'page-coverage.json':{size:page.length,sha256:sha(page)}};
    const seal = JSON.stringify({...manifest, status:'empty', blobs:0, publication_files:files, input_pages:1,
      namespace_coverage_report:name, namespace_coverage_totals:counts, auxiliary_snapshot_sha256:outer,
      build_inputs: nested && {auxiliary_snapshot_sha256:nested}});
    await writeFile(path.join(root, 'complete.json'), seal);
    return (await verifyPublicationEvidence(root, edition, 'empty', sha(seal))).namespaceCoverageTotals;
  }
  const selected = {registry_sha256:ti};
  assert.equal((await check(selected, {outer:pins, nested:pins})).source_unavailable_rows, 1);
  for (const inputs of [{outer:pins}, {nested:pins}])
    await assert.rejects(check({registry_sha256:rw}, inputs), /registry mismatch/);
  await assert.rejects(check({registry_sha256:rw}, {outer:{'namespace-registry':rw},nested:pins}), /auxiliary routing inputs differ/);
  await assert.rejects(check({}, {nested:pins}), /registry mismatch/);
  const selectedSite = {...selected, site_info_sha256:site};
  assert.equal((await check(selectedSite, {nested:pins, used:1})).site_metadata_rows, 1);
  const otherSite = {...pins, 'site-info':rw};
  await assert.rejects(check(selectedSite, {outer:otherSite, nested:otherSite, used:1}), /authority differs/);
  await assert.rejects(check(selected, {nested:pins, used:1}), /Missing site metadata/);
  await assert.rejects(check(selectedSite, {nested:pins}), /Unused site metadata/);
});

test('layout preflight reconciles native dispositions with the sealed edition report', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'reader-dispositions-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'edition'), out = path.join(dir, 'existing-audit');
  await mkdir(root);
  await mkdir(out);
  const totals = {input_rows:1, compile_only_rows:0, source_unavailable_rows:1, dispatched_rows:0,
    expanded_pages:0, fallback_pages:0, duplicate_rows:0};
  const files = {};
  for (const [name, report] of [
    ['page-coverage.json', {version:1, start_page:0, requested_limit:null, index_byte_offset:0,
      expected_input_pages:1, pages_seen:1, page_index_identity:{device_major:0,device_minor:1,inode:2,size:1,mtime_ns:1}}],
    ['namespace-coverage.json', {version:1, namespaces:[{id:0,name:'',kind:'language',...totals}]}]
  ]) {
    const bytes = Buffer.from(JSON.stringify(report));
    await writeFile(path.join(root, name), bytes);
    files[name] = {size:bytes.length, sha256:sha(bytes)};
  }
  const seal = JSON.stringify({edition, date:'20261001', status:'empty', blobs:0, publication_files:files,
    input_pages:1, namespace_coverage_report:'namespace-coverage.json', namespace_coverage_totals:totals});
  await writeFile(path.join(root, 'complete.json'), seal);
  const selected = sha(seal), inventory = path.join(dir, 'editions.tsv');
  await writeFile(inventory, 'edition\tstatus\toutput_directory\tcomplete_sha256\n' +
    [edition,'empty',root,selected].join('\t') + '\n');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  for (const [counts, error] of [
    [{...totals, source_unavailable_rows:0, compile_only_rows:1}, /Native namespace totals differ/],
    [{...totals, source_unavailable_rows:'1'}, /Native namespace totals differ/],
    [totals, /EEXIST.*existing-audit/], [undefined, /EEXIST.*existing-audit/]
  ]) {
    const summary = JSON.stringify({publication_manifest_sha256:selected, records:0, status:'passed',
      scan_complete:true, namespace_coverage_totals:counts});
    await writeFile(path.join(dir, 'scan.json'), summary);
    await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'),
      'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n' +
      [edition,selected,0,'scan.json',sha(summary)].join('\t') + '\n');
    // Valid comparisons reach the existing-output guard before any build or browser.
    await assert.rejects(promisify(execFile)(process.execPath, [script, inventory, out, edition]),
      cause => cause.code === 1 && error.test(cause.stderr));
    assert.deepEqual(await readdir(out), []);
  }
});

test('rendering every stored row cannot cover a missing compiled namespace record', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'edition-record-count-'));
  t.after(() => rm(root, {recursive:true,force:true}));
  const page = {version:1,start_page:0,requested_limit:null,index_byte_offset:0,pages_seen:4,expected_input_pages:4,
    page_index_identity:{device_major:0,device_minor:1,inode:2,size:1,mtime_ns:1}};
  const body = {input_rows:2, compile_only_rows:0, source_unavailable_rows:0, dispatched_rows:2,
    expanded_pages:1, fallback_pages:1, duplicate_rows:0, alias_pages:1};
  const rows = [{id:0,name:'',kind:'language',...body}, {id:100,name:'Appendix',kind:'supplemental',...body}];
  const totals = Object.fromEntries(Object.entries(body).map(([k,v]) => [k,2*v]));
  async function evidence(legacy, namespaceRows = rows) {
    const selected = namespaceRows.map(row => ({...row})), counts = {...totals};
    if (legacy) { delete counts.alias_pages; for (const row of selected) delete row.alias_pages; }
    const inventory = {};
    for (const [name,value] of [['page-coverage.json',page],['namespace-coverage.json',{version:1,namespaces:selected}]]) {
      const bytes = Buffer.from(JSON.stringify(value));
      await writeFile(path.join(root,name),bytes);
      inventory[name] = {size:bytes.length,sha256:sha(bytes)};
    }
    const seal = JSON.stringify({edition,date:'20261001',status:'empty',blobs:0,publication_files:inventory,
      input_pages:4,namespace_coverage_report:'namespace-coverage.json',namespace_coverage_totals:counts});
    await writeFile(path.join(root,'complete.json'),seal);
    return verifyPublicationEvidence(root,edition,'empty',sha(seal));
  }
  const selected = await evidence(false);
  assert.deepEqual(selected.expectedAliasSources,{'0/language':1,'100/supplemental':1});
  function report(byKind, publication = selected, indexFailures = 0, decodedAliasSources = {'0/language':byKind.alias ?? 0}) {
    const indexed = Object.values(byKind).reduce((a,b) => a+b,0);
    const members = Object.keys(byKind).map(kind => [kind + '.wikblb']);
    const stat = {...publication,selectedStatus:members.length ? 'built':'empty',members:members.length,
      completedMembers:members.length-indexFailures,indexFailures,indexed,decoded:indexed,views:[indexed,indexed],byKind,
      decodedAliasSources};
    return editionCoverage(stat, {nativeComparison:'no-reader-row'}, members);
  }
  assert.equal(report({}).emptyCatalog,true);
  assert.equal(report({}).namespaceRecordMismatches.length,3);
  // Surplus language records from multilingual source pages cannot replace a missing alias.
  assert.deepEqual(report({language:4, supplemental:1, alias:1}).namespaceRecordMismatches,
    [{kind:'alias',relation:'exact',expected:2,indexed:1}]);
  assert.deepEqual(report({language:2, supplemental:1, alias:2}).namespaceRecordMismatches,[]);
  assert.deepEqual(report({language:0, supplemental:1, alias:3, rhymes:1}).namespaceRecordMismatches.map(m=>m.kind).sort(),
    ['alias','language','rhymes']);
  assert.deepEqual(report({language:2, supplemental:2, alias:2}).namespaceRecordMismatches,
    [{kind:'supplemental',relation:'exact',expected:1,indexed:2}]);
  assert.equal(report({language:2},selected,1).namespaceRecordMismatches,undefined);
  const old = await evidence(true);
  assert.equal(Object.hasOwn(old,'expectedAliasSources'),false);
  assert.deepEqual(report({language:1,supplemental:1},old).namespaceRecordMismatches,[
    {kind:'language',relation:'minimum',expected:2,sourceRecords:1},
    {kind:'supplemental',relation:'exact',expected:2,sourceRecords:1}]);
  assert.deepEqual(report({language:4},old).namespaceRecordMismatches,
    [{kind:'supplemental',relation:'exact',expected:2,sourceRecords:0}]);
  // A legacy inventory supplies no redirect subtotal. A genuine decoded
  // redirect still accounts for exactly one source page in its source kind.
  const mixed = {language:3,supplemental:1,alias:1};
  assert.deepEqual(report(mixed,old,0,{'100/supplemental':1}).namespaceRecordMismatches,[]);
  const wrongKind = report(mixed,old,0,{'100/rhymes':1});
  assert.deepEqual(wrongKind.namespaceAliasMismatches,
    [{sourceNamespace:100,sourceKind:'rhymes',maximum:0,decoded:1}]);
  assert.deepEqual(wrongKind.namespaceRecordMismatches,
    [{kind:'supplemental',relation:'exact',expected:2,sourceRecords:1},
      {kind:'rhymes',relation:'exact',expected:0,sourceRecords:1}]);
  const excess = report({language:3,alias:3},old,0,{'100/supplemental':3});
  assert.deepEqual(excess.namespaceAliasMismatches,
    [{sourceNamespace:100,sourceKind:'supplemental',maximum:2,decoded:3}]);
  const split = await evidence(true,[rows[0],{...rows[1],input_rows:1,dispatched_rows:1,fallback_pages:0},
    {...rows[1],id:102,name:'Supplement',input_rows:1,dispatched_rows:1,expanded_pages:0}]);
  const swapped = report({language:2,alias:2},split,0,{'100/supplemental':2});
  assert.deepEqual(swapped.namespaceRecordMismatches,[]);
  assert.deepEqual(swapped.namespaceAliasMismatches,
    [{sourceNamespace:100,sourceKind:'supplemental',maximum:1,decoded:2}]);
});

test('source namespace counts distinguish two intact Manx redirects from a misclassified pair', async () => {
  const root = fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/', import.meta.url));
  const member = 'aliases.wikblb';
  const {index,source} = await openPublicationIndex(root, member, {size:309,
    sha256:'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c'});
  const observed = {}, titles = [];
  for (const row of index.rows) {
    const {alias} = decodeAlias(await source.read(row.offset,row.length),row.raw_key);
    countAliasSource(observed,alias.source_namespace,alias.source_kind);
    titles.push([alias.source_title,alias.target_title]);
  }
  assert.deepEqual(titles,[['An tSicil','an tSicil'],['Yn Rank','yn Rank']]);
  const stat = {members:1,completedMembers:1,indexFailures:0,byKind:{alias:2},indexed:2,decoded:2,views:[2,2],
    namespaceCoverageTotals:{alias_pages:2},expectedNamespaceRecords:{alias:2},decodedAliasSources:observed};
  const compare = (expectedAliasSources, changes) => editionCoverage({...stat,expectedAliasSources,...changes},
    {nativeComparison:'no-reader-row'}, [[member]]).namespaceAliasMismatches;
  assert.deepEqual(compare({'0/language':2}),[]);
  assert.deepEqual(compare({'0/language':1,'100/supplemental':1}),[
    {sourceNamespace:0,sourceKind:'language',expected:1,decoded:2},
    {sourceNamespace:100,sourceKind:'supplemental',expected:1,decoded:0}]);
  // The unfinished decode cannot assert where the remaining redirect came from.
  assert.equal(compare({'0/language':1,'100/supplemental':1},{decoded:1,decodedAliasSources:{'0/language':1}}),undefined);
  assert.throws(() => compare({'0/language':2},{decodedAliasSources:{'0/language':1}}),/Decoded redirect count differs/);
});

test('selected manifest dates agree with the generations used to group Reader members', () => {
  for (const [date, valid] of [['20261001',true], ['20240229',true], ['20260229',false],
                               ['20260230',false], ['20261301',false], ['20260900',false], ['00000229',false]]) {
    const bytes = Buffer.from(JSON.stringify({...manifest, date}));
    const members = () => publicationMembers(bytes, edition, 'built', sha(bytes));
    assert.equal(publicationGroup(edition + '-' + date + '-aliases.wikblb'), valid ? edition + '/' + date : null);
    if (valid) assert.equal(members().length, 1);
    else assert.throws(members, /Invalid publication date/, date);
  }
});

test('native counts need a completed scan of the selected bytes even when two generations have equal counts', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-summary-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const selected = sha(JSON.stringify(manifest));
  const other = sha(JSON.stringify({...manifest, date:'20261101'}));
  const row = {sha:selected, count:'2', summary:'result.json'};
  const complete = {status:'passed', scan_complete:true, records:2, publication_manifest_sha256:selected};
  async function scan(report, changes = {}) {
    const bytes = JSON.stringify(report);
    await writeFile(path.join(dir, row.summary), bytes);
    return nativeScan({...row, summarySha:sha(bytes), ...changes}, selected, dir);
  }
  for (const status of ['passed','failed']) {
    assert.deepEqual(await scan({...complete, status}), {
      nativeComparison:'matched', nativeScanStatus:status, nativeDistinctDestinations:2
    });
  }
  assert.equal((await scan({...complete, publication_manifest_sha256:other})).nativeComparison, 'unbound-native-generation');
  assert.equal((await scan({...complete, scan_complete:false})).nativeComparison, 'incomplete-native-scan');
  assert.equal((await scan({status:'error', scan_complete:false})).nativeComparison, 'incomplete-native-scan');
  assert.equal((await nativeScan({sha:other, count:'2'}, selected, dir)).nativeComparison, 'different-selection');
  assert.equal((await nativeScan({sha:selected, count:'2'}, selected, dir)).nativeComparison, 'no-scan-summary');
  await assert.rejects(scan(complete, {summarySha:other}), /summary changed/);
  await assert.rejects(scan(complete, {count:'3'}), /count differs/);
  await assert.rejects(scan({...complete, records:-1}), /Invalid native destination count/);
});

test('missing, duplicated or malformed viewport evidence cannot qualify an entire edition',()=>{
  const base={selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:4,decoded:4,views:[4,4],
    layout:[{width:1000},{width:640}]};
  const full=change=>editionCoverage({...base,...change},{},[['rhymes.wikblb']]).fullLayoutAtBothWidths;
  assert.equal(full({}),true);
  assert.equal(validViewportCounts({...base,views:[4,1]},true),true); // valid partial cursor
  assert.equal(validViewportCounts({...base,layout:undefined},true),false);
  assert.equal(validViewportCounts({...base,views:[4,5]},true),false);
  // A missing viewport is not a successful zero-work viewport, even at the
  // last checkpoint. Sparse JS arrays also skip their holes under every().
  for(const views of [[],[4],[4,4,4],Array(2),[4,3],null,['4',4]])
    assert.equal(full({views}),false);
  for(const layout of [[],[{width:1000}],[{width:1000},{width:1000}],[{width:640},{width:1000}]])
    assert.equal(full({layout}),false);
  assert.equal(full({decoded:0.5,indexed:0.5,views:[0.5,0.5]}),false);
});

test('only a complete Web index can compare stored rows with distinct native destinations', () => {
  const native = {nativeComparison:'matched', nativeScanStatus:'passed', nativeDistinctDestinations:2};
  const web = {selectedStatus:'built', members:2, completedMembers:2, indexFailures:0, indexed:3, decoded:3, views:[3,3]};
  const members = [['aliases.wikblb'], ['rhymes.wikblb.xz']];
  const partial = editionCoverage({...web, indexFailures:1, completedMembers:1}, native, members);
  assert.equal(partial.nativeComparison, 'incomplete-web-index');
  assert.equal(partial.nativeDistinctDestinations, 2);
  assert.equal(Object.hasOwn(partial, 'storedRecordsMinusNativeDestinations'), false);
  assert.equal(partial.fullLayoutAtBothWidths, false);
  const full = editionCoverage(web, native, members);
  assert.equal(full.storedRecordsMinusNativeDestinations, 1);
  assert.equal(full.fullLayoutAtBothWidths, true);
  for (const incomplete of [{decoded:2}, {views:[3,2]}, {indexed:0, decoded:0, views:[0,0]}]) {
    assert.equal(editionCoverage({...web, ...incomplete}, native, members).fullLayoutAtBothWidths, false);
  }
  const unbound = editionCoverage(web, {nativeComparison:'unbound-native-generation'}, members);
  assert.equal(unbound.fullLayoutAtBothWidths, true);
  assert.equal(Object.hasOwn(unbound, 'storedRecordsMinusNativeDestinations'), false);
  const empty = editionCoverage({...web, selectedStatus:'empty', members:0, completedMembers:0, indexed:0,
    decoded:0, views:[0,0]}, {nativeComparison:'no-reader-row'}, []);
  assert.equal(empty.emptyCatalog, true);
  assert.equal(empty.fullLayoutAtBothWidths, false);
});

test('native search keys join retained indexes by collection, heading and ordinary or redirect role', async t => {
  const root = fileURLToPath(new URL('../tests/fixtures/', import.meta.url));
  const dir = await mkdtemp(path.join(tmpdir(),'edition-search-keys-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const fingerprint = '86116424f1c0374ede0964b0ea891c65f4ba714db7354323c26791e74aae1d74';
  // Controlled selection for the original compiled English, supplemental and
  // alias fixtures. The native auditor exercises the same keys via its CLI boundary.
  const selected = sha('fixture selection');
  async function native(extra) {
    const body = JSON.stringify({status:'passed',scan_complete:true,records:184,publication_manifest_sha256:selected,...extra});
    await writeFile(path.join(dir,'summary.json'),body);
    return nativeScan({sha:selected,count:'184',summary:'summary.json',summarySha:sha(body)},selected,dir);
  }
  const scan = await native({search_keys_sha256:fingerprint});
  assert.equal(scan.nativeSearchKeysSha256,fingerprint);
  const inventory = [
    ['alias-cases','aliases.wikblb',916,'6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6'],
    ['','supplemental.wikblb',263,'65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c'],
    ['','languages/'+sha('English')+'.wikblb',262092,'db3c875bf3f4415ccd2df7bf174bddbd8df188071f4e4c38df2aa28ddbb49fd4'],
  ];
  const members = inventory.map(([,name])=>[name]);
  const indexes = [];
  for (const [folder,name,size,sha256] of inventory)
    indexes.push((await openPublicationIndex(path.join(root,folder),name,{size,sha256})).index);
  assert.deepEqual(indexes.map(index=>index.rows.length),[6,2,182]);
  function summary(inputs, nativeReport = scan, changes = {}) {
    const searchKeyIndexes = {ordinary:[],redirects:{}};
    for (const index of inputs) recordIndexSearchKeys(searchKeyIndexes,index);
    const stat = {members:3,completedMembers:3,indexFailures:0,indexed:190,decoded:190,views:[190,190],searchKeyIndexes};
    return editionCoverage({...stat,...changes},nativeReport,members);
  }
  assert.equal(summary(indexes).nativeSearchKeyComparison,'matched');
  assert.equal(summary(indexes.toReversed()).webSearchKeysSha256,fingerprint);
  const [aliases,supplemental,english] = indexes;
  const replace = (index, i, title) => ({...index,rows:index.rows.with(i,{...index.rows[i],title})});
  for (const inputs of [[aliases,supplemental,replace(english,-1,'page180\uFEFF')],
      [replace(aliases,5,'Annexe:E\u0301cole'),supplemental,english],
      [replace(aliases,5,'Annexe:école'),replace(supplemental,0,'Annexe:École'),english],
      [aliases,supplemental,{...english,metadata:{...english.metadata,language:'English '}}]]) {
    const result = summary(inputs);
    assert.equal(result.storedRecordsMinusNativeDestinations,6);
    assert.equal(result.nativeSearchKeyComparison,'different');
  }
  assert.equal(summary(indexes,await native({})).nativeSearchKeyComparison,'unreported');
  await assert.rejects(native({search_keys_sha256:'bad'}),/Invalid native search key/);
  assert.equal(summary(indexes,scan,{indexFailures:1,completedMembers:2}).webSearchKeysSha256,undefined);
});

test('selected XML edge chain detects a raw-target-only change in a real DAL1 member', async t=>{
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const {source,index}=await openPublicationIndex(root,'aliases.wikblb',{size:309,sha256:'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c'});
  const zero='00'.repeat(32), expected='7f7b408a3b006ce02ef857d12511e8dcac98dab0001661f6eb369976e7f799f0';
  const dated=await readFile(new URL('../../compiler/tools/testdata/gv-regional-proper-nouns/dated-page-index.tsv',import.meta.url));
  assert.equal(sha(dated),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540');
  const wanted=new Set(['An tSicil','Yn Rank']);
  const rows=dated.toString('utf8').trimEnd().split('\n').map(line=>line.split('\t'))
    .filter(r=>r[9]==='0' && r[10]==='1' && wanted.has(r[2])).sort((a,b)=>Buffer.compare(Buffer.from(a[2]),Buffer.from(b[2])));
  assert.equal(rows.length,2);
  let oracle=Buffer.alloc(32);
  for(const r of rows) oracle=createHash('sha256').update(oracle).update(r[2]+'\0'+r[3]).digest();
  assert.equal(oracle.toString('hex'),expected);
  let stored=zero, changed=zero, effective={}, changedEffective={};
  for (const row of index.rows) {
    const bytes=Buffer.from(await source.read(row.offset,row.length));
    const {alias}=decodeAlias(bytes,row.raw_key);
    stored=extendXmlMainTargets(stored,alias);
    recordRedirectEdge(effective,alias);
    if (alias.source_title==='An tSicil') {
      const at=bytes.indexOf(Buffer.from(alias.xml_target)); assert.notEqual(at,-1);
      bytes[at]=0x62; // change only raw 'an tSicil' to 'bn tSicil', same length
    }
    const other=decodeAlias(bytes,row.raw_key).alias;
    assert.equal(other.source_title,alias.source_title);
    assert.equal(other.target_title,alias.target_title);
    changed=extendXmlMainTargets(changed,other);
    recordRedirectEdge(changedEffective,other);
  }
  assert.deepEqual(changedEffective,effective);
  assert.equal(stored,expected); assert.notEqual(changed,expected);
  const scratch=await mkdtemp(path.join(tmpdir(),'xml-edges-'));
  t.after(()=>rm(scratch,{recursive:true,force:true}));
  const selected=sha('selected unit'), sourceHash=sha('selected inventory');
  async function summary(proof) {
    const report={status:'passed',scan_complete:true,records:2,publication_manifest_sha256:selected,source_inventory_sha256:sourceHash,
      source_xml_page_coverage:{input_pages:8,namespaces_checked:false,namespace_rows:{0:7,100:1},redirect_rows:{0:7,100:1}},
      source_xml_main_redirect_targets:proof};
    const bytes=JSON.stringify(report); await writeFile(path.join(scratch,'scan.json'),bytes);
    return nativeScan({sha:selected,count:'2',summary:'scan.json',summarySha:sha(bytes)},selected,scratch,sourceHash,{}, {inputPages:8});
  }
  const proof={selected:2,ambiguous:0,unfollowed_checked:0,sha256:expected}, scan=await summary(proof);
  const stat={members:1,completedMembers:1,indexFailures:0,indexed:2,decoded:2,views:[2,2],byKind:{alias:2},
    decodedAliasSources:{'0/language':2},xmlMainTargetsSha256:stored};
  const check=(s,changes={})=>editionCoverage({...stat,...changes},s,[['aliases.wikblb']]);
  assert.equal(check(scan).mainRedirectTargetComparison,'matched');
  assert.equal(check(scan,{xmlMainTargetsSha256:changed}).mainRedirectTargetComparison,'different');
  assert.equal(check(scan,{xmlMainTargetsSha256:changed}).readerReviewPending,true);
  assert.equal(check(scan,{decoded:1}).mainRedirectTargetComparison,'incomplete-decode');
  assert.equal(check(await summary({selected:2,ambiguous:1,unfollowed_checked:0})).mainRedirectTargetComparison,'ambiguous-source');
  assert.equal(check(await summary(undefined)).mainRedirectTargetComparison,undefined);
  for(const bad of [{...proof,selected:8},{...proof,ambiguous:1},{...proof,selected:0},{...proof,unfollowed_checked:3}])
    await assert.rejects(summary(bad),/Invalid native XML main redirect target evidence/);
});

test('dated Manx redirect sources bind decoded first hops independently of the title index', async t => {
  const root = fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/', import.meta.url));
  const member = 'aliases.wikblb';
  const {index,source} = await openPublicationIndex(root, member, {size:309,
    sha256:'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c'});
  const recordIndex = await readFile(new URL('../../compiler/tools/testdata/gv-regional-proper-nouns/dated-page-index.tsv', import.meta.url));
  assert.equal(sha(recordIndex),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540');
  const siteBytes = await readFile(new URL('../../compiler/tools/testdata/gv-current-figure/figure-siteinfo.raw.json', import.meta.url));
  assert.equal(sha(siteBytes),'887ae30e111ad5476f338eb2f2545f4c19d5139f3314f10bc00c68b1cbc219b2');
  const site = JSON.parse(siteBytes);
  assert.deepEqual([site.wiki,site.date,site.query.general.mainpage],['gvwiktionary','20261001','Ard-ghuillag']);
  const rows = recordIndex.toString('utf8').trimEnd().split('\n').map(line => line.split('\t'));
  const mainRedirects = rows.filter(row => row[9] === '0' && row[10] === '1' && row[3]);
  assert.deepEqual([rows.length,mainRedirects.length],[1560,4]);
  // Two direct redirects to the site's main page are classified as site metadata.
  // The other two must agree with the entire retained alias member.
  assert.deepEqual(rows.filter(row=>row[2] === site.query.general.mainpage).map(row=>row.slice(3,6)),[['','1619','13784']]);
  const siteRows = mainRedirects.filter(row => row[3] === site.query.general.mainpage);
  assert.deepEqual(siteRows.map(row=>[row[2],row[4],row[5]]),[['main Page','1700','7089'],['Main Page','2211','5225']]);
  const sourceRows = new Map(mainRedirects.filter(row=>row[3] !== site.query.general.mainpage).map(row=>[row[2],row]));
  assert.equal(sourceRows.size,2);
  const dir = await mkdtemp(path.join(tmpdir(),'edition-edges-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const selected = sha('partial Manx test selection');
  async function native(extra) {
    const body = JSON.stringify({scan_complete:true,status:'passed',records:2,publication_manifest_sha256:selected,...extra});
    await writeFile(path.join(dir,'scan.json'),body);
    return nativeScan({sha:selected,count:'2',summary:'scan.json',summarySha:sha(body)},selected,dir);
  }
  const digest = 'e5e66fae508a86b63fb15cf3f6d2b7406e82afb6fb5317ce354b5149eb262f7f';
  const scan = await native({redirect_edges_sha256:digest,search_keys_sha256:'d526a0f2ca775e9b162742b622059ddc9d3990dabfa2e10ae124d0c6fb135c99'});
  assert.equal(scan.nativeRedirectEdgesSha256,digest);
  const searchKeyIndexes = {ordinary:[],redirects:{}};
  recordIndexSearchKeys(searchKeyIndexes,index);
  const stored = [];
  for (const row of index.rows) {
    const {alias} = decodeAlias(await source.read(row.offset,row.length),row.raw_key);
    const sourceRow = sourceRows.get(alias.source_title);
    assert.deepEqual([alias.xml_target,alias.target_title,alias.target_key,alias.fragment],
      [sourceRow[3],sourceRow[3],sourceRow[3],'']);
    stored.push(alias);
  }
  assert.deepEqual(stored.map(alias=>sourceRows.get(alias.source_title)[5]),['5718','6022']);
  function compare(records, reader=scan, decoded=2) {
    let redirectEdges = {};
    for (const record of records) {
      recordRedirectEdge(redirectEdges,record);
      redirectEdges = JSON.parse(JSON.stringify(redirectEdges)); // member can resume mid-directory
    }
    return editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:2,decoded,views:[0,0],
      searchKeyIndexes,redirectEdges},reader,[[member]]);
  }
  assert.equal(compare(stored).nativeRedirectEdgeComparison,'matched');
  assert.equal(compare(stored.slice(0,1),scan,1).nativeRedirectEdgeComparison,'incomplete-web-decode');
  assert.equal(compare(stored,await native({})).nativeRedirectEdgeComparison,'unreported');
  await assert.rejects(native({redirect_edges_sha256:'wrong'}),/Invalid native redirect edge/);
  for (const delta of [{target_title:'an TSicil'},{fragment:'First section'},{target_title:stored[1].target_title}]) {
    const result = compare([{...stored[0],...delta},stored[1]]);
    assert.equal(result.nativeSearchKeyComparison,'matched');
    assert.equal(result.nativeRedirectEdgeComparison,'different');
  }
});

test('moving or relabelling an owned quotation changes the paired sense fingerprint, not the glosses', async ()=>{
  const data=await readFile(new URL('../../compiler/src/encoder/testdata/fr-reader13-organization/desaparecido-es.json',import.meta.url));
  assert.equal(sha(data),'dfddb7151b54bd1d27957990f333e677c428ccb144b86550efed05cbe761509e');
  const {validate}=await import('./validate.js');
  const [entry]=validate(JSON.parse(data)).entries;
  const proof={count:3,sha256:'abe8938364c88f3bbfd625045378500a202f65e622db54433809d0a176c08c87'};
  const state={completedMembers:1,members:1,indexFailures:0,indexed:1,decoded:1,views:[0,0]};
  const scan={nativeComparison:'matched',nativeDistinctDestinations:1,nativeSenseOwners:proof};
  const name='languages/'+sha(entry.language)+'.wikblb';
  function compare(e) {
    const inventory={ordinary:[],redirects:{}};
    recordIndexSearchKeys(inventory,{metadata:{kind:'language',language:e.language},rows:[{title:e.title}]},false,true,true);
    const row=inventory.ordinary[0];
    row[4]=extendDefinitionRuns(row[4],e);
    row[5]=extendSenseOwners(row[5],e);
    return [row[4],editionCoverage({...state,searchKeyIndexes:inventory},scan,[[name]])];
  }
  const [glosses,good]=compare(entry);
  assert.deepEqual(good.webSenseOwners,proof);
  for(const mutate of [
    ([a,b])=>{[a.quotations,b.quotations]=[b.quotations,a.quotations];},
    ([,b])=>b.quotations.reverse(),
    ([a])=>{a.notes=a.quotations;a.quotations=[];},
    ([,b])=>{b.parent=0;},
    (defs,blocks)=>{blocks[defs[1].quotations[0]].spans[0].text+='!';}
  ]) {
    const e=structuredClone(entry),noun=e.organization.lexemes[1];
    mutate(noun.definitions,e.sections[noun.section].blocks);
    const [unchanged,bad]=compare(e);
    assert.deepEqual(unchanged,glosses);
    assert.equal(bad.nativeSenseOwnerComparison,'different');assert.equal(bad.readerReviewPending,true);
  }
});

test('edition intake compares sense owners from the Italian member with the retained native reading', async t=>{
  const root=fileURLToPath(new URL('../tests/fixtures/it-cediglia-disclosure/',import.meta.url));
  const name='languages/2cb4c2ac5779606a1fc2ff523ddacb4fd3a31294935a676b44c8e5a966586c5a.wikblb';
  const member={size:8368,sha256:'43cd39cdfbd3cf14a1dee5e925a872e5b718184d27446690d8e3c6007ff80ee0'};
  const {index,source}=await openPublicationIndex(root,name,member);
  const [row]=index.rows;
  assert.equal(row.title,'cediglia');
  const entry=decode(await source.read(row.offset,row.length),{...index.metadata,title:row.title});
  const tmp=await mkdtemp(path.join(tmpdir(),'sense-owner-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const selected=sha('cediglia single-member comparison control');
  const proof={count:1,sha256:'e7cbbc1f3b5c7ab0e2fd85054ceeb9a499bf9862f7c9ea2f62079f6aa54c6f7b'};
  async function reader(sense_owners,records=1) {
    const body=JSON.stringify({status:'passed',scan_complete:true,records,publication_manifest_sha256:selected,sense_owners});
    await writeFile(path.join(tmp,'scan.json'),body);
    return nativeScan({sha:selected,count:String(records),summary:'scan.json',summarySha:sha(body)},selected,tmp);
  }
  const report=await reader(proof);
  const stat={members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[0,0]};
  function compare(e,r=report,overrides={},metadata=index.metadata) {
    const inventory={ordinary:[],redirects:{}};
    recordIndexSearchKeys(inventory,{...index,metadata},false,false,true);
    const view=inventory.ordinary[0];
    assert.deepEqual(view.slice(3,5),[null,null]);
    view[5]=extendSenseOwners(view[5],e);
    return editionCoverage({...stat,searchKeyIndexes:inventory,...overrides},r,[[name,member]]);
  }
  const matched=compare(entry);
  assert.deepEqual(matched.webSenseOwners,proof);
  assert.equal(matched.nativeSenseOwnerComparison,'matched');
  assert.equal(matched.nativeDefinitionRunComparison,'unreported');
  assert.equal(matched.fullLayoutAtBothWidths,false);
  for (const change of [l=>{l.kind+=' ';},l=>{l.etymology=0;},l=>{l.definitions[0].examples=[1];},
    l=>{l.definitions[0].form={relation:'form',target:'cediglia',language:'it'};}]) {
    const e=structuredClone(entry);
    change(e.organization.lexemes[0]);
    const wrong=compare(e);
    assert.equal(wrong.webSenseOwners.count,proof.count);
    assert.equal(wrong.nativeSenseOwnerComparison,'different');
    assert.equal(wrong.readerReviewPending,true);
  }
  assert.equal(compare(entry,report,{}, {...index.metadata,language:'other'}).nativeSenseOwnerComparison,'different');
  assert.equal(compare(entry,report,{decoded:0}).nativeSenseOwnerComparison,'incomplete-web-decode');
  assert.equal(compare(entry,report,{completedMembers:0}).nativeSenseOwnerComparison,'incomplete-web-index');
  assert.equal(compare(entry,await reader(undefined)).nativeSenseOwnerComparison,'unreported');
  for(const bad of [null,{...proof,count:-1},{count:1,sha256:'not-a-digest'}])
    await assert.rejects(reader(bad),/Invalid native sense owner comparison/);
  await assert.rejects(reader(proof,0),/Invalid native sense owner comparison/);
  const neutral={count:0,sha256:createHash('sha256').update('language\0\0').update(Buffer.alloc(32)).digest('hex')};
  const aliases=editionCoverage({...stat,searchKeyIndexes:{ordinary:[],redirects:{language:sha('alias')}}},
    await reader(neutral,0),[['aliases.wikblb']]);
  assert.deepEqual(aliases.webSenseOwners,neutral);
  assert.equal(aliases.nativeSenseOwnerComparison,'no-organized-senses');
});

test('paired definition run comparison catches changed glosses and link actions with unchanged keys and sections', async t=>{
  const dir=await mkdtemp(path.join(tmpdir(),'definition-runs-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const root=new URL('./testdata/ruby/',import.meta.url);
  const payload=await readFile(new URL('payload01.bin',root));assert.equal(sha(payload),'2a96d866d3398b5fd3c9ad3a7e4856eeef73e61b23719d50e0693d98c1fc86dd');
  const entry=decode(payload,JSON.parse(await readFile(new URL('WITNESS_RESULT01.json',root))).metadata);
  const proof={count:3,sha256:'68cf85ed7ef06aa2b73547ece0e3b4a53ba794ce51cf85ad221926ae72135bd6'};
  const selected=sha('paired definition test');
  async function scan(proof,records=1) {
    const body=JSON.stringify({status:'passed',scan_complete:true,records,publication_manifest_sha256:selected,direct_definition_runs:proof});
    await writeFile(path.join(dir,'scan.json'),body);
    return nativeScan({sha:selected,count:String(records),summary:'scan.json',summarySha:sha(body)},selected,dir);
  }
  const reader=await scan(proof);
  function compare(e,report=reader,{decoded=1,completed=1,owner=e.language}={}) {
    const inventory={ordinary:[],redirects:{}};
    recordIndexSearchKeys(inventory,{metadata:{kind:'language',language:owner},rows:[{title:e.title}]},false,true);
    // Use the checkpoint's ordinary JSON representation; neither fonts, a
    // second viewport nor an alias lookup should contribute another record.
    const row=inventory.ordinary[0];
    row[4]=extendDefinitionRuns(JSON.parse(JSON.stringify(row[4])),e);
    return editionCoverage({members:1,completedMembers:completed,indexFailures:0,indexed:1,decoded,
      views:[0,0],searchKeyIndexes:inventory},report,[['languages/'+sha(owner)+'.wikblb']]);
  }
  const full=compare(entry);
  assert.deepEqual(full.webDefinitionRuns,proof);
  assert.equal(full.nativeDefinitionRunComparison,'matched');
  assert.equal(full.fullLayoutAtBothWidths,false);
  const defs=e=>e.sections.flatMap(s=>s.blocks.filter(b=>b.kind==='definition'));
  for (const change of [e=>{defs(e)[0].spans[0].text+='x';}, e=>{defs(e)[0].spans[0].target+='x';},
    e=>{defs(e)[0].spans[0].trail='x';},e=>{defs(e)[0].spans[0].target_fragment='section';},
    e=>{defs(e)[0].path='##';},e=>{[defs(e)[0].spans,defs(e)[1].spans]=[defs(e)[1].spans,defs(e)[0].spans];}]) {
    const e=structuredClone(entry);change(e);const altered=compare(e);
    assert.equal(altered.webDefinitionRuns.count,3);assert.equal(altered.nativeDefinitionRunComparison,'different');
    assert.equal(altered.readerReviewPending,true);
  }
  assert.equal(compare(entry,reader,{owner:entry.language+' '}).nativeDefinitionRunComparison,'different');
  assert.equal(compare(entry,await scan({...proof,count:4})).nativeDefinitionRunComparison,'different');
  assert.equal(compare(entry,reader,{decoded:0}).nativeDefinitionRunComparison,'incomplete-web-decode');
  assert.equal(compare(entry,reader,{completed:0}).nativeDefinitionRunComparison,'incomplete-web-index');
  assert.equal(compare(entry,await scan(undefined)).nativeDefinitionRunComparison,'unreported');
  await assert.rejects(scan(proof,0),/Invalid native definition run comparison/);
  // A neutral alias view has a real owner but no direct definitions. This
  // must not be mistaken for an empty edition (no views), or content parity.
  const neutral={count:0,sha256:createHash('sha256').update('language\0\0').update(Buffer.alloc(32)).digest('hex')};
  const empty=await scan(neutral,0);
  const inventory={ordinary:[],redirects:{language:'00'.repeat(32)}};
  const stat={members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[1,1],searchKeyIndexes:inventory};
  const result=editionCoverage(stat,empty,[['aliases.wikblb']]);
  assert.deepEqual(result.webDefinitionRuns,neutral);
  assert.equal(result.nativeDefinitionRunComparison,'no-direct-definitions');
  assert.equal(result.emptyCatalog,false);
  assert.equal(editionCoverage({...stat,members:0,completedMembers:0,indexed:0,decoded:0,views:[0,0],
    selectedStatus:'empty',searchKeyIndexes:{ordinary:[],redirects:{}}},empty,[]).nativeDefinitionRunComparison,'different');
  for(const p of [null,{...proof,count:-1},{...proof,count:false},{count:3,sha256:'bad'}])
    await assert.rejects(scan(p),/Invalid native definition run comparison/);
});

test('direct body destinations distinguish both original Serbian Writer members and misplaced IDs', async t => {
  const {americaFixture,oracle} = await import('./source-anchor-fixtures.mjs');
  const proof = {count:4,sha256:'02226c324bd947095e17da16f14e90e8d44ffcbb735eee3b404f50e92a1c348b'};
  const noIds = {count:0,sha256:'ee69d0ef9c8da67359750296196ea603b56a597648eed5e38aff421fb6812b2f'};
  const selected = sha('controlled source address comparison');
  const dir = await mkdtemp(path.join(tmpdir(),'address-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  async function report(proof) {
    const raw=JSON.stringify({scan_complete:true,status:'passed',records:1,publication_manifest_sha256:selected,direct_body_destinations:proof});
    await writeFile(path.join(dir,'summary.json'),raw);
    return nativeScan({sha:selected,count:'1',summary:'summary.json',summarySha:sha(raw)},selected,dir);
  }
  async function read(branch) {
    const {bytes,filename}=await americaFixture(branch);
    const source=new RawSource(new Blob([bytes])), index=await buildIndex(source);
    const member={id:'retained-test-member',name:filename,...index};
    const hit=exact(collections([member]),{context:member.id,title:oracle.title});
    const entry=await readEntry([member],hit,(_,row)=>source.read(row.offset,row.length));
    return {index,entry};
  }
  function compare({index,entry},scan,decoded=1) {
    const inventory={ordinary:[],redirects:{}};
    recordIndexSearchKeys(inventory,index,false,false,false,true);
    const row=inventory.ordinary[0];
    [,row[6]]=extendDirectBlockProofs(null,row[6],entry);
    return editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:1,decoded,views:[0,0],
      searchKeyIndexes:inventory},scan,[['languages/'+sha(index.metadata.language)+'.wikblb']]);
  }
  const next=await read('candidate'), old=await read('baseline'), current=await report(proof);
  const same=compare(next,current);
  assert.deepEqual(same.webBodyDestinations,proof);assert.equal(same.nativeBodyDestinationComparison,'matched');
  assert.equal(same.fullLayoutAtBothWidths,false);
  const before=compare(old,current);
  assert.deepEqual(before.webBodyDestinations,noIds);assert.equal(before.nativeBodyDestinationComparison,'different');
  assert.equal(before.readerReviewPending,true);
  assert.equal(compare(old,await report(noIds)).nativeBodyDestinationComparison,'no-direct-body-destinations');
  for(const change of [b=>b.reverse(), b=>{b[0].anchor=b[1].anchor;}, b=>{b[0].spans.at(-1).target+='#other';}]) {
    const entry=structuredClone(next.entry);change(entry.sections[10].blocks);
    const bad=compare({...next,entry},current);assert.equal(bad.webBodyDestinations.count,4);
    assert.equal(bad.nativeBodyDestinationComparison,'different');
  }
  assert.equal(compare(next,current,0).nativeBodyDestinationComparison,'incomplete-web-decode');
  assert.equal(compare(next,await report(undefined)).nativeBodyDestinationComparison,'unreported');
  await assert.rejects(report({...proof,count:-1}),/Invalid native body destination comparison/);
});

test('ordinary section destinations compare a retained native export with the original decoded payload', async t => {
  const root = new URL('./testdata/ruby/',import.meta.url);
  const [payload,meta] = await Promise.all([readFile(new URL('payload01.bin',root)),
    readFile(new URL('WITNESS_RESULT01.json',root),'utf8').then(JSON.parse)]);
  assert.equal(sha(payload),'2a96d866d3398b5fd3c9ad3a7e4856eeef73e61b23719d50e0693d98c1fc86dd');
  const entry=decode(payload,meta.metadata), heading=entry.language;
  const dir=await mkdtemp(path.join(tmpdir(),'edition-section-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  // Paired Python scan reads the authenticated native response. The manifest
  // here is a test selection, not the original 135-record language member.
  const selected=sha('section selection'), expected='07b28ea46a6c663f5b1bc70ab1e892d4f8ca761e9faa689cc882db727a0b915b';
  async function scan(extra) {
    const body=JSON.stringify({status:'passed',scan_complete:true,records:1,publication_manifest_sha256:selected,...extra});
    await writeFile(path.join(dir,'scan.json'),body);
    return nativeScan({sha:selected,count:'1',summary:'scan.json',summarySha:sha(body)},selected,dir);
  }
  const reader=await scan({section_destinations_sha256:expected});
  function compare(e,report=reader,owner=heading,decoded=1) {
    const inventory={ordinary:[],redirects:{}};
    recordIndexSearchKeys(inventory,{metadata:{kind:'language',language:owner},rows:[{title:e.title}]},true);
    const row=inventory.ordinary[0];
    row[3]=extendSectionDestinations(row[3],e);
    return editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:1,decoded,views:[0,0],
      searchKeyIndexes:inventory},report,[['languages/'+sha(owner)+'.wikblb']]);
  }
  const full=compare(entry);
  assert.equal(full.nativeSectionDestinationComparison,'matched');
  assert.equal(full.webSectionDestinationsSha256,expected);
  assert.equal(full.fullLayoutAtBothWidths,false); // decode parity is not a viewport result
  for(const mutate of [e=>e.sections[2].anchor='', e=>e.sections[2].anchor_fallback='',
      e=>e.sections[1].heading_content_destination='added', e=>e.title+=' ',
      e=>e.sections[1].title=e.sections[2].title,
      e=>{const [a,b]=e.sections.slice(1,3); [a.anchor,b.anchor]=[b.anchor,a.anchor];}]) {
    const changed=structuredClone(entry);mutate(changed);
    assert.equal(compare(changed).nativeSectionDestinationComparison,'different');
  }
  assert.equal(compare(entry,reader,heading+' ').nativeSectionDestinationComparison,'different');
  assert.equal(compare(entry,reader,heading,0).nativeSectionDestinationComparison,'incomplete-web-decode');
  assert.equal(compare(entry,await scan({})).nativeSectionDestinationComparison,'unreported');
  await assert.rejects(scan({section_destinations_sha256:'bad'}),/Invalid native section destination/);
});

test('a whole-edition language catalog comparison distinguishes identical keys under a changed member code', async t=>{
  const data=await readFile(new URL('../../android/app/src/test/resources/zh-geoyigsimjo-c06.wikblb',import.meta.url));
  assert.equal(sha(data),'d52e17c8ce2d72029d3eedd6f77ac0d09f665f4906bcd8a2405ecdb6d85f5291');
  const expected='f2c36930b752ed88c98d2c2d53a6d49ab8b4d81ffb759432b3e983b07f7a6fa3';
  const dir=await mkdtemp(path.join(tmpdir(),'catalog-code-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const generation=sha('controlled selection'), sourceHash=sha('controlled source');
  async function scan(extra){
    const raw=JSON.stringify({status:'passed',records:1,scan_complete:true,publication_manifest_sha256:generation,
      source_inventory_sha256:sourceHash,...extra});
    await writeFile(path.join(dir,'reader.json'),raw);
    return nativeScan({sha:generation,count:'1',summary:'reader.json',summarySha:sha(raw)},generation,dir,sourceHash);
  }
  const original=await buildIndex(new RawSource(new Blob([data])));
  const members=[['languages/'+sha('朝鮮語')+'.wikblb']];
  const bound=await scan({language_catalog_sha256:expected});
  function check(index,native=bound,overrides={}){
    const languageCatalog=[];
    recordLanguageMember(languageCatalog,index);
    recordLanguageMember(languageCatalog,{metadata:{kind:'alias'},rows:[{}]}); // no neutral pseudo-heading
    return editionCoverage({selectedStatus:'built',sourceInventorySha256:sourceHash,members:1,completedMembers:1,indexFailures:0,
      indexed:1,decoded:0,views:[0,0],languageCatalog,...overrides},native,members);
  }
  assert.equal(check(original).nativeLanguageCatalogComparison,'matched');
  assert.equal(check(original).fullLayoutAtBothWidths,false); // headers only, no browser result
  const changed=Buffer.from(data); assert.equal(changed.subarray(9,12).toString(),'ko\0');
  changed.write('ja',9);
  const wrong=await buildIndex(new RawSource(new Blob([changed])));
  assert.deepEqual(wrong.rows,original.rows);
  assert.deepEqual(wrong.metadata,{...original.metadata,language_code:'ja'});
  assert.equal(check(wrong).nativeLanguageCatalogComparison,'different');
  assert.equal(check(wrong).readerReviewPending,true);
  assert.equal(check(original,bound,{indexFailures:1,completedMembers:0}).nativeLanguageCatalogComparison,'incomplete-web-index');
  assert.equal(check(original,await scan({})).nativeLanguageCatalogComparison,'unreported');
  await assert.rejects(scan({language_catalog_sha256:'bad'}),/catalog fingerprint/);
});

test('native neutral and multilingual key comparisons use the selected redirect directory', () => {
  const inventory = {ordinary:[],redirects:{}};
  const members = [['aliases.wikblb']];
  recordIndexSearchKeys(inventory,{metadata:{kind:'alias'},rows:['A','a'].map(title=>({title,source_kind:'language'}))});
  function compare(hash) {
    return editionCoverage({searchKeyIndexes:inventory,members:members.length,completedMembers:members.length,indexFailures:0,
      indexed:members.length+1,decoded:0,views:[0,0]}, {nativeComparison:'matched',nativeDistinctDestinations:2,
      nativeSearchKeysSha256:hash},members);
  }
  assert.equal(compare('2eec5f1400e88ca6189368acf250f8203d34d814c2a937a5385cf22b8c35a824').nativeSearchKeyComparison,'matched');
  for (const [language,title] of [['\u{10000}','c'],['\uf900','k']]) {
    members.push(['languages/'+sha(language)+'.wikblb']);
    recordIndexSearchKeys(inventory,{metadata:{kind:'language',language},rows:[{title}]});
  }
  const hash = '5ea9bd948440c62bc91ac701ca8834b1b0b83d7faa4a1124812b154497ef12cc';
  assert.equal(compare(hash).nativeSearchKeyComparison,'matched');
  const canonical = members[1];
  members[1] = ['retired/'+canonical[0]];
  assert.equal(compare(hash).nativeSearchKeyComparison,'unselectable-native-member');
  assert.equal(compare(hash).webSearchKeysSha256,undefined);
  members[1] = canonical;
  inventory.redirects.supplemental = inventory.redirects.language;
  assert.equal(compare(hash).nativeSearchKeyComparison,'unselectable-redirect-kind');
});

test('a completed Web scan with an unselectable file cannot corroborate a native edition count', () => {
  const native = {nativeComparison:'matched', nativeScanStatus:'passed', nativeDistinctDestinations:2};
  const stat = {selectedStatus:'built', members:2, completedMembers:2, indexFailures:0, indexed:2, decoded:2, views:[2,2]};
  const hash = sha('Pol');
  for (const name of [`languages/${hash}.wikblb.xz`, 'sign-gloss.wikblb', 'legacy/aliases.wikblb',
      'custom.wikblb.xz', `languages/${hash.toUpperCase()}.wikblb`]) {
    const members = [['aliases.wikblb'], [name]];
    const result = editionCoverage(stat, native, members);
    assert.equal(result.fullLayoutAtBothWidths, true);
    if (name === `languages/${hash}.wikblb.xz` || name === 'sign-gloss.wikblb') {
      assert.equal(result.nativeComparison, 'matched');
      assert.equal(result.storedRecordsMinusNativeDestinations, 0);
    } else {
      assert.equal(result.nativeComparison, 'unselectable-native-member');
      assert.equal(result.nativeUnselectableMember, name);
      assert.equal(Object.hasOwn(result, 'storedRecordsMinusNativeDestinations'), false);
    }
  }
});

test('layout resume rejects switched publication inputs and preserves missing journals', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-resume-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'edition'), out = path.join(dir, 'audit');
  await mkdir(root);
  await mkdir(out);
  const publication = JSON.stringify({...manifest, status:'empty', blobs:0, publication_files:{}});
  await writeFile(path.join(root, 'complete.json'), publication);
  const row = [edition, 'empty', root, sha(publication)];
  const inventory = 'edition\tstatus\toutput_directory\tcomplete_sha256\n' + row.join('\t') + '\n';
  const reader = 'edition\tselected_complete_sha256\trecords\n' + [edition, row[3], '0'].join('\t') + '\n';
  const list = path.join(dir, 'editions.tsv');
  await writeFile(list, inventory);
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), reader);
  const binding = {selected:[row], inventory:sha(inventory), reader:sha(reader)};
  const checkpoint = path.join(out, 'checkpoint.json');
  const prefix = 'previous edition\n';
  // The first empty journal is missing and the next journal lost a byte. Neither
  // can be repaired by starting a new run. No renderer or archive is required.
  const retained = prefix.slice(0,-1);
  await writeFile(path.join(out, 'editions.jsonl'), retained);
  const logs = {issues:{bytes:0, sha256:sha('')}, editions:{bytes:prefix.length, sha256:sha(prefix)}};
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  for (const [change, reason] of [
    [{selected:[[edition, 'empty', root, sha('older publication')]]}, /Resume edition input changed: selected/],
    [{inventory:sha(inventory + 'otherwiktionary\tunavailable\t-\t-\n')}, /Resume edition input changed: inventory/],
    [{reader:sha('older Reader table')}, /Resume edition input changed: reader/],
    [{}, /ENOENT.*issues\.jsonl/]
  ]) {
    const state = {binding:{...binding, ...change}, logs};
    const bytes = JSON.stringify({state, sha256:sha(JSON.stringify(state))});
    await writeFile(checkpoint, bytes);
    await assert.rejects(promisify(execFile)(process.execPath, [script, list, out, edition, '--resume']),
      error => error.code === 1 && reason.test(error.stderr));
    assert.equal(await readFile(checkpoint,'utf8'), bytes);
    assert.equal(await readFile(path.join(out, 'editions.jsonl'),'utf8'), retained);
    assert.deepEqual((await readdir(out)).sort(), ['checkpoint.json','editions.jsonl']);
  }
});

test('layout refuses an unfinished physical root before admitting fresh or resumed work', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-marker-'));
  t.after(() => rm(dir, {recursive: true, force: true}));
  const root = path.join(dir, 'edition'), out = path.join(dir, 'audit');
  await mkdir(root);
  await mkdir(out);
  const bytes = JSON.stringify({...manifest, status:'empty', blobs:0,
    publication_files:{'languages.tsv': files['languages.tsv']}});
  await writeFile(path.join(root, 'languages.tsv'), 'heading\n');
  await writeFile(path.join(root, 'complete.json'), bytes);
  const inventory = path.join(dir, 'inventory.tsv');
  await writeFile(inventory, 'edition\tstatus\toutput_directory\tcomplete_sha256\n' +
    [edition, 'empty', root, sha(bytes)].join('\t') + '\n');
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), 'edition\tselected_complete_sha256\trecords\n');
  await writeFile(path.join(out, 'editions.jsonl'), 'retained\n');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  const marker = path.join(root, '.incomplete');
  for (const [createMarker, flags] of [
    [() => writeFile(marker, ''), []],
    [() => symlink('missing-target', marker), ['--resume']]
  ]) {
    await createMarker();
    await assert.rejects(promisify(execFile)(process.execPath, [script, inventory, out, edition, ...flags]),
      error => error.code === 1 && /Unfinished publication/.test(error.stderr));
    assert.deepEqual(await readdir(out), ['editions.jsonl']);
    assert.equal(await readFile(path.join(out, 'editions.jsonl'), 'utf8'), 'retained\n');
    await rm(marker);
  }
});

test('layout binds declared catalogue and coverage bytes even when sizes and blob counts agree', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-metadata-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const metadata = {'languages.tsv':'heading\n', 'page-coverage.json':'{"pages_seen":2}\n',
    'namespace-coverage.json':'{"version":1}\n'};
  const inventory = {...files};
  for (const [name, contents] of Object.entries(metadata)) {
    await writeFile(path.join(dir, name), contents);
    inventory[name] = {size:Buffer.byteLength(contents), sha256:sha(contents)};
  }
  const bytes = JSON.stringify({...manifest, publication_files:inventory});
  await writeFile(path.join(dir, 'complete.json'), bytes);
  const verify = () => verifyPublicationMetadata(dir, edition, 'built', sha(bytes));
  const expected = Object.keys(metadata);
  assert.deepEqual(await verify(), expected);
  for (const [name, contents] of Object.entries(metadata)) {
    const file = path.join(dir, name);
    await writeFile(file, contents.slice(0,-1) + ' ');
    await assert.rejects(verify, error => error.message.includes('Publication metadata differs') && error.message.includes(name));
    await rm(file);
    await assert.rejects(verify, {code:'ENOENT'});
    await writeFile(file, contents);
  }
  assert.deepEqual(await verify(), expected);
  const legacy = JSON.stringify({...manifest, publication_files:{'aliases.wikblb.xz': files['aliases.wikblb.xz']}});
  await writeFile(path.join(dir, 'complete.json'), legacy);
  assert.deepEqual(await verifyPublicationMetadata(dir, edition, 'built', sha(legacy)), []);
});

test('resume matches credited compressed member bytes without opening failed or future members', async () => {
  const root = fileURLToPath(new URL('../../android/app/src/androidTest/assets/', import.meta.url));
  const name = 'af-aliases.wikblb.xz';
  const expected = {size:3100, sha256:'06f33dd2749511ea03cac4efe3814590cfbb91415ce66aa613007302ce993845'};
  const inventory = [['failed.wikblb', null], [name, expected], ['future.wikblb', null]];
  const credit = new Set([name]);
  await verifyCreditedMembers(root, inventory, credit, 2, null);
  await verifyCreditedMembers(root, inventory, credit, 1, {member:name});
  await assert.rejects(verifyCreditedMembers(root, inventory, credit, 1, null), /outside the committed inventory prefix/);
  await assert.rejects(verifyCreditedMembers(root, inventory, new Set(), 1, {member:name}), /Active member missing/);
});

test('resume refuses a replaced payload before reusing partial or completed edition results', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-credit-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'edition'), out = path.join(dir, 'audit');
  await mkdir(root);
  await mkdir(out);
  const publication = JSON.stringify(manifest);
  const selectedSha = sha(publication);
  const row = [edition, 'built', root, selectedSha];
  await writeFile(path.join(root, 'complete.json'), publication);
  await writeFile(path.join(root, 'languages.tsv'), 'heading\n');
  const member = 'aliases.wikblb.xz';
  await writeFile(path.join(root, member), 'two'); // Same length as the selected "one".
  const inventory = 'edition\tstatus\toutput_directory\tcomplete_sha256\n' + row.join('\t') + '\n';
  const reader = 'edition\tselected_complete_sha256\trecords\n';
  const list = path.join(dir, 'inventory.tsv');
  await writeFile(list, inventory);
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), reader);
  const binding = {selected:[row], inventory:sha(inventory), reader:sha(reader)};
  const stat = {edition, completeHash:selectedSha, completedMembers:1, indexFailures:0, samples:[],
    indexed:2,decoded:2,views:[2,2],layout:[{width:1000},{width:640}]};
  const checkpoint = path.join(out, 'checkpoint.json');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  const progress = [0, 1].map(ordinal => JSON.stringify({edition, member, ordinal, completeHash:selectedSha}) + '\n').join('');
  for (const position of ['between-members', 'after-edition', 'missing-credit', 'switched-summary']) {
    const finished = position === 'after-edition' || position === 'switched-summary';
    const recorded = position === 'switched-summary' ? {...stat, completeHash:sha('previous generation')} : stat;
    const prefixes = {issues:'', progress:position === 'missing-credit' ? '' : progress,
      editions:finished ? JSON.stringify(recorded) + '\n' : ''};
    const logs = {};
    for (const [name, prefix] of Object.entries(prefixes)) {
      logs[name] = {bytes:Buffer.byteLength(prefix), sha256:sha(prefix)};
      await writeFile(path.join(out, name + '.jsonl'), prefix + 'uncommitted tail');
    }
    const state = {binding, logs, editionIndex:finished ? 1 : 0, stat:finished ? null : stat,
      nextMember:finished ? 0 : 1, activeMember:null};
    const sealed = JSON.stringify({state, sha256:sha(JSON.stringify(state))});
    await writeFile(checkpoint, sealed);
    const diagnostic = {
      'between-members': /Credited publication member differs/,
      'after-edition': /Credited publication member differs/,
      'missing-credit': /Committed progress count differs/,
      'switched-summary': /Committed edition generation differs/
    }[position];
    await assert.rejects(promisify(execFile)(process.execPath, [script, list, out, edition, '--resume']),
      error => error.code === 1 && diagnostic.test(error.stderr));
    assert.equal(await readFile(checkpoint, 'utf8'), sealed);
    for (const [name, prefix] of Object.entries(prefixes))
      assert.equal(await readFile(path.join(out, name + '.jsonl'), 'utf8'), prefix + 'uncommitted tail');
  }
});

test('audit output stays outside physical edition roots reached through inventory aliases', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-output-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const actual = path.join(dir, 'editions'), alias = path.join(dir, 'library');
  const current = path.join(actual, 'selected'), other = path.join(actual, 'other');
  const nested = path.join(other, 'languages'), sibling = path.join(actual, 'selected-sibling');
  await mkdir(current, {recursive:true});
  await mkdir(nested, {recursive:true});
  await mkdir(sibling);
  await symlink(actual, alias);
  const bytes = JSON.stringify({...manifest, status:'empty', blobs:0, publication_files:{}});
  for (const root of [current, other]) await writeFile(path.join(root, 'complete.json'), bytes);
  const rows = [
    [edition, 'empty', path.join(alias, 'selected'), sha(bytes)],
    ['otherwiktionary', 'empty', path.join(alias, 'other'), sha(bytes)],
    ['missingwiktionary', 'empty', path.join(dir, 'absent'), sha(bytes)]
  ];
  const list = path.join(dir, 'inventory.tsv');
  await writeFile(list, 'edition\tstatus\toutput_directory\tcomplete_sha256\n' + rows.map(row => row.join('\t')).join('\n') + '\n');
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), 'edition\tselected_complete_sha256\trecords\n');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  const run = (out, ...flags) => promisify(execFile)(process.execPath, [script, list, out, edition, ...flags]);
  await assert.rejects(run(current, '--resume'), error => error.code === 1 && /Output inside edition/.test(error.stderr));
  await assert.rejects(run(nested), error => error.code === 1 && /Output inside edition/.test(error.stderr));
  await assert.rejects(run(sibling, '--resume'), error => error.code === 1 && /ENOENT.*checkpoint\.json/.test(error.stderr));
  assert.deepEqual(await readdir(current), ['complete.json']);
  assert.deepEqual(await readdir(nested), []);
  assert.deepEqual(await readdir(sibling), []);
});

test('whole-edition inventory gives each literal blob path one storage representation', () => {
  const raw = 'languages/\uFEFFentry.wikblb', packed = raw + '.xz';
  const expected = files['aliases.wikblb.xz'];
  function select(names) {
    const entries = names.map(name => [name, expected]);
    const bytes = JSON.stringify({...manifest, blobs:names.length, publication_files:Object.fromEntries(entries)});
    return publicationMembers(bytes, edition, 'built', sha(bytes)).map(([name]) => name);
  }
  assert.deepEqual(select([raw]), [raw]);
  assert.deepEqual(select([packed, 'other/\uFEFFentry.wikblb']), [packed, 'other/\uFEFFentry.wikblb']);
  assert.deepEqual(select([raw, 'languages/entry.wikblb.xz']), [raw, 'languages/entry.wikblb.xz']);
  for (const names of [[raw, packed], [packed, raw]])
    assert.throws(() => select(names), /both dictionary representations/);
  for (const alias of ['./' + raw, raw.replace('/', '//'), raw.replace('/', '/sub/../')])
    assert.throws(() => select([packed, alias]), /Invalid publication member path/);
});

test('Web resume refuses an unlisted representation before opening the audit checkpoint', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-twin-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'edition'), out = path.join(dir, 'audit');
  await mkdir(root);
  await mkdir(out);
  const packed = 'aliases.wikblb.xz', raw = path.join(root, 'aliases.wikblb');
  const bytes = JSON.stringify({...manifest, publication_files:{[packed]: files[packed]}});
  await writeFile(path.join(root, 'complete.json'), bytes);
  await writeFile(path.join(root, packed), 'one');
  const list = path.join(dir, 'inventory.tsv');
  await writeFile(list, 'edition\tstatus\toutput_directory\tcomplete_sha256\n' +
    [edition, 'built', root, sha(bytes)].join('\t') + '\n');
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), 'edition\tselected_complete_sha256\trecords\n');
  const journal = path.join(out, 'editions.jsonl');
  await writeFile(journal, 'retained\n');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  const resume = () => promisify(execFile)(process.execPath, [script, list, out, edition, '--resume']);
  for (const create of [() => writeFile(raw, 'two'), () => symlink('absent', raw)]) {
    await create();
    await assert.rejects(resume, error => error.code === 1 && /Unlisted dictionary representation: .*aliases\.wikblb/.test(error.stderr));
    await rm(raw);
  }
  await assert.rejects(resume, error => error.code === 1 && /ENOENT.*checkpoint\.json/.test(error.stderr));
  assert.deepEqual(await readdir(out), ['editions.jsonl']);
  assert.equal(await readFile(journal, 'utf8'), 'retained\n');
});

test('empty Web selection authenticates exactly the Reader catalogue header', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'edition-empty-catalog-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  const catalog = path.join(root, 'languages.tsv');
  async function select(contents) {
    const publication_files = contents === undefined ? {} :
      {'languages.tsv': {size:Buffer.byteLength(contents), sha256:sha(contents)}};
    const bytes = JSON.stringify({...manifest, status:'empty', blobs:0, publication_files});
    await writeFile(path.join(root, 'complete.json'), bytes);
    return verifyPublicationMetadata(root, edition, 'empty', sha(bytes));
  }
  assert.deepEqual(await select(), []);
  for (const header of ['heading', 'heading\n']) {
    await writeFile(catalog, header);
    assert.deepEqual(await select(header), ['languages.tsv']);
    await assert.rejects(select(), /unlisted language catalog/);
  }
  for (const contents of ['', 'heading\r\n', 'heading\n\n', 'heading\n\uFEFF\n']) {
    await writeFile(catalog, contents);
    await assert.rejects(select(contents), /header-only language catalog/);
  }
  await writeFile(catalog, 'headin?\n');
  await assert.rejects(select('heading\n'), /Publication metadata differs/);
});

test('Web resume withholds empty edition credit for a retained dictionary member', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-empty-member-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'edition'), out = path.join(dir, 'audit');
  const languages = path.join(root, 'languages');
  await mkdir(languages, {recursive:true});
  await mkdir(out);
  const bytes = JSON.stringify({...manifest, status:'empty', blobs:0, publication_files:{}});
  await writeFile(path.join(root, 'complete.json'), bytes);
  const inventory = path.join(dir, 'editions.tsv');
  await writeFile(inventory, 'edition\tstatus\toutput_directory\tcomplete_sha256\n' +
    [edition, 'empty', root, sha(bytes)].join('\t') + '\n');
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), 'edition\tselected_complete_sha256\trecords\n');
  const journal = path.join(out, 'editions.jsonl');
  await writeFile(journal, 'retained\n');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  const resume = () => promisify(execFile)(process.execPath, [script, inventory, out, edition, '--resume']);
  for (const member of [path.join(root, 'aliases.wikblb'), path.join(languages, 'a'.repeat(64) + '.wikblb.xz')]) {
    await writeFile(member, '');
    await assert.rejects(resume, error => error.code === 1 &&
      error.stderr.includes('Empty publication contains a dictionary member: ' + member));
    await rm(member);
  }
  await assert.rejects(resume, error => error.code === 1 && /ENOENT.*checkpoint\.json/.test(error.stderr));
  assert.deepEqual(await readdir(out), ['editions.jsonl']);
  assert.equal(await readFile(journal, 'utf8'), 'retained\n');
});

test('Web refuses a compression partial even when its bytes are listed in a finished manifest', async t => {
  const root=await mkdtemp(path.join(tmpdir(),'edition-compression-partial-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  await mkdir(path.join(root,'languages'));
  const selected='aliases.wikblb.xz', original=files[selected];
  await writeFile(path.join(root,selected),'one');
  for (const name of ['fallback-pages.jsonl.gz.part','languages/candidate.wikblb.xz.part']) {
    const part=path.join(root,name);
    await writeFile(part,'unfinished');
    for(const declared of [false,true]) {
      const bytes=JSON.stringify({...manifest,publication_files:{
        [selected]:original,...(declared?{[name]:{size:10,sha256:sha('unfinished')}}:{})}});
      await writeFile(path.join(root,'complete.json'),bytes);
      await assert.rejects(verifyPublicationMetadata(root,edition,'built',sha(bytes)),/Unfinished publication compression/);
      assert.equal(await readFile(part,'utf8'),'unfinished');
    }
    await rm(part);
  }
  const bytes=JSON.stringify({...manifest,publication_files:{[selected]:original}});
  await writeFile(path.join(root,'complete.json'),bytes);
  assert.deepEqual(await verifyPublicationMetadata(root,edition,'built',sha(bytes)),[]);
});

test('built Web selection rejects a distinct dictionary omitted from Reader directories', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'edition-built-members-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  const languages = path.join(root, 'languages');
  await mkdir(languages);
  const name = 'aliases.wikblb.xz';
  const bytes = JSON.stringify({...manifest, publication_files:{[name]: files[name]}});
  await writeFile(path.join(root, 'complete.json'), bytes);
  await writeFile(path.join(root, name), 'one');
  const verify = () => verifyPublicationMetadata(root, edition, 'built', sha(bytes));
  assert.deepEqual(await verify(), []);
  for (const extra of ['thesaurus.wikblb.xz', 'languages/' + '9'.repeat(64) + '.wikblb']) {
    const member = path.join(root, extra);
    await writeFile(member, 'two');
    await assert.rejects(verify, error => error.message.includes('Unlisted dictionary member: ' + extra));
    await rm(member);
  }
  assert.deepEqual(await verify(), []);
});

test('the file-backed Blob admitted by the layout audit supplies the original indexed record', async () => {
  const {openSource} = await import('./xz.js');
  const {buildIndex} = await import('./blob.js');
  const root = fileURLToPath(new URL('testdata/de-tiff/', import.meta.url));
  // Bounds and digests from the two original German-edition Writer outputs.
  const rows = [
    ['p3289.wikblb', 25824, 'ca4bdbbdbac2c17d96610f0a34b7d75206b38a75306364f34898a8c687b734e0', 'kakophonisch', 36, 25788],
    ['p519864.wikblb', 8982, '217f02b706024d06687f47cad03824ddfc474ea2a7f65688a4aac6a11fc013ec', 'vit som ett lakan', 43, 8939]
  ];
  for (const [name, size, sha256, title, offset, length] of rows) {
    await assert.rejects(verifiedPublicationBlob(root, name, {size, sha256:'0'.repeat(64)}), /member digest differs/);
    const blob = await verifiedPublicationBlob(root, name, {size, sha256});
    const source = await openSource(blob);
    const index = await buildIndex(source);
    assert.deepEqual(index.rows.map(row => [row.title, row.offset, row.length]), [[title, offset, length]]);
    assert.deepEqual(await source.read(offset, 4), new TextEncoder().encode('DPRM'));
  }
});

test('layout resume refuses linked publication files before opening its journal', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-physical-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'edition'), out = path.join(dir, 'audit');
  await mkdir(root);
  await mkdir(out);
  const name = 'aliases.wikblb', expected = {size:3, sha256:sha('one')};
  const bytes = JSON.stringify({...manifest, publication_files:{[name]:expected}});
  const complete = path.join(root, 'complete.json'), member = path.join(root, name);
  await writeFile(path.join(root, 'selected-manifest'), bytes);
  await writeFile(path.join(root, 'selected-bytes'), 'one');
  const list = path.join(dir, 'editions.tsv');
  await writeFile(list, 'edition\tstatus\toutput_directory\tcomplete_sha256\n' +
    [edition, 'built', root, sha(bytes)].join('\t') + '\n');
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), 'edition\tselected_complete_sha256\trecords\n');
  const journal = path.join(out, 'editions.jsonl');
  await writeFile(journal, 'retained\n');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  const resume = () => promisify(execFile)(process.execPath, [script, list, out, edition, '--resume']);
  await symlink('selected-manifest', complete);
  await assert.rejects(resume, error => error.code === 1 && /ELOOP.*complete\.json/.test(error.stderr));
  await rm(complete);
  await writeFile(complete, bytes);
  await symlink('selected-bytes', member);
  await assert.rejects(resume, error => error.code === 1 && /Expected regular publication file: aliases\.wikblb/.test(error.stderr));
  await assert.rejects(verifiedPublicationBlob(root, name, expected), /Expected regular publication file/);
  await assert.rejects(verifyCreditedMembers(root, [[name, expected]], new Set([name]), 1, null),
    error => error.message === 'Expected regular publication file: '+member);
  await rm(member);
  await writeFile(member, 'one');
  await assert.rejects(resume, error => error.code === 1 && /ENOENT.*checkpoint\.json/.test(error.stderr));
  assert.deepEqual(await readdir(out), ['editions.jsonl']);
  assert.equal(await readFile(journal, 'utf8'), 'retained\n');
});

test('resume binds external figure and scroll evidence before consuming saved progress', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-review-source-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const root = path.join(dir, 'selected'), witnessRoot = path.join(dir, 'witness'), out = path.join(dir, 'audit');
  for (const directory of [root, witnessRoot, out]) await mkdir(directory);
  const whole = JSON.stringify({...manifest, status:'empty', blobs:0, publication_files:{}});
  const other = 'witnesswiktionary', name = 'aliases.wikblb';
  const payload = dictionaryBlob(8, []);
  const replaced = Buffer.from(payload); replaced[replaced.length-1] ^= 1;
  const source = JSON.stringify({...manifest, edition:other, publication_files:{[name]:{size:payload.length, sha256:sha(payload)}}});
  await writeFile(path.join(root, 'complete.json'), whole);
  await writeFile(path.join(witnessRoot, 'complete.json'), source);
  const row = [edition, 'empty', root, sha(whole)], witnessRow = [other, 'built', witnessRoot, sha(source)];
  const list = path.join(dir, 'editions.tsv');
  const inventory = 'edition\tstatus\toutput_directory\tcomplete_sha256\n' + [row, witnessRow].map(r=>r.join('\t')).join('\n') + '\n';
  const reader = 'edition\tselected_complete_sha256\trecords\n';
  await writeFile(list, inventory);
  await writeFile(path.join(dir, 'local-edition-reader-checks.tsv'), reader);
  const journal = path.join(out, 'editions.jsonl'), checkpoint = path.join(out, 'checkpoint.json');
  await writeFile(journal, 'retained measurements\n');
  const file = path.join(witnessRoot, name), marker = path.join(witnessRoot, '.incomplete');
  const script = fileURLToPath(new URL('./check-edition-layout.mjs', import.meta.url));
  const config = path.join(dir, 'review.json');
  const figure = {edition:other, completeSha256:sha(source), member:name, title:'example'};
  const scroll = [{edition:other, completeHash:sha(source), members:{[name]:[{ordinal:0}]}}];
  for (const [flag, plan, committed] of [
    ['--figure-witness', figure, {witnessDigest:sha('figure')}],
    ['--scroll-review', scroll, {scrollDigest:sha('scroll')}]
  ]) {
    await writeFile(config, JSON.stringify(plan));
    const binding = {selected:[row], inventory:sha(inventory), reader:sha(reader),
      figureWitness:plan === figure ? figure : null, scrollCasesSha256:plan === scroll ? sha(JSON.stringify(scroll)) : null};
    const state = {binding, ...committed};
    const sealed = JSON.stringify({state, sha256:sha(JSON.stringify(state))});
    await writeFile(checkpoint, sealed);
    const resume = () => promisify(execFile)(process.execPath, [script, list, out, edition, '--resume', flag, config]);
    await writeFile(file, replaced);
    await assert.rejects(resume, error => error.code === 1 && /Publication member digest differs: aliases\.wikblb/.test(error.stderr));
    const pending = {binding};
    await writeFile(checkpoint, JSON.stringify({state:pending, sha256:sha(JSON.stringify(pending))}));
    await assert.rejects(resume, error => error.code === 1 && /ENOENT.*issues\.jsonl/.test(error.stderr));
    await writeFile(checkpoint, sealed);
    await writeFile(file, payload);
    await writeFile(marker, '');
    await assert.rejects(resume, error => error.code === 1 && /Unfinished publication/.test(error.stderr));
    await rm(marker);
    // An intact review source reaches the independent, deliberately missing journal.
    await assert.rejects(resume, error => error.code === 1 && /ENOENT.*issues\.jsonl/.test(error.stderr));
    assert.equal(await readFile(checkpoint, 'utf8'), sealed);
    assert.equal(await readFile(journal, 'utf8'), 'retained measurements\n');
  }
});

test('Web publication checks exact catalogue-to-member identity in both directions', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'edition-catalog-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  const heading = ' \uFEFFPol\u2028A\rB\t';
  const stem = 'languages/' + sha(heading) + '.wikblb';
  const catalog = path.join(root, 'languages.tsv');
  await mkdir(path.join(root, 'languages'));
  for (const name of [stem, stem + '.xz']) {
    await writeFile(path.join(root, name), '');
    for (const row of ['Pol', '', heading + '\nOther', heading, heading + '\n', heading + '\n' + heading]) {
      const data = 'heading\n' + row;
      await writeFile(catalog, data);
      const files = {'languages.tsv':{size:Buffer.byteLength(data), sha256:sha(data)}, [name]:{size:0, sha256:sha('')}};
      const bytes = JSON.stringify({...manifest, publication_files:files});
      await writeFile(path.join(root, 'complete.json'), bytes);
      const verify = () => verifyPublicationMetadata(root, edition, 'built', sha(bytes));
      if (row === heading || row === heading + '\n') assert.deepEqual(await verify(), ['languages.tsv']);
      else await assert.rejects(verify, /Language catalog and publication members differ|Invalid authenticated language inventory/);
    }
    await rm(path.join(root, name));
  }
});

test('publication rejects reordered heading bytes with unchanged member identities', () => {
  const headings=['A','\ue000','\u{10000}'];
  const members=headings.map(h=>['languages/'+sha(h)+'.wikblb',{}]);
  const check=values=>checkLanguageMembers(Buffer.from('heading\n'+values.join('\n')), members);
  check(headings);
  assert.throws(()=>check([...headings].sort()),/strict UTF-8 order/); // UTF-16 is not the writer's order.
  assert.throws(()=>check([...headings].reverse()),/strict UTF-8 order/);
});

test('Web edition index opens the retained Pol member selected by its catalogue and native lookup', async () => {
  const base = new URL('../tests/fixtures/', import.meta.url);
  const contract = JSON.parse(await readFile(new URL('bew-pisany-contract01.json', base)));
  const root = fileURLToPath(new URL('bew-pisany/', base));
  const catalog = await readFile(new URL(contract.catalogue.path, base));
  assert.equal(sha(catalog), contract.catalogue.sha256);
  const name = path.relative(root, fileURLToPath(new URL(contract.member.path, base)));
  const member = {size:contract.member.bytes, sha256:contract.member.sha256};
  checkLanguageMembers(catalog, [[name, member]]);
  const {index} = await openPublicationIndex(root, name, member);
  const expected = await readFile(new URL(contract.reference_response.path, base));
  assert.equal(sha(expected), contract.reference_response.sha256);
  const lookup = JSON.parse(expected);
  assert.equal(index.metadata.language, lookup.language);
  assert.deepEqual(index.rows.map(row => row.title), [lookup.query]);
});

test('three Chinese Writer members keep their native owners through collection search and reading', async () => {
  const data = new URL('../../android/app/src/test/resources/', import.meta.url);
  const members = [];
  const cases = [
    ['zh-tabiji-typed-ruby.wikblb', '5a674511ec65701532d90c002e9285d76dcbe806c050a488c463b79a24bfcce4', '日語', 'たびぢ'],
    ['zh-geoyigsimjo-c06.wikblb', 'd52e17c8ce2d72029d3eedd6f77ac0d09f665f4906bcd8a2405ecdb6d85f5291', '朝鮮語', '거익심조'],
    ['zh-cheng-khi-minimum229.wikblb', '8ace2c6c99c42a29e1fd49e78616873a9f107c58bd3782a58c2adea42dcea8e6', '泉漳話', 'chèng-khì']
  ];
  for (const [id, digest, heading] of cases) {
    const blob = await openAsBlob(new URL(id, data));
    assert.equal(sha(Buffer.from(await blob.arrayBuffer())), digest);
    const source = new RawSource(blob);
    members.push({id, source, name:'zhwiktionary-20261001-' + sha(heading) + '.wikblb', ...await buildIndex(source)});
  }
  // Swapping two names preserves the entire catalogue and its record count.
  const [first, second, third] = members;
  assert.throws(() => collections([{...first, name:second.name}, {...second, name:first.name}, third]), /compiled header/);
  const views = collections(members);
  const packed = await readFile(new URL('../tests/fixtures/zh-geoyigsimjo-reader.qz', import.meta.url));
  const exported = inflateSync(packed.subarray(4), {maxOutputLength:11926});
  assert.equal(exported.length, packed.readUInt32BE());
  assert.equal(sha(exported), '3632474a63b5c0969e3f8ea2535d68c73666a06f9aa7b9f03927790d8f64f577');
  const [native] = JSON.parse(exported).entries;
  assert.equal(native.title, '거익심조');
  for (const [id, , heading, title] of cases) {
    const hit = exact(views, {context:id, title});
    assert.deepEqual(search(views, title), [hit]);
    assert.deepEqual([hit.dictionary, hit.context, hit.title, hit.language], [id, id, title, heading]);
    const entry = await readEntry(members, hit, (owner, row) => owner.source.read(row.offset, row.length));
    assert.deepEqual([entry.title, entry.language, entry.navigation_context], [title, heading, id]);
    if (title === native.title) {
      assert.deepEqual([entry.kind, entry.language_code, entry.language], [native.kind, native.language_code, native.language]);
      assert.deepEqual(entry.sections.map(s => s.title), native.sections.map(s => s.title));
      const child = record => record.sections[1].blocks[0].spans[6].inline_box_group.spans[0];
      const action = span => [span.kind, span.text, span.target, span.language, span.tooltip];
      assert.deepEqual(action(child(entry)), action(child(native)));
    }
  }
});

test('publication indexing keeps an absent language code exclusive to the native Unclassified owner', async t => {
  // This original Writer24 output has an intentionally unverified owner.
  const retained=fileURLToPath(new URL('./testdata/or-audio/',import.meta.url));
  const {index}=await openPublicationIndex(retained,'3667.wikblb',{
    size:2021,sha256:'fa5327f158ffb72ba90b48b8233f693600c6351ed571726d6d425fc68b450057'});
  assert.deepEqual(index.metadata,{kind:'language',language:'Unclassified',language_code:''});
  assert.equal(index.rows.length,1);

  const dir=await mkdtemp(path.join(tmpdir(),'edition-unverified-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));await mkdir(path.join(dir,'languages'));
  for(const [heading,code,valid] of [
    ['Pol','pl',true],['Pol','',false],['unclassified','',false],['Unclassified ','',false],
    ['Multiple languages','mul',true],['Unclassified','',true],
  ]) {
    const bytes=dictionaryBlob(1,[['term',presentation()]],{language:heading,code});
    const member='languages/'+sha(heading)+'.wikblb';
    await writeFile(path.join(dir,member),bytes);
    const expected={size:bytes.length,sha256:sha(bytes)},stamps=new Map();
    // A correct file hash and the exact digest of the heading still don't
    // establish that the compiler's language assignment is a valid one.
    const result=openPublicationIndex(dir,member,expected,stamps);
    if(valid) {
      assert.equal((await result).index.metadata.language_code,code);
      assert.ok(stamps.has(member));
    } else {
      await assert.rejects(result,/Unclassified/);
      assert.equal(stamps.size,0);
      const loose=await buildIndex(new RawSource(new Blob([bytes])));
      assert.equal(loose.metadata.language,heading); // unbound format compatibility
    }
  }
});

test('Web edition index refuses an authenticated member with a different compiled owner', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'edition-header-'));
  t.after(() => rm(root, {recursive:true, force:true}));
  await mkdir(path.join(root, 'languages'));
  const languageMember = heading => 'languages/' + sha(heading) + '.wikblb';
  const cases = [
    {payload:dictionaryBlob(8, []), owner:'aliases.wikblb', others:['rhymes.wikblb', languageMember('Pol')], kind:'alias'},
    {payload:dictionaryBlob(1, [['example', presentation()]], {language:'Pol', code:'pl'}),
      owner:languageMember('Pol'), others:[languageMember('pol'), languageMember('Pol '), 'aliases.wikblb'], kind:'language'},
  ];
  for (const {payload, owner, others, kind} of cases) {
    const expected = {size:payload.length, sha256:sha(payload)};
    await writeFile(path.join(root, owner), payload);
    assert.equal((await openPublicationIndex(root, owner, expected)).index.metadata.kind, kind);
    for (const name of others) {
      await writeFile(path.join(root, name), payload);
      await assert.rejects(openPublicationIndex(root, name, expected), /does not match its compiled header/);
    }
  }
});

test('dated Manx source owners require direct records in each named language', async () => {
  const {reviewedLanguageRecords,reviewedMember,reviewedRecordCoverage} =
    await import('./check-edition-record-owners.mjs');
  const edition = 'gvwiktionary', pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  assert.equal(await reviewedLanguageRecords(edition, undefined), null);
  assert.equal(await reviewedLanguageRecords(edition, sha('another source generation')), null);
  assert.equal(await reviewedLanguageRecords('enwiktionary', pin), null);
  const records = await reviewedLanguageRecords(edition, pin);
  assert.equal(records.length, 155);
  assert.equal(new Set(records.map(r => r.title)).size, 94);
  const root = fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/', import.meta.url));
  const members = [];
  for (const [name,size,sha256] of [
    ['welsh.wikblb.xz',2984,'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae'],
    ['vietnamese.wikblb',3114,'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'],
    ['aliases.wikblb',309,'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c'],
  ]) {
    const {index} = await openPublicationIndex(root,name,{size,sha256});
    const id = index.metadata.language ?? 'aliases';
    const stem = index.metadata.language ? sha(id) : 'aliases';
    members.push({...index,id,name:edition+'-20261001-'+stem+'.wikblb'});
  }
  const [welsh,vietnamese,aliases] = members, views = collections(members);
  assert.equal(exact(views,{context:'Vietnamese',title:'car'}).dictionary,'Welsh');
  const matches = members.map(index => reviewedMember(records,index)).filter(Boolean);
  assert.equal(matches.length, 1);
  assert.ok(matches[0].present.includes('car'));
  assert.deepEqual(records.filter(r => r.title === 'car').map(r => r.heading).sort(), ['English','Welsh']);
  assert.equal(reviewedMember(records,vietnamese), null);
  assert.equal(reviewedMember(records,aliases), null);
  const partial = reviewedRecordCoverage(records,JSON.parse(JSON.stringify(matches)),false);
  assert.equal(partial.status,'incomplete-index');
  assert.equal(partial.matched,12);
  assert.equal(Object.hasOwn(partial,'missing'),false);
  // The same title in a sibling cannot fulfill an English record. A wrong
  // code in an otherwise identical header is a different diagnostic.
  const cars = records.filter(r => r.title === 'car');
  const wrongCode = reviewedMember(cars,{...welsh,metadata:{...welsh.metadata,language_code:'en'}});
  const mismatch = reviewedRecordCoverage(cars,[wrongCode],true);
  assert.equal(mismatch.matched,0);
  assert.deepEqual(mismatch.missing.map(r => [r.heading,r.reason,r.observedCode]),[
    ['Welsh','language-code','en'], ['English','missing-heading',undefined],
  ]);
  const welshCar = cars.filter(r => r.heading === 'Welsh');
  assert.equal(reviewedRecordCoverage(welshCar,matches,true).status,'matched');
  // This is the complete Welsh member, not a complete edition.
  const expectedWelsh = records.filter(r => r.heading === 'Welsh');
  const result = reviewedRecordCoverage(expectedWelsh,matches,true);
  assert.ok(result.missing.every(r => r.reason === 'missing-title'));
  assert.equal(result.status,'missing');
  assert.equal(result.expected,18);
  assert.deepEqual(result.missing.map(r => [r.title,r.pageId,r.revisionId]).sort(), [
    ['blodyn',2494,12935], ['ceffyl',2587,12967], ['dŵr',2938,13010],
    ['llaeth',2535,13111], ['llwynog',2649,13115], ['teisen',2503,13230],
  ]);
});

test('a generation-matched native direct-headword finding survives an equal physical count', async t => {
  const dir = await mkdtemp(path.join(tmpdir(),'native-direct-'));
  t.after(() => rm(dir,{recursive:true,force:true}));
  const selected = sha('selected generation'), sourceHash = sha('selected source');
  const finding = {language:'English',ordinary_keys:1,distinct_destinations:2};
  async function compare(findings, changes = {}) {
    const report = {records:3,publication_manifest_sha256:selected,source_inventory_sha256:sourceHash,
      status:'failed',scan_complete:true,language_destination_mismatches:findings,...changes};
    const raw = JSON.stringify(report);
    await writeFile(path.join(dir,'summary.json'),raw);
    const scan = await nativeScan({sha:selected,count:'3',summary:'summary.json',summarySha:sha(raw)},
      selected,dir,sourceHash);
    return editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:3,decoded:3,views:[3,3]},
      scan,[['languages/'+sha('English')+'.wikblb']]);
  }
  const result = await compare([finding]);
  assert.equal(result.storedRecordsMinusNativeDestinations,0);
  assert.equal(result.fullLayoutAtBothWidths,true);
  assert.deepEqual(result.nativeLanguageDestinationMismatches,[finding]);
  const stale = await compare([finding],{source_inventory_sha256:sha('previous source')});
  assert.equal(stale.nativeComparison,'unbound-native-sources');
  assert.equal(Object.hasOwn(stale,'nativeLanguageDestinationMismatches'),false);
  await assert.rejects(compare([finding],{status:'passed'}),/Invalid native language destination findings/);
  await assert.rejects(compare([{...finding,distinct_destinations:1}]),/Invalid native language destination count/);
});

async function manxSelection(data) {
  const {jobs} = JSON.parse(gunzipSync(await readFile(new URL('gv-current-figure/dumpstatus.json.gz',data))));
  const selection = ['metacurrentdump','pagetable','categorytable','categorylinkstable','pagepropstable',
    'redirecttable','sitestatstable','linktargettable','imagetable','imagelinkstable'];
  const edition = 'gvwiktionary', date = '20261001';
  const inputs = selection.flatMap(job => Object.entries(jobs[job].files).map(([name,info]) =>
    [edition,date,name,info.size,info.sha1]));
  const pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  return {edition,date,inputs,pin};
}

test('distinct XML IDs need not come from a producer index and cannot exceed its population', async t => {
  const root = await mkdtemp(path.join(tmpdir(),'xml-identity-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const source = sha('XML selection'), seal = sha('edition selection'), pin = sha('index selection');
  const counts = {inputPages:3,producerIndexSha256:pin};
  const census = {input_pages:3,namespace_rows:{0:2,10:1},namespaces_checked:false};
  async function compare(fields, paired=false, sourceHash=source) {
    const xml = {...census,...fields};
    const report = {publication_manifest_sha256:seal,source_inventory_sha256:source,status:'passed',
      records:0,scan_complete:true,source_xml_page_coverage:xml};
    if (paired) {
      report.producer_page_index = {...census,page_index_sha256:pin,redirect_rows:{},rows_without_source:{}};
      xml.matched_page_ids_index_sha256 = pin;
    }
    const bytes = JSON.stringify(report);
    await writeFile(path.join(root,'scan.json'),bytes);
    return nativeScan({sha:seal,count:'0',summary:'scan.json',summarySha:sha(bytes)},seal,root,sourceHash,undefined,counts);
  }
  for (const n of [0,2,3]) {
    const scan = await compare({distinct_page_id_rows:n});
    assert.equal(scan.nativeXmlDistinctPageIdRows,n);
    assert.equal(scan.nativeXmlPageIdsIndexSha256,undefined);
  }
  assert.equal((await compare({},true)).nativeXmlDistinctPageIdRows,undefined); // older report
  assert.equal((await compare({distinct_page_id_rows:3},true)).nativeXmlPageIdsIndexSha256,pin);
  for (const n of [true,null,-1,4,1.5])
    await assert.rejects(compare({distinct_page_id_rows:n}),/distinct page ID/);
  await assert.rejects(compare({distinct_page_id_rows:2},true),/distinct page ID/);
  assert.equal((await compare({distinct_page_id_rows:3},false,sha('other generation'))).nativeXmlDistinctPageIdRows,undefined);
});

test('whole-page and namespace claims agree with the independent Manx index even when totals balance', async t => {
  const data = new URL('../../compiler/tools/testdata/',import.meta.url);
  const dated = await readFile(new URL('gv-regional-proper-nouns/dated-page-index.tsv',data));
  const counts = new Map(), redirectRows = {};
  for (const line of dated.toString('utf8').trimEnd().split('\n')) {
    const fields = line.split('\t'), ns = Number(fields[9]);
    if (fields[3]) redirectRows[ns] = (redirectRows[ns] ?? 0) + 1;
    counts.set(ns,(counts.get(ns) ?? 0) + 1);
  }
  const {edition,date,inputs,pin} = await manxSelection(data);
  const root = await mkdtemp(path.join(tmpdir(),'dated-census-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  // This temporary metadata describes no compiled product. Vary the counters
  // and reseal them together, as a producer accounting defect could do.
  async function compare(values, namespaces = true, unavailable = 0, aliases, coverageFields={}) {
    const input_pages = [...values.values()].reduce((sum,n)=>sum+n,0);
    const manifest = {edition,date,status:'empty',blobs:0,input_pages,publication_files:{},build_inputs:{files:inputs}};
    async function put(name, value) {
      const bytes = Buffer.from(JSON.stringify(value));
      await writeFile(path.join(root,name),bytes);
      manifest.publication_files[name] = {size:bytes.length,sha256:sha(bytes)};
    }
    await put('page-coverage.json',{version:1,start_page:0,requested_limit:null,index_byte_offset:0,pages_seen:input_pages,
      expected_input_pages:input_pages,page_index_sha256:sha(dated),page_index_identity:{device_major:0,device_minor:1,inode:1,size:dated.length,mtime_ns:2},...coverageFields});
    if (namespaces) {
      const rows = [...values].map(([id,n])=>({id,name:id ? String(id) : '',kind:id ? null : 'language',
        input_rows:n,compile_only_rows:id ? n : 0,source_unavailable_rows:id ? 0 : unavailable,
        dispatched_rows:id ? 0 : n-unavailable,expanded_pages:id ? 0 : n-unavailable,fallback_pages:0,duplicate_rows:0}));
      manifest.namespace_coverage_report = 'namespace-coverage.json';
      manifest.namespace_coverage_totals = {input_rows:input_pages,compile_only_rows:input_pages-values.get(0),
        source_unavailable_rows:unavailable,dispatched_rows:values.get(0)-unavailable,expanded_pages:values.get(0)-unavailable,
        fallback_pages:0,duplicate_rows:0};
      if (aliases !== undefined) {
        for (const row of rows) row.alias_pages = row.id === 0 ? aliases : 0;
        manifest.namespace_coverage_totals.alias_pages = aliases;
      }
      await put(manifest.namespace_coverage_report,{version:1,namespaces:rows});
    }
    const body = JSON.stringify(manifest);
    await writeFile(path.join(root,'complete.json'),body);
    return verifyPublicationEvidence(root,edition,'empty',sha(body),pin,true);
  }
  const checked = {pageIndexSha256:sha(dated),inputPages:1560,namespacesChecked:true};
  assert.deepEqual((await compare(counts,false)).sourcePageCoverage,{...checked,namespacesChecked:false});
  const ranges={absolute_sum256:'b3e3227c5d5360428b9717ca2999cf1d6082746f7b6ca671a5b420d2e07d9aac'};
  const withRanges=extra=>compare(counts,true,0,undefined,{reviewed_text_ranges:ranges,...extra});
  assert.deepEqual((await withRanges()).producerIndexTextRanges,ranges);
  await assert.rejects(withRanges({page_index_sha256:undefined}),/Missing index digest/);
  await assert.rejects(withRanges({reviewed_text_ranges:{shape_sum256:ranges.absolute_sum256}}),/text ranges differ/);
  const evidence = await compare(counts);
  assert.deepEqual(evidence.sourcePageCoverage,checked);
  const selected = sha(await readFile(path.join(root,'complete.json')));
  async function compareXml(namespace_rows, options = {}, producer, inputPin = pin) {
    const report = {records:0,publication_manifest_sha256:selected,source_inventory_sha256:pin,status:'passed',
      scan_complete:true,producer_page_index:producer,source_xml_page_coverage:{input_pages:1560,namespaces_checked:true,namespace_rows,...options}};
    const body = JSON.stringify(report);
    await writeFile(path.join(root,'reader-summary.json'),body);
    return nativeScan({sha:selected,count:'0',summary:'reader-summary.json',summarySha:sha(body)},
      selected,root,inputPin,evidence.namespaceCoverageTotals,evidence.pageCounts);
  }
  const rows = Object.fromEntries(counts);
  const producer = {input_pages:1560,page_index_sha256:sha(dated),namespaces_checked:true,namespace_rows:rows,
    redirect_rows:redirectRows,rows_without_source:{}};
  const datedIdentities='50e29fc6a64b92abfbdf2bfc83fa327b0868403ac5d58850ace0c83efa5f02ad';
  const fullKeys={...producer,reviewed_page_identities_sha256:datedIdentities,reviewed_xml_main_redirects:4};
  assert.equal((await compareXml(rows,{},fullKeys)).nativeProducerPageIdentitiesSha256,datedIdentities);
  assert.equal((await compareXml(rows,{},producer)).nativeProducerPageIdentitiesSha256,undefined);
  await assert.rejects(compareXml(rows,{}, {...fullKeys,reviewed_page_identities_sha256:sha('other titles')}),/page identities differ/);
  await assert.rejects(compareXml(rows,{}, {...fullKeys,reviewed_xml_main_redirects:3}),/redirect count differs/);
  for (const [mode,proof] of Object.entries({
    absolute_sum256:'b3e3227c5d5360428b9717ca2999cf1d6082746f7b6ca671a5b420d2e07d9aac',
    shape_sum256:'92d46d597654f2d12f54d61fea674136538219e83d1e95a5187b81f99ee3863a'})) {
    assert.deepEqual((await compareXml(rows,{}, {...fullKeys,reviewed_text_ranges:{[mode]:proof}})).nativeProducerTextRanges,{[mode]:proof});
    for (const key of [mode==='shape_sum256'?'absolute_sum256':'shape_sum256','other'])
      await assert.rejects(compareXml(rows,{}, {...fullKeys,reviewed_text_ranges:{[key]:proof}}),/text ranges differ/);
  }
  const result = await compareXml(rows,{redirect_rows:redirectRows},producer);
  assert.equal(result.nativeProducerPageComparison,'matched-by-namespace');
  assert.equal(result.nativeProducerIndexSha256,sha(dated));
  assert.equal((await compareXml(rows)).nativeProducerIndexSha256,undefined);
  for (const change of [{page_index_sha256:sha('different')},{input_pages:1559},{namespaces_checked:false}])
    await assert.rejects(compareXml(rows,{}, {...producer,...change}), /Native producer page index differs/);
  await assert.rejects(compareXml(rows,{}, {...producer,rows_without_source:{0:1}}), /source availability differs/);
  await assert.rejects(compareXml(rows,{}, {...producer,rows_without_source:{999:1}}), /Invalid producer index subset/);
  await assert.rejects(compareXml(rows,{}, {...producer,redirect_rows:{...redirectRows,2:28}}), /differs from reviewed source index/);
  await assert.rejects(compareXml(rows,{redirect_rows:{...redirectRows,2:28}},producer), /Producer redirect census differs from selected XML/);
  // Counts alone never attest XML membership. Bind a new Reader claim to the
  // exact sealed physical producer index, not just another index with 1560 rows.
  const ids = {matched_page_ids_index_sha256:sha(dated)};
  assert.equal(result.nativeXmlPageIdsIndexSha256,undefined);
  assert.equal((await compareXml(rows,ids,producer)).nativeXmlPageIdsIndexSha256,sha(dated));
  await assert.rejects(compareXml(rows,ids),/XML page IDs not matched/);
  for (const bad of [null, true, 'broken', sha('different index with equal counts')])
    await assert.rejects(compareXml(rows,{matched_page_ids_index_sha256:bad},producer),/XML page IDs not matched/);
  const stale = await compareXml(rows,ids,producer,sha('another discovery'));
  assert.equal(stale.nativeXmlPageIdsIndexSha256,undefined);
  assert.equal(stale.nativeProducerPageComparison,undefined);
  assert.equal((await compareXml(rows,ids,producer)).nativeXmlIndexedRevisionRows,undefined);
  for(const n of [0,1,1559,1560])
    assert.equal((await compareXml(rows,{...ids,matched_revision_id_rows:n},producer)).nativeXmlIndexedRevisionRows,n);
  for(const bad of [true,null,'1560',1561,-1,0.5])
    await assert.rejects(compareXml(rows,{...ids,matched_revision_id_rows:bad},producer),/revision identity comparison/);
  await assert.rejects(compareXml(rows,{matched_revision_id_rows:1560},producer),/revision identity comparison/);
  assert.equal((await compareXml(rows,{...ids,matched_revision_id_rows:1560},producer,sha('another discovery')))
    .nativeXmlIndexedRevisionRows,undefined);
  const available = {...ids,source_availability:{0:[613,0]},matched_source_availability_rows:613};
  assert.equal((await compareXml(rows,available,producer)).nativeXmlIndexedAvailabilityRows,613);
  const partial = {...available,matched_revision_id_rows:17,matched_revision_sha1_rows:17};
  assert.equal((await compareXml(rows,partial,producer)).nativeXmlMatchedRevisionSha1Rows,17);
  await assert.rejects(compareXml(rows,{...partial,matched_revision_sha1_rows:18},producer),/exceed matched revision IDs/);
  await assert.rejects(compareXml(rows,{...ids,source_availability:{},matched_source_availability_rows:0},producer),/lost verified main wikitext bodies/);
  assert.equal((await compareXml(rows,{...ids,source_availability:{0:[613,0]}},producer)).nativeXmlIndexedAvailabilityRows,undefined);
  for (const proof of [{...available,matched_source_availability_rows:614},{...available,matched_source_availability_rows:true},
    {source_availability:available.source_availability,matched_source_availability_rows:613},{...ids,matched_source_availability_rows:0}])
    await assert.rejects(compareXml(rows,proof,producer),/source availability not matched to individual producer pages/);
  // Sizes are measured on a subset of stored, revision-matched XML rows.
  // A legacy receipt has neither this comparison nor an implied zero.
  const sizes={...available,matched_revision_id_rows:1200,matched_revision_size_rows:580};
  const sizedIndex={...producer,revision_size_proof_rows:1434};
  const models={...sizes,matched_content_model_rows:1180};
  assert.equal((await compareXml(rows,models,sizedIndex)).nativeXmlMatchedContentModelRows,1180);
  assert.equal((await compareXml(rows,sizes,sizedIndex)).nativeXmlMatchedContentModelRows,undefined);
  assert.equal((await compareXml(rows,models,sizedIndex,sha('another generation'))).nativeXmlMatchedContentModelRows,undefined);
  for (const bad of [true,null,0,579,1201,-1,0.5])
    await assert.rejects(compareXml(rows,{...models,matched_content_model_rows:bad},sizedIndex),/content model comparison/);
  await assert.rejects(compareXml(rows,{...ids,matched_content_model_rows:0},producer),/content model comparison/);
  await assert.rejects(compareXml(rows,{...partial,matched_content_model_rows:16},producer),/content model comparison/);
  const timed={...models,matched_revision_timestamp_rows:1180};
  assert.equal((await compareXml(rows,timed,sizedIndex)).nativeXmlMatchedRevisionTimestampRows,1180);
  assert.equal((await compareXml(rows,models,sizedIndex)).nativeXmlMatchedRevisionTimestampRows,undefined);
  for (const bad of [true,0,1179,1181,null])
    await assert.rejects(compareXml(rows,{...timed,matched_revision_timestamp_rows:bad},sizedIndex),/timestamp comparison/);
  await assert.rejects(compareXml(rows,{...sizes,matched_revision_timestamp_rows:0},sizedIndex),/timestamp comparison/);
  const attributed={...timed,matched_revision_contributor_rows:1180};
  assert.equal((await compareXml(rows,attributed,sizedIndex)).nativeXmlMatchedRevisionContributorRows,1180);
  assert.equal((await compareXml(rows,timed,sizedIndex)).nativeXmlMatchedRevisionContributorRows,undefined);
  assert.equal((await compareXml(rows,attributed,sizedIndex,sha('other generation'))).nativeXmlMatchedRevisionContributorRows,undefined);
  for(const bad of [true,1179,1181,null])
    await assert.rejects(compareXml(rows,{...timed,matched_revision_contributor_rows:bad},sizedIndex),/contributor comparison/);
  await assert.rejects(compareXml(rows,{...models,matched_revision_contributor_rows:1180},sizedIndex),/contributor comparison/);
  const mixed={...models,matched_non_wikitext_availability_rows:600};
  assert.equal((await compareXml(rows,mixed,sizedIndex)).nativeXmlNonWikitextAvailabilityRows,600);
  for (const change of [{matched_non_wikitext_availability_rows:601},{matched_non_wikitext_availability_rows:true},
                        {matched_content_model_rows:1179}])
    await assert.rejects(compareXml(rows,{...mixed,...change},sizedIndex),/non-wikitext source availability/);
  for (const missing of ['matched_content_model_rows','matched_source_availability_rows']) {
    const absent={...mixed}; delete absent[missing];
    await assert.rejects(compareXml(rows,absent,sizedIndex),/non-wikitext source availability/);
  }
  const sized=await compareXml(rows,sizes,sizedIndex);
  assert.equal(sized.nativeXmlMatchedRevisionSizeRows,580);
  assert.equal(sized.nativeProducerRevisionSizeProofRows,1434);
  assert.equal(result.nativeXmlMatchedRevisionSizeRows,undefined);
  for(const changed of [{...sizes,matched_revision_size_rows:614},{...sizes,matched_revision_id_rows:579},
                        {...ids,matched_revision_size_rows:0},{...sizes,matched_revision_size_rows:true}])
    await assert.rejects(compareXml(rows,changed,sizedIndex),/revision size comparison/);
  for(const n of [579,null,1561])
    await assert.rejects(compareXml(rows,sizes,{...producer,revision_size_proof_rows:n}),/revision size (comparison|proof count)/);
  await assert.rejects(compareXml(rows,sizes,producer),/revision size comparison/);
  assert.equal((await compareXml(rows,sizes,sizedIndex,sha('different generation'))).nativeXmlMatchedRevisionSizeRows,undefined);
  const edges = {...ids,redirect_rows:redirectRows,matched_redirect_edges:142};
  assert.equal((await compareXml(rows,edges,producer)).nativeXmlIndexedRedirectEdges,142);
  assert.equal(result.nativeXmlIndexedRedirectEdges,undefined);
  const titles = {...edges,ordinary_title_fingerprint_rows:1418};
  assert.equal((await compareXml(rows,titles,producer)).nativeXmlOrdinaryTitleFingerprintRows,1418);
  assert.equal((await compareXml(rows,edges,producer)).nativeXmlOrdinaryTitleFingerprintRows,undefined);
  assert.equal((await compareXml(rows,titles,producer,sha('wrong discovery'))).nativeXmlOrdinaryTitleFingerprintRows,undefined);
  for (const invalid of [1417,1560,null,true,'1418'])
    await assert.rejects(compareXml(rows,{...titles,ordinary_title_fingerprint_rows:invalid},producer),/ordinary title comparison/);
  await assert.rejects(compareXml(rows,{...ids,redirect_rows:redirectRows,ordinary_title_fingerprint_rows:1418},producer),/ordinary title comparison/);

  for (const bad of [141,true,'142',null])
    await assert.rejects(compareXml(rows,{...edges,matched_redirect_edges:bad},producer),/redirect edges not matched/);
  await assert.rejects(compareXml(rows,{...ids,matched_redirect_edges:0},producer),/redirect edges not matched/);
  await assert.rejects(compareXml(rows,{redirect_rows:redirectRows,matched_redirect_edges:142},producer),/redirect edges not matched/);
  assert.equal((await compareXml(rows,edges,producer,sha('wrong discovery'))).nativeXmlIndexedRedirectEdges,undefined);
  const exact = {'0/language':[4,4]};
  assert.deepEqual(evidence.reviewedSourceRedirectBounds,exact);
  assert.deepEqual((await compareXml(rows,{redirect_rows:redirectRows})).nativeXmlRedirectBounds,exact);
  assert.equal((await compareXml(rows)).nativeXmlRedirectBounds,undefined); // Old receipt has no redirect census.
  await assert.rejects(compareXml(rows,{redirect_rows:{...redirectRows,0:3,10:78}}),/differs from reviewed source index/);
  for (const bad of [null, [], {0:true},{0:0},{0:614},{999:1}])
    await assert.rejects(compareXml(rows,{redirect_rows:bad}),/Invalid native XML redirect counts/);
  assert.equal((await compareXml(rows)).nativeXmlPageComparison,'matched-by-namespace');
  await assert.rejects(compareXml({...rows,2:334,3:98}),/Namespace 2 differs from selected XML dumps/);
  await assert.rejects(compareXml({...rows,2:334}),/Invalid native XML namespace counts/);
  await assert.rejects(compareXml(rows,{namespaces_checked:false}),/coverage scope differs/);
  await assert.rejects(compare(new Map(counts).set(2,334).set(3,98)),/Namespace 2 differs from reviewed source index/);
  await assert.rejects(compare(new Map(counts).set(2,334)),/Publication input pages differ from reviewed source index/);
  await assert.rejects(compare(counts,true,1),/Namespace 0 source availability differs from reviewed source index/);
  assert.deepEqual((await compare(counts,true,0,4)).reviewedSourceRedirectBounds,exact);
  for (const aliases of [3,5]) await assert.rejects(compare(counts,true,0,aliases),/redirect count differs from reviewed source index/);

});

test('a bound XML availability interval rejects both false empty output and suppressed source credit',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'main-source-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const chosen=sha('one edition'), sourceHash=sha('its sources');
  async function check(count,source_availability) {
    const report={records:0,status:'passed',scan_complete:true,publication_manifest_sha256:chosen,source_inventory_sha256:sourceHash,
      source_xml_page_coverage:{input_pages:9,namespaces_checked:true,namespace_rows:{0:8,10:1},source_availability}};
    const bytes=JSON.stringify(report);
    await writeFile(path.join(root,'scan.json'),bytes);
    const counts={inputPages:9,namespaceRows:{0:8,10:1},dispositions:[
      {id:0,kind:'language',input_rows:8,source_unavailable_rows:count},
      {id:10,kind:null,input_rows:1,source_unavailable_rows:0}]};
    return nativeScan({sha:chosen,count:'0',summary:'scan.json',summarySha:sha(bytes)},chosen,root,sourceHash,{},counts);
  }
  const known={0:[2,2],10:[0,1]};
  for(const n of [2,6]) assert.deepEqual((await check(n,known)).nativeXmlSourceAvailability,known);
  for(const n of [0,8]) await assert.rejects(check(n,known),/Namespace 0 source availability.*2\.\.6/);
  for(const bad of [{0:[2,7]},{0:[true,1]},{1:[0,1]},{0:[0,0]},null])
    await assert.rejects(check(2,bad),/Invalid native XML source availability/);
  assert.equal((await check(8,undefined)).nativeXmlSourceAvailability,undefined); // no retroactive qualification
});

test('Web credits native revision checksums only within the selected XML stored-text coverage',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'xml-main-digest-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const chosen=sha('edition'),sources=sha('selected sources'),counts={inputPages:8};
  async function check(extra,pin=sources){
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:chosen,
      source_inventory_sha256:sources,source_xml_page_coverage:{input_pages:8,namespaces_checked:false,
        namespace_rows:{0:6,10:2},...extra}});
    await writeFile(path.join(root,'scan.json'),bytes);
    return nativeScan({sha:chosen,count:'0',summary:'scan.json',summarySha:sha(bytes)},chosen,root,pin,undefined,counts);
  }
  const availability={source_availability:{0:[3,2],10:[1,0]}};
  for(const n of [0,2,4])assert.equal((await check({...availability,matched_revision_sha1_rows:n})).nativeXmlMatchedRevisionSha1Rows,n);
  assert.equal((await check(availability)).nativeXmlMatchedRevisionSha1Rows,undefined);
  for(const n of [5,-1,true,1.5])await assert.rejects(check({...availability,matched_revision_sha1_rows:n}),/revision checksum/);
  await assert.rejects(check({matched_revision_sha1_rows:0}),/revision checksum/);
  assert.deepEqual(await check({...availability,matched_revision_sha1_rows:4},sha('other sources')),{nativeComparison:'unbound-native-sources'});
});

test('Web keeps main slot checksums separate from revision checksums and compiled output',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'xml-slot-digest-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const edition=sha('generation'),sources=sha('source list');
  async function check(extra,pin=sources){
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:edition,
      source_inventory_sha256:sources,source_xml_page_coverage:{input_pages:5,namespaces_checked:false,
        namespace_rows:{0:5},source_availability:{0:[1,1]},matched_revision_sha1_rows:1,...extra}});
    await writeFile(path.join(root,'scan.json'),bytes);
    return nativeScan({sha:edition,count:'0',summary:'scan.json',summarySha:sha(bytes)},edition,root,pin,undefined,{inputPages:5});
  }
  // Three other-model pages may also carry main text hashes; the known
  // withheld page may not. Old reports give no evidence of slot checking.
  for(const n of [0,1,4])assert.equal((await check({matched_main_text_sha1_rows:n})).nativeXmlMatchedMainTextSha1Rows,n);
  assert.equal((await check({})).nativeXmlMatchedMainTextSha1Rows,undefined);
  for(const n of [-1,1.5,true,null,5,6])await assert.rejects(check({matched_main_text_sha1_rows:n}),/main text checksum/);
  assert.deepEqual(await check({matched_main_text_sha1_rows:4},sha('other input')),{nativeComparison:'unbound-native-sources'});
});

test('bound XML redirect limits apply to legacy DAL1 counts without presuming skipped roles',async t=>{
  const root = await mkdtemp(path.join(tmpdir(),'xml-alias-bounds-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const chosen=sha('generation'), sourceHash=sha('source list');
  const rows={0:3,100:2};
  const dispositions=[{id:0,kind:'language',input_rows:3,expanded_pages:1,fallback_pages:1},
    {id:100,kind:'supplemental',input_rows:2,expanded_pages:2,fallback_pages:0}];
  async function check(redirect_rows,split) {
    const report = {records:0,status:'passed',scan_complete:true,publication_manifest_sha256:chosen,
      source_inventory_sha256:sourceHash,source_xml_page_coverage:{input_pages:5,namespaces_checked:true,namespace_rows:rows,redirect_rows}};
    const bytes=JSON.stringify(report);
    await writeFile(path.join(root,'scan.json'),bytes);
    const counts = {inputPages:5,namespaceRows:rows,dispositions:dispositions.map((r,i)=>
      split ? {...r,alias_pages:split[i]} : r)};
    return nativeScan({sha:chosen,count:'0',summary:'scan.json',summarySha:sha(bytes)},chosen,root,sourceHash,{},counts);
  }
  const scan=await check({0:1,100:2});
  assert.deepEqual(scan.nativeXmlRedirectBounds,{'0/language':[0,1],'100/supplemental':[2,2]});
  await assert.rejects(check({0:1,100:2},[2,1]),/redirect count differs from selected XML dumps/);
  // Mixed-up ordinary/redirect sources can balance the legacy namespace and member counts.
  const stat={members:1,completedMembers:1,indexFailures:0,indexed:4,decoded:4,views:[4,4],byKind:{language:0,supplemental:1,alias:3},
    namespaceCoverageTotals:{input_rows:5},legacyNamespacePages:{'0/language':2,'100/supplemental':2},
    decodedAliasSources:{'0/language':2,'100/supplemental':1}};
  const result=editionCoverage(stat,scan,[['aliases.wikblb']]);
  assert.deepEqual(result.namespaceRecordMismatches,[]);
  assert.deepEqual(result.namespaceAliasMismatches,[
    {sourceNamespace:0,sourceKind:'language',minimum:0,maximum:1,decoded:2,basis:'selected-xml'},
    {sourceNamespace:100,sourceKind:'supplemental',minimum:2,maximum:2,decoded:1,basis:'selected-xml'}]);
  assert.deepEqual(editionCoverage(stat,await check(undefined),[['aliases.wikblb']]).namespaceAliasMismatches,[]);
});

test('native reviewed headword counts require the same dated language case inputs', async t => {
  const dir = await mkdtemp(path.join(tmpdir(),'native-source-owners-'));
  t.after(() => rm(dir,{recursive:true,force:true}));
  const pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  const selected = sha('selected receipt');
  const review = {expected:148,matched:147,cases_sha256:'9b66f30cdd0496be3b30097ae32976e9ae9928d3554513ef53b3fcc56cbbdb27',
    page_index_sha256:'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540'};
  async function compare(counts, status) {
    const raw = JSON.stringify({status,scan_complete:true,records:147,publication_manifest_sha256:selected,
      source_inventory_sha256:pin,reviewed_language_records:counts});
    await writeFile(path.join(dir,'reader.json'),raw);
    return nativeScan({sha:selected,count:'147',summary:'reader.json',summarySha:sha(raw)},selected,dir,pin);
  }
  assert.deepEqual((await compare(review,'failed')).nativeReviewedLanguageRecords,{expected:148,matched:147});
  await assert.rejects(compare(review,'passed'),/Invalid native reviewed language record coverage/);
  await assert.rejects(compare({...review,matched:148},'passed'),/Invalid native reviewed language record coverage/);
  await assert.rejects(compare({...review,page_index_sha256:sha('earlier index')},'failed'),/differs from selected source/);
});

test('Web coverage preserves source-bound native definition findings even with every layout completed', async t => {
  const root = await mkdtemp(path.join(tmpdir(),'edition-source-definitions-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const selected = sha('selected generation'), source = sha('selected XML inventory');
  const name = 'native-summary.json';
  async function scan(counts,status='failed',expectedSource=source) {
    const bytes = JSON.stringify({status,scan_complete:true,records:1,publication_manifest_sha256:selected,
      source_inventory_sha256:source,...counts});
    await writeFile(path.join(root,name),bytes);
    return nativeScan({sha:selected,count:'1',summary:name,summarySha:sha(bytes)},selected,root,expectedSource);
  }
  const counts = {eligible:3,matched:2,unmatched:1};
  const observed = await scan(counts);
  const coverage = editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,
    views:[1,1],selectedStatus:'built'},observed,[['aliases.wikblb',{}]]);
  assert.equal(coverage.fullLayoutAtBothWidths,true);
  assert.deepEqual(coverage.nativeSourceDefinitions,counts);
  for (const [counts,status] of [[{eligible:0,matched:0,unmatched:0},'passed'],
    [{eligible:3,matched:3,unmatched:0},'failed']]) {
    assert.deepEqual((await scan(counts,status)).nativeSourceDefinitions,counts);
  }
  assert.equal((await scan({})).nativeSourceDefinitions,undefined);
  assert.equal((await scan(counts,'failed',sha('other edition sources'))).nativeSourceDefinitions,undefined);
  await assert.rejects(scan(counts,'passed'),/Invalid native source definition counts/);
  for (const changed of [{eligible:3,matched:1}, {...counts, matched:4}, {...counts,unmatched:0}, {...counts,eligible:'3'}])
    await assert.rejects(scan(changed),/Invalid native source definition counts/);
});

test('a source-bound full layout cannot close an edition with missing or differently bound native evidence', async t => {
  const dir = await mkdtemp(path.join(tmpdir(),'edition-paired-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const generation=sha('selected generation'), source=sha('selected discovery'), members=[['aliases.wikblb']];
  const stat={sourceInventorySha256:source,selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,
    indexed:1,decoded:1,views:[1,1]};
  const raw=JSON.stringify({status:'passed',scan_complete:true,records:1,
    publication_manifest_sha256:generation,source_inventory_sha256:source});
  await writeFile(path.join(dir,'native.json'),raw);
  const row={sha:generation,count:'1',summary:'native.json',summarySha:sha(raw)};
  for(const [selected,hash,why] of [
    [null,source,'no-reader-row'],[{...row,sha:sha('other complete')},source,'different-selection'],
    [{...row,summary:'-'},source,'no-scan-summary'],[row,sha('other inputs'),'unbound-native-sources']
  ]) {
    const scan=await nativeScan(selected,generation,dir,hash);
    const result=editionCoverage({...stat,sourceInventorySha256:hash},scan,members);
    assert.equal(result.nativeComparison,why);
    assert.equal(result.fullLayoutAtBothWidths,true); // retain independently earned Web coverage
    assert.equal(result.nativeScanEvidenceMissing,true);
    assert.equal(result.nativeScanStatus,undefined); // no fabricated failure finding
  }
  const scan=await nativeScan(row,generation,dir,source);
  assert.equal(editionCoverage(stat,scan,members).nativeScanEvidenceMissing,undefined);
  assert.equal(editionCoverage(stat,scan,[['unselectable.wikblb']]).nativeScanEvidenceMissing,true);
  const emptyStat={...stat,selectedStatus:'empty',members:0,completedMembers:0,indexed:0,decoded:0,views:[0,0]};
  const empty=editionCoverage(emptyStat,await nativeScan(null,generation,dir,source),[]);
  assert.deepEqual([empty.emptyCatalog,empty.nativeScanEvidenceMissing],[true,true]);
  const conflict=editionCoverage(emptyStat,scan,[]);
  assert.deepEqual([conflict.emptyCatalog,conflict.nativeComparison,conflict.nativeRecordsInEmptyCatalog,
    conflict.readerReviewPending,conflict.nativeScanEvidenceMissing],[true,'matched',1,true,undefined]);
  const zeroRaw=JSON.stringify({...JSON.parse(raw),records:0});
  await writeFile(path.join(dir,'native.json'),zeroRaw);
  const zero=await nativeScan({...row,count:'0',summarySha:sha(zeroRaw)},generation,dir,source);
  const consistent=editionCoverage(emptyStat,zero,[]);
  assert.deepEqual([consistent.emptyCatalog,consistent.readerReviewPending,consistent.nativeScanEvidenceMissing],
    [true,undefined,undefined]);
  // The historical Web-only inventory has a different acceptance contract.
  const {sourceInventorySha256,...legacy}=stat;
  assert.equal(editionCoverage(legacy,await nativeScan(null,generation,dir),members).nativeScanEvidenceMissing,undefined);
});

test('completed layouts do not clear marked script errors or a bound failed Reader review', async t => {
  const dir = await mkdtemp(path.join(tmpdir(),'reader-review-fields-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const generation=sha('selected generation'), source=sha('selected source'), name='reader.json';
  async function scan(status,extra={},selectedSource=source) {
    const body=JSON.stringify({status,records:1,scan_complete:true,publication_manifest_sha256:generation,
      source_inventory_sha256:source,...extra});
    await writeFile(path.join(dir,name),body);
    return nativeScan({sha:generation,count:'1',summary:name,summarySha:sha(body)},generation,dir,selectedSource);
  }
  const members=[['aliases.wikblb',{}]];
  function finish(native,categories={}) {
    return editionCoverage({selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:1,
      decoded:1,views:[1,1],categories},native,members);
  }
  for (const count of [0,4,undefined]) {
    const result=finish(await scan('failed',count===undefined?{}:{review_fields:count}));
    assert.equal(result.nativeReviewFields,count);
    assert.equal(result.fullLayoutAtBothWidths,true);
    assert.equal(result.readerReviewPending,true);
  }
  const clean=await scan('passed',{review_fields:0});
  assert.equal(finish(clean).readerReviewPending,undefined);
  assert.equal(finish(clean,{decodedScriptErrorFields:2}).readerReviewPending,true);
  assert.equal(finish(clean,{visibleCitationMarkupCandidates:1}).readerReviewPending,true);
  assert.equal(finish(clean,{citationMarkerDestinationCandidates:1}).readerReviewPending,true);
  const unbound=finish(await scan('failed',{review_fields:4},sha('other source')));
  assert.equal(unbound.nativeComparison,'unbound-native-sources');
  assert.equal(unbound.nativeReviewFields,undefined);
  assert.equal(unbound.readerReviewPending,undefined);
  for(const fields of [-1,1.5,'4',false,null,Number.MAX_SAFE_INTEGER+1])
    await assert.rejects(scan('failed',{review_fields:fields}),/native review field count/);
  await assert.rejects(scan('passed',{review_fields:4}),/native review field count/);
});

test('edition finish refuses an earlier credited member changed after the last row read', async t => {
  const root = await mkdtemp(path.join(tmpdir(),'edition-last-row-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const members = new Map();
  for (const heading of ['One','Two']) {
    const name = 'languages/'+sha(heading)+'.wikblb';
    const payload = Buffer.from(dictionaryBlob(1,[['word',presentation()]],{language:heading,code:'en'}));
    members.set(name,{payload,expected:{size:payload.length,sha256:sha(payload)}});
  }
  await mkdir(path.join(root,'languages'));
  const catalog = 'heading\nOne\nTwo\n';
  const inventory = {'languages.tsv':{size:Buffer.byteLength(catalog),sha256:sha(catalog)}};
  await writeFile(path.join(root,'languages.tsv'),catalog);
  for (const [name,{payload,expected}] of members) {
    inventory[name]=expected;
    await writeFile(path.join(root,name),payload);
  }
  const bytes = JSON.stringify({...manifest,blobs:members.size,publication_files:inventory});
  await writeFile(path.join(root,'complete.json'),bytes);
  const observed = new Map();
  for (const [name,{expected}] of members) {
    const {source,index} = await openPublicationIndex(root,name,expected,observed);
    const [row] = index.rows;
    assert.equal(row.title,'word');
    assert.deepEqual(Buffer.from(await source.read(row.offset,row.length)),Buffer.from(presentation()));
  }
  const finish = () => verifyPublicationEvidence(root,edition,'built',sha(bytes),undefined,{memberStamps:observed});
  assert.deepEqual((await finish()).verifiedMetadata,['languages.tsv']);
  // Resume reconstructs identities from the verified prefix (including the
  // active member), not from the saved counters or serialized file stamps.
  const inventoryRows = [...members].map(([name,{expected}])=>[name,expected]);
  const [first,second] = members.keys();
  const resumed = new Map();
  await verifyCreditedMembers(root,inventoryRows,new Set([first,second]),1,{member:second},resumed);
  assert.deepEqual(resumed,observed);
  const {payload} = members.get(first);
  const changed = Buffer.from(payload);
  changed[changed.length-1] ^= 1;
  await writeFile(path.join(root,first),changed);
  await assert.rejects(finish(),/Credited publication member changed/);
  await assert.rejects(verifyPublicationEvidence(root,edition,'built',sha(bytes),undefined,{memberStamps:resumed}),
    /Credited publication member changed/);
  // A later fresh scan can authenticate identical bytes in a replacement;
  // replacing the pathname does not restore this running scan's custody.
  const replacement = path.join(root,'replacement');
  await writeFile(replacement,payload);
  await rename(replacement,path.join(root,first));
  await assert.rejects(finish(),/Credited publication member changed/);
  const fresh = new Map();
  await verifyCreditedMembers(root,inventoryRows,new Set([first,second]),2,null,fresh);
  assert.equal(fresh.size,2);
  assert.deepEqual((await verifyPublicationEvidence(root,edition,'built',sha(bytes),undefined,{memberStamps:fresh})).verifiedMetadata,
    ['languages.tsv']);
  await writeFile(path.join(root,'.incomplete'),'');
  await assert.rejects(verifyPublicationEvidence(root,edition,'built',sha(bytes),undefined,{memberStamps:fresh}),/Unfinished publication/);
});

test('Web intake reconciles declared fallback rows, namespaces and reasons with their sealed generation', async t => {
  const root = await mkdtemp(path.join(tmpdir(),'edition-fallback-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const name = 'fallback-pages.jsonl', packed = name+'.gz';
  const desc = b=>({size:b.length,sha256:sha(b)});
  const ns = (id,name,kind)=>({id,name,kind,input_rows:1,compile_only_rows:0,source_unavailable_rows:0,
    dispatched_rows:1,expanded_pages:0,fallback_pages:1,duplicate_rows:0});
  const rows = [ns(0,'','language'),ns(100,'Appendix','supplemental')];
  const totals = {input_rows:2,compile_only_rows:0,source_unavailable_rows:0,dispatched_rows:2,
    expanded_pages:0,fallback_pages:2,duplicate_rows:0};
  const page = Buffer.from(JSON.stringify({version:1,start_page:0,requested_limit:null,index_byte_offset:0,
    pages_seen:2,expected_input_pages:2,page_index_identity:{device_major:1,device_minor:1,inode:1,size:32,mtime_ns:1}}));
  const nsReport = Buffer.from(JSON.stringify({version:1,namespaces:rows}));
  const metadata = {'page-coverage.json':desc(page),'namespace-coverage.json':desc(nsReport)};
  await writeFile(path.join(root,'page-coverage.json'),page);
  await writeFile(path.join(root,'namespace-coverage.json'),nsReport);
  const fallback = [{namespace:0,title:'日',reasons:['rendered_lua_error','another']},
    {namespace:100,title:'日',reasons:['another']}];
  const wire = rows=>Buffer.from(rows.map(row=>JSON.stringify(row)).join('\n')+'\n');
  async function verify(records, gzip=false, changes={}, modify=b=>b) {
    const logical=wire(records), data=gzip?gzipSync(logical):logical, selected=gzip?packed:name;
    await rm(path.join(root,gzip?name:packed),{force:true});
    await writeFile(path.join(root,selected),modify(data));
    const seal=JSON.stringify({...manifest,status:'empty',blobs:0,input_pages:2,
      namespace_coverage_report:'namespace-coverage.json',namespace_coverage_totals:totals,
      fallback_report:selected,fallback_pages:2,fallback_reason_counts:{another:2,rendered_lua_error:1},
      publication_files:{...metadata,[selected]:desc(data)},...(gzip?{fallback_report_decoded:desc(logical)}:{}),...changes});
    await writeFile(path.join(root,'complete.json'),seal);
    return verifyPublicationEvidence(root,edition,'empty',sha(seal));
  }
  // Every manifest and stored member below is independently sealed. Equal
  // row totals alone do not identify which pages failed or for what reason.
  await assert.rejects(verify([fallback[0],{...fallback[1],namespace:0,title:'月'}]),/fallback.*namespace|namespace.*fallback/i);
  for(const gzip of [false,true]) {
    const ok=await verify(fallback,gzip);
    assert.ok(ok.verifiedMetadata.includes(gzip?packed:name));
    await assert.rejects(verify([fallback[0],fallback[0]],gzip),/duplicate fallback page/i);
    await assert.rejects(verify(fallback,gzip,{fallback_reason_counts:{another:2,missing_template:1}}),/fallback reason/i);
    await assert.rejects(verify([fallback[0]],gzip),/fallback.*count|fallback.*total/i);
  }
  // An internally consistent failure histogram is not evidence of a usable
  // compilation if the worker timed out or a required input was missing.
  async function withReason(reason,packed) {
    return verify([fallback[0],{...fallback[1],reasons:[reason]}],packed,
      {fallback_reason_counts:{rendered_lua_error:1,another:1,[reason]:1}});
  }
  for (const packed of [false,true]) {
    for (const reason of ['expansion_error:Timeout','expansion_error:expand:OutOfMemory','expansion_error:assets:Crash',
      'expansion_error:FileMetadataSnapshotMissing','expansion_error:expand:FileMetadataMediaTypeMissing',
      'expansion_error:FileMetadataCanonicalTitleMissing','expansion_error:expand:LanguageNameSnapshotMissing',
      'expansion_error:InterfaceMessageSnapshotMissing','expansion_error:CommonsDataSnapshotMissing'])
      await assert.rejects(withReason(reason,packed),/Unusable expansion fallback/);
    for (const reason of ['expansion_error:expand:UnsupportedScriptTimeoutMessage','expansion_error:ExpansionFailed'])
      assert.ok((await withReason(reason,packed)).verifiedMetadata.includes(packed?name+'.gz':name));
  }
  await assert.rejects(verify(fallback,true,{fallback_report_decoded:desc(Buffer.alloc(wire(fallback).length))}),/decoded fallback/i);
  await assert.rejects(verify(fallback,true,{fallback_report_decoded:{size:1,sha256:sha('x')}}),/decoded fallback/i);
  await assert.rejects(verify(fallback,false,{},b=>Buffer.from(b.toString().replace('another','altered'))),/fallback/i);
  await assert.rejects(verify(fallback,false,{fallback_report:'../other'}),/fallback report/i);
  await assert.rejects(verify(fallback,false,{publication_files:metadata}),/fallback report/i);
});

test('sealed Web fallback rows cannot launder fatal worker failures into semantic dispositions', async t=>{
  const root = await mkdtemp(path.join(tmpdir(),'edition-worker-disposition-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const desc = bytes=>({size:bytes.length,sha256:sha(bytes)});
  for (const packed of [false,true]) {
    const name = packed ? 'fallback-pages.jsonl.gz' : 'fallback-pages.jsonl';
    async function check(reason) {
      const logical = Buffer.from(JSON.stringify({namespace:0,title:'頁',reasons:[reason]})+'\n');
      const stored = packed ? gzipSync(logical) : logical;
      const seal = JSON.stringify({...manifest,status:'empty',blobs:0,fallback_report:name,fallback_pages:1,
        fallback_reason_counts:{[reason]:1},publication_files:{[name]:desc(stored)},
        ...(packed ? {fallback_report_decoded:desc(logical)} : {})});
      await writeFile(path.join(root,name),stored);
      await writeFile(path.join(root,'complete.json'),seal);
      return (await verifyPublicationEvidence(root,edition,'empty',sha(seal))).verifiedMetadata;
    }
    for (const semantic of ['expansion_error:expand:LuaRaised','expansion_error:ExpansionFailed',
      'expansion_error:expand:InvalidPageIndexHint','rendered_lua_error'])
      assert.deepEqual(await check(semantic),[name]);
    for (const fatal of ['InvalidPageIndex','BundleDumpChanged','InvalidStoredRedirectTarget',
      'InvalidProgramMetadata','MissingPoemMetadata','FrameTooLarge'])
      for (const prefix of ['expansion_error:','expansion_error:expand:'])
        await assert.rejects(check(prefix+fatal),/Unusable expansion fallback/);
    await rm(path.join(root,name));
  }
});

test('edition coverage retains compiler errors from the actual fallback rows after a successful layout', async t=>{
  const root = await mkdtemp(path.join(tmpdir(),'edition-content-findings-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const name='fallback-pages.jsonl', member='templates.wikblb';
  const stat={selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:2,decoded:2,views:[2,2]};
  async function ingest(rows) {
    const raw=rows.map((reasons,i)=>JSON.stringify({namespace:0,title:'t'+i,reasons})).join('\n')+'\n';
    const published={...manifest,fallback_pages:rows.length,fallback_report:name,
      publication_files:{[member]:{size:3,sha256:sha('one')},[name]:{size:Buffer.byteLength(raw),sha256:sha(raw)}}};
    const seal=JSON.stringify(published), stamps=new Map();
    await writeFile(path.join(root,name),raw);
    await writeFile(path.join(root,'complete.json'),seal);
    const read=()=>verifyPublicationEvidence(root,edition,'built',sha(seal),undefined,{memberStamps:stamps});
    const evidence=await read();
    assert.deepEqual(await read(),evidence,'the finishing read must not erase the earlier finding');
    const coverage=editionCoverage({...stat,...evidence},{},[[member,published.publication_files[member]]]);
    assert.equal(coverage.fullLayoutAtBothWidths,true);
    return {evidence,coverage};
  }
  const {evidence,coverage}=await ingest([['missing_template','expansion_error:expand:LuaRaised'],
    ['expansion_error','rendered_extension_error','render_limit','template_presentation']]);
  assert.deepEqual(evidence.compilerFallbackErrors,{expansion_error:2,missing_template:1,
    rendered_extension_error:1,render_limit:1,template_presentation:1});
  assert.equal(coverage.readerReviewPending,true);
  // A differently named notice or a class requiring separate source disposition
  // is not one of these unconditional errors; absence of a finding is not acceptance.
  const other=await ingest([['missing_template_hint','rendered_lua_error','unresolved_language_heading']]);
  assert.equal(other.evidence.compilerFallbackErrors,undefined);
  assert.equal(other.coverage.readerReviewPending,undefined);
});

test('fallback evidence distinguishes empty reports, partial declarations and split UTF-8 rows', async t=>{
  const root = await mkdtemp(path.join(tmpdir(),'edition-fallback-lines-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const raw='fallback-pages.jsonl', gzip=raw+'.gz';
  async function verify(data,count,reasons,packed,extras={}) {
    const name = packed ? gzip : raw, wire = packed ? gzipSync(data) : data;
    await writeFile(path.join(root,name),wire);
    const seal = JSON.stringify({...manifest,status:'empty',blobs:0,fallback_report:name,fallback_pages:count,
      fallback_reason_counts:reasons,publication_files:{[name]:{size:wire.length,sha256:sha(wire)}},
      ...(packed?{fallback_report_decoded:{size:data.length,sha256:sha(data)}}:{}),...extras});
    await writeFile(path.join(root,'complete.json'),seal);
    return (await verifyPublicationEvidence(root,edition,'empty',sha(seal))).verifiedMetadata;
  }
  assert.deepEqual(await verify(Buffer.alloc(0),0,{},false),[raw]);
  await assert.rejects(verify(Buffer.alloc(0),0,{},false,{fallback_report:undefined}),/fallback report declaration/i);
  for (const packed of [false,true]) {
    await rm(path.join(root,packed?raw:gzip),{force:true});
    // Split a multibyte title across the underlying stream's chunk boundary;
    // no trailing LF is required for the last complete JSON record.
    const prefix='{"namespace":0,"title":"', title='a'.repeat(65535-prefix.length)+'日';
    const record=Buffer.from(prefix+title+'","reasons":["__proto__"]}');
    assert.deepEqual(await verify(record,1,{['__proto__']:1},packed),[packed?gzip:raw]);
    const badBytes=Buffer.from(record); badBytes[65535]=0xff;
    await assert.rejects(verify(badBytes,1,{['__proto__']:1},packed),/Invalid fallback JSONL row/);
    await assert.rejects(verify(Buffer.concat([record,Buffer.from('\n\n')]),1,{['__proto__']:1},packed),/Invalid fallback JSONL row/);
  }
  await assert.rejects(verify(Buffer.alloc(0),0,{},false),/Ambiguous fallback report/); // archive still present
  await rm(path.join(root,gzip));
  await verify(Buffer.alloc(0),0,{},false);
  const seal = sha(await readFile(path.join(root,'complete.json')));
  const options = {memberStamps:new Map()};
  const finish = opts=>verifyPublicationEvidence(root,edition,'empty',seal,undefined,opts);
  await finish(options);
  assert.deepEqual((await finish(options)).verifiedMetadata,[raw]);
  await rename(path.join(root,raw),path.join(root,'old'));
  await writeFile(path.join(root,raw),Buffer.alloc(0));
  await assert.rejects(finish(options),/Fallback report changed/);
  assert.deepEqual((await finish({memberStamps:new Map()})).verifiedMetadata,[raw]);
});

test('Manx fallback page identity must belong to the selected dated source, even after an unbound read', async t=>{
  const {edition,date,inputs,pin}=await manxSelection(new URL('../../compiler/tools/testdata/',import.meta.url));
  const root=await mkdtemp(path.join(tmpdir(),'dated-fallback-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const name='fallback-pages.jsonl', run={memberStamps:new Map()};
  async function seal(title,namespace) {
    const bytes=Buffer.from(JSON.stringify({title,namespace,reasons:['notice']})+'\n');
    await writeFile(path.join(root,name),bytes);
    const data=JSON.stringify({edition,date,build_inputs:{files:inputs},status:'empty',blobs:0,
      fallback_report:name,fallback_pages:1,fallback_reason_counts:{notice:1},
      publication_files:{[name]:{size:bytes.length,sha256:sha(bytes)}}});
    await writeFile(path.join(root,'complete.json'),data);
    return source=>verifyPublicationEvidence(root,edition,'empty',sha(data),source,run);
  }
  const actual=await seal('Gaelg',0);
  assert.ok((await actual(pin)).verifiedMetadata.includes(name));
  for(const [title,ns] of [['Gaelg ',0],['Clowan:Sitesupportpage',0],['Gaelg',2]]) {
    const wrong=await seal(title,ns);
    await wrong(undefined); // An unpinned metadata-only read cannot supply the missing source authority.
    await assert.rejects(wrong(pin),/Fallback page absent from reviewed source/);
  }
});

test('Web binds producer exclusion identities to stored main pages, independently of XML', async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'producer-exclusions-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const seal=sha('generation'), index=sha('index'), proof={pages:1,review_sha256:sha('sealed exclusion')};
  const rows={0:2,10:5};
  async function compare(field, selected=proof, namespaces=true) {
    const census={input_pages:7,page_index_sha256:index,namespaces_checked:namespaces,
      namespace_rows:rows,redirect_rows:{},rows_without_source:{0:1},reviewed_exclusions:field};
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:seal,producer_page_index:census});
    await writeFile(path.join(root,'reader.json'),bytes);
    return nativeScan({sha:seal,count:'0',summary:'reader.json',summarySha:sha(bytes)},seal,root,undefined,undefined,
      {inputPages:7,producerIndexSha256:index,namespaceRows:namespaces?rows:undefined,reviewedExclusions:selected});
  }
  const selected=await compare(proof);
  assert.equal(selected.nativeProducerReviewedExclusions,1);
  assert.equal(selected.nativeXmlStoredExclusions,undefined);
  assert.equal((await compare(undefined)).nativeProducerReviewedExclusions,undefined);
  for(const invalid of [0,2,-1,0.5,true]) {
    const bad={...proof,pages:invalid};
    await assert.rejects(compare(bad,bad),/Native producer exclusion evidence differs/);
  }
  for(const other of [null,{...proof,review_sha256:sha('other review')},{...proof,pages:2}])
    await assert.rejects(compare(proof,other),/Native producer exclusion evidence differs/);
  const bad={...proof,review_sha256:'not a digest'};
  await assert.rejects(compare(bad,bad),/Native producer exclusion evidence differs/);
  await assert.rejects(compare(null),/Native producer exclusion evidence differs/);
  await assert.rejects(compare(proof,proof,false),/Native producer exclusion evidence differs/);
});

test('Web binds native producer fallback titles to the selected report and source-present population',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'index-fallback-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const seal=sha('generation'), producerIndexSha256=sha('producer'), proof={pages:2,report_sha256:sha('fallback report')};
  async function compare(field,descriptor=proof) {
    const census={input_pages:3,page_index_sha256:producerIndexSha256,namespaces_checked:false,
      namespace_rows:{0:3},redirect_rows:{},rows_without_source:{0:1}};
    if(field!==undefined) census.fallback_pages=field;
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:seal,producer_page_index:census});
    await writeFile(path.join(root,'reader.json'),bytes);
    return nativeScan({sha:seal,count:'0',summary:'reader.json',summarySha:sha(bytes)},seal,root,undefined,undefined,
      {inputPages:3,producerIndexSha256,fallbackPages:descriptor});
  }
  const result=await compare(proof);
  assert.equal(result.nativeProducerFallbackPages,2);
  assert.equal(result.nativeXmlStoredFallbackPages,undefined);
  assert.equal((await compare(undefined)).nativeProducerFallbackPages,undefined); // unmeasured is not zero
  const empty={...proof,pages:0};
  assert.equal((await compare(empty,empty)).nativeProducerFallbackPages,0);
  for(const n of [3,-1,0.5,true,undefined]) {
    const bad={...proof,pages:n};
    await assert.rejects(compare(bad,bad),/Native producer fallback evidence differs/);
  }
  for(const other of [null,{...proof,report_sha256:sha('other')},empty])
    await assert.rejects(compare(proof,other),/Native producer fallback evidence differs/);
  const badPin={...proof,report_sha256:'wrong'};
  await assert.rejects(compare(badPin,badPin),/Native producer fallback evidence differs/);
  await assert.rejects(compare(null),/Native producer fallback evidence differs/);
});

test('Web pairs a native XML fallback check with the exact report bytes, not merely its count',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'xml-fallback-receipt-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const name='fallback-pages.jsonl', report=Buffer.from('{"namespace":0,"title":"A","reasons":["notice"]}\n');
  const files=[[edition,manifest.date,'source.xml.bz2',100,'a'.repeat(40)]];
  const generation=JSON.stringify({...manifest,status:'empty',blobs:0,build_inputs:{files},fallback_report:name,fallback_pages:1,
    publication_files:{[name]:{size:report.length,sha256:sha(report)}}});
  await writeFile(path.join(root,name),report);
  await writeFile(path.join(root,'complete.json'),generation);
  const seal=sha(generation), inputs=sha(JSON.stringify(files));
  const {pageCounts}=await verifyPublicationEvidence(root,edition,'empty',seal,inputs,true);
  const proof={pages:1,report_sha256:sha(report)};
  async function compare(field,source=inputs) {
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:seal,
      source_inventory_sha256:source,source_xml_fallback_pages:field});
    await writeFile(path.join(root,'reader.json'),bytes);
    return nativeScan({sha:seal,count:'0',summary:'reader.json',summarySha:sha(bytes)},seal,root,inputs,undefined,pageCounts);
  }
  const membershipOnly=await compare(proof);
  assert.equal(membershipOnly.nativeXmlFallbackPages,1);
  assert.equal(membershipOnly.nativeXmlStoredFallbackPages,undefined);
  assert.equal((await compare({...proof,stored_main_source_pages:1})).nativeXmlStoredFallbackPages,1);
  for(const invalid of [true,0,2,null])
    await assert.rejects(compare({...proof,stored_main_source_pages:invalid}),/stored fallback sources differ/);
  assert.equal((await compare(undefined)).nativeXmlFallbackPages,undefined);
  assert.equal((await compare(proof,sha('other inputs'))).nativeComparison,'unbound-native-sources');
  for(const field of [null,{...proof,pages:true},{...proof,pages:0},{...proof,report_sha256:sha('another correctly sized report')}])
    await assert.rejects(compare(field),/Native XML fallback evidence differs/);
});

test('native language coverage cannot shrink its expected owner set to match a partial scan', async t=>{
  const dir=await mkdtemp(path.join(tmpdir(),'reviewed-owner-set-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const pin='e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0', selected=sha('selected');
  const inputs={cases_sha256:'9b66f30cdd0496be3b30097ae32976e9ae9928d3554513ef53b3fcc56cbbdb27',
    page_index_sha256:'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540'};
  async function compare(records,status='passed',destinations=155){
    const raw=JSON.stringify({status,scan_complete:true,records:destinations,source_inventory_sha256:pin,
      publication_manifest_sha256:selected,reviewed_language_records:{...inputs,...records}});
    await writeFile(path.join(dir,'summary.json'),raw);
    return nativeScan({sha:selected,count:String(destinations),summary:'summary.json',summarySha:sha(raw)},selected,dir,pin);
  }
  await assert.rejects(compare({expected:1,matched:1}),/Invalid native reviewed language record coverage/);
  const single_owner_cases={language_cases:'gv-zaza/articles.json',
    language_cases_sha256:'20a73046283658309268c44a3b110990640ea6997e91ae6ff12f7df49542f92b',heading:'Zaza',code:'zza'};
  const current=await compare({expected:155,matched:155,single_owner_cases});
  assert.deepEqual(current.nativeReviewedLanguageRecords,{expected:155,matched:155,singleOwnerCases:single_owner_cases});
  const occupied={expected:155,matched:155,single_owner_cases,unexpected_owner_count:7};
  assert.equal((await compare(occupied,'failed',162)).nativeReviewedLanguageRecords.unexpectedOwnerCount,7);
  await assert.rejects(compare(occupied,'passed',162),/Invalid native unexpected record owner count/);
  await assert.rejects(compare(occupied,'failed',161),/Invalid native unexpected record owner count/);
  await assert.rejects(compare({expected:148,matched:148,unexpected_owner_count:0}),/Invalid native unexpected record owner count/);
  await assert.rejects(compare({expected:148,matched:148,single_owner_cases}),/Invalid native reviewed language record coverage/);
  await assert.rejects(compare({expected:155,matched:155,single_owner_cases:{...single_owner_cases,code:'diq'}}),
    /Native language record review differs/);
});

test('reviewed main sources count literal distinct keys and check the stored XML edge', async () => {
  const {reviewedLanguageRecords,creditMainSources,mainSourceCoverage,checkMainRedirect} =
    await import('./check-edition-record-owners.mjs');
  const main = new Map(), other = new Map();
  const pin = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  assert.equal(await reviewedLanguageRecords('gvwiktionary',sha('other generation'),{mainSources:other}),null);
  assert.equal(other.size,0);
  await reviewedLanguageRecords('gvwiktionary',pin,{mainSources:main});
  assert.equal(main.size,613);
  const root = fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const ids = [
    ['aliases.wikblb',309,'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c'],
    ['vietnamese.wikblb',3114,'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'],
    ['welsh.wikblb.xz',2984,'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae']
  ];
  const titles = new Set();
  let mask;
  for (const [name,size,sha256] of ids) {
    const {source,index} = await openPublicationIndex(root,name,{size,sha256});
    mask = creditMainSources(main,index,mask);
    assert.equal(creditMainSources(main,index,JSON.parse(JSON.stringify(mask))),mask);
    for (const row of index.rows) {
      titles.add(row.title);
      if (index.metadata.kind !== 'alias') continue;
      const {alias} = decodeAlias(await source.read(row.offset,row.length),row.raw_key);
      checkMainRedirect(main,alias);
      assert.throws(()=>checkMainRedirect(main,{...alias,xml_target:alias.xml_target+' '}),/Reviewed XML redirect target/);
    }
  }
  const stats = {enumerated:true,expectedNamespaceRecords:{language:608},expectedAliasSources:{'0/language':2}};
  const missed = mainSourceCoverage(main,mask,stats);
  assert.equal(missed.available,613);
  assert.equal(titles.size,76); // 64 Welsh, 10 Vietnamese, 2 redirects; no title overlap here.
  assert.equal(missed.indexed,titles.size);
  assert.equal(Buffer.from(mask,'base64').length,77);
  assert.equal(mainSourceCoverage(main,mask,{enumerated:true,legacyNamespacePages:{'0/language':76}}).status,'count-matched');
  const padding = Buffer.from(mask,'base64'); padding[padding.length-1] |= 128;
  assert.throws(()=>mainSourceCoverage(main,padding.toString('base64'),stats),/Invalid main source checkpoint/);
  assert.equal(missed.expectedCompleted,610);
  assert.equal(missed.status,'count-mismatch'); // The three archives are deliberately NOT a whole edition.
  // Layout counts alone accept another heading containing a repeated direct
  // key. The edition decision must use distinct main sources, not just log it.
  const expanded = {members:4,completedMembers:4,indexFailures:0,indexed:77,decoded:77,views:[77,77],
    byKind:{language:75,alias:2},namespaceCoverageTotals:{expanded_pages:77},
    expectedNamespaceRecords:{language:75,alias:2},expectedAliasSources:{'0/language':2},
    decodedAliasSources:{'0/language':2},mainSourceMask:mask};
  const result = editionCoverage(expanded,{},Array(4).fill(['member']),main);
  assert.equal(result.fullLayoutAtBothWidths,true);
  assert.deepEqual(result.namespaceRecordMismatches,[{kind:'language',relation:'exact',expected:77,distinctMainSourceKeys:76}]);
  assert.equal(mainSourceCoverage(main,mask,{...stats,enumerated:false}).status,'incomplete-index');
  assert.equal(mainSourceCoverage(main,mask,{enumerated:true}).status,'source-membership-only');
  const direct = title=>({metadata:{kind:'language'},rows:[{title}]});
  for (const [title,error] of [['not in the dated index',/absent/],['Yn Rank',/role/]])
    assert.throws(()=>creditMainSources(main,direct(title),mask),error);
  assert.throws(()=>creditMainSources(main,{metadata:{kind:'alias'},rows:[
    {source_kind:'language',source_title:'car'}]},mask),/role/);
  assert.equal(creditMainSources(main,{metadata:{kind:'alias'},rows:[
    {source_kind:'supplemental',source_title:'absent'}]},mask),mask);
});

test('an old Dimli member beside every required Zaza key remains a physical owner mismatch',async ()=>{
  const {reviewedLanguageRecords,reviewedMember,reviewedRecordCoverage,nativeOwnerReviewIssue}=
    await import('./check-edition-record-owners.mjs');
  const all=await reviewedLanguageRecords('gvwiktionary','e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0');
  const records=all.filter(r=>r.soleOwner);
  assert.deepEqual([...new Set(records.map(r=>r.heading))],['Zaza']);
  const root=fileURLToPath(new URL('../../compiler/tools/testdata/gv-zaza/',import.meta.url));
  const {index}=await openPublicationIndex(root,'sealed-dimli.wikblb',
    {size:2611,sha256:'8781638f1d2e187ab3067a1da617661348696f30d02b4b2665386839b4b7b344'});
  const stale=reviewedMember(records,index);
  // Hypothetical *additional* corrected header; not a new member/edition.
  const fixed=reviewedMember(records,{metadata:{...index.metadata,language:'Zaza',language_code:'zza'},rows:index.rows});
  const clean=reviewedRecordCoverage(records,[fixed],true);
  assert.deepEqual([clean.status,clean.matched,clean.unexpectedOwnerCount],['matched',7,0]);
  const both=reviewedRecordCoverage(records,JSON.parse(JSON.stringify([stale,fixed])),true);
  assert.deepEqual([both.status,both.matched,both.missing,both.unexpectedOwnerCount],['wrong-owner',7,[],7]);
  assert.deepEqual(both.unexpectedOwnerExamples.map(x=>[x.title,x.observedHeading,x.observedCode,x.expectedHeading]).sort(),
    records.map(r=>[r.title,'Dimli','diq','Zaza']).sort());
  assert.equal(reviewedMember(records,{...index,metadata:{kind:'alias'}}),null);
  const legacy={expected:148,matched:148}, present={expected:155,matched:155,unexpectedOwnerCount:0};
  assert.deepEqual(nativeOwnerReviewIssue(all,legacy),{nativeReviewedLanguageRecords:legacy,additionalRecordsNotReviewed:7,singleOwnersNotChecked:true});
  assert.equal(nativeOwnerReviewIssue(all,null).additionalRecordsNotReviewed,155);
  assert.equal(nativeOwnerReviewIssue(all,present),null);
  assert.equal(nativeOwnerReviewIssue(all,{...present,unexpectedOwnerCount:7}).nativeReviewedLanguageRecords.unexpectedOwnerCount,7);
});

test('dated Manx source rejects a decodable alias that routes to itself instead of the literal target', async () => {
  const {reviewedLanguageRecords,checkMainRedirect} = await import('./check-edition-record-owners.mjs');
  const main = new Map();
  await reviewedLanguageRecords('gvwiktionary','e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0',
    {mainSources:main});
  const root = fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const {source,index} = await openPublicationIndex(root,'aliases.wikblb',
    {size:309,sha256:'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c'});
  const dict = {...index,id:'retained-aliases'};
  const hit = exact(collections([dict]),{title:'Yn Rank'});
  assert.equal(hit.raw_key,'1\tYn Rank');
  const read = (_,r) => source.read(r.offset,r.length);
  const original = await readEntry([dict],hit,read);
  assert.deepEqual(original.redirect,{source_title:'Yn Rank',target_title:'yn Rank',fragment:'',followed:false});
  const row = index.rows.find(r=>r.raw_key===hit.raw_key);
  const changed = Buffer.from(await read(dict,row));
  const stored = decodeAlias(changed,row.raw_key).alias;
  checkMainRedirect(main,stored);
  // This retained DAL1 row has five consecutive short, length-prefixed fields.
  // Keep both source fields and XML unmodified. Change only target title/key.
  let pos=15;
  for (const [i,field] of ['source_title','source_key','xml_target','target_title','target_key'].entries()) {
    const len=changed[pos++];
    assert.ok(len<128);
    assert.equal(changed.toString('utf8',pos,pos+len),stored[field]);
    if (i>=3) { assert.equal(stored[field],'yn Rank'); changed[pos]=0x59; }
    pos+=len;
  }
  const altered = decodeAlias(changed,row.raw_key).alias;
  assert.deepEqual(altered,{...stored,target_title:'Yn Rank',target_key:'Yn Rank'});
  const misrouted = await readEntry([dict],hit,(d,r)=>r.raw_key===row.raw_key?changed:read(d,r));
  assert.deepEqual(misrouted.redirect,{source_title:'Yn Rank',target_title:'Yn Rank',fragment:'',followed:true});
  assert.throws(()=>checkMainRedirect(main,altered),/Reviewed redirect destination differs/);
  // The general XML comparison must make the same distinction without
  // loading Manx-specific rules or requiring an optional native view hash.
  const {recordXmlMainTarget} = await import('./check-edition-publication.mjs');
  const originalRecords = [];
  let proof = Buffer.alloc(32);
  for (const r of index.rows) {
    const value = decodeAlias(await read(dict,r),r.raw_key).alias;
    originalRecords.push(value);
    proof = createHash('sha256').update(proof).update(r.source_title+'\0'+main.get(r.source_title).xmlTarget).digest();
  }
  const comparison = {nativeXmlMainRedirectTargets:{selected:2,ambiguous:0,unfollowed_checked:0,sha256:proof.toString('hex')}};
  function compare(records,changes={}) {
    const stat={members:1,completedMembers:1,indexFailures:0,indexed:2,decoded:2,views:[2,2],byKind:{alias:2},
      decodedAliasSources:{'0/language':2},xmlMainTargetsSha256:'00'.repeat(32),xmlMainDestinationMismatches:0};
    for (const a of records) recordXmlMainTarget(stat,a);
    return {stat,coverage:editionCoverage({...stat,...changes},comparison,[['aliases.wikblb']])};
  }
  const good = compare(originalRecords);
  assert.equal(good.coverage.mainRedirectTargetComparison,'matched');
  const changedRecords = originalRecords.map(a=>a.source_title===altered.source_title?altered:a);
  const bad = compare(changedRecords);
  assert.equal(bad.stat.xmlMainTargetsSha256,good.stat.xmlMainTargetsSha256);
  assert.equal(bad.stat.xmlMainDestinationMismatches,1);
  assert.equal(bad.coverage.mainRedirectTargetComparison,'different-destination');
  assert.equal(bad.coverage.readerReviewPending,true);
  assert.equal(compare(changedRecords,{decoded:1}).coverage.mainRedirectTargetComparison,'incomplete-decode');
});

test('Web compares completed aliases to the source-present part of the native producer census',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'alias-population-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const selected=sha('selected generation'), producerIndexSha256=sha('selected index');
  async function compare(overlap,alias_pages,redirects=1,unavailable=1){
    const census={input_pages:2,page_index_sha256:producerIndexSha256,namespaces_checked:true,
      namespace_rows:{0:2},redirect_rows:{0:redirects},rows_without_source:{0:unavailable}};
    if(overlap!==undefined) census.redirect_rows_without_source=overlap;
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:1,publication_manifest_sha256:selected,producer_page_index:census});
    await writeFile(path.join(root,'reader.json'),bytes);
    const row={sha:selected,count:'1',summary:'reader.json',summarySha:sha(bytes)};
    return nativeScan(row,selected,root,undefined,undefined,{inputPages:2,producerIndexSha256,namespaceRows:{0:2},
      dispositions:[{id:0,kind:'language',input_rows:2,source_unavailable_rows:unavailable,expanded_pages:1,
        fallback_pages:0,alias_pages}]});
  }
  assert.equal((await compare({0:1},0)).nativeProducerPageComparison,'matched-by-namespace');
  assert.equal((await compare({},1)).nativeProducerPageComparison,'matched-by-namespace');
  await assert.rejects(compare({0:1},1),/redirect count differs/);
  await assert.rejects(compare({},0),/redirect count differs/);
  // Legacy summaries do not report the overlap; neither zero nor one is known.
  assert.equal((await compare(undefined,0)).nativeProducerPageComparison,'matched-by-namespace');
  assert.equal((await compare(undefined,1)).nativeProducerPageComparison,'matched-by-namespace');
  for (const overlap of [null,[],{42:1},{0:2},{0:0}])
    await assert.rejects(compare(overlap,0),/producer redirect availability/);
  await assert.rejects(compare({},1,2,1),/producer redirect availability/); // disjoint sets cannot contain three of two rows
});

test('Web does not spend one source redirect on both the homepage and an output alias',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'home-dispositions-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const selected=sha('controlled manifest'),producerIndexSha256=sha('selected index');
  async function compare(redirects,aliasPages,missing) {
    const census={input_pages:5,page_index_sha256:producerIndexSha256,namespaces_checked:true,
      namespace_rows:{0:5},redirect_rows:redirects?{0:redirects}:{},rows_without_source:{0:1}};
    if(missing!==undefined)census.redirect_rows_without_source=missing?{0:missing}:{};
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:2,publication_manifest_sha256:selected,producer_page_index:census});
    await writeFile(path.join(root,'reader.json'),bytes);
    const disposition={id:0,kind:'language',input_rows:5,site_metadata_rows:2,source_unavailable_rows:1,
      expanded_pages:2,fallback_pages:0};
    if(aliasPages!==undefined)disposition.alias_pages=aliasPages;
    return nativeScan({sha:selected,count:'2',summary:'reader.json',summarySha:sha(bytes)},selected,root,undefined,undefined,
      {inputPages:5,producerIndexSha256,namespaceRows:{0:5},dispositions:[disposition]});
  }
  for(const args of [[1,0,0],[2,1,0],[2,1,undefined]])
    assert.equal((await compare(...args)).nativeProducerPageComparison,'matched-by-namespace');
  await assert.rejects(compare(0,undefined,0),/site metadata/i);
  await assert.rejects(compare(1,1,0),/redirect count/);
  await assert.rejects(compare(2,1,1),/redirect count/);
});

test('Italian selected member lookup matches the entire retained native FFI entry',async()=>{
  // This fixture is one complete entry, not a generation or a whole Italian edition.
  const dir=fileURLToPath(new URL('../tests/fixtures/it-cediglia-disclosure/',import.meta.url));
  const nativeBytes=await readFile(path.join(dir,'entry.json'));
  assert.equal(sha(nativeBytes),'24858c50a946139afa44c87d4d4f34bf4c53b7dc519b9aca6d130e9f01c3ed70');
  const {redirect,alias,...native}=JSON.parse(nativeBytes);
  assert.equal(redirect,null); assert.equal(alias,null);
  const name='languages/2cb4c2ac5779606a1fc2ff523ddacb4fd3a31294935a676b44c8e5a966586c5a.wikblb';
  const {source,index}=await openPublicationIndex(dir,name,{size:8368,
    sha256:'43cd39cdfbd3cf14a1dee5e925a872e5b718184d27446690d8e3c6007ff80ee0'});
  assert.deepEqual(index.rows.map(r=>r.title),['cediglia']);
  const owner={source,...index,id:name,name};
  const hit=exact(collections([owner]),{context:name,title:'cediglia'});
  const web=await readEntry([owner],hit,(d,r)=>d.source.read(r.offset,r.length));
  // Adapt only the native schema's known spelling and nullable defaults.
  // Do not project the actual Web output: unexpected fields or lost owners fail.
  function expected(v){
    if(Array.isArray(v))return v.map(expected);
    if(!v||typeof v!=='object')return v;
    const obj=Object.fromEntries(Object.entries(v).map(([k,x])=>[k,expected(x)]));
    if(Object.hasOwn(obj,'list_path')&&Array.isArray(obj.spans)){
      obj.path=obj.list_path; delete obj.list_path;
      if(obj.table===null)delete obj.table;
      if(obj.feature===null)delete obj.feature;
    }
    if(Object.hasOwn(obj,'trail')&&Object.hasOwn(obj,'text')&&Object.hasOwn(obj,'target'))obj.background??=null;
    return obj;
  }
  assert.deepEqual(web,{...expected(native),presentation_version:'DPRa',source_title:'cediglia',
    source_edition:null,navigation_context:name});
});

test('the full Manx Welsh source-marker cohort cannot be satisfied by the retained 64-title member', async t => {
  const {reviewedLanguageRecords,reviewedMember,reviewedRecordCoverage,nativeOwnerReviewIssue}=await import('./check-edition-record-owners.mjs');
  const data=(await import('../../compiler/tools/reviewed_source_page_counts.json',{with:{type:'json'}})).default;
  const pin='e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0', review=data[pin];
  const records=await reviewedLanguageRecords('gvwiktionary',pin,{includeSourceCohort:true});
  const welsh=records.filter(r=>r.heading==='Welsh');
  assert.equal(records.length,210);
  assert.equal(welsh.length,73);
  const dir=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const {index}=await openPublicationIndex(dir,'welsh.wikblb.xz',
    {size:2984,sha256:'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae'});
  const coverage=reviewedRecordCoverage(welsh,[reviewedMember(welsh,index)],true);
  assert.equal(coverage.matched,64);
  assert.deepEqual(coverage.missing.map(r=>r.title).sort(),['barf','bitw','blodyn','ceffyl','dŵr','llaeth','llwynog','pili-pala','teisen']);
  assert.ok(coverage.missing.every(r=>r.reason==='missing-title' && r.code==='cy'));
  assert.equal(welsh.find(r=>r.title==='barf').soleOwner,undefined);
  const tmp=await mkdtemp(path.join(tmpdir(),'welsh-source-scope-'));
  t.after(()=>rm(tmp,{recursive:true,force:true}));
  const selected=await manxSelection(new URL('../../compiler/tools/testdata/',import.meta.url));
  const metadata=JSON.stringify({edition:selected.edition,date:selected.date,status:'empty',blobs:0,
    build_inputs:{files:selected.inputs},publication_files:{}});
  await writeFile(path.join(tmp,'complete.json'),metadata);
  await verifyPublicationEvidence(tmp,selected.edition,'empty',sha(metadata),pin); // source binding only
  const seal=sha('selected generation');
  async function compare(n,cohort) {
    const report={scan_complete:true,status:'passed',publication_manifest_sha256:seal,source_inventory_sha256:pin,
      records:n,reviewed_language_records:{expected:n,matched:n,page_index_sha256:review.page_index_sha256,
      cases_sha256:review.language_cases_sha256,single_owner_cases:review.single_owner_cases,unexpected_owner_count:0,
      source_marker_cohort:cohort}};
    const raw=JSON.stringify(report);await writeFile(path.join(tmp,'native.json'),raw);
    return (await nativeScan({sha:seal,count:String(n),summary:'native.json',summarySha:sha(raw)},seal,tmp,pin)).nativeReviewedLanguageRecords;
  }
  const old=await compare(155,undefined);
  assert.equal(nativeOwnerReviewIssue(records,old).additionalRecordsNotReviewed,55);
  assert.equal(nativeOwnerReviewIssue(records,await compare(210,review.source_marker_cohort)),null);
  await assert.rejects(compare(155,review.source_marker_cohort),/reviewed language record coverage/);
  await assert.rejects(compare(210,{...review.source_marker_cohort,page_ids:review.source_marker_cohort.page_ids.slice(1)}),/review differs/);
});

test('source-owned Manx noun lists require a full ordered decoded definition under the right code',async()=>{
  const {reviewedLanguageRecords,observeDirectNoun,directNounCoverage}=await import('./check-edition-record-owners.mjs');
  const required=new Map(), pin='e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  assert.equal(await reviewedLanguageRecords('gvwiktionary',sha('other generation'),{directNouns:required}),null);
  assert.equal(required.size,0);
  await reviewedLanguageRecords('gvwiktionary',pin,{directNouns:required});
  let seen={};
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  let water;
  for(const [name,size,sha256] of [
    ['vietnamese.wikblb',3114,'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'],
    ['welsh.wikblb.xz',2984,'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae']]) {
    const {source,index}=await openPublicationIndex(root,name,{size,sha256});
    const member={...index,source,id:name,name}, views=collections([member]);
    for(const row of member.rows){
      const e=await readEntry([member],exact(views,{context:name,title:row.title}),(_,r)=>source.read(r.offset,r.length));
      if(e.title==='nước') water=e;
      observeDirectNoun(required,seen,e);
    }
    seen=JSON.parse(JSON.stringify(seen)); // persisted member/row cursor state
  }
  const all=directNounCoverage(required,seen);
  assert.deepEqual([all.expectedTitles,all.matchedTitles,all.expectedDefinitions,all.matchedDefinitions],[206,0,212,53]);
  assert.equal(all.missing.filter(x=>x.reason==='noun-organization').length,51);
  assert.equal(all.missing.filter(x=>x.reason==='no-language-record').length,155);
  assert.ok(all.missing.some(x=>x.title==='гліна' && x.revision===14164 && x.code==='be'));
  assert.equal(all.missing.find(x=>x.title==='nước').reason,'noun-organization');
  const id=required.get('nước').page;
  const defects=[
    [e=>{e.language_code='en';},'language-code'],
    [(_,b)=>{b.reverse();},'definition-content'],
    [(_,b)=>{b[0].path='##';},'definition-content'],
    [(_,b)=>{b[0].spans[0].target='soo';},'definition-content'],
    [(_,b)=>{b[1].spans.at(-1).italic=false;},'definition-content'],
    [(_,b)=>{b[1].spans[0].font_scale=0;},'definition-run'],
    [(_,b)=>{b.push(b[0]);},'definition-count']
  ];
  for(const [mutate,reason] of defects) {
    const e=structuredClone(water), b=e.sections.flatMap(s=>s.blocks).filter(v=>v.kind==='definition');
    const rows={}; mutate(e,b);
    e.sections=[{blocks:b}];
    observeDirectNoun(required,rows,e);
    assert.equal(rows[id],reason);
  }
  observeDirectNoun(required,seen,water);
  assert.equal(seen[id],'multiple-language-records');
});


test('dated Manx word classes own their ordered glosses, not equivalent text elsewhere',async()=>{
  const {reviewedLanguageRecords,observeWordPart,wordPartCoverage}=await import('./check-edition-record-owners.mjs');
  const required=new Map(), nouns=new Map(), pin='e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  for(const [edition,hash] of [['viwiktionary',pin],['gvwiktionary',sha('new inputs')]]) {
    assert.equal(await reviewedLanguageRecords(edition,hash,{wordParts:required}),null);
    assert.equal(required.size,0);
  }
  await reviewedLanguageRecords('gvwiktionary',pin,{wordParts:required,directNouns:nouns});
  assert.equal(required.size,32);
  assert.ok([...required.keys()].every(title=>!nouns.has(title)));
  const observe=(e,seen={})=>{observeWordPart(required,seen,e);return seen;};
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  let seen={};
  for(const [name,size,sha256] of [
    ['welsh.wikblb.xz',2984,'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae'],
    ['vietnamese.wikblb',3114,'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446']]){
    const {source,index}=await openPublicationIndex(root,name,{size,sha256});
    for(const row of index.rows){
      if(!required.has(row.title))continue;
      const bytes=await source.read(row.offset,row.length);
      observe(decode(bytes,{...index.metadata,title:row.title}),seen);
    }
    seen=JSON.parse(JSON.stringify(seen));
  }
  const old=wordPartCoverage(required,seen);
  assert.deepEqual([old.expected,old.matched,old.definitions,old.matchedDefinitions],[32,0,33,0]);
  assert.equal(old.missing.filter(x=>x.reason==='lexical-owner').length,23);
  assert.deepEqual(old.missing.filter(x=>x.reason==='no-language-record').map(x=>x.title).sort(),
    ['barf','bitw','blodyn','ceffyl','dŵr','llaeth','llwynog','pili-pala','teisen']);
  assert.deepEqual(required.get('bitw').senses,[['feer veg',[[0,4,'feer'],[5,8,'beg']],[]]]);
  const bytes=await readFile(new URL('../../compiler/tools/testdata/gv-vietnamese-etymology/cases.json',import.meta.url));
  assert.equal(sha(bytes),'860a28ea82f07a3fa32b0cce47cd638fa7eb61f00965c49fd343e552dd976a9d');
  const c=JSON.parse(bytes).find(x=>x.title==='mặt trời');
  const entry=decode(Buffer.from(c.expected_hex,'hex'),{title:c.title,kind:'language',language:'Vietnamese',language_code:'vi'});
  const id=required.get(c.title).page;
  assert.equal(observe(entry)[id],'matched'); // later Writer frame, NOT a whole generation
  for(const [change,why] of [
    [(e)=>e.language_code='cy','language-member'],
    [(e)=>e.sections[0].title='Other','language-section'],
    [(e,l)=>{e.sections.splice(2,0,{level:2,title:'Other',blocks:[]});++l.section;},'language-section'],
    [(_,l)=>l.kind='Verb','lexical-owner'],
    [(e,l)=>e.sections[l.section].title='Breear','part-of-speech-section'],
    [(_,l)=>l.definitions.length=0,'sense-count'],
    [(_,l)=>l.definitions[0].notes.push(1),'sense-owner'],
    [(_,l)=>l.definitions[0].block=0,'sense-owner'],
    [(e,l)=>e.sections[l.section].blocks[1].spans[0].target='not grian','sense-content'],
  ]){
    const x=structuredClone(entry);change(x,x.organization.lexemes[0]);assert.equal(observe(x)[id],why);
  }
  const foreign=structuredClone(entry);foreign.language_code='en';foreign.language='English';foreign.sections[0].title='Baarle';
  assert.deepEqual(observe(foreign),{});
  const saved=observe(foreign,observe(entry));assert.equal(saved[id],'matched');
  assert.equal(observe(entry,JSON.parse(JSON.stringify(saved)))[id],'duplicate-record');
});

test('reviewed native Writer frames distinguish correct noun bodies from missing or misdirected lexemes',async()=>{
  const {reviewedLanguageRecords,observeDirectNoun,directNounCoverage}=await import('./check-edition-record-owners.mjs');
  const required=new Map(), pin='e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  await reviewedLanguageRecords('gvwiktionary',pin,{directNouns:required});
  const raw=await readFile(new URL('../../compiler/tools/testdata/gv-multilingual-linked-nouns/cases.json',import.meta.url));
  assert.equal(sha(raw),'366835afbbd1c30cfcdcecb2605f06e6c90aa37d0b7b1ba6d5c11977ef4d582e');
  const prior={}, accepted={};
  for(const c of JSON.parse(raw)){
    // The original Writer case provides the member context; standalone DPR
    // frames do not prove inclusion in a published language member.
    const meta={kind:'language',language:c.owner,language_code:c.code,title:c.title};
    observeDirectNoun(required,prior,decode(Buffer.from(c.original,'hex'),meta));
    const updated=decode(Buffer.from(c.expected,'hex'),meta);
    observeDirectNoun(required,accepted,updated);
    if(c.title==='gobhar'){
      const id=required.get(c.title).page;
      for(const change of [e=>e.organization.lexemes[0].definitions[0].block=0,
                           e=>e.organization.lexemes[0].kind='Verb',e=>e.organization.lexemes[0].section=0,
                           e=>e.organization.other_sections.push(1),e=>e.organization.lexemes[0].definitions[0].block_path=[0],
                           e=>e.organization.lexemes[0].other_blocks.push(1),
                           ...['examples','quotations','notes'].map(role=>e=>e.organization.lexemes[0].definitions[0][role].push(1))]){
        const e=structuredClone(updated);change(e);const seen={};
        observeDirectNoun(required,seen,e);assert.equal(seen[id],'noun-organization');
      }
    }
  }
  const before=directNounCoverage(required,prior), after=directNounCoverage(required,accepted);
  assert.deepEqual([before.matchedDefinitions,before.matchedTitles,after.matchedDefinitions],[39,0,39]);
  assert.equal(after.matchedTitles,39);
  assert.equal(Object.keys(accepted).length,39);
});

test('Reader noun organization is distinct from a matching gloss count and cannot cross source generations',async t=>{
  const dir=await mkdtemp(path.join(tmpdir(),'native-direct-nouns-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const selected=sha('complete manifest'), source='e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  const scope={xml_sha1:'f624470195b8747f3bd499deed8eb619bafc277c',pages:206,definitions:212,organized_pages:206,
    table_sha256:'718026542fac1c6f6f89e29059c13b59b114119fcb8723483ffe53f3348b29f4'};
  async function read(nouns,status='passed',sourceHash=source,counts={eligible:212,matched:212,unmatched:0},records=206){
    const body=JSON.stringify({records,scan_complete:true,status,publication_manifest_sha256:selected,
      source_inventory_sha256:sourceHash,...counts,direct_noun_lists:nouns});
    await writeFile(path.join(dir,'reader.json'),body);
    return nativeScan({sha:selected,count:String(records),summary:'reader.json',summarySha:sha(body)},selected,dir,sourceHash);
  }
  assert.deepEqual((await read(scope)).nativeDirectNounLists,scope);
  assert.equal((await read(undefined)).nativeDirectNounLists,undefined);
  const partial={...scope,organized_pages:0};
  assert.deepEqual((await read(partial,'failed')).nativeDirectNounLists,partial);
  // Old reports attest organization in the expected member, not absence
  // of a conflicting copy under a different language.
  assert.equal((await read(scope)).nativeDirectNounLists.other_language_pages,undefined);
  const exclusive={...scope,other_language_pages:0,exclusive_sense_roles:true};
  assert.deepEqual((await read(exclusive)).nativeDirectNounLists,exclusive);
  assert.equal((await read({...scope,other_language_pages:0})).nativeDirectNounLists.exclusive_sense_roles,undefined);
  await assert.rejects(read({...scope,exclusive_sense_roles:true}),/exclusive noun sense/);
  await assert.rejects(read({...exclusive,exclusive_sense_roles:1}),/exclusive noun sense/);
  const rooted={...exclusive,language_section_roots:true};
  assert.deepEqual((await read(rooted)).nativeDirectNounLists,rooted);
  await assert.rejects(read({...scope,language_section_roots:true}),/noun language section/);
  await assert.rejects(read({...exclusive,language_section_roots:1}),/noun language section/);
  const conflict={...partial,other_language_pages:1};
  assert.deepEqual((await read(conflict,'failed')).nativeDirectNounLists,conflict);
  await assert.rejects(read({...partial,organized_pages:1,other_language_pages:1},'failed',source,undefined,1),/single-owner noun/);
  for (const n of [1,-1,true,1.25])
    await assert.rejects(read({...scope,other_language_pages:n}),/single-owner noun/);
  await assert.rejects(read(partial),/source noun list/);
  await assert.rejects(read(scope,'passed',source,undefined,205),/source noun list/);
  await assert.rejects(read({...scope,table_sha256:sha('swapped IDs')}),/source noun list/);
  // An older report validated the gloss list but not the inflection or its owner.
  await assert.rejects(read({...scope,pages:189,definitions:195,organized_pages:189,
    table_sha256:'13ba2500aaa0c981b5b70aca00eac80f568c75c71acbe3c61102e18041505ff2'}),/source noun list/);
  await assert.rejects(read({...scope,definitions:211}),/source noun list/);
  await assert.rejects(read({...scope,xml_sha1:'0'.repeat(40)}),/source noun list/);
  await assert.rejects(read(scope,'passed',sha('different dump')),/source noun list/);
  await assert.rejects(read(scope,'failed',source,{eligible:212,matched:211,unmatched:1}),/source noun list/);
});

test('noun intake rejects a lost inflection even with the right headword, definitions and noun section',async()=>{
  const {reviewedLanguageRecords,observeDirectNoun,directNounCoverage}=await import('./check-edition-record-owners.mjs');
  const required=new Map(), accepted={};
  await reviewedLanguageRecords('gvwiktionary','e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0',{directNouns:required});
  for(const [file,pin] of [
    ['cases','f85a910c6e4369c2837c1a241a37079284b918e394b021078e4fac3631194f24'],
    ['genitive','fb1218395a644ce3d683b2f3a44dac89853ec04da604b6ae0bb287404792b379'],
    ['linked-genitive','cd4843f24f41632ce4cc5cb0bbbb2975e776d3bc0bbc18ce4a1cb6cd4da8f6d6'],
  ]){
    const bytes=await readFile(new URL('../../compiler/tools/testdata/gv-german-plural/'+file+'.json',import.meta.url));
    assert.equal(sha(bytes),pin);
    for(const c of JSON.parse(bytes)){
      const e=decode(Buffer.from(c.expected_hex,'hex'),{kind:'language',language:'German',language_code:'de',title:c.title});
      const id=required.get(c.title).page;
      observeDirectNoun(required,accepted,e); assert.equal(accepted[id],'matched',c.title);
      // Keep all lexical runs, references and member metadata intact.
      // A noun under a foreign, duplicated or detached H2 is not a match.
      for(const prefix of [[],[{...e.sections[0],title:'Bascish'}],[e.sections[0],e.sections[0]],
        [e.sections[0],{...e.sections[0],level:1}]]) {
        const wrong=structuredClone(e),noun=wrong.organization.lexemes[0];
        const section=wrong.sections[noun.section];wrong.sections=[...prefix,section];noun.section=prefix.length;
        wrong.organization.other_sections=prefix.map((_,i)=>i);
        const seen={};observeDirectNoun(required,seen,wrong);
        assert.equal(seen[id],'noun-language-section',c.title);
        assert.equal(directNounCoverage(required,seen).matchedDefinitions,1);
      }
      for(const change of [
        n=>n.introduction=[],
        n=>n.introduction=[1],
        n=>n.introduction_paths=[[0]],
        n=>n.other_blocks=[0],
        (n,b)=>b.spans.find(s=>s.target===c.plural).target=c.title,
        (n,b)=>b.spans.find(s=>s.target===c.plural).bold=false,
        (n,b)=>b.spans[0].text+='!',
      ]){
        const copy=structuredClone(e),noun=copy.organization.lexemes[0];
        change(noun,copy.sections[noun.section].blocks[0]);
        const seen={};observeDirectNoun(required,seen,copy);
        assert.equal(seen[id],'noun-headword',c.title);
        assert.equal(directNounCoverage(required,seen).matchedDefinitions,1);
      }
    }
  }
  assert.equal(Object.keys(accepted).length,20);
});

test('a completed ordinary-only native scan must account for both literal lookup destinations', async t => {
  const root=fileURLToPath(new URL('../tests/fixtures/',import.meta.url)), name='supplemental.wikblb';
  const identity={size:263,sha256:'65b85eeaa867d0f2f6a55be2350ea1d0cbc8d8cbe58a11ef192a8bbf06dc2b9c'};
  const {index,source}=await openPublicationIndex(root,name,identity);
  const member={...index,source,id:name,name},views=collections([member]);
  const direct=[];
  for(const {title} of member.rows){
    const hit=exact(views,{context:name,title});
    const entry=await readEntry([member],hit,(owner,row)=>owner.source.read(row.offset,row.length));
    assert.equal(entry.redirect,undefined);
    direct.push(entry.title);
  }
  assert.deepEqual(direct,['Annexe:école','Appendix:école']);
  // Actual raw index and Web lookups; controlled scan summaries, not a native run.
  const dir=await mkdtemp(path.join(tmpdir(),'direct-destinations-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const selected=sha('ordinary fixture selection'), inputs=sha('fixture source inventory'), count=direct.length;
  const stat={sourceInventorySha256:inputs,selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,
    indexed:count,decoded:count,views:[count,count]};
  const finish=(scan,changes={},files=[[name,identity]])=>editionCoverage({...stat,...changes},scan,files);
  const scan=async n=>{
    const raw=JSON.stringify({scan_complete:true,status:'passed',records:n,publication_manifest_sha256:selected,
      source_inventory_sha256:inputs});
    await writeFile(path.join(dir,'summary.json'),raw);
    return nativeScan({sha:selected,count:String(n),summary:'summary.json',summarySha:sha(raw)},selected,dir,inputs);
  };
  for(const n of [0,1,2,3]){
    const native=await scan(n), result=finish(native);
    assert.equal(result.fullLayoutAtBothWidths,true); // independent Web coverage
    assert.equal(result.nativeComparison,'matched'); // same selected bytes
    if(n===count)assert.equal(result.readerReviewPending,undefined);
    else{
      assert.equal(result.readerReviewPending,true);
      assert.deepEqual(result.nativeDirectRecordMismatch,{indexed:count,nativeDistinct:n});
    }
    const incomplete=finish(native,{indexFailures:1,completedMembers:0});
    assert.equal(incomplete.nativeDirectRecordMismatch,undefined);
    // Shared redirects can legitimately coalesce with an ordinary destination.
    assert.equal(finish(native,{members:2,completedMembers:2},[[name],['aliases.wikblb.xz']]).nativeDirectRecordMismatch,undefined);
  }
});

test('selected storage agrees with the raw Betawi and packed Cherokee members', async () => {
  const {openSource} = await import('./xz.js');
  for (const [url,name,digest,kind] of [
    ['../tests/fixtures/bew-pisany/','languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb',
      'f837afb12a46307490464f8604acd56b68f8c81b6bb35c9e67c18de7a517f2e7','language'],
    ['./testdata/chr-redirect/','aliases.wikblb.xz',
      'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3','alias'],
  ]) {
    const root=fileURLToPath(new URL(url,import.meta.url));
    const blob=await openAsBlob(path.join(root,name)), expected={size:blob.size,sha256:digest};
    const {source,index}=await openPublicationIndex(root,name,expected);
    assert.equal(index.metadata.kind,kind);
    assert.equal(source.size,(await openSource(blob)).size); // loose-file sniffing remains supported
    const wrong=name.endsWith('.xz')?name.slice(0,-3):name+'.xz';
    await assert.rejects(openSource(blob,wrong),/storage representation/);
  }
});

test('a matching manifest digest cannot credit a raw member named as XZ at scan or resume',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'storage-mismatch-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const bytes=dictionaryBlob(5,[['term',presentation()]]), expected={size:bytes.length,sha256:sha(bytes)};
  const name='rhymes.wikblb.xz';
  await writeFile(path.join(root,name),bytes);
  const stamps=new Map();
  for(const check of [()=>openPublicationIndex(root,name,expected,stamps),
    ()=>verifiedPublicationBlob(root,name,expected,stamps),
    ()=>verifyCreditedMembers(root,[[name,expected]],new Set([name]),1,null,stamps),
    ()=>verifyCreditedMembers(root,[[name,expected]],new Set([name]),0,{member:name},stamps)]){
    await assert.rejects(check,/storage representation/);
    assert.equal(stamps.size,0);
  }
});

test('selected XML page identity is independent of rendering and distinguishes unknown from measured zero', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'source-pages-'));
  t.after(() => rm(dir, {recursive:true,force:true}));
  const generation = sha('generation'), source = sha('discovery');
  const stat = {sourceInventorySha256:source, selectedStatus:'empty', members:0,completedMembers:0,
    indexFailures:0,indexed:0,decoded:0,views:[0,0]};
  async function result(n, change=()=>{}, namespaces=true, scanSource=source) {
    const namespace_rows = n ? {0:n} : {};
    const pin = sha('producer index for '+n);
    const common = {input_pages:n,namespace_rows,namespaces_checked:namespaces};
    const report = {publication_manifest_sha256:generation,source_inventory_sha256:source,records:0,status:'passed',scan_complete:true,
      producer_page_index:{...common,page_index_sha256:pin,distinct_revision_id_rows:n,redirect_rows:{},rows_without_source:{}},
      source_xml_page_coverage:{...common,matched_page_ids_index_sha256:pin,distinct_page_id_rows:n,matched_revision_id_rows:n}};
    change(report);
    const bytes = JSON.stringify(report);
    await writeFile(path.join(dir,'scan.json'),bytes);
    const scan = await nativeScan({sha:generation,count:'0',summary:'scan.json',summarySha:sha(bytes)},generation,dir,scanSource,
      undefined,{inputPages:n,producerIndexSha256:pin,namespaceRows:namespaces ? namespace_rows : undefined});
    return editionCoverage(stat,scan,[]);
  }
  for (const n of [0,3]) {
    const complete=await result(n);
    assert.equal(complete.sourcePageIdentities,'matched');
    assert.equal(complete.nativeXmlIndexedRevisionRows,n);
    assert.equal((await result(n,r=>delete r.producer_page_index.distinct_revision_id_rows)).sourcePageIdentities,'missing-distinct-revisions');
    const prior=await result(n,r=>{delete r.producer_page_index; delete r.source_xml_page_coverage;});
    assert.equal(prior.sourcePageIdentities,'missing-namespace-comparison');
    assert.equal(prior.nativeScanEvidenceMissing,undefined);
    assert.equal(prior.emptyCatalog,true);
    assert.equal((await result(n,r=>delete r.source_xml_page_coverage.distinct_page_id_rows)).sourcePageIdentities,'missing-distinct-pages');
    assert.equal((await result(n,r=>delete r.source_xml_page_coverage.matched_revision_id_rows)).sourcePageIdentities,'missing-page-revisions');
    assert.equal((await result(n,r=>{delete r.source_xml_page_coverage.matched_page_ids_index_sha256;
      delete r.source_xml_page_coverage.matched_revision_id_rows;})).sourcePageIdentities,'missing-index-membership');
    assert.equal((await result(n,undefined,false)).sourcePageIdentities,'missing-namespace-comparison');
  }
  assert.equal((await result(3,r=>r.source_xml_page_coverage.matched_revision_id_rows=2)).sourcePageIdentities,'missing-page-revisions');
  assert.equal((await result(3,undefined,true,sha('other inputs'))).sourcePageIdentities,'no-bound-scan');
  const repeated=await result(3,r=>r.producer_page_index.distinct_revision_id_rows=2);
  assert.equal(repeated.sourcePageIdentities,'repeated-page-revisions');
  assert.equal(repeated.readerReviewPending,true);
  for (const bad of [true,-1,1.5,4,'3'])
    await assert.rejects(result(3,r=>r.producer_page_index.distinct_revision_id_rows=bad),/Invalid distinct producer revision count/);
  const review=await result(3,r=>r.status='failed');
  assert.equal(review.sourcePageIdentities,'matched');
  assert.equal(review.readerReviewPending,true); // page identity does not pardon a Reader finding
});

test('strict page accounting rejects an unbound inventory before opening its output', async t => {
  const dir = await mkdtemp(path.join(tmpdir(),'strict-pages-'));
  t.after(()=>rm(dir,{force:true,recursive:true}));
  const list=path.join(dir,'local.tsv'), out=path.join(dir,'unused');
  await writeFile(list,'edition\tstatus\toutput_directory\tcomplete_sha256\n');
  const script=fileURLToPath(new URL('check-edition-layout.mjs',import.meta.url));
  await assert.rejects(promisify(execFile)(process.execPath,[script,list,out,edition,'--require-source-pages']),
    error=>error.code===1 && /needs a source-bound edition inventory/.test(error.stderr));
  assert.deepEqual(await readdir(dir),['local.tsv']);
});

test('generation-bound native text extents must fit the selected index and decoded members',async t=>{
  const raw=await readFile(new URL('../../compiler/tools/testdata/hsb-figure242/page-index.tsv',import.meta.url));
  const pin=sha(raw);
  assert.equal(pin,'bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce');
  const [header,...lines]=raw.toString('utf8').trimEnd().split('\n');
  assert.equal(header,'# dict-page-index-v3\tmultistream-zstd');
  const rows={},members=new Set(),proof={nonempty_rows:0,members_with_text:0,text_bytes:0,largest_end:0};
  for(const line of lines){
    const fields=line.split('\t'),[stream,start,size]=fields,ns=fields[10];
    rows[ns]=(rows[ns]??0)+1;
    if(+size){members.add(stream); proof.nonempty_rows++; proof.text_bytes+=+size; proof.largest_end=Math.max(proof.largest_end,+start + +size);}
  }
  proof.members_with_text=members.size;
  assert.deepEqual(proof,{nonempty_rows:7006,members_with_text:109,text_bytes:26729754,largest_end:1132920});
  const root=await mkdtemp(path.join(tmpdir(),'native-index-ranges-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const selected=sha('controlled generation');
  async function examine(ranges,absent={},blank=false){
    const source={inputPages:blank?0:lines.length,producerIndexSha256:blank?sha(header+'\n'):pin,namespaceRows:blank?{}:rows};
    const census={input_pages:source.inputPages,page_index_sha256:source.producerIndexSha256,namespaces_checked:true,
      namespace_rows:source.namespaceRows,redirect_rows:{},rows_without_source:absent};
    if(ranges!==undefined)census.compressed_text_ranges=ranges;
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:blank?0:1,publication_manifest_sha256:selected,producer_page_index:census});
    await writeFile(path.join(root,'reader.json'),bytes);
    return nativeScan({sha:selected,count:blank?'0':'1',summary:'reader.json',summarySha:sha(bytes)},selected,root,undefined,undefined,source);
  }
  assert.deepEqual((await examine(proof)).nativeProducerTextRanges,proof);
  assert.equal((await examine(undefined)).nativeProducerTextRanges,undefined);
  const empty={nonempty_rows:0,members_with_text:0,text_bytes:0,largest_end:0};
  assert.deepEqual((await examine(empty,{},true)).nativeProducerTextRanges,empty);
  for(const bad of [null,{},[],{...proof,text_bytes:1},{...proof,members_with_text:0},
    {...proof,members_with_text:7010},{...proof,largest_end:128*1024*1024+1},
    {...proof,largest_end:245227},{...proof,text_bytes:3.5},{...proof,largest_end:-1},{...empty,text_bytes:1},
    {...empty,largest_end:1}])await assert.rejects(examine(bad),/compressed text ranges/);
  await assert.rejects(examine(proof,{0:11}),/compressed text ranges/);
});

test('edition intake binds Serbian 日 table contents to their original cells, not a bag of links', async t=>{
  const root=fileURLToPath(new URL('../../android/app/src/androidTest/assets/sr-empty/',import.meta.url));
  const member={size:9988,sha256:'87f98c982729ab8d8b58e563ec2dd1895984119bacb740eca721e4084865a617'};
  const {index,source}=await openPublicationIndex(root,'original-ja.wikblb.xz',member);
  const [row]=index.rows;
  assert.deepEqual([index.rows.length,row.title,index.metadata.language],[1,'日','Јапански']);
  const entry=decode(await source.read(row.offset,row.length),{...index.metadata,title:row.title});
  // Cross-implementation golden from the saved native Reader, not a whole-edition receipt.
  const proof={count:7,sha256:'c6a66f0764cb3fe0503473f48d729e32b25e095b1845bdeb404bf86864a96a0d'};
  const link_languages={count:337,sha256:'934ee866825709d9eb2224f8085bc11d329d740b542bc9622bf593364c8240f1'};
  const tmp=await mkdtemp(path.join(tmpdir(),'table-cell-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const selected=sha('single-member table control'), name='languages/'+sha(index.metadata.language)+'.wikblb.xz';
  async function reader(direct_tables) {
    const body=JSON.stringify({status:'passed',scan_complete:true,records:1,publication_manifest_sha256:selected,direct_tables});
    await writeFile(path.join(tmp,'scan.json'),body);
    return nativeScan({sha:selected,count:'1',summary:'scan.json',summarySha:sha(body)},selected,tmp);
  }
  const report=await reader({...proof,link_languages});
  const stat={members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[0,0]};
  function compare(e,r=report,extra={}) {
    const inventory={ordinary:[],redirects:{}};
    recordIndexSearchKeys(inventory,index,false,false,false,false,r.nativeDirectTables ?? true);
    const view=inventory.ordinary[0];
    assert.deepEqual(view.slice(3,7),[null,null,null,null]);
    view[7]=extendDirectTables(view[7],e);
    return editionCoverage({...stat,searchKeyIndexes:inventory,...extra},r,[[name,member]]);
  }
  const actual=compare(entry);
  assert.deepEqual(actual.webDirectTables,proof);
  assert.equal(actual.nativeDirectTableComparison,'matched');
  assert.deepEqual(actual.webTableLinkLanguages,link_languages);
  assert.equal(actual.nativeTableLinkLanguageComparison,'matched');
  // The retained ruby reading is itself a link. A wrong language is invisible
  // to the legacy grid, even when every written label and target is correct.
  const shifted=structuredClone(entry);
  const reading=shifted.sections.find(s=>s.title==='See also').blocks[0].table.rows[2].cells[2]
    .spans[0].ruby.segments[0].annotations[0].spans[0];
  assert.deepEqual([reading.kind,reading.text,reading.language],['link','ふつ','ja']);
  reading.language='sr';
  const wrong=compare(shifted);
  assert.equal(wrong.nativeDirectTableComparison,'matched');
  assert.equal(wrong.nativeTableLinkLanguageComparison,'different');
  assert.equal(wrong.webTableLinkLanguages.count,337);
  assert.equal(wrong.readerReviewPending,true);
  const emptyHash=createHash('sha256').update('language\0Јапански\0').update(Buffer.alloc(32)).digest('hex');
  const zero={count:0,sha256:emptyHash};
  const noGrids=compare({...entry,sections:[]},await reader({...zero,link_languages:zero}));
  assert.equal(noGrids.nativeDirectTableComparison,'no-direct-tables');
  assert.equal(noGrids.nativeTableLinkLanguageComparison,'no-tagged-table-links');
  const old=compare(entry,await reader(proof));
  assert.equal(old.nativeDirectTableComparison,'matched');
  assert.equal(old.nativeTableLinkLanguageComparison,'unreported');
  assert.equal(compare(entry,report,{decoded:0}).nativeTableLinkLanguageComparison,'incomplete-web-decode');
  assert.equal(compare(entry,report,{completedMembers:0}).nativeTableLinkLanguageComparison,'incomplete-web-index');
  for (const tags of [null,{...link_languages,count:-1},{...link_languages,count:1.5},{...link_languages,sha256:'bad'}])
    await assert.rejects(reader({...proof,link_languages:tags}),/Invalid native table link language/);
  await assert.rejects(reader({...proof,count:0,link_languages}),/Invalid native table link language/);
  assert.equal(actual.fullLayoutAtBothWidths,false);
  for (const change of [
    cells=>cells.reverse(), cells=>{cells[0].header=!cells[0].header;},
    cells=>++cells[0].colspan, cells=>++cells[0].rowspan,
    cells=>{cells.find(c=>c.spans.some(s=>s.kind==='link')).spans.find(s=>s.kind==='link').target+='x';},
  ]) {
    const e=structuredClone(entry);
    const grid=e.sections.find(s=>s.title==='See also').blocks[0].table;
    const r=grid.rows.find(r=>r.cells.length>1 && r.cells.some(c=>c.spans.some(s=>s.kind==='link')));
    change(r.cells);
    const bad=compare(e);
    assert.equal(bad.webDirectTables.count,proof.count);
    assert.equal(bad.nativeDirectTableComparison,'different');
    assert.equal(bad.readerReviewPending,true);
  }
  // These real linked ruby carriers have empty plain text. Altering their
  // readings, fallback or link must still invalidate the table proof.
  for (const change of [a=>a.spans[0].text='か',a=>a.spans[0].target='日',a=>a.fallback_after=[]]) {
    const e=structuredClone(entry), cell=e.sections.find(s=>s.title==='See also').blocks[0].table.rows[2].cells[2];
    const carrier=cell.spans[0], annotation=carrier.ruby.segments[0].annotations[0];
    assert.deepEqual([carrier.text,annotation.spans[0].text],['','ふつ']);
    change(annotation);
    assert.equal(compare(e).nativeDirectTableComparison,'different');
  }
  assert.equal(compare(entry,report,{decoded:0}).nativeDirectTableComparison,'incomplete-web-decode');
  assert.equal(compare(entry,report,{completedMembers:0}).nativeDirectTableComparison,'incomplete-web-index');
  assert.equal(compare(entry,await reader(undefined)).nativeDirectTableComparison,'unreported');
  await assert.rejects(reader({count:7,sha256:null}),/Invalid native table grid comparison/);
});

test('Manx DAL1 first-hop fragments agree with the separately reviewed redirect SQL',async t=>{
  const {reviewedLanguageRecords,checkMainRedirect,creditMainSources}=await import('./check-edition-record-owners.mjs');
  const main=new Map(), pin='e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
  await reviewedLanguageRecords('gvwiktionary',pin,{mainSources:main});
  const reviewed=[...main].filter(([,r])=>Object.hasOwn(r,'sqlFragment'));
  assert.deepEqual(reviewed.map(([t,r])=>[t,r.sqlFragment]).sort(),
    [['An tSicil',''],['Main Page',''],['Yn Rank',''],['main Page','']]);
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const {index,source}=await openPublicationIndex(root,'aliases.wikblb',
    {size:309,sha256:'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c'});
  // Only two of the four source aliases exist in this original member.
  assert.deepEqual(index.rows.map(r=>r.source_title),['An tSicil','Yn Rank']);
  const actualIds=[];
  for(const row of index.rows) {
    const bytes=Buffer.from(await source.read(row.offset,row.length));
    const original=decodeAlias(bytes,row.raw_key);
    actualIds.push(checkMainRedirect(main,original.alias));
    // Alter only the empty sixth DAL1 string. Both Reader-shaped outputs
    // still agree with one another and the XML destination hasn't moved.
    let pos=15;
    for(let i=0;i<5;++i) {const len=bytes[pos++];assert.ok(len<128);pos+=len;}
    assert.equal(bytes[pos],0);
    const changed=Buffer.concat([bytes.subarray(0,pos),Buffer.from([1,88]),bytes.subarray(pos+1)]);
    const {alias,entry}=decodeAlias(changed,row.raw_key);
    assert.deepEqual(alias,{...original.alias,fragment:'X'});
    assert.equal(entry.redirect.fragment,entry.alias.fragment);
    assert.throws(()=>checkMainRedirect(main,alias),/Reviewed SQL redirect fragment differs/);
  }
  const input='aliases.wikblb', members=[[input,{}]], selected=sha('original two-alias comparison control');
  const stat={members:1,completedMembers:1,indexFailures:0,indexed:2,decoded:2,views:[0,0],
    decodedAliasSources:{'0/language':2},sqlMainRedirectIds:actualIds,mainSourceMask:creditMainSources(main,index)};
  const tmp=await mkdtemp(path.join(tmpdir(),'redirect-sql-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  async function report(ids) {
    const bytes=JSON.stringify({status:'passed',scan_complete:true,records:2,publication_manifest_sha256:selected,
      source_inventory_sha256:pin,source_sql_main_redirect_ids:ids});
    await writeFile(path.join(tmp,'scan.json'),bytes);
    return nativeScan({sha:selected,count:'2',summary:'scan.json',summarySha:sha(bytes)},selected,tmp,pin);
  }
  const r=await report(actualIds);
  const coverage=(overrides={},scan=r)=>editionCoverage({...stat,...overrides},scan,members,main);
  assert.deepEqual(coverage().reviewedMainSources.sqlMainRedirectIds,[2373,2468]);
  assert.equal(coverage().nativeSqlRedirectComparison,'matched-emitted');
  assert.equal(coverage({sqlMainRedirectIds:[2373,2373]}).nativeSqlRedirectComparison,'incomplete-web-decode');
  assert.equal(coverage({decoded:1}).nativeSqlRedirectComparison,'incomplete-web-decode');
  assert.equal(coverage({},await report([1700,2211])).nativeSqlRedirectComparison,'different');
  assert.equal(coverage({},await report(undefined)).nativeSqlRedirectComparison,'unreported');
  await assert.rejects(report([2373,2373]),/Invalid native reviewed SQL redirect IDs/);
  await assert.rejects(report([1560]),/Invalid native reviewed SQL redirect IDs/);
});

test('dated page SQL comparisons identify the selected source, producer and exact checked subsets', async t => {
  const root = await mkdtemp(path.join(tmpdir(), 'page-sql-'));
  t.after(() => rm(root, {recursive:true,force:true}));
  const date = '20261001', prefix = edition+'-'+date+'-', idx = sha('producer index'), sqlSha = '7'.repeat(40);
  const rows = [[edition,date,prefix+'page.sql.gz',42,sqlSha], [edition,date,prefix+'pages-meta-current.xml.bz2',99,'6'.repeat(40)]];
  const source = sha(JSON.stringify(rows)), name = 'page-coverage.json';
  const page = JSON.stringify({version:1,start_page:0,index_byte_offset:0,requested_limit:null,pages_seen:3,expected_input_pages:3,
    page_index_identity:{device_major:0,device_minor:1,inode:1,size:100,mtime_ns:1},page_index_sha256:idx});
  const body = JSON.stringify({edition,date,status:'empty',blobs:0,input_pages:3,build_inputs:{files:rows},
    publication_files:{[name]:{size:Buffer.byteLength(page),sha256:sha(page)}}});
  const seal = sha(body);
  await writeFile(path.join(root, name),page);
  await writeFile(path.join(root,'complete.json'),body);
  const {pageCounts} = await verifyPublicationEvidence(root,edition,'empty',seal,source,true);
  assert.equal(pageCounts.pageSqlSha1,sqlSha);
  const unpinned = await verifyPublicationEvidence(root,edition,'empty',seal,undefined,true);
  assert.equal(unpinned.pageCounts.pageSqlSha1,undefined);
  const proof = {page_index_sha256:idx,page_sql_sha1:sqlSha,matched_pages:3,matched_explicit_models:2,matched_single_slot_sizes:1};
  async function compare(sql, counts=pageCounts, pin=source) {
    const census = {page_index_sha256:idx,input_pages:3,namespaces_checked:false,namespace_rows:{0:3},
      redirect_rows:{},rows_without_source:{},revision_size_proof_rows:1,source_page_sql:sql};
    const bytes = JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:seal,
      source_inventory_sha256:pin,producer_page_index:census});
    await writeFile(path.join(root,'summary.json'),bytes);
    return nativeScan({sha:seal,count:'0',summary:'summary.json',summarySha:sha(bytes)},seal,root,pin,undefined,counts);
  }
  assert.deepEqual((await compare(proof)).nativeProducerPageSql,{sha1:sqlSha,pages:3,explicitModels:2,singleSlotSizes:1});
  assert.equal((await compare({...proof,matched_local_titles:3})).nativeProducerPageSql.localTitles,3);
  await assert.rejects(compare({...proof,matched_local_titles:2}),/title population differs/);
  assert.equal((await compare(undefined)).nativeProducerPageSql,undefined);
  for (const change of [{page_index_sha256:sha('other')},{page_sql_sha1:'8'.repeat(40)},{matched_pages:2},
    {matched_explicit_models:4},{matched_explicit_models:true},{matched_single_slot_sizes:3}])
    await assert.rejects(compare({...proof,...change}),/page SQL comparison differs/);
  await assert.rejects(compare(proof,unpinned.pageCounts),/page SQL comparison differs/);
});

test('complete layout counts cannot clear a visible unresolved positional parameter',()=>{
  const base={selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[1,1],
    layout:[{width:1000},{width:640}]};
  const clean=editionCoverage(base,{},[['rhymes.wikblb']]);
  assert.equal(clean.fullLayoutAtBothWidths,true);
  assert.ok(!clean.readerReviewPending);
  const flagged=editionCoverage({...base,categories:{visiblePositionalParameterCandidates:1}},{},[['rhymes.wikblb']]);
  assert.equal(flagged.fullLayoutAtBothWidths,true);
  assert.equal(flagged.readerReviewPending,true);
});

async function namespaceReportFixture(t, multipart=false) {
  const root = await mkdtemp(path.join(tmpdir(),'edition-prefixes-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const registry = sha(await readFile(new URL('../../compiler/tools/testdata/gv-current-figure/namespace-registry.tsv',import.meta.url)));
  const wiki='gvwiktionary', date='20261001', idx=sha('controlled producer index'), sqlSha='8'.repeat(40);
  const files=[[wiki,date,wiki+'-'+date+'-page.sql.gz',80,sqlSha],
    ...(multipart ? [1,2].map(i=>[wiki,date,wiki+'-'+date+'-pages-meta-current'+i+'.xml.bz2',90,String(i).repeat(40)]) :
      [[wiki,date,wiki+'-'+date+'-pages-meta-current.xml.bz2',90,'9'.repeat(40)]])];
  const pin=sha(JSON.stringify(files));
  const counts=(n,compiled)=>({input_rows:n,compile_only_rows:compiled,source_unavailable_rows:n-compiled,
    dispatched_rows:0,expanded_pages:0,fallback_pages:0,duplicate_rows:0});
  const covered=[{id:0,name:'',kind:'language',...counts(3,0)},{id:10,name:'Clowan',kind:null,...counts(4,4)}];
  const metadata={'page-coverage.json':{version:1,start_page:0,index_byte_offset:0,requested_limit:null,pages_seen:7,expected_input_pages:7,
    page_index_identity:{device_major:0,device_minor:1,inode:1,size:99,mtime_ns:1},page_index_sha256:idx},
    'namespace-coverage.json':{version:1,namespaces:covered,registry_sha256:registry}};
  const inventory={};
  for(const [name,data] of Object.entries(metadata)){
    const bytes=Buffer.from(JSON.stringify(data));await writeFile(path.join(root,name),bytes);
    inventory[name]={size:bytes.length,sha256:sha(bytes)};
  }
  const body=JSON.stringify({edition:wiki,date,status:'empty',blobs:0,input_pages:7,build_inputs:{files},
    namespace_coverage_report:'namespace-coverage.json',namespace_coverage_totals:counts(7,4),publication_files:inventory});
  const seal=sha(body);
  await writeFile(path.join(root,'complete.json'),body);
  const {pageCounts}=await verifyPublicationEvidence(root,wiki,'empty',seal,pin,true);
  assert.equal(pageCounts.namespaceRegistrySha256,registry);
  async function compare(prefixes,extra={},headers){
    const sql={page_sql_sha1:sqlSha,page_index_sha256:idx,matched_pages:7,matched_local_titles:7,
      matched_explicit_models:0,matched_single_slot_sizes:0,namespace_prefixes:prefixes,...extra};
    const report=JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:seal,source_inventory_sha256:pin,
      source_xml_page_coverage:headers===undefined?undefined:{input_pages:7,namespaces_checked:true,
        namespace_rows:{0:3,10:4},matched_page_ids_index_sha256:idx,namespace_headers:headers},
      producer_page_index:{input_pages:7,page_index_sha256:idx,namespaces_checked:true,namespace_rows:{0:3,10:4},
        redirect_rows:{},rows_without_source:{0:3},revision_size_proof_rows:0,source_page_sql:sql}});
    await writeFile(path.join(root,'summary.json'),report);
    const scan=await nativeScan({sha:seal,count:'0',summary:'summary.json',summarySha:sha(report)},seal,root,pin,undefined,pageCounts);
    return scan;
  }
  return {compare,registry,pin,xml:Object.fromEntries(files.slice(1).map(r=>[r[2],r[4]]))};
}

test('native namespace-prefix evidence belongs to this sealed registry and non-main population', async t => {
  const {compare:run,registry,pin}=await namespaceReportFixture(t);
  const compare=async (...args)=>(await run(...args)).nativeProducerPageSql.namespacePrefixes;
  const p={registry_sha256:registry,exact:3,other:1};
  const measured=await compare(p);
  assert.deepEqual(measured,{registrySha256:registry,exact:3,other:1});
  const stat={sourceInventorySha256:pin,members:0,completedMembers:0,indexFailures:0,selectedStatus:'empty'};
  assert.equal(editionCoverage(stat,{nativeProducerPageSql:{namespacePrefixes:measured}},[]).readerReviewPending,true);
  assert.equal(await compare(undefined),undefined);
  for(const patch of [{registry_sha256:sha('another registry')},{exact:7,other:0},{other:0},{exact:2.5,other:1.5}])
    await assert.rejects(compare({...p,...patch}),/prefix comparison differs/);
  await assert.rejects(compare(p,{matched_local_titles:undefined}),/prefix comparison differs/);
});

test('native namespace declarations require every selected XML member and the Writer routing digest',async t=>{
  const {compare,registry,xml}=await namespaceReportFixture(t,true);
  const prefixes={exact:4,other:0,registry_sha256:registry};
  const proof={registry_sha256:registry,namespaces_per_member:24,member_sha1:xml};
  const result=await compare(prefixes,{},proof);
  assert.deepEqual(result.nativeXmlNamespaceHeaders,{registrySha256:registry,namespacesPerMember:24,members:2});
  assert.equal((await compare(prefixes)).nativeXmlNamespaceHeaders,undefined);
  const [first,second]=Object.keys(xml);
  for(const member_sha1 of [{[first]:xml[first]}, {...xml,[second]:xml[first]}, {...xml,unselected:xml[first]}])
    await assert.rejects(compare(prefixes,{},{...proof,member_sha1}),/header members differ/);
  for(const patch of [{registry_sha256:sha('wrong registry')},{namespaces_per_member:1},{namespaces_per_member:3.5}])
    await assert.rejects(compare(prefixes,{},{...proof,...patch}),/headers differ/);
  await assert.rejects(compare(undefined,{},proof),/headers differ/);
});

test('SQL-checked Reader overlays require matching Web DAL1 destinations, fragments and per-language visit counts',async t=>{
  // A controlled Reader receipt exercises admission; all physical member reads below are real.
  const root=await mkdtemp(path.join(tmpdir(),'source-redirect-views-'));t.after(()=>rm(root,{recursive:true,force:true}));
  const selected=sha('controlled-manifest'),src=sha('selected-sources'),idx=sha('selected-index'),registry=sha('selected-registry');
  const page='1'.repeat(40),sql='2'.repeat(40),proof={matched_targets:2,checked_alias_views:4,sql_fragment_rows:0,interwiki_rows:0,
    nonmain_target_rows:0,namespace_registry_sha256:registry,page_index_sha256:idx,redirect_sql_sha1:sql,redirect_sql_sha256:sha('redirect-sql')};
  const pageCounts={inputPages:2,producerIndexSha256:idx,namespaceRows:{0:2},namespaceRegistrySha256:registry,pageSqlSha1:page,redirectSqlSha1:sql};
  const expectedEdges=[['An tSicil','an tSicil',''],['Yn Rank','yn Rank','']];
  const group=expectedEdges.reduce((h,row)=>createHash('sha256').update(h).update(row.join('\0')).digest(),Buffer.alloc(32));
  const edgeHash=createHash('sha256');
  for(const h of ['Vietnamese','Welsh'])edgeHash.update('language\0'+h+'\0').update(group);
  const fingerprint=edgeHash.digest('hex');
  async function receive(extra={},alias_views=4,counts=pageCounts){
    const report={status:'passed',scan_complete:true,publication_manifest_sha256:selected,source_inventory_sha256:src,records:74,alias_views,
      redirect_edges_sha256:fingerprint,producer_page_index:{page_index_sha256:idx,input_pages:2,namespace_rows:{0:2},
        namespaces_checked:true,redirect_rows:{0:2},rows_without_source:{},revision_size_proof_rows:0,
        source_page_sql:{page_sql_sha1:page,page_index_sha256:idx,matched_local_titles:2,matched_explicit_models:2,
          matched_single_slot_sizes:0,matched_pages:2,namespace_prefixes:{registry_sha256:registry,exact:0,other:0}},
        source_redirect_sql:{...proof,...extra}}};
    const bytes=JSON.stringify(report);await writeFile(path.join(root,'summary.json'),bytes);
    return nativeScan({sha:selected,count:'74',summary:'summary.json',summarySha:sha(bytes)},selected,root,src,undefined,counts);
  }
  const scan=await receive();
  for(const extra of [{page_index_sha256:sha('wrong-index')},{matched_targets:1},{sql_fragment_rows:3},{checked_alias_views:2},
      {namespace_registry_sha256:sha('other-registry')},{redirect_sql_sha1:'3'.repeat(40)}])
    await assert.rejects(receive(extra),/redirect SQL comparison/);
  await assert.rejects(receive({},4,{...pageCounts,redirectSqlSha1:undefined}),/redirect SQL comparison/);
  const captured=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const inventory={ordinary:[],redirects:{}},members=[],edges={},counts={},rows=[];
  let indexed=0;
  for(const [file,size,sha256] of [
    ['welsh.wikblb.xz',2984,'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae'],
    ['vietnamese.wikblb',3114,'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'],
    ['aliases.wikblb',309,'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c']]){
    const {source,index}=await openPublicationIndex(captured,file,{size,sha256}),m=index.metadata;
    members.push([m.kind==='alias'?file:'languages/'+sha(m.language)+'.wikblb'+(file.endsWith('.xz')?'.xz':'')]);
    indexed+=index.rows.length;recordIndexSearchKeys(inventory,index);
    for(const r of index.rows){
      const bytes=await source.read(r.offset,r.length);
      if(m.kind!=='alias'){decode(bytes,{...m,title:r.title});continue;}
      const {alias}=decodeAlias(bytes,r.raw_key);rows.push(alias);
      countAliasSource(counts,alias.source_namespace,alias.source_kind);recordRedirectEdge(edges,alias,true);
    }
  }
  assert.deepEqual(rows.map(a=>[a.source_title,a.target_title,a.fragment]),expectedEdges);
  const stat={members:3,completedMembers:3,indexFailures:0,indexed,decoded:indexed,views:[0,0],
    searchKeyIndexes:inventory,redirectEdges:edges,decodedAliasSources:counts,byKind:{alias:2,language:indexed-2}};
  const ok=editionCoverage(stat,scan,members);
  assert.equal(ok.webSqlAliasViews,4);assert.equal(ok.sourceRedirectSelectionComparison,'matched-materialized');
  assert.equal(ok.fullLayoutAtBothWidths,false);
  for (const decodedAliasSources of [{},{'0/language':-1},{'0/missing':2}]) {
    const partial=editionCoverage({...stat,decodedAliasSources},scan,members);
    assert.equal(partial.sourceRedirectSelectionComparison,'incomplete-web-decode');assert.ok(partial.readerReviewPending);
  }
  const wrongCount=editionCoverage(stat,await receive({checked_alias_views:2},2),members);
  assert.equal(wrongCount.sourceRedirectSelectionComparison,'different-alias-view-count');assert.ok(wrongCount.readerReviewPending);
  const changed={};
  for(const a of rows)recordRedirectEdge(changed,{...a,fragment:a===rows[0]?'wrong section':a.fragment},true);
  assert.equal(editionCoverage({...stat,redirectEdges:changed},scan,members).sourceRedirectSelectionComparison,'different');
  assert.throws(()=>recordRedirectEdge({},{...rows[0],xml_target:'Other'},true),/XML target differs/);
  assert.equal(editionCoverage({...stat,decoded:indexed-1},scan,members).sourceRedirectSelectionComparison,'incomplete-web-decode');
});

test('a different valid DAL1 route cannot pass the original Manx SQL namespace comparison with identical visible text',async()=>{
  const root=fileURLToPath(new URL('../../renderer/src/frontend/testdata/manx-plain-links/',import.meta.url));
  const inventory={ordinary:[],redirects:{}}, counts={}, members=[], edges={}, routes={}, changed={}, unchangedText={};
  let indexed=0;
  for(const [file,size,sha256] of [
    ['vietnamese.wikblb',3114,'dfd5ab1337218111936d98bd38a737be2635374fe66c964940a322d6e4995446'],
    ['welsh.wikblb.xz',2984,'2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae'],
    ['aliases.wikblb',309,'6bb031ea0f2799c2a64ffdd4bc1d4a16b949d0b4eaca7ca197f54dc5529ede4c']]){
    const {source,index}=await openPublicationIndex(root,file,{size,sha256});
    const m=index.metadata;
    members.push([m.kind==='alias'?file:'languages/'+sha(m.language)+'.wikblb']);
    recordIndexSearchKeys(inventory,index); indexed+=index.rows.length;
    for(const row of index.rows){
      const raw=await source.read(row.offset,row.length);
      if(m.kind!=='alias'){decode(raw,{...m,title:row.title});continue;}
      const {alias}=decodeAlias(raw,row.raw_key);
      countAliasSource(counts,alias.source_namespace,alias.source_kind);
      recordRedirectEdge(edges,alias,true,routes);
      const wrong=Uint8Array.from(raw);
      if(row.title==='Yn Rank'){
        new DataView(wrong.buffer).setUint32(10,4,true);wrong[14]=7; // local supplemental, same literal key
      }
      recordRedirectEdge(unchangedText,decodeAlias(wrong,row.raw_key).alias,true,changed);
    }
  }
  assert.deepEqual(unchangedText,edges);
  const stat={members:3,completedMembers:3,indexFailures:0,indexed,decoded:indexed,views:[0,0],byKind:{alias:2,language:indexed-2},
    searchKeyIndexes:inventory,decodedAliasSources:counts,redirectEdges:edges,namespaceRoutes:routes};
  const hash=createHash('sha256');
  for(const h of ['Vietnamese','Welsh'])hash.update('language\0'+h+'\0').update(edges.language,'hex');
  // Computed independently from the dated page index, page SQL and redirect SQL.
  const sql={checkedAliasViews:4,namespaceRoutesSha256:'1e38cc7a74b8209e357dfd4e52a17b123b24ff2dfc8e9ce607717931d4c44570'};
  const scan={nativeComparison:'matched',nativeRedirectEdgesSha256:hash.digest('hex'),nativeSourceRedirectSql:sql};
  const compare=(s,x=scan)=>editionCoverage(s,x,members);
  assert.equal(compare(stat).sourceRedirectRoutingComparison,'matched-materialized');
  const failed=compare({...stat,namespaceRoutes:changed});
  assert.equal(failed.sourceRedirectSelectionComparison,'matched-materialized');
  assert.equal(failed.sourceRedirectRoutingComparison,'different-routing');assert.ok(failed.readerReviewPending);
  assert.equal(compare({...stat,namespaceRoutes:{}}).sourceRedirectRoutingComparison,'incomplete-web-decode');
  assert.equal(compare(stat,{...scan,nativeSourceRedirectSql:{checkedAliasViews:4}}).sourceRedirectRoutingComparison,'unreported');
});

test('dated Lithuanian source banners expose wrong or merged member languages without relabelling entries',async()=>{
  const {reviewedBannerCheck}=await import('./check-edition-record-owners.mjs');
  const check=reviewedBannerCheck('ltwiktionary','20261001');
  assert.equal(reviewedBannerCheck('lvwiktionary','20261001'),null);
  assert.equal(reviewedBannerCheck('ltwiktionary','20261101'),null);
  const source=new URL('../../compiler/tools/testdata/',import.meta.url);
  const records=new URL('../../compiler/src/encoder/testdata/',import.meta.url);
  for(const [file,pin,rawPage,providerRoot,code,owners] of [
    ['lt-direct-senses/actual-reader.json','e8cc16e7549269fff47dc34c317900cd6bc369987bdbdf9bffda6fb219b787cc',
      new URL('lt-direct-senses/actual.wikitext',records),'lt-source-banner01','env',[['env','en']]],
    ['lt-direct-senses/ambasada-reader.json','8d569f21e7635bec15b1ba14167bf15a2a72b6db52b46708de998e69b8b43489',
      new URL('lt-direct-senses/ambasada.wikitext',records),'lt-source-banner01','bsv',[['ltv','lt'],['bsv','bs'],['hrv','hr']]],
    ['lt-reader148/ziyou.json','08e0fba80af4b281b9f97b3c65dd0b668cb5481823de2648c198028937588db7',
      new URL('lt-ziyou128/page.raw.wikitext',source),'lt-owner148','',[['jav','ja'],['yuev','yue'],['cmnv','cmn']]]
  ]) {
    const bytes=await readFile(new URL(file,records)),raw=await readFile(rawPage,'utf8');
    assert.equal(sha(bytes),pin);
    const [entry]=JSON.parse(bytes).entries;
    assert.equal(entry.language_code,code);
    const expected=[];
    for(const [template,expectedCode] of owners){
      // The template name is not its language code (e.g. env versus en).
      assert.ok(raw.split('\n').some(line=>line.replaceAll(' ','')==='=={{'+template+'}}=='));
      const provider=await readFile(new URL(providerRoot+'/'+template+'.wikitext',source),'utf8');
      const label=provider.match(/\[\[:Kategorija:([^|]+)\|\1\]\]/)?.[1];
      assert.ok(label && provider.startsWith('{{flag|'+expectedCode+'|45}}') && provider.includes('{{lang:'+expectedCode+'}}'));
      const section=entry.sections.findIndex(s=>s.level===2 && s.title===label);
      assert.notEqual(section,-1);expected.push({section,label,expectedCode});
    }
    assert.deepEqual(check(entry),{checked:owners.length,conflicts:owners.length,examples:expected});
    // Correcting only the member header cannot repair a merged article.
    const changed={...entry,language_code:owners[0][1]};
    assert.deepEqual(check(changed),{checked:owners.length,conflicts:owners.length-1,examples:expected.slice(1)});
    // A correctly partitioned control uses the same unchanged captured banner.
    const section=entry.sections[expected[0].section];
    assert.deepEqual(check({...changed,sections:[section]}),{checked:1,conflicts:0,examples:[]});
    const heading=section.blocks[0],spans=heading.spans;
    for(const s of [{...section,level:3},{...section,blocks:section.blocks.slice(1)},
      {...section,blocks:[{...heading,spans:[...spans.slice(0,2),{...spans[2],target_fragment:'Other'}]}]},
      {...section,blocks:[{...heading,spans:[...spans.slice(0,2),{...spans[2],target:'Unrelated'}]}]}])
      assert.equal(check({...entry,sections:[s]}),null);
    assert.equal(check({...entry,kind:'alias'}),null);
    assert.equal(entry.language_code,code);
  }
  const stat={selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[1,1],
    categories:{reviewedLanguageBannerConflicts:1}};
  const receipt=editionCoverage(stat,{nativeComparison:'no-reader-row'},[['member',{}]]);
  assert.equal(receipt.fullLayoutAtBothWidths,true);assert.equal(receipt.readerReviewPending,true);
});

test('reviewed Lithuanian source partitions require separate direct records, not seven labels in three bodies',async()=>{
  const {sourcePartitionReview}=await import('./check-edition-record-owners.mjs');
  const cases=JSON.parse(await readFile(new URL('./testdata/lt-20261001-source-partitions.json',import.meta.url)));
  const plan=sourcePartitionReview(cases), historical=plan.start(), controls=plan.start(), entries=[];
  const data=new URL('../../compiler/src/encoder/testdata/',import.meta.url), tools=new URL('../../compiler/tools/testdata/',import.meta.url);
  for(const [i,[raw,rawPin,group,file,readerPin,templates]] of [
    [new URL('lt-direct-senses/actual.wikitext',data),'2326f31dbe7bfee6dc002af9330bb0a08a758ebe4834fab6254beddd952774be',
      'lt-source-banner01','lt-direct-senses/actual-reader.json','e8cc16e7549269fff47dc34c317900cd6bc369987bdbdf9bffda6fb219b787cc',['env']],
    [new URL('lt-direct-senses/ambasada.wikitext',data),'c474879bfd57255c0dcdcccf3e54e3fbf0b596a74070f9abf4028f9077805ab8',
      'lt-source-banner01','lt-direct-senses/ambasada-reader.json','8d569f21e7635bec15b1ba14167bf15a2a72b6db52b46708de998e69b8b43489',['ltv','bsv','hrv']],
    [new URL('lt-ziyou128/page.raw.wikitext',tools),'ad272839608e569095eb6ab4c2723c61473eb80063b303b34e5477e0824b2e54',
      'lt-owner148','lt-reader148/ziyou.json','08e0fba80af4b281b9f97b3c65dd0b668cb5481823de2648c198028937588db7',['jav','yuev','cmnv']]
  ].entries()){
    const body=await readFile(raw);assert.equal(sha(body),rawPin);
    const headings=[...body.toString().matchAll(/^==[ \t]*\{\{([^{}]+)\}\}[ \t]*==[ \t]*$/gmu)].map(m=>m[1]);
    assert.deepEqual(headings,i===1?[...templates,'srv','plv']:templates);
    assert.equal(cases[i].exhaustive,headings.length===templates.length);
    const bytes=await readFile(new URL(file,data));assert.equal(sha(bytes),readerPin);
    const [entry]=JSON.parse(bytes).entries;entries.push(entry);
    assert.equal(cases[i].title,entry.title);plan.observe(historical,entry,file);
    for (const [j,{code,section}] of cases[i].owners.entries()){
      const provider=await readFile(new URL(group+'/'+templates[j]+'.wikitext',tools),'utf8');
      assert.ok(provider.startsWith('{{flag|'+code+'|45}}[[:Kategorija:'+section+'|'+section+']]') && provider.includes('{{lang:'+code+'}}'));
      const levels=entry.sections.filter(s=>s.level===2 && s.title===section);assert.equal(levels.length,1);
      // Controlled separation of the original sections, not freshly compiled output.
      plan.observe(controls,{...entry,sections:levels,language_code:code},code);
    }
  }
  plan.validate(historical,3);plan.validate(controls,7);
  assert.throws(()=>plan.validate(undefined,3),/partition checkpoint/);
  assert.throws(()=>plan.validate(controls,6),/exceed decoded/);
  const damaged=structuredClone(controls);damaged[1].owners[0].rows=0;
  assert.throws(()=>plan.validate(damaged,7),/partition counts/);
  const old=plan.finish(historical,false);assert.equal(old.status,'incomplete-scan');
  assert.deepEqual([old.expected,old.matched],[7,0]);assert.deepEqual(old.issues.map(r=>r.unexpected),[1,1,1]);
  assert.equal(plan.finish(controls,true).status,'matched');
  const e=entries[1],more=structuredClone(controls);
  plan.observe(more,{...e,language_code:'sr',sections:[{level:2,title:'Serbų kalba'}]},'additional language');
  assert.equal(plan.finish(more,true).status,'matched','partially reviewed title admits other owners');
  const add=(state,entry)=>{plan.observe(state,entry,'extra');return plan.finish(state,true);};
  assert.equal(add(more,{...e,language_code:'lt'}).issues[0].examples[0].reason,'duplicate-owner');
  const merged=plan.start();plan.observe(merged,{...e,language_code:'lt'},'renamed');
  assert.equal(plan.finish(merged,true).issues.find(r=>r.title===e.title).examples[0].reason,'foreign-section');
  const wrong=add(structuredClone(controls),{...entries[0],sections:[],language_code:'other'});
  assert.equal(wrong.status,'different');assert.equal(wrong.matched,7); // intact copies alongside a spurious one
  for(const kind of ['alias','supplemental'])plan.observe(controls,{...entries[0],kind},'not a language');
  assert.equal(plan.finish(controls,true).status,'matched');
});

test('native lookup comparison rejects a partial, relabelled or differently versioned direct response',async()=>{
  const {reviewedNativeLookup}=await import('./check-edition-record-owners.mjs');
  const bytes=await readFile(new URL('../tests/fixtures/bew-pisany/lookup.expected.json',import.meta.url));
  const pin='61dddeca2cd127ef498096682bd9f8f286a4c9e186ca3b932fc2d882a970b554';
  const idx={rows:[{title:'pisany'}]},entry={kind:'language',title:'pisany',language:'Pol',language_code:'pl',
    source_title:'pisany',source_edition:'bewwiktionary',presentation_version:'DPRa'};
  const original=JSON.parse(bytes);
  assert.equal(reviewedNativeLookup(bytes,pin,idx,entry).sections.length,original.entries[0].sections.length);
  for(const edit of [r=>r.has_more=true,r=>r.offset=1,r=>r.record_count=2,r=>r.total_matches=2,r=>r.match_mode='prefix',
    r=>r.query='Pisany',r=>r.entries.push(r.entries[0]),r=>r.entries[0].language_code='bew',
    r=>r.entries[0].redirect={followed:true},r=>r.entries[0].source_edition='plwiktionary',
    r=>r.entries[0].presentation_version='DPRb',r=>r.entries[0].presentation_features=0]){
    const bad=structuredClone(original);edit(bad);const data=Buffer.from(JSON.stringify(bad));
    assert.throws(()=>reviewedNativeLookup(data,sha(data),idx,entry),/Native (?:lookup|response)/);
  }
  assert.throws(()=>reviewedNativeLookup(bytes,'0'.repeat(64),idx,entry),/digest differs/);
});

const cherokeeMemberPins=[
    ['1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6',8928,'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a'],
    ['a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf',4100,'02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171'],
    ['aliases',1088,'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3']];

test('an edition with shared aliases compares native selections, not stored rows or distinct destinations',async t=>{
  const {collections}=await import('./library.js'),dir=await mkdtemp(path.join(tmpdir(),'alias-counts-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const fixture=fileURLToPath(new URL('./testdata/chr-redirect/',import.meta.url)),dictionaries=[],members=[],counts={};
  const byKind={};let indexed=0;
  for(const [stem,size,sha256] of cherokeeMemberPins){
    const file=stem+'.wikblb.xz',{index,source}=await openPublicationIndex(fixture,file,{size,sha256}),kind=index.metadata.kind;
    dictionaries.push({...index,id:stem,name:'chrwiktionary-20261001-'+file});
    members.push([kind==='alias'?file:'languages/'+file]);indexed+=index.rows.length;byKind[kind]=(byKind[kind]??0)+index.rows.length;
    if(kind==='alias')for(const row of index.rows){
      const {alias}=decodeAlias(await source.read(row.offset,row.length),row.raw_key);
      countAliasSource(counts,alias.source_namespace,alias.source_kind);
    }
  }
  const views=collections(dictionaries),hits=views.flatMap(v=>v.hits),expected=hits.filter(h=>h.dictionary==='aliases').length;
  assert.deepEqual([indexed,byKind.alias,hits.length,expected],[264,51,315,102]);
  const stat={selectedStatus:'built',members:3,completedMembers:3,indexFailures:0,indexed,decoded:indexed,views:[indexed,indexed],byKind,
    decodedAliasSources:counts,aliasOverlay:{checked:byKind.language,collisions:0}};
  // Controlled compact receipt to vary only its counters; not a new native run.
  const generation=sha('controlled selection');
  async function receive(alias_views,records=263) {
    const data=JSON.stringify({publication_manifest_sha256:generation,status:'passed',scan_complete:true,records,alias_views});
    await writeFile(path.join(dir,'receipt'),data);
    return nativeScan({sha:generation,count:String(records),summary:'receipt',summarySha:sha(data)},generation,dir);
  }
  const good=await receive(expected),compare=(scan,delta={})=>editionCoverage({...stat,...delta},scan,members);
  const stale=compare(await receive(byKind.alias));
  assert.deepEqual([stale.fullLayoutAtBothWidths,stale.webAliasSelections,stale.nativeAliasSelectionComparison,stale.readerReviewPending],
    [true,expected,'different',true]);
  const ok=compare(good);assert.equal(ok.nativeAliasSelectionComparison,'matched');assert.equal(ok.readerReviewPending,undefined);
  for(const count of [212,316])assert.deepEqual(compare(await receive(expected,count)).nativeDestinationBoundsMismatch,
    {minimum:213,maximum:315,nativeDistinct:count});
  assert.equal(compare(await receive(undefined)).nativeAliasSelectionComparison,undefined,'missing receipt is not a zero count');
  for(const n of [-1,1.5,'102'])await assert.rejects(receive(n),/native alias view count/);
  for(const [delta,reason] of [[{decoded:indexed-1},'incomplete-web-decode'],[{aliasOverlay:{checked:213,collisions:1}},'reader-key-collision']]){
    const r=compare(good,delta);assert.equal(r.nativeAliasSelectionComparison,reason);assert.equal(r.webAliasSelections,undefined);
  }
});

test('neutral and fixed redirect selections require their native kinds even when the totals agree',()=>{
  const alias='aliases.wikblb',feature='sign-gloss.wikblb.xz';
  const stat={selectedStatus:'built',members:2,completedMembers:2,indexFailures:0,indexed:5,decoded:5,
    views:[5,5],byKind:{alias:5,sign_gloss:0},decodedAliasSources:{'0/language':4,'101/sign_gloss':1},
    aliasOverlay:{checked:0,collisions:0}};
  const scan={nativeComparison:'matched',nativeDistinctDestinations:3,nativeAliasViews:5};
  const check=(s=stat,n=scan,m=[[alias],[feature]])=>editionCoverage(s,n,m);
  assert.equal(check().nativeAliasSelectionComparison,'matched');
  const missing=check({...stat,members:1,completedMembers:1},scan,[[alias]]);
  assert.deepEqual([missing.webAliasSelections,missing.nativeAliasSelectionComparison,missing.nativeUnselectableKind,
    missing.readerReviewPending],[5,'unselectable-redirect-kind','sign_gloss',true]);
  const {nativeAliasViews,...olderScan}=scan;
  const legacy=check({...stat,members:1,completedMembers:1},olderScan,[[alias]]);
  assert.equal(legacy.nativeAliasSelectionComparison,undefined);
  assert.equal(legacy.nativeUnselectableKind,'sign_gloss');assert.equal(legacy.readerReviewPending,true);
  assert.equal(check({...stat,decodedAliasSources:{'0/language':4}}).nativeAliasSelectionComparison,'incomplete-web-decode');
  assert.equal(check({...stat,completedMembers:1}).nativeAliasSelectionComparison,'incomplete-web-index');
  const direct={...stat,members:1,completedMembers:1,byKind:{sign_gloss:5},decodedAliasSources:{},aliasOverlay:undefined};
  assert.equal(check(direct,{...scan,nativeAliasViews:0,nativeDistinctDestinations:5},[[feature]]).nativeAliasSelectionComparison,'matched');
  assert.equal(check(direct,{...scan,nativeAliasViews:1,nativeDistinctDestinations:5},[[feature]]).nativeAliasSelectionComparison,'different');
  const none=check(stat,{nativeComparison:'no-reader-row'});
  assert.equal(none.webAliasSelections,5);assert.equal(none.nativeAliasSelectionComparison,undefined);
});

test('Tswana French selection must keep both the registry heading and the differently spelled source H2',async()=>{
  const {sourcePartitionReview}=await import('./check-edition-record-owners.mjs');
  const root=new URL('../../compiler/tools/testdata/tn-project-equals/',import.meta.url);
  const [raw,provider,registry,receipt]=await Promise.all([
    ['page.raw.wikitext','ddef7bf73a6a379426ea6e514d48a383eee0ef0ad711c1c7528b4cdaf3d1b81b'],
    ['fr-template.wikitext','52d97a11c5c29bc4ddf6b1c80805d6d88a0a398cd0a8fd50fa7d0aaac6030c76'],
    ['language-registry.tsv','9ebabbfb83fc0c8665671105119a41f4f1fe249ca04782d3efe4b3377b2df3b7'],
    ['courant-reader.json','218046dc3b1e3c9b0a54d1da4e4ba0a76ab657458b9a6317f9865b07229b93e2']
  ].map(async([file,pin])=>{const b=await readFile(new URL(file,root));assert.equal(sha(b),pin);return b.toString();}));
  const cases=JSON.parse(await readFile(new URL('./testdata/tn-20261001-source-partitions.json',import.meta.url)));
  const [{title,owners:[owner]}]=cases;
  assert.equal(raw.match(/^==([^=]+)==$/mu)?.[1],owner.section);
  assert.ok(raw.includes("'''"+title+"'''"));assert.ok(provider.includes('==[[Wiktionary:French|'+owner.section+']]=='));
  assert.equal(registry.split('\n').find(line=>line.startsWith(owner.code+'\t')).split('\t')[1],owner.heading);
  const [historical]=JSON.parse(receipt).entries,review=sourcePartitionReview(cases);
  assert.deepEqual([historical.title,historical.language,historical.language_code,historical.sections[0].title],
    [title,'Unclassified','',owner.section]);
  function verdict(entry){
    const state=review.start();review.observe(state,entry,'selected member');return review.finish(state,true);
  }
  assert.equal(verdict(historical).issues[0].examples[0].reason,'unexpected-owner');
  // Changing the code alone must not repair the wrong Dictionary/Reader heading.
  const bad=verdict({...historical,language_code:owner.code});
  assert.equal(bad.status,'different');
  assert.deepEqual([bad.issues[0].examples[0].reason,bad.issues[0].examples[0].heading],['different-heading','Unclassified']);
  assert.equal(verdict({...historical,language:owner.heading,language_code:owner.code}).status,'matched',
    'controlled header only, not a regenerated edition');
  for(const heading of [null,'',3])assert.throws(()=>sourcePartitionReview([{title,owners:[{...owner,heading}]}]),/source partition/);
});

test('compact destination join agrees with every returned Cherokee identity across both member orders and restart',async()=>{
  const {aliasDestinationJoin,aliasOverlayKeys}=await import('./check-edition-publication.mjs');
  const {collections,readEntry}=await import('./library.js');
  const root=fileURLToPath(new URL('./testdata/chr-redirect/',import.meta.url)),models=[],members=[],routes=[];
  for(const [stem,size,sha256] of [
    ['aliases',1088,'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3'],
    ['a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf',4100,'02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171'],
    ['1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6',8928,'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a']]){
    const file=stem+'.wikblb.xz',o=await openPublicationIndex(root,file,{size,sha256},null,null,a=>routes.push(a));
    models.push({...o.index,source:o.source,id:stem,name:'chrwiktionary-20261001-'+file});
    members.push([stem==='aliases'?file:'languages/'+file]);
  }
  const identities=new Set(),aliases=new Set();let visits=0;
  for(const view of collections(models))for(const hit of view.hits){
    const e=await readEntry(models,hit,(m,r)=>m.source.read(r.offset,r.length));++visits;
    identities.add(JSON.stringify([e.kind,e.language,e.title]));if(e.kind==='alias')aliases.add(e.title);
  }
  assert.deepEqual([visits,identities.size,aliases.size],[315,263,50]);
  const [sidecar,one,two]=models,keys=aliasOverlayKeys(sidecar),counts={'0/language':51};
  const stat={selectedStatus:'built',members:3,completedMembers:3,indexFailures:0,indexed:264,decoded:264,views:[264,264],
    aliasOverlay:{checked:213,collisions:0},byKind:{language:213,alias:51},decodedAliasSources:counts};
  for(const [first,last] of [[one,two],[two,one]]){
    const firstPass=aliasDestinationJoin(routes,keys,members);firstPass.observe(first);
    const saved=JSON.parse(JSON.stringify(firstPass.state));
    assert.equal(saved.checkedMembers,1);assert.ok(Buffer.from(saved.missing,'base64').length<=Math.ceil(51/8));
    const restored=aliasDestinationJoin(routes,keys,members,saved);restored.observe(last);firstPass.observe(last);
    assert.deepEqual(restored.state,firstPass.state);
    for(const [records,comparison] of [[262,'different'],[263,'matched'],[264,'different']]){
      const scan={nativeComparison:'matched',nativeDistinctDestinations:records,nativeAliasViews:102,nativeScanStatus:'passed'};
      const row=editionCoverage({...stat,aliasDestinationState:restored.state},scan,members);
      assert.equal(row.nativeDestinationBoundsMismatch,undefined);
      assert.deepEqual([row.nativeDestinationCountComparison,row.webDistinctDestinations,row.webAliasDestinations],
        [comparison,identities.size,aliases.size]);assert.equal(!!row.readerReviewPending,records!==263);
      for(const drift of [{decoded:263},{aliasOverlay:{checked:213,collisions:1}},{aliasDestinationState:saved}]){
        const partial=editionCoverage({...stat,aliasDestinationState:restored.state,...drift},scan,members);
        assert.equal(partial.webDistinctDestinations,undefined);assert.equal(partial.nativeDestinationCountComparison,undefined);
      }
    }
  }
});

test('Reader count joins fixed, neutral and cross-kind aliases without counting a chained destination twice',async()=>{
  const {aliasCases,aliasPayload}=await import('./alias-fixtures.mjs');
  const {aliasDestinationJoin,aliasOverlayKeys}=await import('./check-edition-publication.mjs');
  const {publicationMemberStem}=await import('./library.js');
  async function model(bytes){
    const source=new RawSource(new Blob([bytes])),routes=[];
    const index=await buildIndex(source,{publication:true,onAlias:a=>routes.push(a)}),kind=index.metadata.kind,stem=publicationMemberStem(index.metadata);
    return {...index,source,routes,id:stem,name:'testwiktionary-20000101-'+stem+'.wikblb',file:(kind==='language'?'languages/':'')+stem+'.wikblb'};
  }
  const alias=await model(aliasCases()),english=await model(dictionaryBlob(1,[['cat',presentation()]])),
    neutralFeature=await model(dictionaryBlob(2,[['animal',presentation()]])),supplemental=await model(dictionaryBlob(7,[['Annexe:école',presentation()]]));
  for(const subset of [[alias],[alias,english],[alias,supplemental],[alias,neutralFeature],[alias,english,neutralFeature,supplemental]]){
    const join=aliasDestinationJoin(alias.routes,aliasOverlayKeys(alias),subset.map(m=>[m.file]));
    for(const m of subset.slice(1))join.observe(m);
    const observed=new Set();
    for(const v of collections(subset))for(const hit of v.hits){
      const e=await readEntry(subset,hit,(m,r)=>m.source.read(r.offset,r.length));
      observed.add(JSON.stringify([e.kind,e.language,e.title]));
    }
    assert.equal(subset.slice(1).reduce((n,m)=>n+m.rows.length,0)+join.state.aliasDestinations,observed.size);
  }
  for(const [target,targetNamespace] of [['Thesaurus:animal',111],['Other:animal',110]]){
    // The local key exists; the declared namespace or complete title does not agree.
    const a=await model(dictionaryBlob(8,[
      ['1\tTo feature',aliasPayload({source:'To feature',target,targetNamespace,targetKind:2})],
      ['2\tanimal',aliasPayload({source:'Thesaurus:animal',sourceKind:2,sourceNamespace:110,target:'cat'})]]));
    const hit=exact(collections([a]),{title:'To feature'});
    await assert.rejects(readEntry([a],hit,(m,r)=>m.source.read(r.offset,r.length)),/Invalid compiled alias target identity/);
    const members=[[a.file]],state=aliasDestinationJoin(a.routes,aliasOverlayKeys(a),members).state;
    const row=editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:2,decoded:2,views:[2,2],
      byKind:{alias:2},decodedAliasSources:{'0/language':1,'110/thesaurus':1},aliasOverlay:{checked:0,collisions:0},
      aliasDestinationState:state},{nativeComparison:'no-reader-table'},members);
    assert.deepEqual(row.invalidAliasTargets,{count:1,first:{ordinal:0,targetOrdinal:1}});
    assert.ok(row.readerReviewPending);assert.equal(row.webDistinctDestinations,undefined);
  }
});

test('distinct main-title proof uses the selected namespace basis, not search hits across headings',async t=>{
  const dir=await mkdtemp(path.join(tmpdir(),'main-titles-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const generation='d'.repeat(64),source='e'.repeat(64),legacy={kind:'language',expanded_pages:5,fallback_pages:1};
  async function receive(expected,observed,aliases,dispositions,extras={}){
    const counts={expected_distinct:expected,observed_distinct:observed,...(aliases?{basis:'source_keys_including_aliases'}:{})};
    const bytes=JSON.stringify({scan_complete:true,status:'passed',records:5,publication_manifest_sha256:generation,
      source_inventory_sha256:source,main_title_counts:counts,main_title_count_mismatch:false,...extras});
    await writeFile(path.join(dir,'summary'),bytes);
    return nativeScan({sha:generation,count:'5',summary:'summary',summarySha:sha(bytes)},generation,dir,source,undefined,{dispositions});
  }
  const split=[{...legacy,alias_pages:2},{kind:'supplemental',expanded_pages:30,fallback_pages:0,alias_pages:1}];
  const ordinary=await receive(4,4,false,split);
  assert.deepEqual(ordinary.nativeMainTitles,{expected:4,observed:4,includesAliases:false});
  await assert.rejects(receive(5,5,false,split),/expectation differs/);
  await assert.rejects(receive(4,4,false,[legacy]),/basis differs/);
  await assert.rejects(receive(4,3,false,split),/Invalid native distinct/);
  await assert.rejects(receive(4,4,false,split,{main_title_count_mismatch:true}),/Invalid native distinct/);
  const inclusive=await receive(6,6,true,[legacy]); // More source keys than returned destinations is legitimate.
  const names=['English','French','Dutch'],members=names.map(n=>['languages/'+sha(n)+'.wikblb']).concat([['aliases.wikblb']]);
  const keys={ordinary:[],redirects:{}},catalog=[];let union;
  for(const [i,n] of names.entries()){
    const index={metadata:{kind:'language',language:n,language_code:n[0]},rows:(i===2?['b','c','d']:['a','b','c']).map(title=>({title}))};
    union=extendMainTitleUnion(union,index);
    recordLanguageMember(catalog,index);recordIndexSearchKeys(keys,index);
  }
  const stat={selectedStatus:'built',completedMembers:4,members:4,indexFailures:0,indexed:11,decoded:11,views:[11,11],
    byKind:{language:9,alias:2},aliasOverlay:{checked:9,collisions:0},decodedAliasSources:{'0/language':2},
    searchKeyIndexes:keys,languageCatalog:catalog};
  const evidence=(proof,s=stat)=>editionCoverage(s,proof,members);
  // Identical English/French sets count once, partial Dutch overlap has no exact union witness.
  assert.deepEqual(evidence(ordinary).webMainTitleBounds,{minimum:4,maximum:6});
  assert.equal(evidence(ordinary).nativeMainTitleComparison,'within-bounds');
  assert.equal(evidence(ordinary).readerReviewPending,true);
  assert.deepEqual(evidence(inclusive).webMainTitleBounds,{minimum:6,maximum:8});
  assert.equal(evidence(inclusive).nativeMainTitleComparison,'within-bounds');
  assert.deepEqual(union.keys,['a','b','c','d']);
  assert.equal(evidence(ordinary,{...stat,mainTitleUnion:union}).nativeMainTitleComparison,'matched');
  const wrong=await receive(5,5,false,[{...legacy,alias_pages:1}]);
  assert.equal(evidence(wrong,{...stat,mainTitleUnion:union}).nativeMainTitleComparison,'different');
  assert.deepEqual(evidence(inclusive,{...stat,mainTitleUnion:union}).webMainTitleBounds,{minimum:6,maximum:6});
  const overflow=extendMainTitleUnion(union,{metadata:{kind:'language'},rows:[{title:'é'.repeat(40000)}]});
  assert.equal(overflow,null);assert.equal(extendMainTitleUnion(overflow,{metadata:{kind:'language'},rows:[]}),null);
  assert.equal(evidence(ordinary,{...stat,decoded:10}).nativeMainTitleComparison,'incomplete-web-decode');
});

test('retained Cherokee has 209 ordinary main titles, not 213 language rows or 260 redirect-inclusive keys',async()=>{
  const root=fileURLToPath(new URL('./testdata/chr-redirect/',import.meta.url));
  const catalog=[],keys={ordinary:[],redirects:{}},members=[],counts={},inputs=[];let union;
  for(const [stem,size,sha256] of cherokeeMemberPins){
    const file=stem+'.wikblb.xz',{source,index}=await openPublicationIndex(root,file,{size,sha256});
    const alias=index.metadata.kind==='alias';members.push([alias?file:'languages/'+file]);
    recordLanguageMember(catalog,index);recordIndexSearchKeys(keys,index);union=extendMainTitleUnion(union,index);
    if(alias)for(const row of index.rows){
      const {alias:edge}=decodeAlias(await source.read(row.offset,row.length),row.raw_key);
      countAliasSource(counts,edge.source_namespace,edge.source_kind);
    }
    else inputs.push(index.rows.map(r=>r.title));
  }
  // Independent sorted-list intersection; do not use the verifier's union as oracle.
  let i=0,j=0,common=0;const [left,right]=inputs;
  while(i<left.length&&j<right.length){
    const cmp=Buffer.compare(Buffer.from(left[i]),Buffer.from(right[j]));
    if(cmp<=0)i++;if(cmp>=0)j++;if(!cmp)common++;
  }
  assert.deepEqual([left.length,right.length,common,counts['0/language']],[144,69,4,51]);
  const stat={members:3,completedMembers:3,indexFailures:0,indexed:264,decoded:264,views:[264,264],
    byKind:{language:213,alias:51},aliasOverlay:{checked:213,collisions:0},languageCatalog:catalog,searchKeyIndexes:keys,
    mainTitleUnion:JSON.parse(JSON.stringify(union)),decodedAliasSources:counts};
  for(const [includesAliases,native,wanted] of [[false,209,'matched'],[false,213,'different'],[true,260,'matched'],[true,264,'different']]){
    const result=editionCoverage(stat,{nativeMainTitles:{expected:native,observed:native,includesAliases}},members);
    assert.equal(result.nativeMainTitleComparison,wanted);const n=includesAliases?260:209;
    assert.deepEqual(result.webMainTitleBounds,{minimum:n,maximum:n});
  }
});

test('overflow comparison reopens each distinct pinned key set once and preserves literal Unicode identity',async()=>{
  const words=[['e\u0301','é','𐀀','\uE000'],['\uFEFFé','é','👩'],['\uFEFFé','é','👩'],['É','𐀀']];
  const members=[],indexes=new Map(),catalog=[],keys={ordinary:[],redirects:{}},opened=[];
  for(const [i,list] of words.entries()){
    const language='owner '+i,name='languages/'+sha(language)+'.wikblb'+(i%2?'.xz':''),pin={sha256:sha(JSON.stringify(list))};
    const index={metadata:{kind:'language',language},rows:list.toSorted((a,b)=>Buffer.compare(Buffer.from(a),Buffer.from(b))).map(title=>({title}))};
    recordLanguageMember(catalog,index);recordIndexSearchKeys(keys,index);
    members.push([name,pin]);indexes.set(name,{pin,index});
  }
  const open=async(name,pin)=>{const entry=indexes.get(name);assert.equal(pin,entry.pin);opened.push(name);return entry;};
  const stat={mainTitleUnion:null,members:4,completedMembers:4,indexFailures:0,indexed:12,decoded:12,languageCatalog:catalog,searchKeyIndexes:keys};
  let attempts=0;
  await assert.rejects(resolveMainTitleOverflow(stat,members,async(...args)=>{
    if(++attempts===2)throw Error('Unavailable verified member');return open(...args);
  }),/Unavailable verified member/);
  opened.length=0;
  const exact=await resolveMainTitleOverflow(stat,members,open);
  assert.deepEqual(exact,{ordinary:7,distinctKeySets:3});
  assert.equal(opened.length,3);assert.equal(new Set(opened).size,3);assert.equal(opened.at(-1),members[0][0]);
  opened.length=0;
  for(const extra of [{mainTitleUnion:{keys:[],bytes:2}},{indexFailures:1},{completedMembers:3},{decoded:11},{aliasOverlay:{collisions:1}}])
    assert.equal(await resolveMainTitleOverflow({...stat,...extra},members,open),undefined);
  assert.deepEqual(opened,[]);
});

test('a painted orphan table cell leaves an otherwise complete edition pending review',()=>{
  const base={selectedStatus:'built',members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[1,1],byKind:{language:1}};
  const members=[['languages/'+sha('Esperanto')+'.wikblb']],scan={nativeComparison:'matched',nativeScanStatus:'passed',nativeDistinctDestinations:1};
  const assess=categories=>editionCoverage({...base,categories},scan,members);
  assert.notEqual(assess({}).readerReviewPending,true);
  const bad=assess({visibleTableTailCandidates:2});assert.equal(bad.fullLayoutAtBothWidths,true);assert.equal(bad.readerReviewPending,true);
});

test('direct language redirect receipts distinguish empty, missing, malformed and wrong-generation scans',async t=>{
  const dir=await mkdtemp(path.join(tmpdir(),'language-follows-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const generation=sha('g'),source=sha('s'),zero={count:0,sha256:sha('')};
  async function scan(extra,selection=generation){
    const raw=JSON.stringify({status:'passed',scan_complete:true,records:0,alias_views:0,
      publication_manifest_sha256:generation,source_inventory_sha256:source,...extra});
    await writeFile(path.join(dir,'scan.json'),raw);
    return nativeScan({sha:generation,count:'0',summary:'scan.json',summarySha:sha(raw)},selection,dir,source);
  }
  const stat={selectedStatus:'empty',members:0,completedMembers:0,indexFailures:0,indexed:0,decoded:0,views:[0,0],languageFollows:[]};
  const accepted=editionCoverage(stat,await scan({direct_language_redirects:zero}),[]);
  assert.equal(accepted.nativeDirectLanguageRedirectComparison,'matched');assert.deepEqual(accepted.webDirectLanguageRedirects,zero);
  assert.equal(editionCoverage(stat,await scan({}),[]).nativeDirectLanguageRedirectComparison,undefined);
  assert.deepEqual(await scan({direct_language_redirects:zero},sha('another generation')),{nativeComparison:'different-selection'});
  for(const malformed of [null,[],{count:1,sha256:sha('')},{count:-1,sha256:sha('')},{count:0,sha256:'-'}]){
    await assert.rejects(scan({direct_language_redirects:malformed}),/Invalid native direct language redirect comparison/);
  }
});

test('full native redirect receipts cannot contradict their own named language views',async t=>{
  const dir=await mkdtemp(path.join(tmpdir(),'redirect-views-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const generation=sha('selected'),zero='00'.repeat(32),frame=sha(Buffer.concat([Buffer.alloc(32),Buffer.from('View\0word\0Sense')]));
  const v={kind:'language',language:'日本語',neutral:false,alias_matches:1,direct_language_follows:1,language_follows_sha256:frame};
  const proof={count:1,sha256:sha(Buffer.concat([Buffer.from('language\0日本語\0'),Buffer.from(frame,'hex')]))};
  const scan=async views=>{
    const raw=JSON.stringify({status:'passed',scan_complete:true,records:2,alias_views:2,publication_manifest_sha256:generation,
      views,direct_language_redirects:proof});
    await writeFile(path.join(dir,'scan.json'),raw);
    return nativeScan({sha:generation,count:'2',summary:'scan.json',summarySha:sha(raw)},generation,dir);
  };
  const feature={kind:'sign-gloss',language:null,neutral:false,alias_matches:1,direct_language_follows:0,language_follows_sha256:zero};
  assert.deepEqual((await scan([feature,v])).nativeDirectLanguageRedirectViews,[['日本語',1,frame]]);
  for(const [bad,message] of [
    [[v,v],/Duplicate native alias count owner/],[[{...v,language:'\ud800'}],/alias count owner/],
    [[{...v,alias_matches:0}],/redirect follows in language view/],[[{...v,language:'日本語2'}],/disagree with the aggregate/],
    [[{...v,direct_language_follows:0}],/language redirect view/],[[v,{...feature,direct_language_follows:1}],/Nonlanguage view/],
    [[v],/disagree with total selections/],[[v,{...feature,alias_matches:null}],/Invalid native per-view alias count/],
    [[v,{...feature,matches:0}],/Invalid native per-view alias count/],
    [[v,feature,feature],/Duplicate native alias count owner/],
    [[v,{...feature,kind:'language',neutral:true}],/cannot coexist with named/]
  ])await assert.rejects(scan(bad),message);
});

test('compact alias count fingerprints include fixed, neutral and empty views, not just a global total',async t=>{
  const dir=await mkdtemp(path.join(tmpdir(),'view-counts-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const seal=sha('private selection');
  const frame=(kind,n)=>Buffer.concat([Buffer.from(kind+'\0\0'),Buffer.from([0,0,0,0,0,0,0,n])]);
  const expected=sha(Buffer.concat([frame('language',4),frame('sign_gloss',1),frame('thesaurus',0)]));
  const stat={members:3,completedMembers:3,indexFailures:0,indexed:5,decoded:5,views:[5,5],
    byKind:{alias:5},decodedAliasSources:{'0/language':4,'101/sign_gloss':1},aliasOverlay:{checked:0,collisions:0}};
  const members=[['aliases.wikblb'],['thesaurus.wikblb'],['sign-gloss.wikblb.xz']];
  const check=async(counts,extra={},overrides={},files=members)=>{
    const raw=JSON.stringify({publication_manifest_sha256:seal,scan_complete:true,status:'passed',records:5,
      alias_views:5,alias_view_counts_sha256:counts,...extra});
    await writeFile(path.join(dir,'result.json'),raw);
    const scan=await nativeScan({sha:seal,count:'5',summary:'result.json',summarySha:sha(raw)},seal,dir);
    return editionCoverage({...stat,...overrides},scan,files);
  };
  const v=[
    {kind:'thesaurus',neutral:false,language:null,matches:0},
    {kind:'sign-gloss',neutral:false,language:null,alias_matches:1,matches:1},
    {kind:'language',neutral:true,language:null,alias_matches:4,matches:4}];
  for(const extra of [{},{views:v}]){
    const r=await check(expected,extra);assert.equal(r.nativeAliasViewCountComparison,'matched');
    assert.equal(r.webAliasViewCountsSha256,expected);assert.equal(r.nativeAliasViewCounts,undefined);
  }
  const withoutEmpty=sha(Buffer.concat([frame('language',4),frame('sign_gloss',1)]));
  const bad=await check(withoutEmpty,{views:v.slice(1)});
  assert.equal(bad.nativeAliasSelectionComparison,'matched');assert.equal(bad.nativeAliasViewCountComparison,'different');
  assert.deepEqual(bad.aliasViewCountDifferences,{views:1,examples:[{kind:'thesaurus',heading:null,web:0,native:null}]});
  assert.equal(bad.readerReviewPending,true);
  await assert.rejects(check(withoutEmpty,{views:v}),/disagree with fingerprint/);
  await assert.rejects(check('not a digest'),/Invalid native per-view alias count fingerprint/);
  for(const [overrides,why] of [[{indexFailures:1},'incomplete-web-index'],[{decoded:4},'incomplete-web-decode'],
    [{aliasOverlay:{checked:0,collisions:1}},'reader-key-collision']]){
    const r=await check(expected,{},overrides);assert.equal(r.nativeAliasViewCountComparison,why);
    assert.equal(r.webAliasViewCountsSha256,undefined);
  }
  const old=await check(undefined);assert.equal(old.nativeAliasSelectionComparison,'matched');assert.equal(old.nativeAliasViewCountComparison,undefined);
});

test('dated Zhuang body-action audit rejects actual Audaihleihya leakage, not translation or escaped links', async () => {
  const {datedInterlanguageBodyActions}=await import('./check-edition-record-owners.mjs');
  const {reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const {validate}=await import('./validate.js');
  const edition='zawiktionary',date='20261001';
  const manifest={edition,date,build_inputs:{files:[
    [edition,date,edition+'-'+date+'-pages-meta-current.xml.bz2',124384,'b6d3890d017732aa64121a18884e3abe6da0bf0c'],
  ]}};
  const census=reviewedXmlMember(manifest);
  const plan=await datedInterlanguageBodyActions(edition,date,census);
  for(const args of [[edition,date,null],[edition,'20260901',census],['ikwiktionary',date,census],
    [edition,date,{...census,sha1:'0'.repeat(40)}]])
    assert.equal(await datedInterlanguageBodyActions(...args),null);
  const sample=JSON.parse(await readFile(new URL('./testdata/za-heading-destinations.json',import.meta.url)));
  const a=sample.records.find(x=>x.title==='Audaihleihya');
  const raw=Buffer.from(a.payload_b64,'base64');
  assert.equal(sha(raw),'73e3cfe1528bb5f4325bf52554e7d379853dbd2a1861901ac60fe58aef498f16');
  const audai=decode(raw,{kind:'language',title:a.title,language:a.language,language_code:a.code});
  const rawCung=await readFile(new URL('../../android/app/src/test/resources/za-cungzcoj.dpra',import.meta.url));
  assert.equal(sha(rawCung),'22b6d17adefbdb2f10d9720fc37605eff4fe7d016834daa15046c3c51e5e6cde');
  const cung=decode(rawCung,{kind:'language',title:'Cungzcoj',language:'Vahcuengh',language_code:a.code});
  // Retained heading-only document+codec exports (null namespace catalog).
  const twins=JSON.parse(await readFile(new URL('../../renderer/src/frontend/za-heading-fragments-payloads.json',import.meta.url)));
  const canton=sample.records.filter(r=>r.title==='Canton').map(r=>{
    assert.equal(twins.payloads.find(t=>t.title===r.title && t.code===r.code).payload_b64,r.payload_b64);
    const bytes=Buffer.from(r.payload_b64,'base64');
    assert.equal(sha(bytes),r.sha256);
    return decode(bytes,{kind:'language',title:r.title,language:r.language,language_code:r.code});
  });
  const dutch=canton.find(r=>r.language_code==='nl');
  validate({schema:'dict.results.v1',entries:[audai,cung,...canton]});
  const first=plan.start();
  plan.observe(first,audai);
  plan.observe(first,cung);
  assert.equal(plan.finish(first,false).status,'incomplete-scan');
  const state=JSON.parse(JSON.stringify(first));
  plan.validate(state,2);
  for(const entry of canton)plan.observe(state,entry);
  plan.validate(state,5);
  const red=plan.finish(state,true);
  assert.deepEqual([red.status,red.checked,red.leaked],['different',2,12]);
  const [issue,nl]=red.issues;
  assert.deepEqual([nl.title,nl.code,nl.page,nl.revision,nl.leaked],['Canton','nl',8720,12108,9]);
  assert.deepEqual(nl.examples.map(x=>x.target),['en','et','fr','gl','hu','mg','ru','uk'].map(p=>p+':Canton'));
  assert.deepEqual([issue.title,issue.page,issue.revision],['Audaihleihya',8795,12221]);
  assert.deepEqual(issue.examples.map(x=>[x.path,x.target]),['ko','lb','sv'].map((p,i)=>
    [`entry.sections[1].blocks[9].spans[${i*2}].target`,p+':Audaihleihya']));

  // A control, not a fresh Writer export: remove just the leaked paragraph.
  // All actual translation actions remain, including language and term targets.
  const green=structuredClone(audai);
  green.sections[1].blocks.splice(9,1);
  const countActions=entry=>entry.sections.flatMap(s=>s.blocks.filter(b=>b.kind==='list_item'))
    .flatMap(b=>b.spans.filter(span=>span.kind==='link')).length;
  assert.deepEqual([countActions(green),countActions(cung)],[16,6]);
  const passed=plan.start();
  plan.observe(passed,cung);
  plan.observe(passed,green);
  const cleanDutch=structuredClone(dutch);
  const pattern=/^(en|et|fr|gl|hu|mg|ru|uk|zh):Canton$/;
  let removed=0;
  for(const section of cleanDutch.sections){
    section.blocks=section.blocks.filter(block=>{
      const count=block.spans?.filter(span=>span.kind==='link' && pattern.test(span.target)).length ?? 0;
      removed+=count;
      return !count;
    });
  }
  assert.equal(removed,9);
  plan.observe(passed,cleanDutch);
  const duplicate=structuredClone(passed);
  plan.observe(duplicate,cleanDutch);
  assert.deepEqual(plan.finish(duplicate,true).issues,[
    {title:'Canton',code:'nl',page:8720,revision:12108,reason:'duplicate-direct-record',rows:2},
  ]);
  assert.equal(plan.finish(duplicate,true).checked,2);
  const missingDutch=plan.start();
  for(const entry of [green,...canton.filter(e=>e!==dutch),{...dutch,redirect:{followed:true}}])plan.observe(missingDutch,entry);
  assert.deepEqual(plan.finish(missingDutch,true).issues,[
    {title:'Canton',code:'nl',page:8720,revision:12108,reason:'missing-direct-record'},
  ]);
  assert.deepEqual(plan.finish(passed,true),{status:'matched',checked:2,leaked:0,issues:[]});

  // An explicitly visible link could have exactly these decoded bytes on a
  // different source page; do not generalize from the spelling of a prefix.
  const scoped=plan.start();
  for(const entry of [{...audai,title:'Unreviewed source'}, {...audai,language_code:'en'},
    {...audai,alias:{source_title:'Alias'}},{...audai,redirect:{followed:true}}])plan.observe(scoped,entry);
  plan.observe(scoped,cung);
  assert.equal(plan.finish(scoped,false).checked,0);
  assert.equal(plan.finish(scoped,false).status,'incomplete-scan');
  assert.deepEqual(plan.finish(scoped,false).issues,[]);
  assert.equal(plan.finish(passed,false).status,'incomplete-scan');
  const missing=plan.finish(scoped,true);
  assert.equal(missing.status,'missing');
  assert.deepEqual(missing.issues,[
    {title:'Audaihleihya',code:'za',page:8795,revision:12221,reason:'missing-direct-record'},
    {title:'Canton',code:'nl',page:8720,revision:12108,reason:'missing-direct-record'},
  ]);
  const escaped=structuredClone(green);
  escaped.sections[1].blocks.push({kind:'paragraph',spans:[
    {kind:'external_link',text:'Visible escaped link',target:'https://ko.wiktionary.org/wiki/Other'},
    {kind:'text',text:'ko:Audaihleihya'},
  ]});
  plan.observe(scoped,escaped);
  plan.observe(scoped,cleanDutch);
  assert.equal(plan.finish(scoped,true).status,'matched');
  escaped.sections[1].blocks.at(-1).spans[0].target='https://ko.wiktionary.org/wiki/Audaihleihya';
  const external=plan.start();
  plan.observe(external,escaped);
  assert.equal(plan.finish(external,true).issues[0].examples[0].kind,'external_link');
});

test('dated Zhuang source owners keep the authored levels, including every part of Canton', async () => {
  const {datedSourcePartitions,sourcePartitionReview}=await import('./check-edition-record-owners.mjs');
  const {decode}=await import('./blob.js');
  const wiki='zawiktionary', date='20261001', inventory='2b3bf6d319e35153067500c4c9cd48ee49aa71fb036f142cadb74ff86d392a24';
  const plan=await datedSourcePartitions(wiki,date,inventory);
  for(const args of [[wiki,date,undefined],[wiki,'20260901',inventory],['ikwiktionary',date,inventory],[wiki,date,'0'.repeat(64)]])
    assert.equal(await datedSourcePartitions(...args),null);
  const xml={size:124384,sha1:'b6d3890d017732aa64121a18884e3abe6da0bf0c'};
  const primaryOnly=await datedSourcePartitions(wiki,date,sha('other verified SQL selection'),xml);
  assert.equal(primaryOnly.casesSha256,plan.casesSha256);
  assert.equal(await datedSourcePartitions(wiki,date,inventory,{...xml,sha1:'0'.repeat(40)}),null);
  assert.equal(await datedSourcePartitions(wiki,date,null,xml),null);
  const sample=JSON.parse(await readFile(new URL('./testdata/za-heading-destinations.json',import.meta.url)));
  const state=plan.start(), decoded=[];
  for(const {title,code,language,sha256,payload_b64} of sample.records){
    const bytes=Buffer.from(payload_b64,'base64');assert.equal(createHash('sha256').update(bytes).digest('hex'),sha256);
    decoded.push(decode(bytes,{kind:'language',language,language_code:code,title}));
  }
  const bytes=await readFile(new URL('../../android/app/src/test/resources/za-cungzcoj.dpra',import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),'22b6d17adefbdb2f10d9720fc37605eff4fe7d016834daa15046c3c51e5e6cde');
  decoded.push(decode(bytes,{kind:'language',language:'Vahcuengh',language_code:'za',title:'Cungzcoj'}));
  for(const e of decoded)plan.observe(state,e,e.language);
  plan.validate(state,decoded.length);
  const result=plan.finish(state,false);
  assert.deepEqual([result.titles,result.expected,result.matched,result.status],[169,179,5,'incomplete-scan']);
  assert.ok(result.issues.every(x=>!['Canton','Cungzcoj','Audaihleihya'].includes(x.title)));
  // Neither downgrading a source heading nor putting the same sections under
  // another language is a successful check for that physical Reader record.
  const damaged=plan.start();
  for(const e of decoded){
    plan.observe(damaged,e.title==='Canton'&&e.language_code==='en'?
      {...e,sections:e.sections.map(s=>({...s,level:2}))}:e,e.language);
  }
  const wrong=plan.finish(damaged,false);assert.equal(wrong.matched,4);
  assert.equal(wrong.issues.find(x=>x.title==='Canton').examples[0].reason,'missing-section');
  // Retain the exact title, heading, role, and visible definition; only change
  // the link target or move/duplicate its definition. None is a source match.
  for(const change of ['wrong target','added fragment','nested definition','wrong depth','wrong section','extra definition']){
    const changed=plan.start();
    for(const e of decoded){
      const record=structuredClone(e);
      if(record.title==='Canton' && record.language_code==='en'){
        const owner=record.sections.find(s=>s.title==='Yinghyij (en)');
        const index=owner.blocks.findIndex(b=>b.kind==='definition'), block=owner.blocks[index];
        assert.equal(block.spans[0].text,'Gvangjcouh');
        if(change==='wrong target')block.spans[0].target='Elsewhere';
        if(change==='added fragment')block.spans[0].target_fragment='Other';
        if(change==='nested definition')block.path='##';
        if(change==='wrong depth')block.depth=2;
        if(change==='wrong section')record.sections[0].blocks.push(...owner.blocks.splice(index,1));
        if(change==='extra definition')owner.blocks.push(structuredClone(block));
      }
      plan.observe(changed,record,record.language);
    }
    const result=plan.finish(changed,false);
    assert.equal(result.matched,4,change);
    assert.equal(result.issues.find(x=>x.title==='Canton').examples[0].reason,'different-definitions');
  }
  assert.deepEqual(result.directDefinitions,{expected:175,matched:5});
  const shifted=plan.start();for(const e of decoded)plan.observe(shifted,{...e,language_code:'unrelated'},'moved');
  assert.equal(plan.finish(shifted,true).issues.find(x=>x.title==='Canton').unexpected,3);
  for(const level of [0,7,'1',null])assert.throws(()=>sourcePartitionReview([{title:'A',owners:[{code:'en',section:'A',level}]}]),/partition/);
});

test('source census rejects redistributed namespace rows even when the published total is unchanged',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'edition-ns-census-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const {single_xml_members:cases}=JSON.parse(await readFile(new URL('../../compiler/tools/reviewed_source_page_counts.json',import.meta.url)));
  const date='20261001';
  for(const [name,{pages,namespace_rows,size,sha1}] of Object.entries(cases)){
    const wiki=name.split('-')[0], xml=[wiki,date,name,size,sha1];
    const page={version:1,start_page:0,index_byte_offset:0,requested_limit:null,pages_seen:pages,expected_input_pages:pages,
      page_index_identity:{device_major:0,device_minor:0,inode:1,size:100,mtime_ns:0}};
    async function verify(counts,inputs,aliases,unavailable=0){
      const namespaces=Object.entries(counts).map(([ns,n])=>({id:Number(ns),name:ns==='0'?'':'namespace '+ns,
        kind:ns==='0'?'language':null,input_rows:n,compile_only_rows:ns==='0'?0:n,source_unavailable_rows:ns==='0'?unavailable:0,
        dispatched_rows:ns==='0'?n-unavailable:0,expanded_pages:ns==='0'?n-unavailable:0,fallback_pages:0,duplicate_rows:0}));
      if(aliases!==undefined) for(const row of namespaces){
        row.alias_pages=row.id===0?aliases:0;
        if(row.id===0){row.expanded_pages=row.dispatched_rows=row.input_rows;row.source_unavailable_rows=0;}
      }
      const totals=Object.fromEntries(Object.keys(namespaces[0]).slice(3).map(k=>[k,namespaces.reduce((s,r)=>s+r[k],0)]));
      const files={};
      for(const [filename,data] of [['page-coverage.json',page],['namespace-coverage.json',{version:1,namespaces}]]){
        const bytes=Buffer.from(JSON.stringify(data));files[filename]={size:bytes.length,sha256:sha(bytes)};
        await writeFile(path.join(root,filename),bytes);
      }
      const seal=JSON.stringify({edition:wiki,date,status:'empty',blobs:0,input_pages:pages,publication_files:files,
        namespace_coverage_report:'namespace-coverage.json',namespace_coverage_totals:totals,build_inputs:{files:inputs}});
      await writeFile(path.join(root,'complete.json'),seal);
      return verifyPublicationEvidence(root,wiki,'empty',sha(seal),sha(JSON.stringify(inputs)),true);
    }
    if(namespace_rows[0]){
      const limit=namespace_rows[0]-cases[name].verified_main_wikitext_pages;
      await assert.rejects(verify(namespace_rows,[xml],undefined,limit+1),/main source availability differs from reviewed XML/);
    }
    const changed={...namespace_rows};
    const donor=Object.keys(changed).find(k=>k!=='0' && changed[k]>0);assert.ok(donor);
    --changed[donor]; changed['0']=(changed['0']??0)+1;
    assert.equal((await verify(namespace_rows,[xml])).pageCounts.inputPages,pages);
    await assert.rejects(verify(changed,[xml]),new RegExp('Namespace (0|'+donor+') differs from reviewed XML'));
    // A different compressed member or extra XML cannot inherit the census.
    if(wiki==='bewwiktionary'){
      // 183 of the 8069 main pages in the selected XML are redirects.
      // A re-sealed coverage report cannot exchange a direct row for an alias.
      const actual=await verify(namespace_rows,[xml],183);
      assert.equal(actual.expectedNamespaceRecords.alias,183);
      assert.deepEqual(actual.reviewedXmlRedirectBounds['0/language'],[183,183]);
      // Publishing the correct alias total does not authenticate a Reader
      // census which silently moves a compile-only namespace redirect.
      const selected=sha(await readFile(path.join(root,'complete.json'))), source=sha(JSON.stringify([xml]));
      const redirects=cases[name].redirect_rows;
      async function reader(redirect_rows, source_availability){
        const body=JSON.stringify({records:0,status:'passed',scan_complete:true,publication_manifest_sha256:selected,
          source_inventory_sha256:source,source_xml_page_coverage:{input_pages:pages,namespaces_checked:true,namespace_rows,redirect_rows,source_availability}});
        await writeFile(path.join(root,'reader.json'),body);
        return nativeScan({sha:selected,count:'0',summary:'reader.json',summarySha:sha(body)}, selected,root,source,
          actual.namespaceCoverageTotals,actual.pageCounts);
      }
      assert.equal((await reader(redirects)).nativeXmlSourceAvailability,undefined); // Optional in older receipts.
      assert.deepEqual((await reader(redirects,{0:[8069,0]})).nativeXmlSourceAvailability,{0:[8069,0]});
      await assert.rejects(reader(redirects,{0:[8068,0]}),/lost verified main wikitext bodies/);
      const donor=Object.keys(redirects).find(ns=>ns!=='0' && redirects[ns]>1);
      const other=Object.keys(namespace_rows).find(ns=>ns!=='0' && ns!==donor && (redirects[ns]??0)<namespace_rows[ns]);
      assert.ok(donor && other);
      await assert.rejects(reader({...redirects,[donor]:redirects[donor]-1,[other]:(redirects[other]??0)+1}),
        /redirect census differs from reviewed XML/);
      for(const bad of [182,184])
        await assert.rejects(verify(namespace_rows,[xml],bad),/redirect count differs from reviewed XML/);
      await verify(namespace_rows,[[...xml.slice(0,4),'0'.repeat(40)]],184);
    }
    if(wiki==='zawiktionary'){
      assert.equal(namespace_rows[0],185);
      for(const inputs of [[[...xml.slice(0,4),'0'.repeat(40)]],[[wiki,date,'extra.xml.bz2',1,'0'.repeat(40)],xml]])
        assert.equal((await verify(changed,inputs)).sourcePageCoverage,undefined);
    }
  }
});

test('dated Betawi source banner aliases preserve literal language ownership', async () => {
  const {datedSourcePartitions}=await import('./check-edition-record-owners.mjs');
  const {decode}=await import('./blob.js');
  const inventory='e96fd1781c6126ab043c91754024db525b315da986abe9de2c1c06258ab279eb';
  const review=await datedSourcePartitions('bewwiktionary','20261001',inventory);
  assert.equal(await datedSourcePartitions('bewwiktionary','20261001','0'.repeat(64)),null);
  const root=new URL('../tests/fixtures/bew-pisany/',import.meta.url);
  const contract=JSON.parse(await readFile(new URL('../bew-pisany-contract01.json',root)));
  const raw=await readFile(new URL(contract.member_relative,root));assert.equal(sha(raw),contract.member.sha256);
  const {index,source}=await openPublicationIndex(fileURLToPath(root),contract.member_relative,{size:raw.length,sha256:sha(raw)});
  const [record]=index.rows;assert.equal(record.title,contract.title);
  const entries=[decode(await source.read(record.offset,record.length),{...index.metadata,title:record.title})];
  for(const name of ['acicim','acocol']){
    const saved=JSON.parse(await readFile(new URL('../../compiler/src/encoder/testdata/bew-term/'+name+'.reader.json',import.meta.url)));
    assert.equal(saved.operation,'lookup');assert.equal(saved.total_matches,1);
    assert.equal(saved.entries[0].title,"'"+name);entries.push(saved.entries[0]);
  }
  const check=entries=>{
    const state=review.start();for(const entry of entries)review.observe(state,entry,entry.language);
    review.validate(state,entries.length);
    return review.finish(state,false);
  };
  const result=check(entries);
  assert.deepEqual([result.titles,result.expected,result.matched,result.status],[2352,2352,0,'incomplete-scan']);
  for(const e of entries)
    assert.equal(result.issues.find(i=>i.title===e.title).examples[0].reason,'different-lexical-owner');
  assert.deepEqual(result.directDefinitions,{expected:2030,matched:0});
  // Controlled organization only: the original two Amis exports have none.
  const joined=structuredClone(entries[1]);
  joined.organization={lexemes:[{language:'Amis',kind:'Adjective',section:1,introduction:[0,1],other_blocks:[],
    definitions:[{block:2,parent:null,examples:[],quotations:[],notes:[]}]}],other_sections:[0]};
  assert.equal(check([joined]).directDefinitions.matched,1);
  for(const [reason,alter] of [
    ['different-definitions',e=>e.sections[1].blocks[2].spans[0].target='gangsing'],
    ['different-definitions',e=>e.sections[1].blocks.push(e.sections[1].blocks[2])],
    ['different-definitions',e=>e.sections.splice(1,0,{title:'Other',level:2,blocks:[]})],
    ['different-lexical-owner',e=>e.organization.lexemes[0].kind='Noun'],
    ['different-lexical-owner',e=>e.organization.lexemes[0].language='Betawi'],
    ['different-lexical-owner',e=>e.organization.lexemes[0].definitions[0].block=1],
    ['different-lexical-owner',e=>e.organization.lexemes[0].definitions[0].block_path=[0]],
    ['different-lexical-owner',e=>e.organization.other_sections.push(1)],
  ]){
    const altered=structuredClone(joined);alter(altered);
    const got=check([altered]);assert.equal(got.matched,0);assert.equal(got.directDefinitions.matched,0);
    assert.equal(got.issues.find(i=>i.title===altered.title).examples[0].reason,reason);
  }
  assert.equal(check([{...joined,redirect:{followed:true}}]).directDefinitions.matched,0);
  // pisany is an actual packed member, with a source-qualified participle
  // before a separate inflection table. Project only the controlled owner.
  const polish=structuredClone(entries[0]);
  polish.organization={lexemes:[{kind:'Participle',language:'Pol',section:1,introduction:[0,1,2],other_blocks:[4,5],
    definitions:[{block:3,parent:null,examples:[],quotations:[],notes:[]}]}],other_sections:[0]};
  assert.equal(check([polish]).matched,1);
  for(const [expected,alter] of [
    [1,(s,l)=>Object.assign(l,{target:'pisać',target_fragment:'Basa Pol'})],
    [0,(s,l)=>Object.assign(l,{target:'pisać#Basa Pol',target_fragment:'Basa Pol'})],
    [0,(s,l)=>l.target='pisać#Basa Amis'],
    [0,(s,l)=>l.target='pisac#Basa Pol'],
    [0,(s,l)=>l.bold=false],
    [0,s=>s[2].text='dumanan penyipat deri'],
    [0,(s,l,e)=>e.organization.lexemes[0].definitions[0].block=5],
  ]){
    const e=structuredClone(polish),spans=e.sections[1].blocks[3].spans;alter(spans,spans.at(-1),e);
    assert.equal(check([e]).directDefinitions.matched,expected);
  }
  const xml={size:985638,sha1:'620644544efed6404de42ceae1b9ddec594edc99'};
  assert.equal((await datedSourcePartitions('bewwiktionary','20261001',sha('changed SQL sidecar'),xml)).casesSha256,review.casesSha256);
  assert.equal(await datedSourcePartitions('bewwiktionary','20261001',inventory,{...xml,size:1}),null);
  const shifted=check([{...entries[0],language_code:'bew'}]);
  assert.equal(shifted.matched,0);
  assert.equal(shifted.issues.find(issue=>issue.title==='pisany').unexpected,1);
});

test('dated Inupiaq partitions bind the exact XML and reject the retained wrong aasiak owner', async()=>{
  const {datedPartitionInput,datedSourcePartitions}=await import('./check-edition-record-owners.mjs');
  const {reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const {validate}=await import('./validate.js');
  const edition='ikwiktionary',date='20261001';
  const archive=[edition,date,`${edition}-${date}-pages-meta-current.xml.bz2`,155688,'a65e804514b93b99207d8a7b170c16d53a6f5237'];
  const manifest=(...files)=>({edition,date,build_inputs:{files}});
  const census=reviewedXmlMember(manifest(archive));
  const inventory=files=>sha(JSON.stringify(files));
  const inv=inventory([archive]);
  assert.equal(datedPartitionInput(edition),'ik-lexical-owners/source-partitions.json');
  assert.ok(census);
  const plan=await datedSourcePartitions(edition,date,inv,census);
  const empty=plan.finish(plan.start(),false);
  assert.deepEqual([empty.titles,empty.expected,empty.directDefinitions.expected,empty.status],[105,106,106,'incomplete-scan']);
  const sombra=empty.issues.find(x=>x.title==='sombra');
  assert.deepEqual(sombra.unresolved.map(x=>x.code),['pt','es']);
  for(const args of [
    [edition,'20260901',inv,census], ['unreviewedwiktionary',date,inv,census], ['zawiktionary',date,inv,census],
    [edition,date,undefined,census], [edition,date,inv,null],
    [edition,date,inv,{...census,sha1:'0'.repeat(40)}], [edition,date,inv,{...census,size:census.size+1}],
  ]) assert.equal(await datedSourcePartitions(...args),null);
  const sql=[edition,date,`${edition}-${date}-redirect.sql.gz`,100,'1'.repeat(40)];
  const withSQL=await datedSourcePartitions(edition,date,inventory([archive,sql]),reviewedXmlMember(manifest(archive,sql)));
  assert.equal(withSQL.casesSha256,plan.casesSha256);

  const fixture=new URL('../../compiler/src/encoder/testdata/ik-aasiak-lrm/reader-current100.json',import.meta.url);
  const bytes=await readFile(fixture);
  assert.equal(sha(bytes),'8348e7c8b21b1ed021a3b8d81a64eb06371cec0689b952e2eee40a2ea663a98a');
  const response=validate(JSON.parse(bytes));
  const [entry]=response.entries;
  assert.deepEqual([response.operation,response.query,response.entries.length,entry.title,entry.language,entry.language_code],
    ['lookup','aasiak',1,'aasiak','Unclassified','']);
  assert.equal(entry.redirect,null);
  assert.equal(entry.alias,null);
  // Native JSON spells the same field 'list_path'; the normal Web decoder uses 'path'.
  for(const section of entry.sections)for(const block of section.blocks){
    assert.ok(typeof block.list_path==='string' && !Object.hasOwn(block,'path'));
    block.path=block.list_path;delete block.list_path;
  }
  const inspect=record=>{
    const state=plan.start();
    plan.observe(state,record,'retained/aasiak');
    plan.validate(state,1);
    return plan.finish(state,false);
  };
  const actual=inspect(entry);
  assert.deepEqual([actual.status,actual.matched,actual.directDefinitions.matched],['incomplete-scan',0,0]);
  const bad=actual.issues.find(x=>x.title==='aasiak');
  assert.equal(bad.unresolved[0].code,'kl');
  assert.equal(bad.examples[0].reason,'unexpected-owner');
  // Only ownership changes in this control; the stored Reader body is unchanged.
  const corrected={...entry,language:'Kalaallisut',language_code:'kl'};
  const good=inspect(corrected);
  assert.deepEqual([good.status,good.matched,good.directDefinitions.matched],['incomplete-scan',1,1]);
  assert.ok(!good.issues.some(x=>x.title==='aasiak'));
  const damaged=structuredClone(corrected);
  damaged.sections[0].blocks.find(b=>b.kind==='indent').spans.find(s=>s.kind==='link').target='aarsivak';
  assert.equal(inspect(damaged).issues.find(x=>x.title==='aasiak').examples[0].reason,'different-definitions');
});

test('dated Cherokee source headings distinguish a correctly displayed sense from its language owner', async()=>{
  const {datedSourcePartitions}=await import('./check-edition-record-owners.mjs');
  const {publicationInventory,reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const {retainedCherokeeMembers}=await import('./cherokee-fixtures.mjs');
  const edition='chrwiktionary',date='20261001',xml=edition+'-'+date+'-pages-meta-current.xml.bz2';
  const files=[[edition,date,xml,366003,'10bf199f5a19af31bd1b980e9ab7b5db9e109631']];
  function selection(files){
    const raw=JSON.stringify({edition,date,status:'empty',blobs:0,publication_files:{},build_inputs:{files}});
    const inventory=sha(JSON.stringify(files));
    return [inventory,reviewedXmlMember(publicationInventory(raw,edition,'empty',sha(raw),inventory).manifest)];
  }
  const bound=selection(files),plan=await datedSourcePartitions(edition,date,...bound);
  assert.ok(plan);
  for(const args of [[edition,'20260901',...bound],[edition,date,undefined,bound[1]],
    [edition,date,...selection([[edition,date,xml,files[0][3],'0'.repeat(40)]])],
    [edition,date,...selection([[edition,date,xml,files[0][3]+1,files[0][4]]])]])
    assert.equal(await datedSourcePartitions(...args),null);
  const rows=plan.start();let count=0,sky,skyMember;
  for(const member of await retainedCherokeeMembers(true)){
    if(member.metadata.kind!=='language')continue;
    const views=collections([member]);
    for(const row of member.rows){
      const entry=await readEntry([member],exact(views,{context:member.id,title:row.title}),
        (d,r)=>d.source.read(r.offset,r.length));
      if(member.id==='english' && row.title==='sky'){sky=entry;skyMember=member.id;}
      plan.observe(rows,entry,member.id);++count;
    }
  }
  plan.validate(rows,count);const result=plan.finish(rows,false);
  assert.equal(count,213);assert.equal(result.status,'incomplete-scan');
  assert.equal(result.expected,93);assert.equal(result.matched,19);
  assert.equal(result.issues.filter(i=>i.unexpected).length,8);
  assert.ok(sky);
  const extra=structuredClone(sky),body=extra.sections.find(s=>s.title==='ᎩᎵᏏ (en)').blocks;
  const aside=structuredClone(body.find(b=>b.kind==='indent'));
  aside.spans=[{kind:'text',text:'An unrelated indented note.'}];body.push(aside);
  const withNote=plan.start();plan.observe(withNote,extra,skyMember);
  assert.ok(!plan.finish(withNote,false).issues.some(i=>i.title==='sky'),'only the numbered first sense is scoped');
  for(const change of ['target','style','path','section','duplicate']){
    const altered=structuredClone(sky);
    const section=altered.sections.find(s=>s.title==='ᎩᎵᏏ (en)'),sense=section.blocks.find(b=>b.kind==='indent');
    if(change==='target')sense.spans.find(s=>s.kind==='link').target='unchanged label, wrong target';
    if(change==='style')sense.spans.find(s=>s.italic).italic=false;
    if(change==='path')sense.path='::';
    if(change==='section'){
      section.blocks.splice(section.blocks.indexOf(sense),1);
      altered.sections.find(s=>s!==section).blocks.push(sense);
    }
    if(change==='duplicate')section.blocks.push(structuredClone(sense));
    const mutated=plan.start();plan.observe(mutated,altered,skyMember);
    const issue=plan.finish(mutated,false).issues.find(i=>i.title==='sky');
    assert.equal(issue?.examples[0]?.reason,'different-definitions',change);
  }
  assert.deepEqual(result.directDefinitions,{expected:93,matched:19});
  const arabic=result.issues.find(i=>i.title==='طير');
  assert.equal(arabic.unresolved[0].code,'ar');assert.equal(arabic.unexpected,1);
  assert.equal(arabic.examples[0].reason,'unexpected-owner');
  assert.ok(!result.issues.some(i=>i.title==='apple'||i.title==='水')); // Japanese banner isn't an H1.
});

test('Cherokee Reader aliases preserve the emitted subset of literal main XML targets', async()=>{
  const {checkReviewedMainEdge}=await import('./check-edition-record-owners.mjs');
  const {retainedCherokeeMembers}=await import('./cherokee-fixtures.mjs');
  const {decodeAlias}=await import('./blob.js');
  const {reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const edition='chrwiktionary',date='20261001',name=edition+'-'+date+'-pages-meta-current.xml.bz2';
  const row=[edition,date,name,366003,'10bf199f5a19af31bd1b980e9ab7b5db9e109631'];
  const source=files=>reviewedXmlMember({edition,date,build_inputs:{files}});
  const targets=source([row]).main_redirect_targets;
  assert.equal(Object.keys(targets).length,53);
  assert.equal(source([[...row.slice(0,4),'0'.repeat(40)]]),null);
  const emitted=new Set();let direct=0,first;
  for(const d of await retainedCherokeeMembers(true))for(const r of d.rows){
    const alias=d.metadata.kind==='alias'?decodeAlias(await d.source.read(r.offset,r.length),r.raw_key).alias:null;
    checkReviewedMainEdge(targets,d.metadata.kind,r.title,alias);
    if(alias){emitted.add(alias.source_title); first??=alias;}else ++direct;
  }
  assert.deepEqual([direct,emitted.size],[213,51]);
  for(const k of ['xml_target','target_title'])
    assert.throws(()=>checkReviewedMainEdge(targets,'alias','unused',{...first,[k]:'Wrong'}),/destination differs/);
  assert.throws(()=>checkReviewedMainEdge({},'alias','unused',first),/role differs/);
  assert.throws(()=>checkReviewedMainEdge(targets,'language',first.source_title,null),/role differs/);
  checkReviewedMainEdge(targets,'citations',first.source_title,null);
});

test('dated Cherokee body image review does not credit link-only records or their illustrated navigation table',async()=>{
  const {datedBodyImages,bodyImageInput}=await import('./check-edition-record-owners.mjs');
  const {directMembers}=await import('./native-ui/tests/direct-reader.browser-fixture.mjs');
  const {wiki,date,xml_sha1,cases}=JSON.parse(await readFile(new URL('../../compiler/tools/testdata/'+bodyImageInput,import.meta.url)));
  const inventory='a'.repeat(64),census={size:366003,sha1:xml_sha1};
  const plan=await datedBodyImages(wiki,date,inventory,census);
  for(const args of [[wiki,date,null,census],[wiki,date,inventory,{...census,size:366002}],
    [wiki,date,inventory,{...census,sha1:'0'.repeat(40)}],[wiki,'20261101',inventory,census],
    ['gvwiktionary',date,inventory,census]])assert.equal(await datedBodyImages(...args),null);
  const m=(await directMembers()).find(m=>m.id==='unclassified'), v=collections([m]);
  const entries=[];
  for(const {title} of cases)entries.push(await readEntry([m],exact(v,{context:m.id,title}),(m,r)=>m.file.source.read(r.offset,r.length)));
  const rows=plan.start();entries.forEach(e=>plan.observe(rows,e));
  const measured=plan.finish(rows,true);
  assert.deepEqual([measured.status,measured.matched,measured.expected],['different',0,18]);
  assert.ok(measured.issues.every(r=>r.rows===1 && !r.matched));
  assert.equal(plan.finish(rows,false).status,'incomplete-scan');
  plan.validate(structuredClone(rows),entries.length);
  assert.throws(()=>plan.validate(rows,17));assert.throws(()=>plan.validate(rows.slice(1),18));
  // Controlled change only to the original link in its original paragraph.
  const repaired=plan.start();
  for(const [i,e] of entries.entries()){
    const w=cases[i],blocks=e.sections.find(s=>s.title===w.section && s.level===w.level).blocks;
    const p=blocks.find(b=>b.kind==='paragraph' && b.spans.some(s=>s.target==='File:'+w.file));
    const run=p.spans.find(s=>s.target==='File:'+w.file);
    run.image={file:w.file,width_px:80};plan.observe(repaired,e);
  }
  assert.equal(plan.finish(repaired,true).status,'matched');
  const w=cases[0],e=entries[0],section=e.sections.find(s=>s.title===w.section);
  const p=section.blocks.find(b=>b.spans.some(s=>s.image?.width_px===80));
  const img=p.spans.find(s=>s.image?.width_px===80), sole=(blocks,over={})=>{
    const state=plan.start();plan.observe(state,{...e,sections:[{...section,blocks}],...over});return state[0].matched;
  };
  assert.equal(sole([{kind:'container',container:{blocks:[{kind:'paragraph',flow:[{kind:'scope',scope:{parts:[{kind:'inline',spans:[img]}]}}]}]}}]),1);
  const frame=span=>({kind:'paragraph',spans:[],figure:{image_span:span,caption_blocks:[p]}});
  assert.equal(sole([frame(img)]),1);
  assert.equal(sole([frame({...img,image:null})]),0); // Caption cannot supply the missing image.
  assert.equal(sole([p,{...p,spans:[{...img,image:null}]}]),0);
  assert.equal(sole([p,p]),0);
  for(const s of [{...img,target:'File:Wrong.svg'},{...img,target_fragment:'part'},{...img,kind:'text'},
      {...img,image:{...img.image,width_px:16}},{...img,image:{...img.image,file:'Elsewhere.svg'}}])
    assert.equal(sole([{...p,spans:[s]}]),0);
  assert.equal(sole([{...p,kind:'heading'}]),0);
  assert.equal(sole([p],{redirect:{}}),0);
  assert.equal(sole([p],{sections:[{...section,title:'Other',blocks:[p]}]}),0);
  plan.observe(repaired,e);assert.equal(plan.finish(repaired,true).matched,17);
});

test('original Betawi caption state and button labels are independently bound to the table',async t=>{
  const root=fileURLToPath(new URL('../tests/fixtures/bew-pisany/',import.meta.url));
  const contract=JSON.parse(await readFile(path.join(root,'../bew-pisany-contract01.json')));
  const name=contract.member_relative,member={size:contract.member.bytes,sha256:contract.member.sha256};
  const {source,index}=await openPublicationIndex(root,name,member);
  const [row]=index.rows;assert.equal(row.title,'pisany');
  const entry=decode(await source.read(row.offset,row.length),{...index.metadata,title:row.title});
  const tmp=await mkdtemp(path.join(tmpdir(),'table-control-'));t.after(()=>rm(tmp,{recursive:true,force:true}));
  const selected=sha('retained Polish member control'),grid={count:1,sha256:'f79cb9f9fe4a4f169e5480b685d29925d91fbf2f1e2372d708a6d2557cb29693'};
  const caption_disclosures={count:1,sha256:'879abd6ef904c9c4822c51754ba2f6948f2d20dcf2958a0d2cac7718bffcd067'};
  async function reader(proof){
    const body=JSON.stringify({status:'passed',scan_complete:true,records:1,publication_manifest_sha256:selected,direct_tables:proof});
    await writeFile(path.join(tmp,'native.json'),body);
    return nativeScan({sha:selected,count:'1',summary:'native.json',summarySha:sha(body)},selected,tmp);
  }
  const report=await reader({...grid,caption_disclosures});
  function compare(r,extra={}){
    const keys={ordinary:[],redirects:{}};
    recordIndexSearchKeys(keys,index,false,false,false,false,r.nativeDirectTables);
    const view=keys.ordinary[0];view[7]=extendDirectTables(view[7],entry);
    return editionCoverage({members:1,completedMembers:1,indexFailures:0,indexed:1,decoded:1,views:[0,0],searchKeyIndexes:keys,...extra},r,[[name,member]]);
  }
  const ok=compare(report);
  assert.equal(ok.nativeTableCaptionComparison,'matched');
  assert.deepEqual(ok.webTableCaptions,caption_disclosures);
  const table=entry.sections[1].blocks[5].table,policy=table.caption_disclosure;
  for(const changed of [null,{...policy,initially_collapsed:false},{...policy,collapse_label:policy.expand_label,expand_label:policy.collapse_label}]){
    table.caption_disclosure=changed;
    const wrong=compare(report);
    assert.equal(wrong.nativeDirectTableComparison,'matched');
    assert.equal(wrong.nativeTableCaptionComparison,'different');assert.equal(wrong.readerReviewPending,true);
  }
  table.caption_disclosure=policy;
  assert.equal(compare(report,{decoded:0}).nativeTableCaptionComparison,'incomplete-web-decode');
  assert.equal(compare(report,{completedMembers:0}).nativeTableCaptionComparison,'incomplete-web-index');
  const older=compare(await reader(grid));assert.ok(!older.webTableCaptions && older.nativeTableCaptionComparison==='unreported');
  for(const bad of [null,{...caption_disclosures,count:-1},{...caption_disclosures,count:2},{...caption_disclosures,sha256:'bad'}])
    await assert.rejects(reader({...grid,caption_disclosures:bad}),/Invalid native table caption disclosure/);
});

test('dated source distinguishes Betawi grammatical cells even when the Readers agree',async()=>{
  const {datedBetawiLiteralTables}=await import('./check-edition-record-owners.mjs');
  const {reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const root=fileURLToPath(new URL('../tests/fixtures/bew-pisany/',import.meta.url));
  const c=JSON.parse(await readFile(path.join(root,'../bew-pisany-contract01.json')));
  const {source,index}=await openPublicationIndex(root,c.member_relative,{size:c.member.bytes,sha256:c.member.sha256});
  const [row]=index.rows, original=decode(await source.read(row.offset,row.length),{...index.metadata,title:row.title});
  const select=xml=>datedBetawiLiteralTables('bewwiktionary','20261001',xml);
  const xml={size:985638,sha1:'620644544efed6404de42ceae1b9ddec594edc99'};
  assert.equal(await select({...xml,sha1:'0'.repeat(40)}),null);
  assert.equal(await select(null),null);
  const plan=await select(xml);
  const edition='bewwiktionary',date='20261001',files=[
    [edition,date,edition+'-'+date+'-pages-meta-current.xml.bz2',xml.size,xml.sha1],
    [edition,date,edition+'-'+date+'-page.sql.gz',100,'1'.repeat(40)]];
  assert.equal((await select(reviewedXmlMember({edition,date,build_inputs:{files}}))).casesSha256,plan.casesSha256);
  for(const [reason,change] of [
    [null,()=>{}],
    ['different-table-grid',t=>{const a=t.rows[3].cells[1],b=t.rows[4].cells[1];[a.spans,b.spans]=[b.spans,a.spans];}],
    ['different-table-grid',t=>t.rows[2].cells[1].spans[0].bold=false],
    ['different-table-grid',t=>t.rows[2].cells[3].spans[0].target='pisani'],
    ['different-table-disclosure',t=>t.caption_disclosure.collapse_label=t.caption_disclosure.expand_label],
    ['missing-table',(_,s,e)=>e.sections.push({level:2,title:'Elsewhere',blocks:s.blocks.splice(5,1)})],
    ['duplicate-table',(_,s)=>s.blocks.push(s.blocks[5])],
  ]){
    const entry=structuredClone(original),section=entry.sections[1];
    change(section.blocks[5].table,section,entry);
    const state=plan.start();plan.observe(state,entry,c.member_relative);plan.validate(state,1);
    assert.equal(plan.finish(state,false).status,'incomplete-scan');
    const {matched,expected,issues}=plan.finish(state,true);
    assert.equal(expected,6);assert.equal(matched,reason?0:1);
    assert.equal(issues.find(r=>r.title==='pisany')?.examples[0].reason??null,reason);
  }
});

test('alternate Manx SQL inventory preserves XML lexical reviews but never lends SQL evidence',async t=>{
  const {reviewedLanguageRecords,observeDirectNoun}=await import('./check-edition-record-owners.mjs');
  const {reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const edition='gvwiktionary',date='20261001',name=edition+'-'+date;
  const files=[[edition,date,name+'-pages-meta-current.xml.bz2',386891,'f624470195b8747f3bd499deed8eb619bafc277c'],
    [edition,date,name+'-page.sql.gz',25,'7'.repeat(40)]].sort((a,b)=>a[2]<b[2]?-1:1);
  const source=sha(JSON.stringify(files)),xml=reviewedXmlMember({edition,date,build_inputs:{files}});
  const nouns=new Map(),parts=new Map(),main=new Map();
  assert.equal(await reviewedLanguageRecords(edition,source,{xmlCensus:xml,directNouns:nouns,wordParts:parts,mainSources:main}),null);
  assert.deepEqual([nouns.size,parts.size,main.size],[206,32,0]);
  const wrong=new Map(); await reviewedLanguageRecords(edition,source,{xmlCensus:{...xml,size:1},directNouns:wrong});
  assert.equal(wrong.size,0);
  const c=JSON.parse(await readFile(new URL('../../compiler/tools/testdata/gv-german-plural/cases.json',import.meta.url)))[0];
  const meta={kind:'language',language:'German',language_code:'de',title:c.title};
  const observed={};observeDirectNoun(nouns,observed,decode(Buffer.from(c.expected_hex,'hex'),meta));
  assert.equal(observed[nouns.get(c.title).page],'matched');
  const root=await mkdtemp(path.join(tmpdir(),'manx-lex-'));t.after(()=>rm(root,{recursive:true,force:true}));
  const manifest=JSON.stringify({edition,date,status:'empty',blobs:0,build_inputs:{files},publication_files:{}});
  const selected=path.join(root,'selection');await mkdir(selected);
  await writeFile(path.join(selected,'complete.json'),manifest);
  const evidence=await verifyPublicationEvidence(selected,edition,'empty',sha(manifest),source,{includePageCounts:true});
  assert.equal(evidence.lexicalReviewInventory,xml.lexical_review_inventory);
  assert.equal(evidence.pageCounts,undefined); // No count or SQL assertion is invented for a legacy seal.
  const shaSeal=sha('selected manifest'),scope={xml_sha1:xml.sha1,table_sha256:'4ef48d666f917db851ac4edf4bbc0950508e048e6e11498517660e514e35a270',
    status:'different',titles:32,expected:32,matched:1,direct_definitions:{expected:33,matched:1}};
  async function fromReport(p,xmlSource=xml,src=source){
    const raw=JSON.stringify({records:1,scan_complete:true,status:'failed',publication_manifest_sha256:shaSeal,
      source_inventory_sha256:source,...p});
    await writeFile(path.join(root,'native.json'),raw);
    return nativeScan({sha:shaSeal,summary:'native.json',summarySha:sha(raw),count:'1'},shaSeal,root,src,undefined,{reviewedXmlCensus:xmlSource});
  }
  const good=await fromReport({dated_gv_word_parts:scope});
  assert.deepEqual(good.nativeManxParts,scope);
  const noun={...scope,table_sha256:'718026542fac1c6f6f89e29059c13b59b114119fcb8723483ffe53f3348b29f4',
    expected:206,titles:206,direct_definitions:{expected:212,matched:1}};
  await assert.rejects(fromReport({dated_gv_word_parts:scope,dated_gv_direct_nouns:noun}),/Disjoint Manx lexical counts/);
  const oldRaw={xml_sha1:xml.sha1,table_sha256:noun.table_sha256,pages:206,definitions:212,organized_pages:1};
  const legacy={eligible:212,matched:1,unmatched:211,direct_noun_lists:oldRaw};
  assert.deepEqual((await fromReport(legacy)).nativeDirectNounLists,oldRaw);
  await assert.rejects(fromReport(legacy,{}),/native source noun list/);
  assert.equal((await fromReport({})).nativeManxParts,undefined);
  assert.equal((await fromReport({dated_gv_word_parts:scope},xml,'8'.repeat(64))).nativeComparison,'unbound-native-sources');
  await assert.rejects(fromReport({dated_gv_word_parts:scope},{}),/Manx lexical/);
  for(const corrupt of [{matched:2},{status:'matched'},{xml_sha1:'1'.repeat(40)},{table_sha256:sha('unrelated')},
                        {direct_definitions:{expected:33,matched:4}}])
    await assert.rejects(fromReport({dated_gv_word_parts:{...scope,...corrupt}}),/Manx lexical/);
});

test('every declared compiler plan is authenticated, including legacy and nested metadata', async t => {
  const root=await mkdtemp(path.join(tmpdir(),'edition-plans-'));
  t.after(()=>rm(root,{recursive:true,force:true}));
  const plan='compile-plan.tsv', modulePlan='module-compile-plan.tsv', nested='reports/notes.tsv';
  const rows=[[edition,'20261001','source.xml.bz2',1,'a'.repeat(40)]];
  const data={[plan]:'ordinary\n',[modulePlan]:'compiled\n',[nested]:'\n'};
  const pins=Object.fromEntries(Object.entries(data).map(([name,s])=>[name,{size:Buffer.byteLength(s),sha256:sha(s)}]));
  const bytes=JSON.stringify({edition,date:'20261001',status:'empty',blobs:0,build_inputs:{files:rows},publication_files:pins});
  const verify=(source,options)=>verifyPublicationEvidence(root,edition,'empty',sha(bytes),source,options);
  await mkdir(path.join(root,'reports')); await writeFile(path.join(root,'complete.json'),bytes);
  for (const [name,s] of Object.entries(data)) await writeFile(path.join(root,name),s);
  for (const source of [undefined,sha(JSON.stringify(rows))]) {
    assert.deepEqual((await verify(source)).verifiedMetadata,Object.keys(pins));
    for (const [name,s] of Object.entries(data)) {
      const file=path.join(root,name);
      await writeFile(file,'X'.repeat(s.length));
      await assert.rejects(verify(source),e=>e.message.includes('Publication metadata differs') && e.message.includes(name));
      await rm(file);
      await assert.rejects(verify(source),{code:'ENOENT'});
      await writeFile(file,s);
    }
  }
  // A later boundary must still refer to the original file even when the
  // replacement has the same bytes. A new independent selection can read it.
  const options={memberStamps:new Map()};
  await verify(undefined,options);
  await rename(path.join(root,plan),path.join(root,'replaced'));
  await writeFile(path.join(root,plan),data[plan]);
  await assert.rejects(verify(undefined,options),/Credited publication member changed/);
  assert.deepEqual((await verify()).verifiedMetadata,Object.keys(pins));
  await rename(path.join(root,'reports'),path.join(root,'other'));
  await symlink('other',path.join(root,'reports'));
  await assert.rejects(verify(),/Linked publication path/);
});

test('dated Inuktitut owners distinguish a source placeholder from its syllabic peer and a lookalike heading',async()=>{
  const {datedPartitionInput,datedSourcePartitions}=await import('./check-edition-record-owners.mjs');
  const {reviewedXmlMember}=await import('./check-edition-publication.mjs');
  const wiki='iuwiktionary',date='20261001',label='ᐃᓄᒃᑎᑐᑦ';
  const archive=[wiki,date,wiki+'-'+date+'-pages-meta-current.xml.bz2',242457,'e40726ef1c83694113cc86e49e37dac356dc64de'];
  const xml=reviewedXmlMember({edition:wiki,date,build_inputs:{files:[archive]}});
  assert.equal(datedPartitionInput(wiki),'iu-dated-owner/source-partitions.json');
  const inventory=sha(JSON.stringify([archive])),plan=await datedSourcePartitions(wiki,date,inventory,xml);
  for(const [when,inv,census] of [['20260901',inventory,xml],[date,null,xml],[date,inventory,{...xml,size:1}],[date,inventory,null]])
    assert.equal(await datedSourcePartitions(wiki,when,inv,census),null);
  const empty=plan.finish(plan.start(),false);
  assert.deepEqual([empty.expected,empty.titles,empty.directDefinitions.expected],[282,273,278]);
  assert.ok(!empty.issues.some(x=>x.title==='ᓂᓴ'));
  assert.ok(!Object.hasOwn(empty.issues.find(x=>x.title==='inuktitut').unresolved[0],'definitions'));
  const inspect=(title,spans,{code='iu',heading=label,direct=false,level=2}={})=>{
    const block={kind:direct?'definition':'indent',path:direct?'#':':',depth:1,spans},state=plan.start();
    plan.observe(state,{kind:'language',title,language_code:code,sections:[{level,title:heading,blocks:[block]}]},'control');
    plan.validate(state,1);
    const result=plan.finish(state,false),issue=result.issues.find(x=>x.title===title);
    if(issue?.examples.length)return issue.examples[0].reason;
    if(issue?.unresolved.some(o=>o.code===code))return 'missing-owner';
    assert.equal(result.directDefinitions.matched,1);
    return 'matched';
  };
  const literal=[{kind:'text',text:'[1] ...'}];
  assert.equal(inspect('kuuk',literal),'matched');
  assert.equal(inspect('ᑰᒃ',literal),'different-definitions');
  assert.equal(inspect('kuuk',literal,{code:'ike-cans'}),'unexpected-owner');
  assert.equal(inspect('kuuk',literal,{direct:true}),'different-definitions');
  assert.equal(inspect('kuuk',literal,{level:3}),'missing-section');
  const name=[{kind:'text',text:'[1] '},{kind:'text',text:'Canis lupus',italic:true}];
  assert.equal(inspect('amaruq',name),'matched');
  name[1].italic=false;assert.equal(inspect('amaruq',name),'different-definitions');
  const link=[{kind:'link',text:label,target:label}];
  assert.equal(inspect('Inuktitut',link,{direct:true}),'matched');
  link[0].target='inuktitut';assert.equal(inspect('Inuktitut',link,{direct:true}),'different-definitions');
});

test('Inuktitut edition requires separate sibling owners, ordered link targets and the actual child section',async()=>{
  const {datedSourcePartitions}=await import('./check-edition-record-owners.mjs');
  const plan=await datedSourcePartitions('iuwiktionary','20261001',sha('selected'),{size:242457,sha1:'e40726ef1c83694113cc86e49e37dac356dc64de'});
  const label='ᐃᓄᒃᑎᑐᑦ',en='ᖃᓪᓗᓈᑎᑐᑦ',es='ᓯᐸᐃᓂᑎᑐᑦ';
  const entry=(title,code,sections)=>({kind:'language',title,language_code:code,sections});
  const section=(title,blocks=[],level=2)=>({level,title,blocks});
  const def=(...spans)=>({kind:'definition',path:'#',depth:1,spans});
  const link=(text,target=text)=>({kind:'link',text,target}),text=t=>({kind:'text',text:t});
  const reviewed=rows=>{
    const state=plan.start();
    rows.forEach(e=>plan.observe(state,e,e.language_code));plan.validate(state,rows.length);
    return plan.finish(state,true);
  };
  const partial=[entry('Inuktitut','iu',[section(label,[def(link(label))])])];
  assert.deepEqual(reviewed(partial).issues.find(x=>x.title==='Inuktitut').unresolved.map(x=>x.code),['en']);
  assert.ok(!reviewed([...partial,entry('Inuktitut','en',[section(en,[def(link(label))])])]).issues.some(x=>x.title==='Inuktitut'));
  const child=section('ᐅᖃᐅᓯᖅ',[def(text('ᓯᓇᖅᕈᑐᖅ'))],3),root=section(en);
  const failure=(e)=>reviewed([e]).issues.find(x=>x.title===e.title)?.examples[0]?.reason;
  for(const [sections,reason] of [[[root,child],null],[[child,root],'missing-subsection'],
      [[root,section('other'),child],'missing-subsection'],[[root,child,child],'duplicate-subsection']]){
    const e=entry('triangular','en',sections);
    if(reason)assert.equal(failure(e),reason);
    else assert.ok(!reviewed([e]).issues.some(x=>x.title==='triangular'));
  }
  const terms=[link('ᐃᓄᐃᑦ','ᐃᓄᒃ'),text(', '),link('inuit','inuk')];
  const plural=()=>entry('personas','es',[section(es,[def(...terms)])]);
  assert.ok(!reviewed([plural()]).issues.some(x=>x.title==='personas'));
  terms[2].target='inuit';
  assert.equal(failure(plural()),'different-definitions');
});

test('IU translation audit preserves rows even where no term is authored',async()=>{
  const {datedIuTranslationTables}=await import('./check-edition-record-owners.mjs');
  const xml={size:242457,sha1:'e40726ef1c83694113cc86e49e37dac356dc64de'};
  const review=await datedIuTranslationTables('iuwiktionary','20261001',xml);
  assert.equal(await datedIuTranslationTables('iuwiktionary','20261001',{...xml,size:0}),null);
  assert.equal(await datedIuTranslationTables('iuwiktionary','20260901',xml),null);
  const marker={kind:'indent',depth:1,path:':',spans:[{kind:'text',text:'[1] ...'}]};
  const rows=[[['ᐃᓯᐱᕋᓐᑐ'],['ᐅᐃᒍᐃᕐᒥᐅᖅ'],['ᔅᕙᐦᐃᓕᑐᑦ']],[['ᑯᕆᐊᑎᑐᑦ'],['ᓯᐸᐃᓂᑎᑐᑦ'],['ᖃᓪᓗᓈᑎᑐᑦ','kiss']]];
  const link=t=>({kind:'link',target:t,text:t});
  function inspect(blocks,extra={}){
    const state=review.start(),entry={kind:'language',title:'kunippuq',language_code:'iu',
      sections:[{level:2,title:'ᐃᓄᒃᑎᑐᑦ',blocks}],...extra};
    review.observe(state,entry,'control');review.validate(state,1);
    assert.equal(review.finish(state,false).status,'incomplete-scan');
    const result=review.finish(state,true),issue=result.issues.find(r=>r.title===entry.title);
    assert.equal(result.expected,63);
    if(issue)assert.deepEqual([issue.sourcePage,issue.sourceRevision],[2085,10054]);
    return issue?.examples[0]?.reason??(issue?'missing-owner':null);
  }
  for(const flat of [false,true]){
    const cells=rows.map(col=>({header:false,colspan:1,rowspan:1,spans:[],
      blocks:col.map(row=>({kind:'list_item',depth:1,path:'*',spans:[link(row[0]),{kind:'text',text:': '},...row.slice(1).map(link)]}))}));
    if(flat)for(const c of cells){
      c.spans=c.blocks.flatMap((b,i)=>[...(i?[{kind:'line_break',text:'\n'}]:[]),...b.spans]);delete c.blocks;
    }
    const table={kind:'table',table:{rows:[{cells}]}},body={kind:'container',container:{blocks:[table]}};
    assert.equal(inspect([marker,body]),null);
    assert.equal(inspect([body,marker]),'missing-translation-table');
    assert.equal(inspect([marker,body,table]),'duplicate-translation-table');
    assert.equal(inspect([marker,body],{redirect:'other'}),'missing-owner');
    assert.equal(inspect([marker,body],{language_code:'en'}),'unexpected-owner');
    const first=flat?cells[0].spans:cells[0].blocks[0].spans;
    first.splice(1,0,link('kiss')); // An empty [[]] must not gain a clickable translation.
    assert.equal(inspect([marker,body]),'different-translation-rows');
  }
});

test('IU translations must have their reviewed destination senses, not just clickable labels',async()=>{
  const {datedSourcePartitions}=await import('./check-edition-record-owners.mjs');
  const plan=await datedSourcePartitions('iuwiktionary','20261001',sha('selection'),{size:242457,sha1:'e40726ef1c83694113cc86e49e37dac356dc64de'});
  const link=t=>({kind:'link',text:t,target:t});
  const spans=[link('ᑰᒃ'),{kind:'text',text:', '},link('kuuk'),{kind:'text',text:' '},link('Ainngmka')];
  const e={title:'rivière',kind:'language',language_code:'fr',sections:[{level:2,title:'ᐅᐃᒍᐃᕐᒥᐅᖅ',
    blocks:[{kind:'definition',path:'#',depth:1,spans}]}]};
  for(const missing of [false,true]){
    if(missing)spans.splice(-2); // Still points to kuuk; loses a different authored action.
    const state=plan.start();plan.observe(state,e,'control');
    assert.equal(plan.finish(state,true).issues.find(i=>i.title==='rivière')?.examples[0].reason??null,
      missing?'different-definitions':null);
  }
});

test('Inuktitut compound headings, literal bullets and qualified sibling links survive dated intake',async()=>{
  const {datedSourcePartitions}=await import('./check-edition-record-owners.mjs');
  const plan=await datedSourcePartitions('iuwiktionary','20261001',sha('selection'),{size:242457,sha1:'e40726ef1c83694113cc86e49e37dac356dc64de'});
  const inspect=(title,code,label,spans,kind='definition',path='#',extra=[])=>{
    const state=plan.start();
    plan.observe(state,{title,kind:'language',language_code:code,sections:[{level:2,title:label,blocks:[{kind,path,depth:1,spans},...extra]}]},'control');
    plan.validate(state,1);
    const r=plan.finish(state,true);return [r.issues.find(i=>i.title===title)?.examples[0]?.reason??null,r.matched,r.directDefinitions.matched];
  };
  const link=t=>({kind:'link',text:t,target:t}),comma={kind:'text',text:', '};
  const returns=[link('ᐋᓯᕙᖅ'),comma,link('aasivaq')],kl='Greenlandic ᐊᑯᑭᑦᑐᑦ / akukittut';
  assert.deepEqual(inspect('aasiak','kl',kl,returns),[null,1,1]);
  assert.deepEqual(inspect('aasiak','kl','Greenlandic',returns),['missing-section',0,0]);
  assert.deepEqual(inspect('pes','cs','ᑦᓰᑭᐊ / tsiikia',[link('ᕿᖕᒥᖅ')],'list_item','*'),[null,1,0]);
  assert.deepEqual(inspect('pes','cs','ᑦᓰᑭᐊ / tsiikia',[link('ᕿᖕᒥᖅ')]),['different-list-items',0,0]);
  for(const extra of [{kind:'definition',path:'#',depth:1,spans:[link('ᕿᖕᒥᖅ')]},
    {kind:'indent',path:':',depth:1,spans:[{kind:'text',text:'[1] ...'}]}])
    assert.deepEqual(inspect('pes','cs','ᑦᓰᑭᐊ / tsiikia',[link('ᕿᖕᒥᖅ')],'list_item','*',[extra]),['different-list-items',0,0]);
  const fragment='ᐃᓄᒃᑎᑐᑦ / inuktitut';
  for(const split of [true,false]){
    const dest=t=>({...link(t),...(split?{target_fragment:fragment}:{target:t+'#'+fragment})});
    const spans=[dest('ᔪᓂ'),comma,dest('juni')];
    assert.deepEqual(inspect('juni','sw','ᔅᕙᐦᐃᓕᑐᑦ',spans),[null,1,1]);
    assert.deepEqual(inspect('juni','iu','ᐃᓄᒃᑎᑐᑦ',spans),['different-definitions',0,0]);
    spans[2]=link('juni');
    assert.deepEqual(inspect('juni','sw','ᔅᕙᐦᐃᓕᑐᑦ',spans),['different-definitions',0,0]);
  }
});

test('dated kuuk translations keep romanizations and grammatical labels beside the right terms',async()=>{
  const {datedIuTranslationTables}=await import('./check-edition-record-owners.mjs');
  const plan=await datedIuTranslationTables('iuwiktionary','20261001',{size:242457,sha1:'e40726ef1c83694113cc86e49e37dac356dc64de'});
  const link=text=>({kind:'link',text,target:text}), text=(text,extra)=>({kind:'text',text,...extra});
  const row=(label,...terms)=>({kind:'list_item',path:'*',depth:1,spans:[link(label),text(': '),...terms]});
  const f=text('f',{italic:true}), su=text(', su), ');
  const fr=row('ᐅᐃᒍᐃᕐᒥᐅᖅ',link('rivière'),text(' '),f,text('., '),link('fleuve'),text(' '),text('m',{italic:true}));
  const ko=row('ᑯᕆᐊᑎᑐᑦ',link('내'),text(' (nae), '),link('수'),text(' ('),link('水'),su,link('강'),text(' ('),link('江'),text(', gang)  '));
  const cols=[[row('ᐃᓯᐱᕋᓐᑐ',link('rivero')),fr,row('ᔅᕙᐦᐃᓕᑐᑦ',link('mto'))],
    [row('ᑮᓱᐊ',link('mayu')),ko,row('ᓯᐸᐃᓂᑎᑐᑦ',link('río')),row('ᖃᓪᓗᓈᑎᑐᑦ',link('river'))]];
  function count(flat){
    const cells=cols.map(blocks=>({header:false,colspan:1,rowspan:1,...(flat?
      {spans:blocks.flatMap((b,i)=>[...(i?[{kind:'line_break',text:'\n'}]:[]),...b.spans])}:{spans:[],blocks})}));
    const state=plan.start();
    plan.observe(state,{kind:'language',title:'kuuk',language_code:'iu',sections:[{title:'ᐃᓄᒃᑎᑐᑦ',level:2,blocks:[
      {kind:'indent',path:':',depth:1,spans:[text('[1] ...')]},{kind:'table',table:{rows:[{cells}]}}]}]},'control');
    return plan.finish(state,true).matched;
  }
  for(const flat of [false,true]){
    assert.equal(count(flat),1);
    su.text=', nae), ';assert.equal(count(flat),0);su.text=', su), ';
    f.italic=false;assert.equal(count(flat),0);f.italic=true;
  }
});

test('IU grid starts at its own section and a language label can be a non-interactive self reference',async()=>{
  const {datedIuTranslationTables}=await import('./check-edition-record-owners.mjs');
  const plan=await datedIuTranslationTables('iuwiktionary','20261001',{size:242457,sha1:'e40726ef1c83694113cc86e49e37dac356dc64de'});
  const page='ᐅᐃᒍᐃᕐᒥᐅᖅ',text=(text,extra)=>({kind:'text',text,...extra}),link=t=>({kind:'link',text:t,target:t});
  const self=text(page,{bold:true,classes:'mw-selflink selflink'});
  const line=(label,...terms)=>[label,...terms.flatMap((t,i)=>[text(i?', ':': '),link(t)])];
  const cols=[[line(link('ᖃᓪᓗᓈᑎᑐᑦ'),'French'),line(link('ᓯᐸᐃᓂᑎᑐᑦ'),'francés','lengua francesa')],[line(self,'français')]];
  const inspect=(blocks,sibling=[])=>{
    const state=plan.start();
    plan.observe(state,{kind:'language',title:page,language_code:'iu',sections:[
      {level:2,title:'ᐃᓄᒃᑎᑐᑦ',blocks},{level:2,title:'Other',blocks:sibling}]},'control');
    return plan.finish(state,true).issues.find(p=>p.title===page)?.examples[0]?.reason??null;
  };
  for(const flat of [false,true]){
    const cells=cols.map(col=>({rowspan:1,colspan:1,header:false,...(flat
      ? {spans:col.flatMap((sp,i)=>[...(i?[{kind:'line_break',text:'\n'}]:[]),...sp])}
      : {spans:[],blocks:col.map(spans=>({kind:'list_item',path:'*',depth:1,spans}))})}));
    const grid={kind:'table',table:{rows:[{cells}]}},wrap=(...blocks)=>({kind:'container',container:{blocks}});
    assert.equal(inspect([wrap(grid)]),null);
    assert.equal(inspect([], [grid]),'missing-translation-table');
    assert.equal(inspect([grid,wrap(grid)]),'duplicate-translation-table');
    assert.equal(inspect([wrap({kind:'indent',spans:[text('[2] ...')]},grid)]),'different-translation-marker');
    const base={...self};
    for(const change of [link(page),{bold:false},{classes:'irrelevant'},{target_fragment:'iu'},{target:page}]){
      Object.assign(self,change);assert.equal(inspect([grid]),'different-translation-rows');
      for(const key of Object.keys(change))delete self[key];Object.assign(self,base);
    }
  }
});
