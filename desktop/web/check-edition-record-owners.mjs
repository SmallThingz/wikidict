// Reviewed compiler cases are independent of the publication being inspected.
// A title in another heading or in the shared alias store cannot satisfy them.
import assert from 'node:assert/strict';
import {isDeepStrictEqual} from 'node:util';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {collections,findRecord,readingLink,readEntry} from './library.js';
import {isSourceSpecialPageTitle,linkTargetParts,readingLinkParts,validate} from './validate.js';
import {normalizeVisibleText} from './check-edition-text.js';
import {activateLink} from './check-edition-viewport.mjs';
import pageCounts from '../../compiler/tools/reviewed_source_page_counts.json' with {type:'json'};

const manxLexicalInventory = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
const review = pageCounts[manxLexicalInventory];
export const manxLexicalInputs=[review.page_index,review.direct_noun_lists.table,review.word_class_senses.table];

async function reviewedInput(name, sha256) {
  const url = new URL('../../compiler/tools/testdata/' + name, import.meta.url);
  const bytes = await readFile(url);
  assert.equal(createHash('sha256').update(bytes).digest('hex'), sha256, 'Changed language record review: ' + name);
  return bytes.toString('utf8');
}

// Only an ordinary decoded record in the declared language counts. A followed
// alias has a lookup key and destination but does not store that headword.
export async function datedDirectTitles(xmlCensus) {
  const spec=xmlCensus?.required_direct_titles;
  if (!spec) return null;
  const titles=(await reviewedInput(spec.file,spec.sha256)).replace(/\n$/,'').split('\n');
  const ordinals=new Map(titles.map((title,i)=>[title,i]));
  assert.ok(ordinals.size===titles.length && titles.length===spec.count && !ordinals.has(''),
    'Invalid dated direct-title roster');
  return {
    casesSha256:spec.sha256,
    start:()=>[],
    validate(state,decoded) {
      assert.ok(Array.isArray(state) && Number.isSafeInteger(decoded) && state.length<=decoded &&
        state.every(i=>Number.isSafeInteger(i) && i>=0 && i<titles.length),'Invalid direct-title checkpoint');
    },
    observe(state,entry) {
      if (entry.kind!=='language' || entry.language_code!==spec.code || entry.redirect || entry.alias) return;
      const i=ordinals.get(entry.title);
      if (i!==undefined) state.push(i);
    },
    finish(state,complete) {
      const counts=new Array(titles.length).fill(0), issues=[];
      for (const i of state) ++counts[i];
      for (const [i,count] of counts.entries())
        if (count!==1) issues.push({title:titles[i],observed:count});
      return {code:spec.code,expected:titles.length,matched:titles.length-issues.length,issues,
        status:!complete?'incomplete-scan':issues.length?'different':'matched'};
    }
  };
}

// Dated source-provider review, not a language classifier. These seven direct
// flag/category banners are independently preserved in lt-source-banner01
// and lt-owner148. Never infer an owner from the template name, translated
// heading alone, or a flag appearing elsewhere in the body.
const ltBanners=new Map([
  ['Anglų kalba',['en','Flag of the United Kingdom.svg']],
  ['Lietuvių kalba',['lt','Flag of Lithuania.svg']],
  ['Bosnių kalba',['bs','Flag of Bosnia and Herzegovina.svg']],
  ['Kroatų kalba',['hr','Flag of Croatia.svg']],
  ['Japonų kalba',['ja','Flag of Japan.svg']],
  ['Kantono kalba',['yue','Lang-zht.png']],
  ['Kinų mandarinų kalba',['cmn','Flag of Chinese language.png']]
]);

function lithuanianBanners(entry) {
  if (entry.kind!=='language') return null;
  let checked=0, conflicts=0;
  const examples=[];
  for (const [section,s] of entry.sections.entries()) {
    if (s.level!==2) continue;
    const expected=ltBanners.get(s.title), heading=s.blocks?.[0];
    if (!expected || heading?.kind!=='heading' || heading.level!==2 || heading.spans?.length!==3) continue;
    const [code,file]=expected, [flag,space,link]=heading.spans;
    if (flag.kind!=='link' || flag.image?.file!==file || flag.target!=='File:'+file ||
        flag.text || flag.trail || flag.target_fragment!=null || space.kind!=='text' ||
        space.text!=='\u00a0' || space.target || space.trail || space.image ||
        link.kind!=='link' || link.text!==s.title || link.target!=='Kategorija:'+s.title ||
        link.target_fragment!=null || link.trail || link.image) continue;
    ++checked;
    if (entry.language_code===code) continue;
    ++conflicts;
    if (examples.length<4) examples.push({section,label:s.title,expectedCode:code});
  }
  return checked ? {checked,conflicts,examples} : null;
}

export function reviewedBannerCheck(edition,date) {
  return edition==='ltwiktionary' && date==='20261001' ? lithuanianBanners : null;
}

// The Writer records (source namespace, literal page title) for fallbacks,
// including redirects. The incoming sets are no longer needed for counting.
export async function verifyFallbackSources(review, pending) {
  if (!review?.page_index || !pending.size) return;
  const index = await reviewedInput(review.page_index,review.page_index_sha256);
  for (const line of index.split('\n')) {
    if (!line) continue;
    const fields = line.split('\t');
    if (fields[10] === '1') pending.get(Number(fields[9]))?.delete(fields[2]);
  }
  for (const [ns,titles] of pending)
    if (titles.size) throw Error(`Fallback page absent from reviewed source index: ${ns}:${JSON.stringify(titles.values().next().value)}`);
}

// The verified discovery digest includes the edition and date in every row.
export async function reviewedLanguageRecords(edition, sourceHash, {includeSingleOwner=true,includeSourceCohort=false,mainSources,directNouns,wordParts,xmlCensus}={}) {
  if (edition!==review.edition) return null;
  const full=sourceHash===manxLexicalInventory;
  const xml=pageCounts.single_xml_members['gvwiktionary-20261001-pages-meta-current.xml.bz2'];
  const primary=xmlCensus?.lexical_review_inventory===manxLexicalInventory && xmlCensus.size===xml.size && xmlCensus.sha1===xml.sha1;
  if ((xmlCensus && !primary) || (!full && !(primary && /^[0-9a-f]{64}$/.test(sourceHash??'') && (directNouns || wordParts)))) return null;
  const groups = [review];
  if (includeSingleOwner && review.single_owner_cases) groups.push(review.single_owner_cases);
  const index = await reviewedInput(review.page_index, review.page_index_sha256);
  const pages = new Map(), fragments=review.main_redirect_fragments?.by_page_id, matchedIds=new Set();
  for (const line of index.trimEnd().split('\n')) {
    const row = line.split('\t');
    if (row[9] !== '0' || row[10] !== '1') continue;
    if (full && mainSources) {
      assert.ok(!mainSources.has(row[2]), 'Ambiguous reviewed main source: ' + row[2]);
      const source={ordinal:mainSources.size, xmlTarget:row[3]};
      if (fragments && row[3]) {
        const id=row[4];
        assert.ok(!matchedIds.has(id) && Object.hasOwn(fragments,id) && typeof fragments[id]==='string',
          'Dated main redirect differs from reviewed SQL page IDs');
        source.sqlFragment=fragments[id];
        source.sqlPageId=Number(id);
        matchedIds.add(id);
      }
      mainSources.set(row[2],source);
    }
    if (!row[3]) pages.set(row[2], row);
  }
  if (full && mainSources && fragments)
    assert.equal(matchedIds.size,Object.keys(fragments).length,'Reviewed SQL redirect absent from dated main pages');
  if (directNouns && review.direct_noun_lists) {
    const scope = review.direct_noun_lists;
    const headings = pageCounts.single_xml_members['gvwiktionary-20261001-pages-meta-current.xml.bz2'].direct_noun_headings;
    const byId = new Map([...pages.values()].map(row=>[row[4],row]));
    const raw = await reviewedInput(scope.table,scope.table_sha256);
    let definitions = 0;
    for (const line of raw.trimEnd().split('\n')) {
      const [id,code,count,sha,headSha,...extra] = line.split('\t');
      const row = byId.get(id);
      assert.ok(!extra.length && row && !directNouns.has(row[2]) && /^[a-z]+$/.test(code) &&
        /^[1-9][0-9]*$/.test(count) && Number.isSafeInteger(+count) && /^[0-9a-f]{64}$/.test(sha) && /^[0-9a-f]{64}$/.test(headSha),
        'Invalid reviewed direct noun list');
      assert.ok(Object.hasOwn(headings,code) && headings[code], 'No reviewed noun parent for '+code);
      directNouns.set(row[2], {page:+id,revision:+row[5],code,heading:headings[code],count:+count,sha,headSha});
      definitions += +count;
    }
    assert.equal(directNouns.size,scope.pages);
    assert.equal(definitions,scope.definitions);
  }
  if (wordParts && review.word_class_senses) {
    const scope=review.word_class_senses;
    const table=await reviewedInput(scope.table,scope.table_sha256);
    let definitions=0;
    for (const line of table.trimEnd().split('\n')) {
      const [page,revision,title,code,kind,senses]=JSON.parse(line), row=pages.get(title);
      assert.ok(row && page===+row[4] && revision===+row[5] && !wordParts.has(title) &&
        Object.hasOwn(manxLanguages,code) && Object.hasOwn(manxParts,kind) && senses.length,
        'Invalid source word class witness: '+title);
      wordParts.set(title,{page,revision,code,kind,senses});
      definitions+=senses.length;
    }
    assert.equal(wordParts.size,scope.pages);assert.equal(definitions,scope.definitions);
  }
  // Do not carry over SQL fragments, fallback or inventory-specific receipts.
  if (!full) return null;
  const records = [];
  const seen = new Set();
  for (const group of groups) {
    const cases = JSON.parse(await reviewedInput(group.language_cases, group.language_cases_sha256));
    for (const {title, raw, records: owners} of cases) {
      const page = pages.get(title);
      assert.ok(page && Number(page[13]) === Buffer.byteLength(raw), 'Source page differs: ' + title);
      const lines = new Set(raw.split('\n'));
      for (const {key: heading, code} of group === review ? owners : [{key:group.heading, code:group.code}]) {
        // No source language assertion is available for the unclassified record.
        if (!code) continue;
        assert.ok(lines.has('{{=' + code + '=}}'), 'Missing reviewed source heading: ' + title);
        const key = JSON.stringify([heading,title]);
        assert.ok(!seen.has(key), 'Duplicate reviewed record: ' + key);
        seen.add(key);
        records.push({title, heading, code, pageId:Number(page[4]), revisionId:Number(page[5]), ...(group !== review && {soleOwner:true})});
      }
    }
  }
  if (includeSourceCohort && review.source_marker_cohort) {
    const {page_ids:ids,heading,code}=review.source_marker_cohort;
    assert.ok(ids.length && ids.every((id,i)=>Number.isSafeInteger(id) && id>0 && (!i || id>ids[i-1])), 'Invalid source marker cohort IDs');
    const pending=new Set(ids), known=new Map(records.filter(r=>r.heading===heading).map(r=>[r.title,r]));
    for (const [title,row] of pages) {
      const pageId=Number(row[4]);
      if (!pending.delete(pageId)) continue;
      const revisionId=Number(row[5]), old=known.get(title);
      if (old) assert.ok(old.code===code && old.pageId===pageId && old.revisionId===revisionId, 'Contradictory source marker cohort');
      else records.push({title,heading,code,pageId,revisionId});
    }
    assert.equal(pending.size,0,'Missing main source marker cohort page');
  }
  return records;
}

