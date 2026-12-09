import assert from 'node:assert/strict';
import {mkdir,mkdtemp,rm,writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import test from 'node:test';
import audit from '../../compiler/docs/empty-source-audit-2026-11-26.json' with {type:'json'};
import {compare,sha} from './empty-edition-test-fixture.mjs';
import {nativeScan} from './check-edition-publication.mjs';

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

test('source rejection receipts must name the selected XML and two genuinely different SHA-1 values',async t=>{
  const root=await mkdtemp(path.join(tmpdir(),'source-rejection-'));t.after(()=>rm(root,{recursive:true,force:true}));
  const manifest=sha('generation'),source=sha('inputs'),name='testwiktionary-20261001-pages-meta-current.xml.bz2',member='a'.repeat(40);
  const observed='ffff00112233445566778899aabbccddeeff0011',actual=BigInt('0x'+observed);
  const p={selected_manifest_sha256:manifest,selected_inventory_sha256:source,member:name,selected_member_sha1:member,
    page_id:17,revision_id:23,namespace:3,field:'slot_sha1',declared:(actual-1n).toString(36),observed};
  async function read(extra){
    const bytes=JSON.stringify({status:'error',scan_complete:false,attempted_xml_revision:{...p,...extra}});
    await writeFile(path.join(root,'failure.json'),bytes);
    const s=await nativeScan({sha:manifest,count:'-',summary:'failure.json',summarySha:sha(bytes)},manifest,root,source,
      undefined,{xmlMemberSha1:{[name]:member}});
    assert.equal(s.nativeComparison,'incomplete-native-scan');assert.equal(s.nativeDistinctDestinations,undefined);
    return s.attemptedXmlRevision;
  }
  assert.equal((await read({})).field,'slot_sha1');assert.equal((await read({field:'revision_sha1'})).observed,observed);
  const verified={slot:actual.toString(36),revision:actual.toString(36),observed};
  const size={field:'bytes',declared:'35',observed:36,matching_body_sha1:verified};
  assert.equal((await read(size)).matchingBodySha1,observed);
  for(const w of [null,{}, {...verified,slot:undefined}, {...verified,revision:'0'}, {...verified,observed:'1'.repeat(40)}]){
    assert.equal((await read({...size,matching_body_sha1:w})).matchingBodySha1,undefined);
  }
  assert.equal((await read({...size,declared:'18446744073709551616'})).matchingBodySha1,undefined);
  assert.equal((await read({matching_body_sha1:verified})).matchingBodySha1,undefined);
  const body='c221893fa52d1a6802c208f0ab220a0d02a45a83', shortened='2bf8cf8638e36b32f0729459bbf9219589917d35';
  const claim='54wsd0sb9zy3v8umrdocr0viysax7at';
  const alt={slot:claim,revision:claim,observed:shortened,declared_bytes:'43',delivered_bytes:43};
  const lf={field:'slot_sha1',declared:claim,observed:body,without_final_lf_sha1:alt};
  assert.deepEqual((await read(lf)).withoutFinalLf,{sha1:shortened,deliveredBytes:43});
  for(const invalid of [{...alt,slot:'0'}, {...alt,revision:'0'}, {...alt,observed:body}, {...alt,declared_bytes:'44'}]){
    assert.equal((await read({...lf,without_final_lf_sha1:invalid})).withoutFinalLf,undefined);
  }

  for(const invalid of [{declared:actual.toString(36)},{selected_inventory_sha256:sha('other')},{member:'other.xml.bz2'},
    {selected_member_sha1:'b'.repeat(40)},{revision_id:0},{declared:'garbled!'}]){
    assert.equal(await read(invalid),undefined);
  }
});
