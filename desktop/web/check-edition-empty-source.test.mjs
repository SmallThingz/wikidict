import assert from 'node:assert/strict';
import {mkdir,mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import test from 'node:test';
import audit from '../../compiler/docs/empty-source-audit-2026-11-26.json' with {type:'json'};
import {compare} from './empty-edition-test-fixture.mjs';

test('dated empty intake distinguishes 21 archived source populations and binds reviewed exclusions to exact revisions',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'empty-revisions-'));t.after(()=>rm(root,{recursive:true,force:true}));
  let pages=0,main=0,reviewed=0,emptyMain=0;
  for(const r of audit.editions){
    const dir=path.join(root,r.edition);await mkdir(dir);
    const s=await compare(dir,r),proof=s.datedEmptySource;
    assert.equal(proof.comparison,'matched',r.edition);assert.equal(proof.observedXmlSha256,proof.expectedXmlSha256);
    assert.equal(s.emptyCatalog,true);pages+=r.total_pages;main+=proof.mainPages;reviewed+=proof.reviewedNonlexical;emptyMain+=!proof.mainPages;
  }
  assert.deepEqual([audit.editions.length,pages,main,reviewed,emptyMain],[21,3585,42,10,3]);
  for(const [edition,mode,want] of [
    ['av','wrong-body','different-reviewed-revisions'],['av','wrong-title','different-reviewed-revisions'],
    ['av','wrong-revision','different-reviewed-revisions'],['av','no-stored-rows','missing-reviewed-xml-revisions'],
    ['rm','wrong-disposition','different-main-dispositions'],['ak','wrong-census','different-namespace-census'],
    ['ak','older','missing-archive-digest'],['ak','repacked','different-archive']]){
    const r=audit.editions.find(r=>r.edition===edition+'wiktionary'),s=await compare(path.join(root,r.edition),r,mode);
    assert.equal(s.datedEmptySource.comparison,want,mode);
    if(['wrong-body','wrong-title','wrong-revision','wrong-disposition','wrong-census'].includes(mode))assert.equal(s.readerReviewPending,true);
  }
  const r=audit.editions[0];await assert.rejects(compare(path.join(root,r.edition),r,'wrong-selection'),/archive differs from selected source/);
});