// One bit per source title in the independently pinned index, shared across
// language members. Never count the same spelling twice just because two
// headings contain it. Credit the mask only after the whole index is checked.
function sourceMask(main, saved) {
  const bytes = Math.ceil(main.size / 8);
  if (saved === undefined) return Buffer.alloc(bytes);
  const mask = Buffer.from(saved,'base64');
  const remainder = main.size % 8;
  assert.ok(mask.length === bytes && mask.toString('base64') === saved &&
    (!remainder || mask[bytes-1] < (1 << remainder)), 'Invalid main source checkpoint');
  return mask;
}

export function creditMainSources(main, index, saved) {
  const kind = index.metadata.kind;
  if (kind !== 'language' && kind !== 'alias') return saved;
  const mask = sourceMask(main,saved);
  for (const row of index.rows) {
    if (kind === 'alias' && row.source_kind !== 'language') continue;
    const title = kind === 'alias' ? row.source_title : row.title;
    const source = main.get(title);
    if (!source) throw Error('Reviewed main source absent from dated page index: ' + JSON.stringify(title));
    if (Boolean(source.xmlTarget) !== (kind === 'alias'))
      throw Error('Reviewed main source role differs from dated page index: ' + JSON.stringify(title));
    mask[source.ordinal >>> 3] |= 1 << (source.ordinal & 7);
  }
  return mask.toString('base64');
}

// Compare the emitted role and both DAL1 destinations even when there is no
// separately retained producer index. Absence from a partial scan is not loss.
export function checkReviewedMainEdge(targets, kind, title, alias) {
  if (!targets || (alias?.source_kind ?? kind) !== 'language') return;
  const key=alias ? alias.source_title : title;
  if (Object.hasOwn(targets,key)!==Boolean(alias))
    throw Error('Reader main redirect role differs from reviewed XML: '+JSON.stringify(key));
  if (alias && (alias.xml_target!==targets[key] || alias.target_title!==targets[key]))
    throw Error('Reader main redirect destination differs from reviewed XML: '+JSON.stringify(key));
}

export function checkMainRedirect(main, alias) {
  if (alias.source_kind !== 'language') return;
  const source = main.get(alias.source_title), target = source?.xmlTarget;
  if (!target || target !== alias.xml_target)
    throw Error('Reviewed XML redirect target differs: ' + JSON.stringify(alias.source_title));
  if (target !== alias.target_title)
    throw Error('Reviewed redirect destination differs: ' + JSON.stringify(alias.source_title));
  if (Object.hasOwn(source,'sqlFragment') && alias.fragment !== source.sqlFragment)
    throw Error('Reviewed SQL redirect fragment differs: ' + JSON.stringify(alias.source_title));
  return source.sqlPageId;
}

export function mainSourceCoverage(main, saved, stat, enumerated = stat.enumerated) {
  const mask = sourceMask(main,saved);
  let indexed = 0;
  for (let byte of mask) while (byte) { byte &= byte - 1; ++indexed; }
  const evidence = {pageIndexSha256:review.page_index_sha256, available:main.size, indexed};
  if (Array.isArray(stat.sqlMainRedirectIds) && enumerated && Number.isSafeInteger(stat.indexed) && stat.decoded===stat.indexed) {
    const compared=stat.sqlMainRedirectIds.toSorted((a,b)=>a-b);
    const indexedIds=[];
    for (const s of main.values()) if (Object.hasOwn(s,'sqlPageId') && (mask[s.ordinal>>>3] & (1<<(s.ordinal&7))))
      indexedIds.push(s.sqlPageId);
    if (compared.length===(stat.decodedAliasSources?.['0/language']??0) &&
        JSON.stringify(compared)===JSON.stringify(indexedIds.sort((a,b)=>a-b))) evidence.sqlMainRedirectIds=compared;
  }
  if (stat.expectedNamespaceRecords)
    evidence.expectedCompleted = (stat.expectedNamespaceRecords.language ?? 0) + (stat.expectedAliasSources['0/language'] ?? 0);
  else if (stat.legacyNamespacePages) evidence.expectedCompleted = stat.legacyNamespacePages['0/language'] ?? 0;
  evidence.status = !enumerated ? 'incomplete-index' : evidence.expectedCompleted === undefined ? 'source-membership-only'
    : indexed !== evidence.expectedCompleted ? 'count-mismatch' : 'count-matched';
  return evidence;
}

// Check only the small reviewed title set. Retain enough evidence to tell a
// missing heading from a missing headword or a wrong compiled language code.
export function reviewedMember(records, index) {
  const {kind, language, language_code} = index.metadata;
  if (kind !== 'language') return null;
  let expected = false;
  const present = [];
  // A corrected member may coexist with stale direct keys under another
  // heading. Only whole-page, single-owner witnesses authorize this negative.
  for (const record of records) {
    if (record.heading === language) expected = true;
    else if (!record.soleOwner) continue;
    if (findRecord(index.rows,record.title)) present.push(record.title);
  }
  if (!expected && !present.length) return null;
  return {heading:language, code:language_code, present};
}

export function reviewedRecordCoverage(records, members, enumerated) {
  const headings = new Map();
  for (const {heading, code, present} of members) {
    assert.ok(!headings.has(heading), 'Duplicate reviewed language member: ' + heading);
    headings.set(heading, {code, titles:new Set(present)});
  }
  const missing = [];
  for (const record of records) {
    const member = headings.get(record.heading);
    if (!member) missing.push({...record, reason:'missing-heading'});
    else if (!member.titles.has(record.title)) missing.push({...record, reason:'missing-title'});
    else if (member.code !== record.code) missing.push({...record, reason:'language-code', observedCode:member.code});
  }
  const result = {casesSha256:review.language_cases_sha256, pageIndexSha256:review.page_index_sha256, expected:records.length, matched:records.length - missing.length};
  if (review.single_owner_cases) result.singleOwnerCases = review.single_owner_cases;
  let unexpectedOwnerCount = 0;
  const unexpectedOwnerExamples = [];
  const exclusive = new Map(records.filter(r=>r.soleOwner).map(r=>[r.title,r.heading]));
  if (exclusive.size) {
    for (const [observedHeading,{code,titles}] of headings) for (const title of titles) {
      const expectedHeading = exclusive.get(title);
      if (!expectedHeading || observedHeading === expectedHeading) continue;
      unexpectedOwnerCount++;
      if (unexpectedOwnerExamples.length < 16) unexpectedOwnerExamples.push({title,expectedHeading,observedHeading,observedCode:code});
    }
    Object.assign(result,{unexpectedOwnerCount,unexpectedOwnerExamples});
  }
  if (!enumerated) return {...result, status:'incomplete-index'};
  return {...result, status:missing.length ? 'missing' : unexpectedOwnerCount ? 'wrong-owner' : 'matched', missing};
}

// Keep Web enumeration independent of older native scans. Missing evidence is
// actionable, not proof the old scan found a wrong owner.
export function nativeOwnerReviewIssue(records, native) {
  if (!records) return null;
  const shortfall = records.length - (native?.expected ?? 0);
  const unchecked = records.some(record=>record.soleOwner) && native?.unexpectedOwnerCount === undefined;
  if (!shortfall && !unchecked && native?.matched === native?.expected && !native?.unexpectedOwnerCount) return null;
  return {nativeReviewedLanguageRecords:native ?? null, ...(shortfall > 0 && {additionalRecordsNotReviewed:shortfall}),
    ...(unchecked && {singleOwnersNotChecked:true})};
}

function flatSourceRuns(spans, linkParts=false, literalGrid=false) {
  let text='', at=0;
  const links=[], styles=[];
  for (const span of spans) {
    let kind=span.kind;
    if (literalGrid) {
      if (kind==='line_break' && span.text==='\n') kind='text';
      else if (span.text.includes('\n')) return null;
      if ((kind==='text' && span.target) || (kind==='link' && span.language) || span.audio_control || span.inline_style) return null;
    }
    if (!['text','link'].includes(kind) || span.image || span.ruby || span.inline_action_group ||
        span.inline_box_group || span.inline_padding_group || span.clipped_absolute || (!linkParts && span.target_fragment != null) ||
        span.trail || span.font_scale === 0) return null;
    const run=span.text, end=at+[...run].length;
    if (span.kind==='link') {
      if (linkParts) {
        const {title,fragment}=linkTargetParts(span.target,span.target_fragment);
        links.push([at,end,title,fragment??null]);
      } else links.push([at,end,span.target]);
    }
    if (end!==at && (span.bold || span.italic)) {
      const style=span.bold ? span.italic ? 'bold-italic' : 'bold' : 'italic';
      const last=styles.at(-1);
      if (last && last[1]===at && last[2]===style) last[1]=end;
      else styles.push([at,end,style]);
    }
    text+=run; at=end;
  }
  return [text,links,literalGrid ? styles.map(([a,b,s])=>[a,b,s.includes('bold'),s.includes('italic')]) : styles];
}

