import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdir,mkdtemp,readFile,rename,rm,writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {promisify} from 'node:util';
import audit from '../../compiler/docs/empty-source-audit-2026-11-26.json' with {type:'json'};
import {compare,sha} from './empty-edition-test-fixture.mjs';

const run=promisify(execFile),cli=fileURLToPath(new URL('./check-edition-layout.mjs',import.meta.url));
test('edition CLI separates dated empty-source matches from wrong exclusions and missing or different archive proof',async t=>{
  const base=await mkdtemp(path.join(tmpdir(),'empty-cli-'));t.after(()=>rm(base,{recursive:true,force:true}));
  const inventory=['edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256'];
  const readers=['edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256'];
  const names=[];
  for(const [wiki,mode] of [['bi','matched'],['rm','wrong-disposition'],['ak','older'],['cr','repacked']]){
    const id=wiki+'wiktionary',r=audit.editions.find(x=>x.edition===id),root=path.join(base,id);
    await mkdir(root);await compare(root,r,mode);
    const raw=await readFile(path.join(root,'complete.json')),seal=sha(raw);
    const receipt=await readFile(path.join(root,'scan.json'));
    inventory.push([id,'empty',root,seal,sha(JSON.stringify(JSON.parse(raw).build_inputs.files))].join('\t'));
    readers.push([id,seal,'0',id+'/scan.json',sha(receipt)].join('\t'));names.push(id);
  }
  const list=path.join(base,'inventory.tsv');
  await writeFile(list,inventory.join('\n')+'\n');await writeFile(path.join(base,'local-edition-reader-checks.tsv'),readers.join('\n')+'\n');
  const lines=async (dir,file)=>(await readFile(path.join(dir,file),'utf8')).trim().split('\n').filter(Boolean).map(s=>JSON.parse(s));
  for(const strict of [false,true]){
    const out=path.join(base,strict?'strict':'ordinary');
    const code=await run(process.execPath,[cli,list,out,...names,...(strict?['--require-source-pages']:[])])
      .then(()=>0,e=>{assert.equal(e.code,2,e.stderr);return e.code;});
    assert.equal(code,2);
    const stats=await lines(out,'editions.jsonl'),issues=await lines(out,'issues.jsonl');
    assert.deepEqual(stats.map(s=>s.datedEmptySource.comparison),['matched','different-main-dispositions','missing-archive-digest','different-archive']);
    const runSummary=JSON.parse(await readFile(path.join(out,'run.json')));
    assert.equal(runSummary.incompleteEditions,strict?4:1);
    for(const s of stats){
      const problems=issues.filter(i=>i.edition===s.edition);
      const findings=problems.filter(i=>i.problems.datedEmptySource);
      assert.equal(findings.length,+(s.datedEmptySource.comparison!=='matched'));
      for(const found of findings){
        assert.deepEqual(found.problems.datedEmptySource,s.datedEmptySource);
        assert.equal(found.completeHash,s.completeHash);assert.equal(found.sourceInventorySha256,s.sourceInventorySha256);
      }
      assert.equal(problems.some(i=>i.problems.sourcePageIdentities),strict);
    }
  }
});

