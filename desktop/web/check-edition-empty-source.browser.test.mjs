import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {mkdir,mkdtemp,readFile,rm,writeFile} from 'node:fs/promises';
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