// Dated source markers and their expanded labels. Only these independently
// reviewed sections are compared. In particular, numbered synonyms below a
// different heading are not numbered senses of the preceding adjective.
const manxLanguages={cy:['Welsh','Bretnish'],vi:['Vietnamese','Vietnamish']};
const manxParts={Noun:'Ennymockle',Verb:'Breear','Proper noun':'Ennym Cair',Adjective:'Marennym'};

export function observeWordPart(required,seen,e) {
  const w=required.get(e.title);
  if (!w || e.kind!=='language' || e.alias!=null || e.redirect!=null) return;
  const [language,heading]=manxLanguages[w.code];
  const roots=e.sections.filter(s=>s.level===2 && s.title===heading);
  // A title may legitimately occur in another language collection.
  if (e.language_code!==w.code && e.language!==language && !roots.length) return;
  const record=reason=>{seen[w.page]=reason;};
  if (Object.hasOwn(seen,w.page)) return record('duplicate-record');
  if (e.language!==language || e.language_code!==w.code) return record('language-member');
  if (roots.length!==1) return record('language-section');
  const lex=e.organization?.lexemes;
  if (lex?.length!==1 || lex[0].language!==language || lex[0].kind!==w.kind) return record('lexical-owner');
  const owner=lex[0], section=e.sections[owner.section];
  if (section?.level!==3 || section.title!==manxParts[w.kind] || e.organization.other_sections.includes(owner.section))
    return record('part-of-speech-section');
  let root=owner.section-1;
  while(root>=0 && e.sections[root].level>2) --root;
  if(e.sections[root]!==roots[0]) return record('language-section');
  const refs=owner.definitions;
  const blocks=section.blocks.flatMap((b,i)=>b.kind==='definition'?[i]:[]);
  if (refs.length!==w.senses.length || refs.length!==blocks.length) return record('sense-count');
  for (const [i,ref] of refs.entries()) {
    if (ref.block!==blocks[i] || ref.block_path?.length || ref.parent!=null || ref.examples.length ||
        ref.notes.length || ref.quotations.length || owner.other_blocks.includes(ref.block) || owner.introduction.includes(ref.block))
      return record('sense-owner');
    const block=section.blocks[ref.block];
    if (block.path!=='#' || JSON.stringify(flatSourceRuns(block.spans))!==JSON.stringify(w.senses[i]))
      return record('sense-content');
  }
  record('matched');
}

export function wordPartCoverage(required,seen) {
  let definitions=0, matchedDefinitions=0;
  const missing=[];
  for (const [title,{page,revision,code,kind,senses}] of required) {
    definitions+=senses.length;
    if (seen[page]==='matched') matchedDefinitions+=senses.length;
    else missing.push({title,page,revision,code,kind,reason:seen[page]??'no-language-record'});
  }
  return {expected:required.size, matched:required.size-missing.length,definitions,matchedDefinitions,missing};
}

// Compare meaning from the Web decoder, not copied native JSON or rendered labels.
// The reviewed list hashes bind page, revision, title, code, ordered list paths,
// literal text, link targets/ranges and contiguous emphasis in Unicode code points.
export function observeDirectNoun(required, seen, entry) {
  if (entry.kind !== 'language' || entry.alias!=null || entry.redirect!=null) return;
  const want = required.get(entry.title);
  if (!want) return;
  const {page,revision,code,count,sha,headSha} = want;
  if (Object.hasOwn(seen,page)) { seen[page]='multiple-language-records'; return; }
  if (entry.language_code !== code) { seen[page]='language-code'; return; }
  const senses=[];
  for (const section of entry.sections) for (const block of section.blocks) {
    if (block.kind !== 'definition') continue;
    if (senses.length >= count) { seen[page]='definition-count'; return; }
    const runs=flatSourceRuns(block.spans);
    if (!runs) { seen[page]='definition-run'; return; }
    senses.push([block.path,...runs]);
  }
  const body=JSON.stringify([page,revision,entry.title,code,senses]);
  if (senses.length!==count) { seen[page]='definition-count'; return; }
  if (createHash('sha256').update(body).digest('hex')!==sha) { seen[page]='definition-content'; return; }
  // Good glosses can still be parked in other_sections with no noun at all.
  // Require each compiled sense to point back to the actual flat noun block.
  const org=entry.organization, lex=org?.lexemes?.length===1 ? org.lexemes[0] : null;
  const section=lex && entry.sections[lex.section];
  const refs=lex?.definitions;
  const blocks=section?.blocks.flatMap((b,i)=>b.kind==='definition' ? [i] : []);
  const owned=lex?.kind==='Noun' && !!entry.language && lex.language===entry.language &&
    section?.level===3 && section.title==='Ennymockle' && !org.other_sections.includes(lex.section) &&
    blocks.length===count && refs?.length===count && refs.every((r,i)=>r.block===blocks[i] &&
      !lex.other_blocks.includes(r.block) && r.parent==null && !r.block_path?.length &&
      !r.examples.length && !r.quotations.length && !r.notes.length);
  if (!owned) { seen[page]='noun-organization'; return; }
  const roots=entry.sections.filter(s=>s.level===2);
  let parent=lex.section-1;
  while(parent>=0 && entry.sections[parent].level>2) --parent;
  if (roots.length!==1 || roots[0].title!==want.heading || roots[0]!==entry.sections[parent]) {
    seen[page]='noun-language-section';return;
  }
  const head=section.blocks[0], paths=lex.introduction_paths ?? [];
  const ownsHead=lex.introduction?.length===1 && lex.introduction[0]===0 && blocks[0]>0 &&
    Array.isArray(paths) && (paths.length===0 || (paths.length===1 && Array.isArray(paths[0]) && !paths[0].length)) &&
    !lex.other_blocks.includes(0) && head.kind==='paragraph';
  const runs=ownsHead && flatSourceRuns(head.spans);
  seen[page]=runs && createHash('sha256').update(JSON.stringify(runs)).digest('hex')===headSha ? 'matched' : 'noun-headword';
}

export function directNounCoverage(required, seen) {
  const missing=[];
  let matchedDefinitions=0, expectedDefinitions=0;
  for (const [title,{page,revision,code,count}] of required) {
    expectedDefinitions+=count;
    const status=seen[page] ?? 'no-language-record';
    if (status==='matched' || status==='noun-organization' || status==='noun-headword' || status==='noun-language-section') matchedDefinitions+=count;
    if (status!=='matched') missing.push({title,page,revision,code,reason:status});
  }
  return {expectedTitles:required.size,matchedTitles:required.size-missing.length,
    expectedDefinitions,matchedDefinitions,missing};
}

// The caller has already authenticated the generation, member, title and
// ordinal. Never combine an entry's language label with another entry's body.
export async function verifySourceSense(page, entry, witness) {
  for(const field of ['heading','section','text'])
    assert.ok(typeof witness?.[field]==='string' && witness[field].trim(), 'Invalid source sense '+field);
  assert.ok(typeof witness.code==='string','Invalid source sense code');
  assert.ok(entry.kind==='language' && entry.language===witness.heading && entry.language_code===witness.code,
    'Source sense belongs to a different language member');
  const locate=Object.hasOwn(witness,'etymology');
  const {hasTitle,seen}=await page.evaluate(({title,display_title,section,text,locate})=>{
    const main=document.querySelector('main');
    return {hasTitle:Product.hasRenderedHeading(main,{title,display_title},true),seen:Product.observeSourceSense(main,section,text,locate)};
  },{title:entry.title,display_title:entry.display_title,section:witness.section,text:witness.text,locate});
  assert.ok(hasTitle,'Rendered source sense title differs or cannot be verified');
  assert.equal(seen.owner,witness.heading,'Rendered source sense language differs');
  assert.ok(seen.sectionFound && seen.matches===1,'Expected one visible source definition in '+witness.section);
  if (locate) {
    const origin=witness.etymology;
    assert.ok(origin===null || (typeof origin==='string' && origin.trim()),'Invalid source sense etymology');
    const sections=entry.sections;
    const indexOfAnchor=anchor=>{
      const i=sections.findIndex(s=>s.anchor===anchor);
      assert.ok(i!==-1 && sections.findLastIndex(s=>s.anchor===anchor)===i,'Missing or ambiguous source section: '+anchor);
      return i;
    };
    const section=indexOfAnchor(witness.section), blocks=sections[section].blocks;
    // A section title or a spelling in a sibling lexeme is not an owner.
    // Tie the actually painted body to the corresponding direct block and its unique lexical reference.
    const roots=blocks.flatMap((b,i)=>b.kind==='definition' && (b.list_path ?? b.path)==='#' ? [i] : []);
    assert.equal(seen.total,roots.length,'Cannot bind visible source definitions to direct compiled blocks');
    const block=roots[seen.ordinal], runs=blocks[block]?.spans;
    assert.ok(runs?.length && runs.every(s=>['text','link','external_link'].includes(s.kind) && typeof s.text==='string') &&
      normalizeVisibleText(runs.map(s=>s.text+(s.trail || '')).join(''))===normalizeVisibleText(witness.text),
      'Compiled source sense spelling differs or cannot be verified');
    const owners=[];
    for (const lex of entry.organization?.lexemes ?? []) if (lex.section===section)
      for (const def of lex.definitions) if (def.block===block && !def.block_path?.length) {
        assert.equal(def.parent,null,'Expected a direct source sense owner');
        owners.push(lex);
      }
    assert.ok(owners.length===1 && owners[0].language===witness.heading,'Missing or ambiguous source sense owner');
    const recorded=owners[0].etymology;
    assert.equal(recorded,origin===null ? null : indexOfAnchor(origin),'Recorded source sense etymology differs');
    return {...seen,block,etymology:recorded===null ? null : sections[recorded].anchor};
  }
  return seen;
}

function physicalCellAddress(value) {
  return Array.isArray(value) && value.length===3 && Array.from(value).every(n=>Number.isSafeInteger(n) && n>0);
}

