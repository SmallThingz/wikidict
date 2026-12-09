// Exercise the maintained CLI, not an alternate renderer or corpus compiler.
// The envelope below is a test selection, not an English edition generation.
import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {createHash} from 'node:crypto';
import {link,mkdir,mkdtemp,readFile,rm,writeFile} from 'node:fs/promises';
import path from 'node:path';
import test from 'node:test';
import {fileURLToPath} from 'node:url';
import {promisify} from 'node:util';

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