test('actual rejected XML prefix reaches the edition issue without native or whole-archive credit',async t=>{
  const base=await mkdtemp(path.join(tmpdir(),'revision-cli-'));t.after(()=>rm(base,{recursive:true,force:true}));
  const edition='aawiktionary',date='20261001',name=edition+'-'+date+'-pages-meta-current.xml.bz2';
  const root=path.join(base,'edition'),dump=path.join(base,name);
  await mkdir(root);
  // Original delivered text and both digest declarations for Afar 589/4834
  // inside a private one-page export. This is NOT the historical publication.
  const digest='aszrtp94kzk3lkzcbjeyq5f0ukvvcvo';
  const xml='<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>'+edition+
    '</dbname></siteinfo><page><title>MediaWiki:All messages</title><ns>8</ns><id>589</id><revision><id>4834</id>'+
    '<model>wikitext</model><format>text/x-wiki</format><text bytes="35" sha1="'+digest+'" xml:space="preserve">'+
    '#REDIRECT [[Template:All messages]]\n</text><sha1>'+digest+'</sha1></revision></page></mediawiki>';
  const {stdout:memberSha}=await run('python3',['-c',
    'import bz2,hashlib,pathlib,sys; b=bz2.compress(sys.argv[2].encode()); pathlib.Path(sys.argv[1]).write_bytes(b); print(hashlib.sha1(b).hexdigest(),end="")',dump,xml]);
  const raw=await readFile(dump);
  await compare(root,{edition,total_pages:1,namespace_counts:{8:1},matched_pages:[],
    sources:[{path:name,bytes:raw.length,sha256:sha(raw)}]},'matched',memberSha);
  await rename(path.join(root,'scan.json'),path.join(base,'control.json')); // native inventory has no unlisted report
  const manifest=await readFile(path.join(root,'complete.json'));
  const seal=sha(manifest),source=sha(JSON.stringify(JSON.parse(manifest).build_inputs.files));
  const stub=path.join(base,'unopened-reader');await writeFile(stub,'');
  const report=path.join(base,'full.json'), native=fileURLToPath(new URL('../../compiler/tools/verify_presentation.py',import.meta.url));
  const failure=await run('python3',[native,'--root',root,'--report',report,'--binary',stub,'--summary-json',
    '--definition-dump',dump,'--source-inventory-sha256',source,'--publication-sha256',seal],{env:{...process.env,PYTHONDONTWRITEBYTECODE:'1'}})
    .then(()=>assert.fail('false native pass'),e=>{assert.equal(e.code,2,e.stderr);return JSON.parse(e.stdout);});
  const prefix=failure.attempted_xml_revision;
  assert.ok(prefix,failure.error);
  const observed=createHash('sha1').update('#REDIRECT [[Template:All messages]]\n').digest('hex');
  assert.deepEqual(prefix.matching_body_sha1,{slot:digest,revision:digest,observed});
  assert.deepEqual(prefix,(JSON.parse(await readFile(report))).attempted_xml_revision);
  assert.deepEqual([prefix.selected_manifest_sha256,prefix.selected_inventory_sha256,prefix.member,prefix.selected_member_sha1],
    [seal,source,name,memberSha]);
  assert.equal(failure.scan_complete,false);assert.equal(failure.publication_manifest_sha256,undefined);
  assert.equal(failure.source_xml_page_coverage,undefined);
  const inventory=path.join(base,'inventory.tsv');
  await writeFile(inventory,'edition\tstatus\toutput_directory\tcomplete_sha256\tsource_inventory_sha256\n'+[edition,'empty',root,seal,source].join('\t')+'\n');
  for(const [suffix,issue] of [['bound',prefix],['other-generation',{...prefix,selected_manifest_sha256:sha('other output')}] ]){
    const out=path.join(base,suffix),summary=JSON.stringify({...failure,attempted_xml_revision:issue});
    await writeFile(path.join(base,'failure.json'),summary);
    await writeFile(path.join(base,'local-edition-reader-checks.tsv'),'edition\tselected_complete_sha256\trecords\tscan_summary\tscan_summary_sha256\n'+
      [edition,seal,'-','failure.json',sha(summary)].join('\t')+'\n');
    await assert.rejects(run(process.execPath,[cli,inventory,out,edition]),e=>e.code===2);
    const record=JSON.parse(await readFile(path.join(out,'editions.jsonl')));
    assert.equal(record.nativeComparison,'incomplete-native-scan');assert.equal(record.nativeScanEvidenceMissing,true);
    assert.equal(record.nativeDistinctDestinations,undefined);assert.equal(record.datedEmptySource,undefined);
    const findings=(await readFile(path.join(out,'issues.jsonl'),'utf8')).trim().split('\n').map(s=>JSON.parse(s));
    const emitted=findings.filter(i=>i.problems.attemptedXmlRevision);
    if(suffix==='bound'){
      assert.equal(emitted.length,1);assert.equal(emitted[0].completeHash,seal);assert.equal(emitted[0].sourceInventorySha256,source);
      assert.deepEqual(record.attemptedXmlRevision,{member:name,selectedMemberSha1:memberSha,pageId:589,revisionId:4834,namespace:8,field:'bytes',declared:'35',observed:36,matchingBodySha1:observed});
      assert.deepEqual(emitted[0].problems.attemptedXmlRevision,record.attemptedXmlRevision);
    } else {assert.equal(emitted.length,0);assert.equal(record.attemptedXmlRevision,undefined);}
    assert.equal(JSON.parse(await readFile(path.join(out,'run.json'))).incompleteEditions,1);
  }
});