export async function verifySourceTableCell(page,entry,witness) {
  const {heading,code,section,tableCell,text,header,rowspan,colspan}=witness ?? {};
  assert.ok([heading,section,text].every(s=>typeof s==='string' && s.trim()) && typeof code==='string' &&
    physicalCellAddress(tableCell) && typeof header==='boolean' &&
    [rowspan,colspan].every(n=>Number.isSafeInteger(n) && n>0),'Invalid source table cell witness');
  assert.ok(entry.kind==='language' && entry.language===heading && entry.language_code===code,
    'Source table cell belongs to a different language member');
  const seen=await page.evaluate(({title,display_title,section,tableCell})=>{
    const main=document.querySelector('main');
    return {...Product.observeSourceTableCell(main,section,tableCell),hasTitle:Product.hasRenderedHeading(main,{title,display_title},true)};
  },{title:entry.title,display_title:entry.display_title,section,tableCell});
  assert.ok(seen.hasTitle && seen.owner===heading,'Rendered source table cell title or language differs');
  const where=entry.title+' / '+section+' ['+tableCell.join(',')+']';
  assert.ok(seen.cell,'Missing drawn source table cell: '+where);
  for(const [field,value] of Object.entries({text:normalizeVisibleText(text),header,rowspan,colspan}))
    assert.equal(seen.cell[field],value,'Source table cell '+field+' differs: '+where);
  return {owner:seen.owner,...seen.cell};
}

// Match exactly one dictionary lookup in the named source section. The action
// proves dispatch, not that the target edition has the requested destination.
export async function verifySourceLookup(page,entry,witness) {
  return (await activateSourceLookup(page,entry,witness)).lookup;
}

async function activateSourceLookup(page,entry,witness) {
  const {heading,code,section,target,name,tableCell,fragment}=witness ?? {};
  assert.ok([heading,section,target,name].every(s=>typeof s==='string' && s.trim()) &&
    typeof code==='string' && (!target.includes('#') || fragment!==undefined) &&
    (fragment===undefined || (typeof fragment==='string' && fragment.trim())), 'Invalid source lookup witness');
  assert.ok(tableCell===undefined || physicalCellAddress(tableCell),'Invalid source lookup table cell');
  assert.ok(entry.kind==='language' && entry.language===heading && entry.language_code===code,
    'Source lookup belongs to a different language member');
  const seen=await page.evaluate(({section,target,name,tableCell,fragment,title,display_title})=>{
    const main=document.querySelector('main'),observed=Product.observeSourceLookup(main,section,target,tableCell,fragment);
    return {...observed,hasTitle:Product.hasRenderedHeading(main,{title,display_title},true),
      nameMatches:observed.name!==null && Product.normalizeVisibleText(observed.name)===Product.normalizeVisibleText(name)};
  },{section,target,name,tableCell,fragment,title:entry.title,display_title:entry.display_title});
  assert.ok(seen.hasTitle && seen.owner===heading,'Rendered source lookup title or language differs');
  assert.equal(seen.targets,1,'Expected one lookup target in '+section+'; observed '+seen.targets);
  assert.ok(seen.nameMatches,'Visible source lookup name differs');
  const link=page.locator('main a').nth(seen.index).and(page.getByRole('link',{name,exact:true}));
  assert.equal(await link.count(),1,'Source lookup accessible name differs');
  assert.ok(await link.evaluate(a=>a.tabIndex>=0 && !a.closest('[inert]')),'Source lookup is not keyboard reachable');
  const before=await page.evaluate(()=>window.auditActions.length);
  await link.focus();
  assert.ok(await link.evaluate(a=>a===document.activeElement),'Source lookup did not receive focus');
  assert.equal(await page.evaluate(()=>window.auditActions.length),before,'Source lookup activated on focus');
  await page.keyboard.press('Enter');
  const actions=await page.evaluate(n=>window.auditActions.slice(n),before);
  const expected=fragment===undefined ? [target] : seen.componentized ? [target,fragment] : [target+'#'+fragment];
  assert.deepEqual(actions,[expected],'Source lookup keyboard destination differs');
  const parsed=readingLinkParts(...actions[0]);
  assert.ok(parsed.title===target && parsed.fragment===fragment,'Source lookup keyboard address differs');
  return {lookup:{owner:seen.owner,name:seen.name,target,...(fragment===undefined?{}:{fragment})},address:parsed};
}

// Runs in the browser. Each address starts from the actual Reader's initial
// disclosure state, not the state left open by a preceding successful lookup.
function observeMemberArrivals({value,fragments}) {
  const main=document.querySelector('main');
  return fragments.map(fragment=>{
    Product.mountAuditEntry(main,value,value.source_edition);
    if (!Product.hasRenderedHeading(main,value,true)) throw Error('Member lookup destination heading differs');
    const reached=Product.revealFragment(main,fragment), focus=document.activeElement;
    const lead=focus?.matches('details') ? focus.querySelector(':scope > summary') :
      focus?.matches('li') ? focus.querySelector(':scope > .definition') ?? focus : focus;
    const box=lead?.getBoundingClientRect();
    const reason=reached ? null : Product.unresolvedLocalFragments(main,[fragment]).examples[0]?.reason ?? 'not-resolved';
    return {reached,reason,focusedId:main.contains(focus)?focus.id:null,visible:!!(main.contains(focus) && main!==focus && box && box.width && box.height &&
      box.bottom>0 && box.top<innerHeight && box.right>0 && box.left<innerWidth &&
      !lead.closest('[inert],[aria-hidden="true" i]') && lead.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}))};
  });
}

// Review a source record without a hand-picked list of its known-good links.
// Only direct titles in this member are in scope; an absent title is not an error.
export async function verifyMemberFragments(page,entry,member) {
  const urls=await page.locator('main a').evaluateAll(links=>{
    const unique=new Map();
    for (const [index,a] of links.entries()) {
      const href=a.getAttribute('href');
      if (!href?.startsWith('#') || (href.indexOf('#',1)<0 && !/%23/i.test(href)) ||
          a.dataset.localFragment!==undefined || unique.has(href) ||
          !a.getClientRects().length || !a.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) continue;
      unique.set(href,index);
    }
    return [...unique];
  });
  const targets=new Map(), seen={outsideMember:0,activated:0,destinations:0,reached:0,unreached:0,examples:[]};
  for (const [href,index] of urls) {
    const parts=href.slice(1).split('#').map(decodeURIComponent);
    if (parts.length>2) throw Error('Invalid Reader lookup href');
    const {lookupTitle,fragment}=readingLinkParts(...parts);
    if (!fragment || !lookupTitle || lookupTitle===entry.title || isSourceSpecialPageTitle(lookupTitle)) continue;
    const row=findRecord(member.rows,lookupTitle);
    if (!row) {++seen.outsideMember;continue;}
    const link=page.locator('main a').nth(index);
    assert.ok(await link.evaluate(a=>a.tabIndex>=0 && !a.closest('[inert],[aria-hidden="true" i]')),
      'Member fragment link is not keyboard reachable');
    const action=await activateLink(page,link);
    assert.equal(action.href,href,'Source link changed during review');
    assert.equal(action.confirmedBy,'matching dispatch','Member fragment keyboard dispatch differs');
    assert.deepEqual(action.after.actions.at(-1),parts);
    await page.evaluate(()=>{window.auditActions.length=0;});
    ++seen.activated;
    if (!targets.has(row)) targets.set(row,new Set());
    targets.get(row).add(fragment);
  }
  for (const [row,fragments] of targets) {
    const hit={dictionary:member.id,context:member.id,raw_key:row.raw_key??row.title,title:row.title,kind:'language',language:entry.language};
    const value=await readEntry([member],hit,(m,r)=>m.source.read(r.offset,r.length));
    assert.ok(value.title===row.title && value.language===entry.language && value.language_code===entry.language_code,
      'Member fragment destination identity differs');
    value.source_edition=entry.source_edition;
    const addresses=[...fragments], results=await page.evaluate(observeMemberArrivals,{value,fragments:addresses});
    for(const [i,result] of results.entries()){
      ++seen.destinations;
      if (result.reached && result.visible) {++seen.reached;continue;}
      ++seen.unreached;
      if (seen.examples.length<8) seen.examples.push({title:row.title,fragment:addresses[i],reason:result.reason ?? 'focus-not-visible'});
    }
  }
  return seen;
}

// A compiled route witness does not certify a source generation or a lookup in
// another member. Never substitute a sibling, alias, or a plain headword for
// the reviewed target. readEntry consumes the same sealed index and byte source.
export async function verifyMemberLookup(page,entry,member,witness) {
  const dest=witness?.destination;
  assert.ok(typeof witness?.fragment==='string' && witness.fragment.trim() && witness.target!==entry.title &&
    typeof dest?.focusedId==='string' && dest.focusedId.length>0 &&
    [dest.ordinal,dest.offset,dest.length].every(n=>Number.isSafeInteger(n) && n>=0) && dest.length>0,
    'Invalid member lookup destination');
  const {lookup,address:{title,fragment,lookupTitle}}=await activateSourceLookup(page,entry,witness);
  assert.ok(!isSourceSpecialPageTitle(title) && lookupTitle!==entry.title && fragment===witness.fragment,
    'Expected a dictionary lookup to a different entry');
  const row=findRecord(member.rows,lookupTitle);
  assert.ok(row && row===member.rows[dest.ordinal] && row.offset===dest.offset && row.length===dest.length &&
    member.metadata.kind==='language','Member lookup destination row differs: '+lookup.target);
  const hit={dictionary:member.id,context:member.id,raw_key:row.title,title:lookupTitle,kind:'language',language:entry.language};
  const value=await readEntry([member],hit,(m,r)=>m.source.read(r.offset,r.length));
  assert.ok(value.title===lookupTitle && value.language_code===entry.language_code && value.language===entry.language,
    'Member lookup destination identity differs');
  value.source_edition=entry.source_edition;
  return {lookup,destination:await reviewedArrival(page,value,fragment,dest,row)};
}

