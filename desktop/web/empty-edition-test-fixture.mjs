import {createHash} from 'node:crypto';
import {writeFile} from 'node:fs/promises';
import path from 'node:path';
import {verifyPublicationEvidence,nativeScan,editionCoverage} from './check-edition-publication.mjs';

export const sha=s=>createHash('sha256').update(s).digest('hex');
const date='20261001';
// The XML archive digests, counts, and historical revision tuples below come
// from the original independent audit. The manifest and native replies are
// constructed controls, never the historical generation or a fresh XML scan.
export async function compare(root,r,mode='matched',xmlSha1='a'.repeat(40)){
  const edition=r.edition,source=r.sources.find(s=>s.path.endsWith('xml.bz2')),name=path.basename(source.path);
  const [main,reviewed]=[r.matched_pages.filter(p=>p.namespace===0),r.matched_pages.filter(p=>p.retained_disposition==='reviewed_nonlexical')];
  const xml={name,bytes:source.bytes,sha1:xmlSha1,sha256:source.sha256};
  const inputs=[[edition,date,name,xml.bytes,xml.sha1]],sourceHash=sha(JSON.stringify(inputs));
  const census={...r.namespace_counts};
  if(mode==='wrong-census'){const other=Object.keys(census).filter(ns=>ns!=='0').sort((a,b)=>census[b]-census[a]);--census[other[0]];++census[other[1]];}
  let exclusions=reviewed.map(p=>({namespace:0,page_id:p.page_id,revision_id:p.revision_id,title:p.title,decoded_source_sha256:p.source_sha256}));
  if(mode==='wrong-body')exclusions[0]={...exclusions[0],decoded_source_sha256:sha('different reviewed body')};
  if(mode==='wrong-title')exclusions[0]={...exclusions[0],title:'Another entry'};
  if(mode==='wrong-revision')exclusions[0]={...exclusions[0],revision_id:exclusions[0].revision_id+1};
  const have=exclusions.length>0,pins={},registry=sha('namespace registry'),site=sha('site metadata'),index=sha('page index');
  async function store(file,value){
    const raw=JSON.stringify(value);pins[file]={sha256:sha(raw),size:Buffer.byteLength(raw)};await writeFile(path.join(root,file),raw);
    return pins[file].sha256;
  }
  const identity={files:inputs},nsReport={version:have?2:1,namespaces:[],registry_sha256:registry};
  if(have){
    identity.reviewed_nonlexical_source_review_sha256=sha('execution source review');
    identity.reviewed_nonlexical_sha256=await store('reviewed-nonlexical.json',{
      schema:'wikidict.reviewed-nonlexical.v1',wiki:edition,date,namespace_registry_sha256:registry,dump_sha256:sha('producer dump'),
      page_index_sha256:index,source_review_sha256:identity.reviewed_nonlexical_source_review_sha256,rows:exclusions});
    Object.assign(nsReport,{reviewed_nonlexical_sha256:identity.reviewed_nonlexical_sha256,
      reviewed_nonlexical_page_ids:exclusions.map(p=>p.page_id).sort((a,b)=>a-b)});
  }
  const totals={};
  for(const [ns,n] of Object.entries(census)){
    const primary=ns==='0',unavailable=primary && mode==='wrong-disposition'?1:0;
    const counters={input_rows:n,compile_only_rows:primary?0:n,source_unavailable_rows:unavailable,
      site_metadata_rows:primary?main.length-reviewed.length-unavailable:0,dispatched_rows:0,expanded_pages:0,fallback_pages:0,
      duplicate_rows:0,alias_pages:0,...(have && {reviewed_nonlexical_rows:primary?reviewed.length:0})};
    if(counters.site_metadata_rows>0)nsReport.site_info_sha256=site;
    nsReport.namespaces.push({id:+ns,name:primary?'':'Namespace '+ns,kind:primary?'language':null,...counters});
    for(const [key,v] of Object.entries(counters))totals[key]=(totals[key]??0)+v;
  }
  await store('namespace-coverage.json',nsReport);
  await store('page-coverage.json',{version:1,start_page:0,requested_limit:null,index_byte_offset:0,pages_seen:r.total_pages,
    expected_input_pages:r.total_pages,page_index_identity:{device_major:0,device_minor:1,inode:1,size:123,mtime_ns:1},page_index_sha256:index});
  const manifest={edition,date,status:'empty',blobs:0,publication_files:pins,build_inputs:identity,input_pages:r.total_pages,
    fallback_pages:0,namespace_coverage_report:'namespace-coverage.json',namespace_coverage_totals:totals};
  const raw=JSON.stringify(manifest),seal=sha(raw);await writeFile(path.join(root,'complete.json'),raw);
  const evidence=await verifyPublicationEvidence(root,edition,'empty',seal,sourceHash,{includePageCounts:true});
  const source_xml_page_coverage={input_pages:r.total_pages,namespaces_checked:true,namespace_rows:census};
  if(mode!=='older')source_xml_page_coverage.single_empty_xml={...xml,...(mode==='repacked'?{sha256:sha('different archive')}:
    mode==='wrong-selection'?{sha1:'f'.repeat(40)}:{})};
  const receipt=JSON.stringify({status:'passed',scan_complete:true,records:0,publication_manifest_sha256:seal,
    source_inventory_sha256:sourceHash,source_xml_page_coverage,...(have && mode!=='no-stored-rows' && {source_xml_reviewed_exclusions:{
      pages:reviewed.length,stored_main_source_pages:reviewed.length,review_sha256:identity.reviewed_nonlexical_sha256}})});
  await writeFile(path.join(root,'scan.json'),receipt);
  const scan=await nativeScan({sha:seal,count:'0',summary:'scan.json',summarySha:sha(receipt)},seal,root,sourceHash,
    evidence.namespaceCoverageTotals,evidence.pageCounts);
  return editionCoverage({selectedStatus:'empty',members:0,completedMembers:0,views:[0,0],indexFailures:0,
    indexed:0,decoded:0,byKind:{},decodedAliasSources:{},sourceInventorySha256:sourceHash,...evidence},scan,[]);
}
