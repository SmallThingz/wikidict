// This review identifies exact compressed XML bytes, not every future build
// of a wiki or even every archive bearing the same dump date. No SQL or
// rendered-body comparison is inferred from it.
import assert from 'node:assert/strict';
import audit from '../../compiler/docs/empty-source-audit-2026-11-26.json' with {type:'json'};

// This is a reviewed input, not a discovery list. Fail closed on a partial
// review; a matching archive name alone says nothing about lexical coverage.
assert.equal(audit.schema,'wikidict.dated-empty-source-audit.v1');
const byArchive=new Map();
for(const review of audit.editions){
  const {edition,matched_pages:pages,namespace_counts:counts}=review;
  assert.match(edition,/^[a-z0-9_-]+wiktionary$/);
  assert.ok(review.xml_eof===true && review.status==='EXACT_DATED_SOURCE_JOIN_PASS','Incomplete dated XML review');
  const name=edition+'-20261001-pages-meta-current.xml.bz2';
  const sources=review.sources.filter(s=>s.path==='data/inputs/dumps/'+edition+'/20261001/'+name);
  assert.ok(!byArchive.has(name) && sources.length===1,'Ambiguous dated XML source');
  const [source]=sources;
  assert.ok(Number.isSafeInteger(source.bytes) && source.bytes>0 && /^[0-9a-f]{64}$/.test(source.sha256));
  const main=pages.filter(p=>p.namespace===0);
  assert.ok(main.length===(counts['0']??0) && Object.values(counts).every(n=>Number.isSafeInteger(n) && n>=0) &&
    Object.values(counts).reduce((sum,n)=>sum+n,0)===review.total_pages,'Incomplete dated namespace census');
  assert.ok(pages.every(p=>p.all_declared_fields_match===true && typeof p.title==='string' && p.title.length &&
    Number.isSafeInteger(p.page_id) && p.page_id>0 && Number.isSafeInteger(p.revision_id) && p.revision_id>0 &&
    /^[0-9a-f]{64}$/.test(p.source_sha256)) && new Set(pages.map(p=>p.page_id)).size===pages.length &&
    new Set(pages.map(p=>p.revision_id)).size===pages.length,'Incomplete dated revision comparison');
  assert.ok(main.every(p=>['reviewed_nonlexical','site_metadata'].includes(p.retained_disposition)),
    'Unreviewed main-namespace exclusion');
  byArchive.set(name,{review,source});
}

export function datedEmptyArchive(selected){
  return selected && byArchive.get(selected.name);
}

// Published execution rows have already been validated for uniqueness and
// type. Include title and decoded body hash, not just counts or page IDs.
export function reviewedEmptyRevisions({review},actual){
  const expected=review.matched_pages.filter(p=>p.namespace===0 && p.retained_disposition==='reviewed_nonlexical');
  if(actual.length!==expected.length)return false;
  const pages=new Map(actual.map(p=>[p.page_id,p]));
  return expected.every(p=>{
    const row=pages.get(p.page_id);
    return row?.namespace===0 && row.title===p.title && row.revision_id===p.revision_id &&
      row.decoded_source_sha256===p.source_sha256;
  });
}

export function datedEmptyComparison(bound,selected,observed,census,dispositions,rowsMatch,stored){
  const {review,source}=bound;
  const result={expectedXmlSha256:source.sha256,mainPages:review.namespace_counts['0']??0,
    reviewedNonlexical:review.matched_pages.filter(p=>p.namespace===0 && p.retained_disposition==='reviewed_nonlexical').length};
  let comparison;
  if(!observed)comparison='missing-archive-digest';
  else if(selected.bytes!==source.bytes || observed.sha256!==source.sha256)comparison='different-archive';
  else if(!census || Object.keys(review.namespace_counts).some(ns=>census[ns]!==review.namespace_counts[ns]) ||
    Object.keys(census).some(ns=>census[ns] !== (review.namespace_counts[ns]??0)))comparison='different-namespace-census';
  else if(!dispositions)comparison='missing-namespace-dispositions';
  else{
    const main=dispositions.find(row=>row.id===0);
    // Non-main project redirect terminals in the archive are not lexical
    // sources. Never count them as separately excluded dictionary entries.
    if((main?.input_rows??0)!==result.mainPages ||
      (main?.site_metadata_rows??0)!==result.mainPages-result.reviewedNonlexical ||
      (main?.reviewed_nonlexical_rows??0)!==result.reviewedNonlexical)comparison='different-main-dispositions';
    else if(!(rowsMatch??(result.reviewedNonlexical===0)))comparison='different-reviewed-revisions';
    else if(result.reviewedNonlexical && stored!==result.reviewedNonlexical)comparison='missing-reviewed-xml-revisions';
    else comparison='matched';
  }
  return {...result,...(observed && {observedXmlSha256:observed.sha256}),comparison};
}