async function reviewedArrival(page,value,fragment,dest,row) {
  const [seen]=await page.evaluate(observeMemberArrivals,{value,fragments:[fragment]});
  const address=value.title+'#'+fragment;
  assert.ok(seen.reached,'Member lookup did not reach '+address);
  assert.equal(seen.focusedId,dest.focusedId,'Member lookup focused owner differs: '+address);
  assert.ok(seen.visible,'Member lookup focus not visible: '+address);
  return {title:value.title,ordinal:dest.ordinal,offset:row.offset,length:row.length,
    focusedId:seen.focusedId,visible:seen.visible};
}

// Scan each sealed index once per reviewed address. Keep just the matching row
// and its payload, never every index or the expanded members in a second catalog.
// A DAL1 match needs a different (alias/redirect) witness; do not hide it by
// inspecting only the two language members named in the review.
export function siblingCatalogFor(origin,{edition,date,members,openIndex}) {
  let lastTitle,lastCatalog;
  return async lookupTitle=>{
    if (lastTitle===lookupTitle) return lastCatalog;
    lastTitle=lastCatalog=undefined; // release the last address before reading another
    const catalog=[];
    for (const id of members.keys()) {
      const {index,source}=await openIndex(id);
      if (index.metadata.kind==='alias') {
        assert.ok(!index.rows.some(r=>r.title===lookupTitle || r.source_title===lookupTitle),
          'Sibling lookup requires an alias-aware review for '+lookupTitle);
        continue;
      }
      const row=findRecord(index.rows,lookupTitle);
      if (!row && id!==origin) continue;
      const name=edition+'-'+date+'-'+id.split('/').at(-1);
      catalog.push({id,name,metadata:index.metadata,rows:row?[row]:[],ordinal:row?index.rows.indexOf(row):-1,
        bytes:row && await source.read(row.offset,row.length)});
    }
    lastTitle=lookupTitle;
    return lastCatalog=catalog;
  };
}

export async function verifySiblingLookup(page,entry,origin,edition,members,catalogFor,witness) {
  const dest=witness?.destination;
  assert.ok(typeof witness?.fragment==='string' && witness.fragment.trim() &&
    typeof dest?.focusedId==='string' && dest.focusedId.length && members.has(dest.member) && dest.member!==origin &&
    [dest.ordinal,dest.offset,dest.length].every(n=>Number.isSafeInteger(n)&&n>=0) && dest.length>0,
    'Invalid sibling lookup destination');
  const {lookup,address:{title,fragment,lookupTitle}}=await activateSourceLookup(page,entry,witness);
  assert.ok(!isSourceSpecialPageTitle(title),'Expected an internal dictionary route');
  const catalog=await catalogFor(lookupTitle);
  const args={context:origin,title:lookupTitle,fragment};
  const read=hit=>readEntry(catalog,hit,d=>d.bytes);
  const selected=await readingLink(collections(catalog),args,read);
  assert.ok(selected?.dictionary===dest.member && selected.context===dest.member && selected.source_edition===edition &&
    selected.kind==='language','Reader selected a different sibling for '+lookupTitle);
  // Installing the same members in reverse order must not change this witness.
  const reversed=await readingLink(collections([...catalog].reverse()),args,read);
  assert.deepEqual(reversed,selected,'Sibling lookup depends on installation order');
  const peer=catalog.find(d=>d.id===selected.dictionary),[row]=peer.rows;
  assert.ok(row && peer.ordinal===dest.ordinal && row.offset===dest.offset && row.length===dest.length,
    'Sibling lookup destination row differs');
  const value=await read(selected);
  assert.ok(value.title===lookupTitle && value.language===peer.metadata.language && value.language_code===peer.metadata.language_code &&
    value.source_edition===edition,'Sibling lookup decoded identity differs');
  const arrival=await reviewedArrival(page,value,fragment,dest,row);
  return {lookup,destination:{...arrival,member:peer.id,memberSha256:members.get(peer.id).sha256,
    heading:value.language,code:value.language_code},matchedMembers:catalog.filter(d=>d.rows.length).length};
}

// The scroll-review selection supplies independently observed source spelling,
// rather than deriving the requested fragment from the decoded heading.
export async function verifySourceHeadingFragment(page,entry,witness) {
  const {heading,code,section,label,fragment}=witness ?? {};
  assert.ok([heading,section,label,fragment].every(s=>typeof s==='string' && s.trim()) &&
    typeof code==='string','Invalid source heading fragment');
  assert.ok(entry.kind==='language' && entry.language===heading && entry.language_code===code,
    'Source heading fragment belongs to a different language member');
  const seen=await page.evaluate(({title,display_title,section,fragment})=>{
    const main=document.querySelector('main');
    if(!Product.hasRenderedHeading(main,{title,display_title},true)) throw Error('Rendered fragment article title differs');
    return Product.observeSourceHeadingFragment(main,section,fragment,Product.revealFragment);
  },{title:entry.title,display_title:entry.display_title,section,fragment});
  assert.equal(seen.owner,heading,'Rendered fragment language differs');
  assert.equal(normalizeVisibleText(seen.label ?? ''),normalizeVisibleText(label),'Rendered fragment heading differs');
  assert.ok(seen.reached,'Missing or ambiguous source fragment: '+fragment);
  assert.ok(seen.focused && seen.visible,'Source fragment did not focus the visible heading: '+fragment);
  return seen;
}

// Unlike the decoded-body fingerprint, this expectation comes from the selected
// source revision. Agreement between two Readers on a missing ID cannot pass.
export async function verifySourceBodyFragment(page,entry,witness) {
  const {heading,code,section,kind,fragment,text}=witness ?? {};
  assert.ok([heading,section,fragment,text].every(s=>typeof s==='string' && s.trim()) &&
    typeof code==='string' && ['paragraph','definition'].includes(kind),'Invalid source body fragment');
  assert.ok(entry.kind==='language' && entry.language===heading && entry.language_code===code && !entry.redirect,
    'Source body fragment belongs to a different direct record');
  const sections=entry.sections.filter(s=>s.anchor===section);
  assert.ok(sections.length===1 && sections[0].blocks.filter(b=>b.kind===kind && b.anchor===fragment).length===1,
    'Missing or ambiguous source body destination: '+fragment);
  const seen=await page.evaluate(({title,display_title,section,fragment,kind})=>{
    const main=document.querySelector('main');
    if(!Product.hasRenderedHeading(main,{title,display_title},true))throw Error('Rendered body fragment title differs');
    return Product.observeSourceBodyFragment(main,section,fragment,kind,Product.revealFragment);
  },{title:entry.title,display_title:entry.display_title,section,fragment,kind});
  assert.equal(seen.owner,heading,'Rendered body fragment language differs');
  assert.ok(seen.reached && seen.focused && seen.visible,'Source body fragment did not focus the visible owner: '+fragment);
  assert.equal(normalizeVisibleText(seen.text),normalizeVisibleText(text),'Source body text differs: '+fragment);
  return seen;
}

// Reviewed source-derived cases; the publication and its input inventory
// are selected independently. A matching edition name alone is not enough.
const partitionInputs = new Map([
  ['zawiktionary', ['2b3bf6d319e35153067500c4c9cd48ee49aa71fb036f142cadb74ff86d392a24',
    'za-prefix-owner/source-partitions.json','57e54088353c841f42e4361feb75f77368b9c538a753a5c74c3a462660e8bea0']],
  ['bewwiktionary', ['e96fd1781c6126ab043c91754024db525b315da986abe9de2c1c06258ab279eb',
    'bew-language-banners/source-partitions.json','a45510e6d246830e71815d418290a596c11e19384110989f1167b3c0f5a66969']],
]);
const cherokeeSenses='chr-terminal-doc/source-senses.json';
export function datedPartitionInput(edition){
  if(edition==='iuwiktionary')return 'iu-dated-owner/source-partitions.json';
  if(edition==='ikwiktionary')return 'ik-lexical-owners/source-partitions.json';
  return edition==='chrwiktionary' ? cherokeeSenses : partitionInputs.get(edition)?.[1];
}
export const betawiTableInput='bew-language-banners/literal-tables.json';
export async function datedBetawiLiteralTables(edition,date,xmlCensus) {
  if (edition!=='bewwiktionary' || date!=='20261001' || xmlCensus?.size!==985638 ||
      xmlCensus.sha1!=='620644544efed6404de42ceae1b9ddec594edc99') return null;
  const doc=JSON.parse(await reviewedInput(betawiTableInput,'825bc0924e89cf7fde37bf4cb141527e62ecd14e68a137e72b084d1de5a5795e'));
  return sourcePartitionReview(doc.tables.map(({title,code,section,caption,grid_sha256})=>({title,owners:[{code,section,
    literalGrid:{caption,sha256:grid_sha256,expand:doc.expand_label,collapse:doc.collapse_label}}]})));
}

export const iuTranslationInput='iu-dated-owner/translation-tables.json';
export async function datedIuTranslationTables(edition,date,xml) {
  if(edition!=='iuwiktionary' || date!=='20261001' || xml?.size!==242457 ||
      xml.sha1!=='e40726ef1c83694113cc86e49e37dac356dc64de')return null;
  const doc=JSON.parse(await reviewedInput(iuTranslationInput,'8d2e2ee1cdb145ac35f3b072fabc185264689f5a007ba20d35efb1feb83149a0'));
  const rows=doc.rows.map(([code,terms,runs])=>{
    const [label,...edit]=doc.providers[code];
    return {actions:[['link',label,label],...edit.map(url=>['external_link','here',url]),...terms.map(t=>['link',t,t])],
      ...(runs && {runs})};
  });
  const onPage=(i,title)=>{
    const row=rows[i];
    return row.actions.some(([kind,,target])=>kind==='link' && target===title)
      ? {...row,actions:row.actions.map(a=>a[0]==='link' && a[2]===title ? ['self',a[1],''] : a)} : row;
  };
  return sourcePartitionReview(doc.tables.map(([sourcePage,sourceRevision,title,marker,cols])=>({title,sourcePage,sourceRevision,owners:[{code:'iu',section:doc.section,
    translationRows:{marker,columns:cols.map(col=>col.map(i=>onPage(i,title)))}}]})));
}

export async function datedSourcePartitions(edition,date,inventory,xmlCensus) {
  if(date!=='20261001')return null;
  if(edition==='iuwiktionary'){
    if(!/^[0-9a-f]{64}$/.test(inventory??'') || xmlCensus?.sha1!=='e40726ef1c83694113cc86e49e37dac356dc64de' ||
        xmlCensus.size!==242457)return null;
    const doc=JSON.parse(await reviewedInput(datedPartitionInput(edition),'3030686e4394eb6ad8339d417eac4061fe43d6a2897a4d8ea34fe41cef646f39'));
    assert.ok(doc.edition===edition && doc.date===date && doc.xml_sha1===xmlCensus.sha1 && doc.xml_size===xmlCensus.size);
    // Standalone provider calls only. Plain lookalike headings are not language owners.
    return sourcePartitionReview(doc.pages.map(([sourcePage,sourceRevision,title,...roles])=>({title,sourcePage,sourceRevision,owners:roles.map(([code,...sense])=>{
      assert.ok(Object.hasOwn(doc.providers,code),'Unreviewed Inuktitut source banner');
      const owner={code,section:doc.providers[code][2],level:2};
      if(sense.length){
        const [marker,runs,child]=sense;
        assert.ok([2,3].includes(sense.length) && ['#',':[1]','*'].includes(marker),'Invalid Inuktitut source list');
        const list={count:1,sha256:definitionDigest([runs]),...(runs[1].some(a=>a.length===4) && {linkParts:true})};
        if(marker==='*'){
          assert.equal(child,undefined,'Source bullet must be direct');
          owner.bulletItems=list;
        }
        else owner.definitions={...list,...(marker===':[1]' && {kind:'first-sense-indent'}),...(child!==undefined && {child})};
      }
      return owner;
    })})));
  }
  if(edition==='ikwiktionary'){
    // The reviewed single XML member identifies these source revisions;
    // separately verified SQL sidecars do not change their glosses.
    if(!/^[0-9a-f]{64}$/.test(inventory??'') || xmlCensus?.sha1!=='a65e804514b93b99207d8a7b170c16d53a6f5237' ||
        xmlCensus.size!==155688)return null;
    const doc=JSON.parse(await reviewedInput(datedPartitionInput(edition),'7aba2c1caf4c481af960fe0e4366c56635145dd7878b0c8d198d2d8bcf80eb6b'));
    assert.ok(doc.edition===edition && doc.date===date && doc.xml_sha1===xmlCensus.sha1 && doc.xml_size===xmlCensus.size);
    return sourcePartitionReview(doc.pages.map(([, ,title,...owners])=>({title,owners:owners.map(([code,sha256])=>{
      assert.ok(Object.hasOwn(doc.providers,code),'Unreviewed Inupiaq source banner');
      return {code,section:doc.providers[code],level:2,definitions:{kind:'first-sense-indent',count:1,sha256}};
    })})));
  }
  if(edition==='chrwiktionary'){
    // SQL selections can vary. The caller verifies the entire discovery hash;
    // this review specifically depends on its one exact dated primary XML.
    if(!/^[0-9a-f]{64}$/.test(inventory??'') || xmlCensus?.sha1!=='10bf199f5a19af31bd1b980e9ab7b5db9e109631' ||
        xmlCensus.size!==366003)return null;
    const doc=JSON.parse(await reviewedInput(cherokeeSenses,'31ae675f6ca176a4236b90d7af0148ad80b4497b3795d7a9864ead362d099c81'));
    assert.ok(doc.edition===edition && doc.date===date && doc.xml_sha1===xmlCensus.sha1 && doc.xml_size===xmlCensus.size);
    const cases=[];
    for(const [, , title,code,link,roman,italicGap] of doc.pages){
      const {level,label}=doc.providers[code];
      // A banner may be visible inline text but not an authored heading.
      if(level===null)continue;
      const prefix='[1] ',end=prefix.length+[...link].length,gap=italicGap??' ';
      const suffix=roman ? gap+'('+roman+')' : '';
      const start=end+gap.length+1;
      const styles=italicGap===undefined?[]:[[start,start+[...roman].length,'italic']];
      const runs=[prefix+link+suffix,[[prefix.length,end,link.trim()]],styles];
      cases.push({title,owners:[{code,section:label+' ('+code+')',level,
        definitions:{kind:'first-sense-indent',count:1,sha256:definitionDigest([runs])}}]});
    }
    return sourcePartitionReview(cases);
  }
  const input=partitionInputs.get(edition);
  if(!input)return null;
  // The exact dated XML determines these language sections and senses;
  // changing only verified SQL sidecars cannot drop their obligations.
  const reviewed=pageCounts.single_xml_members[edition+'-'+date+'-pages-meta-current.xml.bz2'];
  if(xmlCensus){
    if(!/^[0-9a-f]{64}$/.test(inventory??'') || !reviewed ||
        xmlCensus.size!==reviewed.size || xmlCensus.sha1!==reviewed.sha1)return null;
  }else if(inventory!==input[0])return null;
  const doc=JSON.parse(await reviewedInput(input[1],input[2]));
  assert.ok(doc.edition===edition && doc.date===date && doc.source_inventory_sha256===input[0]);
  if(edition==='bewwiktionary'){
    assert.ok(doc.xml_size===reviewed.size && doc.xml_sha1===reviewed.sha1);
    return sourcePartitionReview(doc.pages.map(([, ,title,code,sense,marker])=>({title,owners:[{
      ...doc.providers[code],...(sense===undefined?{}:{definitions:{kind:'lexical-sense',count:1,sense,part:doc.pos_markers[marker].kind}})
    }]})));
  }
  return sourcePartitionReview(doc.pages.map(([page, , title,...roles])=>({title,owners:roles.map(role=>{
    assert.ok(Object.hasOwn(doc.providers,role),'Unreviewed source banner');
    const {code,section,level}=doc.providers[role];
    const runs=doc.direct_definitions?.[page]?.[role];
    return runs===undefined ? {code,section,level} :
      {code,section,level,definitions:{count:runs.length,sha256:definitionDigest(runs)}};
  })})));
}

// These source pages contain only unescaped occurrences of the listed
// interlanguage destinations. Do not apply their obligations to other revisions.
export const zaInterlanguageInput='za-prefix-owner/interlanguage-body-actions.json';
const zaInterlanguageHash='770fcd3a20cfee146e4021de271a6f5e2930f0044295f067bdcfada0ba5b6e31';
export async function datedInterlanguageBodyActions(edition,date,xmlCensus) {
  if(edition!=='zawiktionary' || date!=='20261001' || !xmlCensus)return null;
  const proof=JSON.parse(await reviewedInput(zaInterlanguageInput,zaInterlanguageHash));
  assert.ok(proof.edition===edition && proof.date===date);
  if(proof.xml_size!==xmlCensus.size || proof.xml_sha1!==xmlCensus.sha1)return null;
  const key=(title,code)=>JSON.stringify([title,code]);
  const cases=new Map(proof.cases.map(c=>[key(c.title,c.code),c]));
  assert.equal(cases.size,proof.cases.length,'Duplicate interlanguage body action proof');

  function *leaks(value,path,actions) {
    if(!value || typeof value!=='object')return;
    const {kind,target,text}=value;
    if((kind==='link' || kind==='external_link') && typeof text==='string' &&
        actions.some(dest=>dest[kind]===target))yield {path:path+'.target',kind,target};
    if(Array.isArray(value)){
      for(const [i,child] of value.entries())yield *leaks(child,path+'['+i+']',actions);
    }else{
      for(const [name,child] of Object.entries(value))yield *leaks(child,path+'.'+name,actions);
    }
  }
  return {
    casesSha256:zaInterlanguageHash,
    start:()=>Object.fromEntries(Array.from(cases.keys(),id=>[id,{rows:0,leaked:0,examples:[]}])),
    validate(state,decoded) {
      let total=0;
      assert.ok(state && Object.keys(state).length===cases.size,'Invalid interlanguage body action checkpoint');
      for(const id of cases.keys()){
        const row=state[id];
        assert.ok(row && Number.isSafeInteger(row.rows) && row.rows>=0 &&
          Number.isSafeInteger(row.leaked) && row.leaked>=0 && (row.rows || !row.leaked) &&
          Array.isArray(row.examples) && row.examples.length===Math.min(row.leaked,8),
          'Invalid interlanguage body action checkpoint');
        total+=row.rows;
      }
      assert.ok(total<=decoded,'Invalid interlanguage body action checkpoint');
    },
    observe(state,entry) {
      if(entry.kind!=='language' || entry.redirect || entry.alias)return;
      const id=key(entry.title,entry.language_code), obligation=cases.get(id);
      if(!obligation)return;
      const row=state[id];
      ++row.rows;
      for(const [i,section] of entry.sections.entries()){
        for(const action of leaks(section.blocks,'entry.sections['+i+'].blocks',obligation.actions)){
          ++row.leaked;
          if(row.examples.length<8)row.examples.push(action);
        }
      }
    },
    finish(state,complete) {
      let checked=0, leaked=0;
      const issues=[];
      for(const [id,{title,code,page,revision}] of cases){
        const row=state[id], source={title,code,page,revision};
        if(row.rows)++checked;
        leaked+=row.leaked;
        if(row.leaked)issues.push({...source,leaked:row.leaked,examples:row.examples});
        if(complete && !row.rows)issues.push({...source,reason:'missing-direct-record'});
        if(row.rows>1)issues.push({...source,reason:'duplicate-direct-record',rows:row.rows});
      }
      return {checked,leaked,status:!complete?'incomplete-scan':checked<cases.size?'missing':issues.length?'different':'matched',issues};
    }
  };
}

// Body illustrations are source obligations, not a count of catalog files or
// navigation-table images. This witness covers the file, requested width and
// default File action; it does not certify float geometry, alt text or pixels.
export const bodyImageInput='chr-terminal-doc/body-images.json';
const bodyImageHash='35939204175e183771a6bfbd6f5f07a0e428bc9feb502e75dfd1a563a12e8ea2';
export async function datedBodyImages(edition,date,inventory,xmlCensus) {
  if (edition!=='chrwiktionary' || date!=='20261001' || !/^[a-f0-9]{64}$/.test(inventory??'') ||
      xmlCensus?.sha1!=='10bf199f5a19af31bd1b980e9ab7b5db9e109631' || xmlCensus.size!==366003) return null;
  const {wiki,date:when,xml_sha1,width_px,cases}=JSON.parse(await reviewedInput(bodyImageInput,bodyImageHash));
  assert.ok(wiki===edition && when===date && xml_sha1===xmlCensus.sha1);
  const titles=new Map(cases.map(({title},i)=>[title,i]));
  return {
    casesSha256:bodyImageHash,
    start:()=>cases.map(()=>({rows:0,matched:0})),
    validate(rows,decoded) {
      assert.ok(Array.isArray(rows) && rows.length===cases.length &&
        rows.every(r=>r && Number.isSafeInteger(r.rows) && Number.isSafeInteger(r.matched) &&
          r.matched>=0 && r.matched<=r.rows) && rows.reduce((n,r)=>n+r.rows,0)<=decoded,
        'Invalid source body image checkpoint');
    },
    observe(rows,entry) {
      if(entry.kind!=='language' || entry.alias || entry.redirect) return;
      const i=titles.get(entry.title);
      if(i===undefined) return;
      const want=cases[i], state=rows[i];
      ++state.rows;
      const sections=entry.sections.filter(s=>s.level===want.level && s.title===want.section);
      if(sections.length!==1)return;
      let images=0, actions=0, matching=0;
      function inspect(s) {
        const action=s.kind==='link' && s.target==='File:'+want.file && s.target_fragment==null;
        if(action)++actions;
        if(s.image?.file===want.file) {
          ++images;
          if(action && s.image.width_px===width_px)++matching;
        }
      }
      function flow(parts) {
        for(const p of parts) {
          if(p.kind==='inline')p.spans.forEach(inspect);
          else if(p.kind==='figure' && p.figure?.image_span)inspect(p.figure.image_span);
          else if(p.kind==='scope')flow(p.scope.parts);
        }
      }
      function blocks(items) {
        for(const b of items) {
          if(b.kind==='container')blocks(b.container.blocks);
          else if(b.kind==='paragraph'){
            if(b.flow)flow(b.flow);
            else if(b.figure?.image_span)inspect(b.figure.image_span);
            else b.spans.forEach(inspect);
          }
        }
      }
      blocks(sections[0].blocks);
      if(images===1 && actions===1 && matching===1)++state.matched;
    },
    finish(rows,complete) {
      const issues=cases.flatMap(({page,revision,title},i)=>{
        const r=rows[i];
        return r.rows===1 && r.matched===1 ? [] : [{page,revision,title,...r}];
      });
      return {expected:cases.length,matched:cases.length-issues.length,
        status:!complete?'incomplete-scan':issues.length?'different':'matched',issues};
    }
  };
}

// Ordered direct definition blocks only. Preserve literal text, Unicode scalar
// link ranges and targets, and emphasis. Another section cannot supply them.
function definitionDigest(runs) {
  return createHash('sha256').update(JSON.stringify(runs)).digest('hex');
}

function betawiDefinitionProblem(section, proof, entry) {
  // Limit the check to the authored language. The single numbered
  // definition must also be referenced by the correct compiled lexeme.
  let inside=false, si=-1, bi=-1;
  for(const [i,current] of entry.sections.entries()){
    if(current===section)inside=true;
    else if(inside && current.level<=section.level)break;
    if(!inside)continue;
    for(const [j,b] of current.blocks.entries()){
      if(b.kind!=='definition')continue;
      if(si!==-1 || b.depth!==1 || (b.path??b.list_path)!=='#')return 'different-definitions';
      if(typeof proof.sense==='string'){
        if(b.spans.length!==1)return 'different-definitions';
        const [s]=b.spans;
        if(s.kind!=='link' || s.text!==proof.sense || s.target!==proof.sense || s.trail ||
            s.target_fragment!=null || s.font_scale===0 || s.image || s.ruby || s.inline_action_group ||
            s.inline_box_group || s.inline_padding_group || s.clipped_absolute)return 'different-definitions';
      }else if(JSON.stringify(flatSourceRuns(b.spans,true))!==JSON.stringify(proof.sense.runs))return 'different-definitions';
      si=i;bi=j;
    }
  }
  if(si<0)return 'different-definitions';
  const org=entry.organization, lex=org.lexemes.length===1 && org.lexemes[0];
  if(lex && !org.other_sections.includes(si) && lex.kind===proof.part && lex.language===entry.language &&
      lex.section===si && !lex.introduction.includes(bi) && !lex.other_blocks.includes(bi) && lex.definitions.length===1){
    const ref=lex.definitions[0];
    if(ref.block===bi && !ref.block_path?.length && ref.parent==null && (typeof proof.sense!=='string' || ref.form==null) &&
        !ref.examples.length && !ref.quotations.length && !ref.notes.length)return null;
  }
  return 'different-lexical-owner';
}

function literalTableProblem(entry,owner,proof) {
  let seen=0, inside=false;
  for (const section of entry.sections) {
    if (section===owner) inside=true;
    else if (inside && section.level<=owner.level) break;
    if (!inside) continue;
    for (const block of section.blocks) {
      const table=block.table;
      if (block.kind!=='table' || !table || table.caption.map(s=>s.text).join('')!==proof.caption) continue;
      ++seen;
      const policy=table.caption_disclosure;
      if (typeof policy?.initially_collapsed!=='boolean' || policy.expand_label!==proof.expand ||
          policy.collapse_label!==proof.collapse) return 'different-table-disclosure';
      const rows=[];
      for (const row of table.rows) {
        const cells=[];
        for (const c of row.cells) {
          if (c.nested_table || c.blocks?.length) return 'different-table-grid';
          cells.push([c.header,c.colspan,c.rowspan,flatSourceRuns(c.spans,false,true)]);
        }
        rows.push(cells);
      }
      const grid=[flatSourceRuns(table.caption,false,true),policy.initially_collapsed,rows];
      if (createHash('sha256').update(JSON.stringify(grid)).digest('hex')!==proof.sha256) return 'different-table-grid';
    }
  }
  return seen===1 ? null : seen ? 'duplicate-table' : 'missing-table';
}

function translationCellMatches(cell,expected) {
  if(cell.header || cell.rowspan!==1 || cell.colspan!==1 || cell.nested_table!=null)return false;
  let lines;
  if(cell.blocks==null) {
    lines=[[]];
    for(const span of cell.spans){
      if(span.kind==='line_break' && !span.target && !span.trail)lines.push([]);
      else lines.at(-1).push(span);
    }
    if(!lines.at(-1).length)lines.pop();
  }else{
    if(cell.spans.length || cell.blocks.some(b=>b.kind!=='list_item' || b.path!=='*' || b.depth!==1 ||
       b.flow!=null || b.figure!=null))return false;
    lines=cell.blocks.map(b=>b.spans);
  }
  if(lines.length!==expected.length)return false;
  for(const [j,line] of lines.entries()){
    const actions=[];
    let bodyStart, previousSelf=false;
    for(const [i,s] of line.entries()){
      if(!['text','link','external_link'].includes(s.kind) || s.target_fragment!=null || s.trail || s.font_scale===0 ||
          s.image!=null || s.ruby!=null || s.inputbox_create!=null || s.audio_control!=null ||
          s.inline_action_group!=null || s.inline_box_group!=null || s.inline_padding_group!=null ||
          s.clipped_absolute!=null)return false;
      const classes=(s.classes??'').split(/\s+/u);
      const self=classes.includes('mw-selflink') || classes.includes('selflink');
      if(self){
        if(s.kind!=='text' || s.target || !s.bold || !classes.includes('mw-selflink') || !classes.includes('selflink'))return false;
        if(previousSelf)actions.at(-1)[1]+=s.text;
        else actions.push(['self',s.text,'']);
      }else if(s.kind!=='text')actions.push([s.kind,s.text,s.target]);
      else if(s.target)return false;
      if(actions.length===1 && (self || s.kind!=='text'))bodyStart=i+1;
      previousSelf=self;
    }
    const {actions:wanted,runs}=expected[j];
    if(!isDeepStrictEqual(actions,wanted))return false;
    if(runs){
      const actual=flatSourceRuns(line.slice(bodyStart));
      if(!actual)return false;
      actual[0]=actual[0].replace(/[ \t]+$/u,'');
      if(!isDeepStrictEqual(actual,runs))return false;
    }
  }
  return true;
}

function translationTableProblem(section,{marker:[marker,runs],columns}) {
  let blocks=section.blocks;
  if(marker!=='section'){
    const direct=marker==='#', kind=direct?'definition':'indent', path=direct?'#':':';
    const markers=blocks.flatMap((b,i)=>b.kind===kind && b.path===path && b.depth===1 &&
      isDeepStrictEqual(flatSourceRuns(b.spans),runs) ? [i] : []);
    if(markers.length!==1)return 'different-translation-marker';
    blocks=blocks.slice(markers[0]+1);
  }
  function* content(blocks) {
    for(const b of blocks){
      if(b.kind==='container')yield* content(b.container.blocks);
      else yield b;
    }
  }
  let table;
  for(const b of content(blocks)){
    if(marker==='section' && (b.kind==='definition' ||
        (b.kind==='indent' && /^\s*\[[0-9]+\]/u.test(b.spans.map(s=>s.text).join('')))))return 'different-translation-marker';
    if(b.kind==='table'){
      if(table)return 'duplicate-translation-table';
      table=b.table;
    }
  }
  if(!table)return 'missing-translation-table';
  const rows=table.rows;
  return rows.length===1 && rows[0].cells.length===columns.length && rows[0].cells.every((c,i)=>translationCellMatches(c,columns[i]))
    ? null : 'different-translation-rows';
}

function sectionDefinitionProblem(section, proof, entry) {
  if (!proof) return null;
  if (proof.kind==='lexical-sense') return betawiDefinitionProblem(section,proof,entry);
  if(proof.child!==undefined){
    let inside=false, found;
    for(const current of entry.sections){
      if(current===section)inside=true;
      else if(inside){
        if(current.level<=section.level)break;
        if(current.level===section.level+1 && current.title===proof.child){
          if(found)return 'duplicate-subsection';
          found=current;
        }
      }
    }
    if(!found)return 'missing-subsection';
    section=found;
  }
  const indent=proof.kind==='first-sense-indent';
  return sourceListMatches(section,proof,indent?'indent':'definition',indent?':':'#') ? null : 'different-definitions';
}

function sourceListMatches(section,proof,kind,path) {
  // For [1] count only authored first-sense lines, not incidental indentation.
  const firstSense=b=>b.kind==='indent' && /^\s*\[1\]/u.test(b.spans.map(s=>s.text).join(''));
  if(kind==='list_item' && section.blocks.some(b=>b.kind==='definition' || firstSense(b)))return false;
  const items=section.blocks.filter(b=>b.kind===kind && (kind!=='indent' || firstSense(b)));
  return items.length===proof.count && items.every(b=>b.depth===1 && b.path===path) &&
    definitionDigest(items.map(b=>flatSourceRuns(b.spans,proof.linkParts===true)))===proof.sha256;
}

// Evaluate a reviewer's source-derived partitions during ordinary decoding.
// A word being present somewhere, or its headings being scattered between
// members, is not evidence of one intact direct record per source owner.
export function sourcePartitionReview(cases) {
  assert.ok(Array.isArray(cases) && cases.length,'Empty source partition review');
  const byTitle=new Map(), nonblank=s=>typeof s==='string' && s.trim().length>0;
  for (const [index,{title,owners,exhaustive=false}] of cases.entries()) {
    assert.ok(nonblank(title) && !byTitle.has(title) && typeof exhaustive==='boolean' &&
      Array.isArray(owners) && owners.length,'Invalid source partition case');
    const codes=new Map(), labels=new Map(), headings=new Set();
    for (const [i,{code,section,heading,level=2,definitions,bulletItems,literalGrid,translationRows}] of owners.entries()) {
      assert.ok(nonblank(code) && nonblank(section) && !codes.has(code) && !labels.has(section) &&
        Number.isInteger(level) && level>=1 && level<=6,'Invalid or ambiguous source partition');
      if (heading!==undefined) {
        assert.ok(nonblank(heading) && !headings.has(heading),'Invalid or repeated source partition heading');
        headings.add(heading);
      }
      if (bulletItems!==undefined) assert.ok(bulletItems && Number.isSafeInteger(bulletItems.count) &&
        bulletItems.count>0 && /^[0-9a-f]{64}$/.test(bulletItems.sha256),'Invalid source bullet list proof');
      if (translationRows!==undefined) assert.ok(Array.isArray(translationRows.marker) && translationRows.marker.length===2 &&
        (translationRows.marker[0]==='section' ? translationRows.marker[1]===null :
          ['#',':[1]'].includes(translationRows.marker[0]) && translationRows.marker[1]?.length===3) &&
        Array.isArray(translationRows.columns) && [1,2].includes(translationRows.columns.length) &&
        translationRows.columns.every(col=>Array.isArray(col) && col.length && col.every(({actions,runs})=>Array.isArray(actions) && actions.length &&
          (runs===undefined || (Array.isArray(runs) && runs.length===3)) && actions.every(a=>Array.isArray(a) && a.length===3 && nonblank(a[1]) &&
            (a[0]==='self' ? a[1]===title && a[2]==='' : ['link','external_link'].includes(a[0]) && nonblank(a[2]))))), 'Invalid translation table proof');
      if (literalGrid!==undefined) assert.ok(literalGrid && nonblank(literalGrid.caption) &&
        nonblank(literalGrid.expand) && nonblank(literalGrid.collapse) && /^[0-9a-f]{64}$/.test(literalGrid.sha256),
        'Invalid literal table proof');
      if (definitions?.kind==='lexical-sense') assert.ok((nonblank(definitions.sense) ||
        (Array.isArray(definitions.sense?.runs) && definitions.sense.runs.length===3)) && nonblank(definitions.part) &&
        definitions.count===1, 'Invalid lexical sense proof');
      else if (definitions!==undefined) assert.ok(definitions && (definitions.kind===undefined || definitions.kind==='first-sense-indent') && Number.isSafeInteger(definitions.count) && definitions.count>0 &&
        (definitions.child===undefined || nonblank(definitions.child)) && typeof definitions.sha256==='string' && /^[0-9a-f]{64}$/.test(definitions.sha256),'Invalid source definition proof');
      codes.set(code,i);labels.set(section,{index:i,level});
    }
    byTitle.set(title,{index,codes,labels,exhaustive});
  }
  return {
    casesSha256:createHash('sha256').update(JSON.stringify(cases)).digest('hex'),
    start:()=>cases.map(({owners})=>({owners:owners.map(()=>({rows:0,intact:0})),unexpected:0,examples:[]})),
    validate(state,decoded) {
      const count=n=>Number.isSafeInteger(n) && n>=0;
      assert.ok(Array.isArray(state) && state.length===cases.length,'Missing source partition checkpoint');
      let total=0;
      for (const [i,row] of state.entries()) {
        assert.ok(row && Array.isArray(row.owners) && row.owners.length===cases[i].owners.length &&
          count(row.unexpected) && Array.isArray(row.examples) && row.examples.length<=4,'Invalid source partition checkpoint');
        total+=row.unexpected;
        for (const o of row.owners) {
          assert.ok(o && count(o.rows) && count(o.intact) && o.intact<=o.rows,'Invalid source partition counts');
          total+=o.rows;
        }
      }
      assert.ok(count(decoded) && total<=decoded,'Source partition counts exceed decoded records');
    },
    observe(state,entry,member) {
      const review=byTitle.get(entry.title);
      if (!review || entry.kind!=='language' || entry.alias!=null || entry.redirect!=null) return;
      const {index,codes,labels,exhaustive}=review, row=state[index], own=codes.get(entry.language_code);
      let matching=0, foreign=0, ownSection;
      for (const section of entry.sections) {
        const label=labels.get(section.title);
        if (!label || section.level!==label.level) continue;
        if (label.index===own) { ++matching; ownSection=section; } else ++foreign;
      }
      let reason;
      if (own===undefined) {
        if (!foreign && !exhaustive) return;
        ++row.unexpected;reason='unexpected-owner';
      } else {
        const stats=row.owners[own];++stats.rows;
        const {heading,definitions,bulletItems,literalGrid,translationRows}=cases[index].owners[own];
        const named=heading===undefined || entry.language===heading;
        const intactOwner=matching===1 && foreign===0 && named;
        const problem=intactOwner && (sectionDefinitionProblem(ownSection,definitions,entry) ||
          (bulletItems && !sourceListMatches(ownSection,bulletItems,'list_item','*') && 'different-list-items') ||
          (literalGrid && literalTableProblem(entry,ownSection,literalGrid)) ||
          (translationRows && translationTableProblem(ownSection,translationRows)));
        const intact=intactOwner && !problem;
        if (intact) ++stats.intact;
        if (stats.rows>1) reason='duplicate-owner';
        else if (!named) reason='different-heading';
        else if (foreign) reason='foreign-section';
        else if (matching!==1) reason=matching?'duplicate-section':'missing-section';
        else if (problem) reason=problem;
      }
      if (reason && row.examples.length<4)
        row.examples.push({member,code:entry.language_code,matching,foreign,reason,
          ...(reason==='different-heading' && {heading:entry.language})});
    },
    finish(state,complete) {
      const issues=[];let expected=0,matched=0,expectedDefs=0,matchedDefs=0;
      for (const [i,{title,owners,sourcePage,sourceRevision}] of cases.entries()) {
        const row=state[i], unresolved=[];
        for (const [j,owner] of owners.entries()) {
          const {rows,intact}=row.owners[j];++expected;
          const n=owner.definitions?.count ?? 0; expectedDefs+=n;
          if (rows===1 && intact===1) { ++matched; matchedDefs+=n; } else unresolved.push({...owner,rows,intact});
        }
        if (unresolved.length || row.unexpected)
          issues.push({title,...(sourcePage!==undefined && {sourcePage,sourceRevision}),unresolved,unexpected:row.unexpected,examples:row.examples});
      }
      return {titles:cases.length,expected,matched,...(expectedDefs ? {directDefinitions:{expected:expectedDefs,matched:matchedDefs}} : {}),status:!complete?'incomplete-scan':issues.length?'different':'matched',issues};
    }
  };
}

// Compare the native exact-lookup response, not a search page, redirected
// destination, or selected rows from a larger response. This doesn't attest
// how the historical lookup was executed or authorize an unversioned feature.
export function reviewedNativeLookup(bytes,expectedHash,index,entry){
  assert.equal(createHash('sha256').update(bytes).digest('hex'),expectedHash,'Native lookup receipt digest differs');
  const r=JSON.parse(bytes);
  assert.ok(r?.schema==='dict.results.v1'&&r.operation==='lookup'&&r.match_mode==='exact-utf8'&&
    r.query===entry.title&&entry.kind==='language'&&r.kind===entry.kind&&r.language===entry.language&&
    r.record_count===index.rows.length&&r.total_matches===1&&r.offset===0&&r.has_more===false&&
    Array.isArray(r.entries)&&r.entries.length===1&&Array.isArray(r.matches)&&!r.matches.length,
    'Native response is not the exact selected member lookup');
  const [e]=r.entries;
  assert.ok(e&&e.title===entry.title&&e.kind===entry.kind&&e.language===entry.language&&e.language_code===entry.language_code&&
    e.alias==null&&e.redirect==null&&entry.alias==null&&entry.redirect==null,'Native lookup record owner differs');
  for(const field of ['source_edition','source_title','presentation_version'])
    if(Object.hasOwn(e,field))assert.equal(e[field],entry[field],'Native lookup differs: '+field);
  assert.equal(e.presentation_features,entry.presentation_features,'Native lookup differs: presentation_features');
  const bound={...e,source_edition:entry.source_edition,source_title:entry.source_title,presentation_version:entry.presentation_version};
  validate({...r,entries:[bound]});
  return bound;
}
