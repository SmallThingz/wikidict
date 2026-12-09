import assert from 'node:assert/strict';
import {isUtf8} from 'node:buffer';
import reviewedPageCounts from '../../compiler/tools/reviewed_source_page_counts.json' with {type:'json'};
import {createHash} from 'node:crypto';
import {constants, openAsBlob} from 'node:fs';
import {lstat, open, readdir, readFile, realpath} from 'node:fs/promises';
import path from 'node:path';
import {gunzipSync} from 'node:zlib';
import {buildIndex} from './blob.js';
import {findRecord, publicationMemberStem, validPublicationDate} from './library.js';
import {openSource, storageIsXz} from './xz.js';
import {mainSourceCoverage, reviewedLanguageRecords} from './check-edition-record-owners.mjs';
import {datedEmptyArchive,datedEmptyComparison,reviewedEmptyRevisions} from './check-edition-empty-source.mjs';
import {verifyFallbackReport} from './check-edition-fallback.mjs';

const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const validDigest = value => typeof value === 'string' && /^[0-9a-f]{64}$/.test(value);
const reviewFile = 'reviewed-nonlexical.json';
const fixedMember = /^(aliases|supplemental|thesaurus|citations|reconstruction|rhymes|sign-gloss)\.wikblb$/;

export const isAliasMember=name=>/^aliases\.wikblb(?:\.xz)?$/.test(name);
export function isReaderMember(name) {
  const logical=name.replace(/\.xz$/,'');
  return fixedMember.test(logical) || /^languages\/[0-9a-f]{64}\.wikblb$/.test(logical);
}

// The installed Reader overlays DAL1 source keys by exact spelling and kind.
// Keep only the shared alias titles and their original row ordinals, not a
// second copy of the ordinary indexes or an edition-sized set of definitions.
export function aliasOverlayKeys(index) {
  assert.equal(index.metadata.kind,'alias');
  const keys=new Map();
  for(const [ordinal,row] of index.rows.entries()){
    let group=keys.get(row.source_kind);
    if(!group)keys.set(row.source_kind,group=new Map());
    group.set(row.title,ordinal);
  }
  return keys;
}
export function aliasOverlayCollisions(keys,index) {
  const kind=index.metadata.kind, group=keys.get(kind),examples=[];
  let count=0;
  if(group)for(const [ordinal,row] of index.rows.entries()){
    const aliasOrdinal=group.get(row.title);
    if(aliasOrdinal===undefined)continue;
    ++count;
    if(examples.length<8)examples.push({title:row.title,kind,ordinal,aliasOrdinal});
  }
  return {count,examples};
}

// A shared DAL1 edge can be followed in one language but remain an alias
// page in another. Join only direct language targets, excluding one-hop
// alias-to-alias selections. Do not retain any ordinary index or record body.
export function directLanguageFollows(routes, keys) {
  const targets=new Map(),frames=[];
  for(const a of routes){
    if(a.source_kind!=='language' || a.target_kind!=='language' || keys.get('language')?.has(a.target_key))continue;
    let ordinals=targets.get(a.target_key);
    if(!ordinals)targets.set(a.target_key,ordinals=[]);
    ordinals.push(frames.length);
    frames.push(a.source_title+'\0'+a.target_title+'\0'+a.fragment);
  }
  return index=>{
    const found=[];
    const add=ordinals=>{if(ordinals)for(const ordinal of ordinals)found.push(ordinal);};
    if(index.rows.length<targets.size*Math.log2(index.rows.length+2)){
      for(const row of index.rows)add(targets.get(row.title));
    }else{
      for(const [key,ordinals] of targets)if(findRecord(index.rows,key))add(ordinals);
    }
    // The native scan visits incoming source keys in order, not target order.
    let chain=emptyKeys;
    for(const i of found.sort((a,b)=>a-b))chain=createHash('sha256').update(chain).update(frames[i]).digest();
    return [index.metadata.language,found.length,chain.toString('hex')];
  };
}

// Frame the sorted heading exactly as the native view fingerprint does. Keep
// per-view rows only while validating or localizing a mismatch; not in journals.
function languageFollowProof(rows) {
  const seen=new Set(),hash=createHash('sha256');let count=0;
  const ordered=rows.map(([heading,n,chain])=>{
    assert.ok(typeof heading==='string' && heading && heading.isWellFormed() && !heading.includes('\0') && !seen.has(heading) &&
      Number.isSafeInteger(n) && n>=0 && validDigest(chain) && (n || chain===emptyKeys.toString('hex')),
      'Invalid or duplicate language redirect view');
    seen.add(heading);return [Buffer.from(heading),n,chain];
  }).sort((a,b)=>Buffer.compare(a[0],b[0]));
  for(const [heading,n,chain] of ordered){
    hash.update('language\0').update(heading).update('\0').update(chain,'hex');count+=n;
  }
  assert.ok(Number.isSafeInteger(count),'Invalid language redirect total');
  return {count,sha256:hash.digest('hex')};
}

function differentLanguageFollows(web,native) {
  const remaining=new Map(native.map(([heading,count,sha256])=>[heading,{count,sha256}]));
  const examples=[];let headings=0;
  const record=(heading,web,native)=>{++headings;if(examples.length<8)examples.push({heading,web,native});};
  for(const [heading,count,sha256] of web){
    const expected=remaining.get(heading);
    if(!expected || expected.count!==count || expected.sha256!==sha256)record(heading,{count,sha256},expected ?? null);
    remaining.delete(heading);
  }
  for(const [heading,expected] of remaining)record(heading,null,expected);
  return {headings,examples};
}

// All direct rows already occur in the destination set. Only returned alias
// records can add identities. A shared main alias contributes its own title
// if its direct target is missing in ANY language view (not once per view).
// An alias-to-alias lookup follows exactly one hop, even when it is a cycle.
export function aliasDestinationJoin(routes, keys, members, saved) {
  const available=new Set(members.filter(([name])=>!isAliasMember(name)).map(([name])=>
    name.startsWith('languages/') ? 'language' : name.split('.')[0].replace('-','_')));
  const extras=new Set(), byKind=new Map();
  let targets=0,invalidTargets=0,firstInvalid;
  for(const [ordinal,a] of routes.entries()){
    const other=a.target_kind ? keys.get(a.target_kind)?.get(a.target_key) : undefined;
    if(other!==undefined){
      const target=routes[other];
      if(target.source_namespace!==a.target_namespace || target.source_title!==a.target_title){
        ++invalidTargets;firstInvalid??={ordinal,targetOrdinal:other};
      }else extras.add(target.source_title);
    }else if(!available.has(a.target_kind) || (a.target_kind==='language' && a.source_kind!=='language')){
      extras.add(a.source_title); // Includes external/virtual targets and neutral language selections.
    }else{
      let group=byKind.get(a.target_kind);
      if(!group)byKind.set(a.target_kind,group=new Map());
      let bucket=group.get(a.target_key);
      if(!bucket)group.set(a.target_key,bucket={bit:targets++,titles:[]});
      bucket.titles.push(a.source_title);
    }
  }
  const bytes=Math.ceil(targets/8);
  const mask=saved?.missing ? Buffer.from(saved.missing,'base64') : Buffer.alloc(bytes);
  assert.equal(mask.length,bytes,'Invalid redirect destination checkpoint');
  function miss(group,key,bucket) {
    const i=bucket.bit;
    mask[i>>>3]|=1<<(i&7);
    for(const title of bucket.titles)extras.add(title);
    group.delete(key);
  }
  if(saved)for(const group of byKind.values())for(const [key,b] of group)
    if(mask[b.bit>>>3] & (1<<(b.bit&7)))miss(group,key,b);
  const state={checkedMembers:saved?.checkedMembers ?? 0,aliasDestinations:extras.size,
    ...(invalidTargets && {invalidTargets,firstInvalid}),...(saved?.missing && {missing:saved.missing})};
  if(saved)assert.deepEqual(state,saved,'Redirect destination checkpoint disagrees with selected aliases');
  return {state,observe(index){
    const group=byKind.get(index.metadata.kind),rows=index.rows;
    if(group?.size){
      const prior=group.size;
      if(rows.length <= group.size * Math.log2(rows.length+2)){
        // Retain only target keys that occur in this member, never its entire ordinary index.
        const present=new Set();for(const r of rows)if(group.has(r.title))present.add(r.title);
        for(const [key,b] of group)if(!present.has(key))miss(group,key,b);
      }else{
        for(const [key,b] of group)if(!findRecord(rows,key))miss(group,key,b);
      }
      if(prior!==group.size)state.missing=mask.toString('base64');
    }
    ++state.checkedMembers;state.aliasDestinations=extras.size;
  }};
}

// A matching hash authenticates bytes, not their text encoding. Do not turn
// a malformed headword or path into the distinct literal U+FFFD.
function publicationJson(bytes, name, reviver) {
  if (typeof bytes !== 'string') assert.ok(isUtf8(bytes), `Invalid UTF-8 in ${name}`);
  return JSON.parse(bytes, reviver);
}

// The Writer accepts a positive signed i64 or null. Preserve its JSON
// integer lexeme: Number rounds adjacent seconds above 2^53 to the same value.
function reviveBuildTime(key, value, context) {
  if ((key === 'now_unix' || key === '') && typeof value === 'number' &&
      /^[1-9][0-9]{0,18}$/.test(context.source)) return BigInt(context.source);
  return value;
}

// The manifest and saved envelope use ordinary JSON values for the existing
// schema checks. Retain just the numeric information that JS would otherwise
// erase when comparing build options (notably nanosecond file identities).
const recipeNumberKinds=new WeakMap();
function reviveAuthority(key,value,context) {
  if(typeof value==='number' && (Number.isInteger(value)||!Number.isFinite(value))){
    const token=context.source;
    const tag=!Number.isFinite(value)?token:/[.eE]/.test(token)?'float':!Number.isSafeInteger(value)?token:null;
    if(tag!==null){
      let values=recipeNumberKinds.get(this);
      if(!values)recipeNumberKinds.set(this,values=new Map());
      values.set(key,tag);
    }
  }
  return reviveBuildTime(key,value,context);
}
function sameRecipe(a,b,root=false) {
  if(a===b)return true;
  if(!a || !b || typeof a!=='object' || typeof b!=='object' || Array.isArray(a)!==Array.isArray(b))return false;
  const keys=Object.keys(a), an=recipeNumberKinds.get(a), bn=recipeNumberKinds.get(b);
  return keys.length===Object.keys(b).length && keys.every(key=>Object.hasOwn(b,key) &&
    (root && key==='files' || an?.get(key)===bn?.get(key) && sameRecipe(a[key],b[key])));
}

function validateBuildTime(value) {
  assert.ok(value === null || (typeof value === 'bigint' && value <= 0x7fffffffffffffffn),
    'Invalid publication build time');
  return value;
}

async function requireAbsent(filename, diagnostic) {
  try {
    await lstat(filename);
  } catch (error) {
    if (error.code === 'ENOENT') return;
    throw error;
  }
  throw Error(`${diagnostic}: ${filename}`);
}

function alternateRepresentation(name) {
  if (name.endsWith('.wikblb.xz')) return name.slice(0, -3);
  if (name.endsWith('.wikblb')) return name + '.xz';
  return null;
}

function verifySourceFiles(manifest, rows, expected) {
  assert.ok(Array.isArray(rows) && rows.length, 'Publication has no source inventory');
  const names = new Set();
  for (const row of rows) {
    assert.ok(Array.isArray(row) && row.length === 5 && row[0] === manifest.edition && row[1] === manifest.date &&
      typeof row[2] === 'string' && /^[A-Za-z0-9_.-]+$/.test(row[2]) && !['.', '..'].includes(row[2]) &&
      Number.isSafeInteger(row[3]) && row[3] > 0 && typeof row[4] === 'string' && /^[0-9a-f]{40}$/.test(row[4]) &&
      !names.has(row[2]), 'Invalid publication source inventory row');
    const dated = /^([a-z0-9_-]+wiktionary)-([0-9]{8})-/.exec(row[2]) ??
      /^([A-Za-z0-9_-]+)-([0-9]{8})-pages-[A-Za-z0-9-]+\.xml(?:[.-]|$)/.exec(row[2]) ??
      /^([a-z0-9_-]*wiki[a-z]*)-([0-9]{8})-[a-z][a-z0-9_]*\.sql\.gz$/.exec(row[2]);
    assert.ok(!dated || (dated[1] === row[0] && dated[2] === row[1]),
      'Dump filename differs from the selected edition or generation');
    names.add(row[2]);
  }
  // The edition and date are constant. Unique ASCII filenames order these rows.
  const ordered = [...rows].sort((a, b) => a[2] < b[2] ? -1 : a[2] > b[2] ? 1 : 0);
  assert.equal(digest(JSON.stringify(ordered)), expected, 'Publication source inventory differs from discovery');
  return names;
}

export function reviewedXmlMember(manifest) {
  const rows=manifest.build_inputs?.files;
  if (!Array.isArray(rows)) return null;
  let member;
  for (const row of rows) {
    if (!Array.isArray(row) || row.length!==5 || typeof row[2]!=='string') return null;
    if (!row[2].endsWith('.sql.gz')) {
      if (member) return null;
      member=row;
    }
  }
  const name=manifest.edition+'-'+manifest.date+'-pages-meta-current.xml.bz2';
  if (!member || member[0]!==manifest.edition || member[1]!==manifest.date || member[2]!==name) return null;
  const census=reviewedPageCounts.single_xml_members[name];
  return census && member[3]===census.size && member[4]===census.sha1 ? census : null;
}

function verifySourceInventory(manifest, expected) {
  const rows = manifest.build_inputs?.files;
  const names = verifySourceFiles(manifest, rows, expected);
  // This checks the declared partition, not the contents of the source XML.
  const ranges = [], prefix = manifest.edition+'-'+manifest.date+'-';
  let hasPages = false;
  for (const name of names) {
    const match = /^(.*-pages-meta-current)([0-9]*)\.xml(?:-p([0-9]+)p([0-9]+))?\.bz2$/.exec(name);
    if (name.startsWith(prefix)) {
      if (match && match[1] === prefix+'pages-meta-current') hasPages = true;
    } else if (/^.+\.xml(?:(?:-p[0-9]+p[0-9]+)?\.bz2)?$/.test(name)) hasPages = true;
    if (!match) continue;
    const [,stem,part,low,high] = match;
    if ((part && names.has(stem+'.xml.bz2')) || (low !== undefined && names.has(stem+part+'.xml.bz2')))
      throw Error('Selected XML includes a complete member and its partition: '+name);
    if (low !== undefined) ranges.push([BigInt(low), BigInt(high)]);
  }
  assert.ok(hasPages, 'Publication source inventory has no current XML page input');
  ranges.sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
  let previous = -1n;
  for (const [low, high] of ranges) {
    assert.ok(low <= high && low > previous, `Invalid or overlapping selected XML page ranges: ${low}..${high}`);
    previous = high;
  }
  const review = reviewedPageCounts[expected];
  if (review) {
    assert.ok(review.edition === manifest.edition && review.date === manifest.date,
      'Reviewed page index belongs to a different source generation');
    for (const [scope,name] of [[review.source_marker_cohort,'source marker cohort'],[review.direct_noun_lists,'direct noun lists'],[review.word_class_senses,'word class senses']]) {
      if (!scope) continue;
      const current = manifest.edition+'-'+manifest.date+'-pages-meta-current.xml.bz2';
      assert.ok(rows.some(row=>row[2]===current && row[4]===scope.xml_sha1),
        'Reviewed '+name+' differs from selected XML');
    }
    if (review.main_redirect_fragments) {
      const name=prefix+'redirect.sql.gz';
      assert.ok(rows.some(r=>r[2]===name && r[4]===review.main_redirect_fragments.redirect_sql_sha1),
        'Reviewed redirect fragments differ from selected SQL');
    }
    if (Object.hasOwn(manifest,'input_pages'))
      assert.equal(manifest.input_pages,Object.values(review.namespace_rows).reduce((sum,n)=>sum+n,0),
        'Publication input pages differ from reviewed source index');
  }
  // The census is not a producer index or a Reader record count.
  const census = reviewedXmlMember(manifest);
  if (census && Object.hasOwn(manifest,'input_pages'))
    assert.equal(manifest.input_pages,census.pages,'Publication input pages differ from reviewed XML');
  return review;
}

function checkWikibaseCapture(manifest) {
  const inputs = manifest.build_inputs;
  if (!inputs || !['auxiliary_capture_sha256','auxiliary_capture_artifact_sha256'].some(key=>Object.hasOwn(inputs,key)))
    return; // Output-only legacy manifests do not attest a capture.
  const full='wikibase-entities', terms='wikibase-entity-terms';
  const outputs=inputs.auxiliary_snapshot_sha256, inventory=inputs.auxiliary_capture_artifact_sha256;
  const tables = [outputs,inputs.auxiliary_capture_sha256,inventory];
  const hasPublished = Object.hasOwn(manifest,'auxiliary_snapshot_sha256');
  if (hasPublished) tables.push(manifest.auxiliary_snapshot_sha256);
  for (const role of [full,terms]) {
    if (!tables.some(t=>t && typeof t === 'object' && Object.hasOwn(t,role))) continue;
    assert.ok(tables.every(t=>validDigest(t?.[role])), 'Incomplete Wikibase capture identity: '+role);
    if (hasPublished) assert.equal(outputs[role],manifest.auxiliary_snapshot_sha256[role],
      'Published Wikibase output differs from build inputs: '+role);
  }
  if (inventory?.[full] !== undefined && inventory?.[terms] !== undefined)
    assert.equal(inventory[full],inventory[terms],'Selected entity and term roles belong to different Wikibase captures');
}

function validAuxiliaryDigests(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    Object.entries(value).every(([role,digest])=>role && validDigest(digest));
}

function checkAuxiliaryIdentity(manifest) {
  const inputs = manifest.build_inputs, key = 'auxiliary_snapshot_sha256';
  if (!inputs) return;
  const outputs = inputs[key];
  if (Object.hasOwn(inputs,'auxiliary_capture_sha256') || Object.hasOwn(inputs,'auxiliary_capture_artifact_sha256')) {
    checkWikibaseCapture(manifest);
    const captures = inputs.auxiliary_capture_sha256, inventories = inputs.auxiliary_capture_artifact_sha256;
    assert.ok([outputs,captures,inventories].every(validAuxiliaryDigests) &&
      Object.keys(captures).length === Object.keys(inventories).length &&
      Object.keys(captures).every(role=>Object.hasOwn(inventories,role) && Object.hasOwn(outputs,role)),
      'Incomplete auxiliary capture identity');
  }
  if (Object.hasOwn(inputs,key) && Object.hasOwn(manifest,key)) {
    assert.ok(validAuxiliaryDigests(outputs),'Invalid auxiliary routing inputs');
    assert.deepEqual(outputs,manifest[key],'Published auxiliary routing inputs differ from build inputs');
  }
}

async function checkRoutingSidecars(root, manifest, files) {
  const checked = [];
  for (const [name,key] of [['.interwiki-map.sha256','interwiki_map_sha256'],
                             ['.auxiliary-snapshots.sha256.json','auxiliary_snapshot_sha256']]) {
    if (!Object.hasOwn(files,name)) continue;
    const interwiki = key === 'interwiki_map_sha256';
    const raw = await verifyPublishedFile(path.join(root,name),files[name],'Publication metadata differs',interwiki ? 65 : 64*1024);
    let selected;
    if (interwiki) {
      selected = raw.subarray(0,64).toString('latin1');
      assert.ok(raw.length === 65 && raw[64] === 10 && validDigest(selected),'Invalid interwiki routing input digest');
    } else {
      selected = publicationJson(raw,name);
      assert.ok(validAuxiliaryDigests(selected), 'Invalid auxiliary routing input inventory');
    }
    assert.deepEqual(manifest[key],selected,'Published routing inputs disagree with '+name);
    if (manifest.build_inputs && Object.hasOwn(manifest.build_inputs,key))
      assert.deepEqual(manifest.build_inputs[key],selected,'Build routing inputs disagree with '+name);
    checked.push(name);
  }
  return checked;
}

function rejectCompressionPartial(name) {
  if (name.endsWith('.wikblb.xz.part') || name==='fallback-pages.jsonl.gz.part')
    throw Error('Unfinished publication compression: '+name);
}

export function publicationInventory(bytes, edition, status, sha, sourceHash) {
  assert.equal(digest(bytes), sha, `Published manifest changed for ${edition}`);
  const manifest = publicationJson(bytes, 'complete.json', sourceHash === undefined ? reviveBuildTime : reviveAuthority);
  validateBuildTime(manifest.now_unix ?? null);
  assert.equal(manifest.edition, edition, 'Publication edition differs');
  assert.equal(manifest.status, status, 'Publication status differs');
  assert.ok(validPublicationDate(manifest.date), 'Invalid publication date');
  checkAuxiliaryIdentity(manifest);
  const sourceReview = sourceHash === undefined ? null : verifySourceInventory(manifest, sourceHash);
  const files = manifest.publication_files;
  assert.ok(files && typeof files === 'object' && !Array.isArray(files), 'Missing publication inventory');
  assert.ok(!Object.hasOwn(files, '.incomplete'), 'Unfinished publication');
  const members = [];
  for (const [name, entry] of Object.entries(files)) {
    assert.ok(!name.includes('\0') && name.split('/').every(part => part && part !== '.' && part !== '..'),
      `Invalid publication member path: ${name}`);
    rejectCompressionPartial(name);
    const alternate = alternateRepresentation(name);
    if (alternate === null) continue;
    assert.ok(!Object.hasOwn(files, alternate), `Publication declares both dictionary representations: ${name} and ${alternate}`);
    members.push([name, entry]);
  }
  assert.equal(manifest.blobs, members.length, 'Publication blob count differs');
  assert.equal(status, members.length ? 'built' : 'empty', 'Publication blob count contradicts status');
  return {manifest, files, members, sourceReview};
}

export function publicationMembers(bytes, edition, status, sha) {
  return publicationInventory(bytes, edition, status, sha).members;
}

const roleDetails = '.native-tool-roles.json.gz';
const writerIdentityFiles = new Set(['.build-inputs.json', '.build-now-unix.json',
  '.interwiki-map.sha256', '.auxiliary-snapshots.sha256.json', roleDetails]);

async function checkReaderDirectory(directory, prefix, files, status) {
  const entries = await readdir(directory, {withFileTypes:true});
  for (const entry of entries) {
    const name = entry.name;
    const member = prefix + name;
    rejectCompressionPartial(member);
    if (Object.hasOwn(files, member)) {
      assert.ok(entry.isFile(), `Expected regular publication file: ${member}`);
      continue;
    }
    if (writerIdentityFiles.has(member)) throw Error('Unlisted Writer identity file: '+member);
    const alternate = alternateRepresentation(member);
    if (alternate === null) continue;
    if (Object.hasOwn(files, alternate)) throw Error(`Unlisted dictionary representation: ${path.join(directory, name)}`);
    if (status === 'empty') throw Error(`Empty publication contains a dictionary member: ${path.join(directory, name)}`);
    throw Error(`Unlisted dictionary member: ${member}`);
  }
  return entries.map(entry => entry.name);
}

function checkEmptyCatalog(names, files) {
  if (!Object.hasOwn(files, 'languages.tsv')) {
    assert.ok(!names.includes('languages.tsv'), 'Empty publication has an unlisted language catalog');
    return;
  }
  // The metadata hash check below binds the actual file to this descriptor.
  const entry = files['languages.tsv'];
  assert.ok(['heading', 'heading\n'].some(header => entry?.size === header.length && entry.sha256 === digest(header)),
    'Empty publication requires a header-only language catalog');
}

// The native catalogue uses literal LF as its only separator. Hash each
// original UTF-8 heading, preserving any BOM, CR, spaces or combining marks.
export function checkLanguageMembers(bytes, members) {
  const remaining = new Set();
  for (const [name] of members)
    if (name.startsWith('languages/')) remaining.add(name.replace(/\.xz$/, ''));
  let offset = 0, previous;
  do {
    const lf = bytes.indexOf(10, offset);
    const end = lf === -1 ? bytes.length : lf;
    const field = bytes.subarray(offset, end);
    if (offset === 0) {
      assert.ok(field.equals(Buffer.from('heading')), 'Invalid authenticated language inventory');
    } else {
      assert.ok(field.length && isUtf8(field), 'Invalid authenticated language inventory');
      assert.ok(!previous || Buffer.compare(previous,field) < 0, 'Invalid authenticated language inventory: headings not in strict UTF-8 order');
      previous = field;
      const name = 'languages/' + digest(field) + '.wikblb';
      assert.ok(remaining.delete(name), `Language catalog and publication members differ: missing or repeated ${name}`);
    }
    offset = end + 1;
  } while (offset < bytes.length);
  if (remaining.size)
    throw Error(`Language catalog and publication members differ: unselected ${remaining.values().next().value}`);
}

export async function readPublicationManifest(root) {
  const file = await open(path.join(root, 'complete.json'), constants.O_RDONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
  try {
    assert.ok((await file.stat()).isFile(), 'Expected regular publication file: complete.json');
    return await file.readFile();
  } finally {
    await file.close();
  }
}

async function memberFilename(root, name) {
  assert.ok(!name.includes('\0') && !path.isAbsolute(name) && name.split('/').every(part => part && part !== '.' && part !== '..'),
    'Invalid publication member path');
  const physicalRoot = await realpath(root);
  const filename = path.join(physicalRoot, name);
  const parent = path.dirname(filename);
  if (parent !== physicalRoot) assert.equal(await realpath(parent), parent, `Linked publication path: ${name}`);
  return filename;
}

// File stamps are local to one invocation. A checkpoint is never a source
// of these identities: its credited members must first pass their SHA checks.
async function memberStamp(filename) {
  const st = await lstat(filename, {bigint:true});
  assert.ok(st.isFile(), `Expected regular publication file: ${filename}`);
  return [st.dev,st.ino,st.size,st.mtimeNs,st.ctimeNs].join(':');
}

async function observeMember(root, name, stamps, read) {
  const filename = await memberFilename(root, name);
  const before = await memberStamp(filename);
  if (stamps?.has(name)) assert.equal(stamps.get(name), before, `Credited publication member changed: ${name}`);
  const result = await read(filename);
  if (stamps) {
    // Resolve the named path again, not just the file that was already open.
    assert.equal(await memberStamp(await memberFilename(root, name)), before, `Credited publication member changed: ${name}`);
    stamps.set(name, before);
  }
  return result;
}

// Hash the same file-backed Blob that the index and range reader will use.
async function verifiedBlob(filename, name, expected) {
  const blob = await openAsBlob(filename);
  assert.equal(blob.size, expected?.size, `Publication member size differs: ${name}`);
  const hash = createHash('sha256');
  for await (const chunk of blob.stream()) hash.update(chunk);
  assert.equal(hash.digest('hex'), expected.sha256, `Publication member digest differs: ${name}`);
  return blob;
}

export async function verifiedPublicationBlob(root, name, expected, stamps) {
  return observeMember(root, name, stamps, async filename => {
    const blob = await verifiedBlob(filename, name, expected);
    storageIsXz(new Uint8Array(await blob.slice(0,8).arrayBuffer()), name);
    return blob;
  });
}

export async function openPublicationIndex(root, name, expected, stamps, excludedTitles, onAlias) {
  return observeMember(root, name, stamps, async filename => {
    const source = await openSource(await verifiedBlob(filename, name, expected), name);
    const index = await buildIndex(source, {publication:true,onAlias});
    const logical = name.replace(/\.xz$/, '');
    if (logical.startsWith('languages/') || fixedMember.test(logical)) {
      const prefix = index.metadata.kind === 'language' ? 'languages/' : '';
      assert.equal(logical, prefix + publicationMemberStem(index.metadata) + '.wikblb',
        `Publication member does not match its compiled header: ${name}`);
    }
    // Reviewed exclusions are ns0 source identities, never destinations or feature keys.
    const kind = index.metadata.kind;
    if (excludedTitles?.size && (kind === 'language' || kind === 'alias')) {
      for (const row of index.rows) {
        if (kind === 'alias' && row.source_kind !== 'language') continue;
        const title = kind === 'alias' ? row.source_title : row.title;
        if (excludedTitles.has(title)) throw Error(`Reviewed exclusion is a main search source in ${name}: ${JSON.stringify(title)}`);
      }
    }
    return {source, index};
  });
}

// Bind the compact role record to the same bounded encoded and decoded bytes
// as the Writer. Paths inside the record are identity data, not files to open.
async function verifyCompactRoles(root, recipe, files) {
  const ref = recipe.native_tool_roles_details, pin = files[roleDetails];
  assert.ok(Object.hasOwn(files,'.build-inputs.json') && pin && ref && typeof ref === 'object' && !Array.isArray(ref),
    'Unbound native role detail publication member');
  const limit = 64*1024*1024, kinds = recipeNumberKinds.get(ref);
  assert.ok(Object.keys(ref).length === 6 && ref.member === roleDetails && ref.version === 1 &&
    !kinds?.has('version') && ['size','decoded_size'].every(k=>Number.isSafeInteger(ref[k]) && !kinds?.has(k) &&
    ref[k] > 0 && ref[k] <= limit) && validDigest(ref.sha256) && validDigest(ref.decoded_sha256),
    'Invalid native role detail reference');
  assert.ok(pin.size === ref.size && pin.sha256 === ref.sha256 && Object.keys(pin).length === 2 &&
    !recipeNumberKinds.get(pin)?.has('size'), 'Unbound native role detail publication member');
  const encoded = await verifyPublishedFile(path.join(root,roleDetails),pin,'Native role detail member differs',limit);
  let decoded;
  try { decoded = gunzipSync(encoded,{maxOutputLength:ref.decoded_size}); }
  catch (cause) { throw Error('Invalid native role detail encoding or length',{cause}); }
  assert.ok(decoded.length === ref.decoded_size && digest(decoded) === ref.decoded_sha256,'Native role detail decoded identity differs');
  const roles = publicationJson(decoded,roleDetails,reviveAuthority);
  const object = row=>row !== null && typeof row === 'object' && !Array.isArray(row);
  assert.ok(object(roles),'Invalid native role detail record');
  for (const row of Object.values(roles)) {
    assert.ok(object(row),'Invalid native role detail record');
    delete row.source_paths;
    delete row.source_payload_files;
  }
  assert.ok(sameRecipe(roles,recipe.native_tool_roles),'Native role detail summary differs');
}

// Older layout selections may inventory only blobs. Authenticate each declared
// catalogue and coverage report alongside the independently checked payloads.
export async function verifyPublicationMetadata(root, edition, status, sha, sourceHash, options) {
  const evidence = await verifyPublicationEvidence(root, edition, status, sha, sourceHash, options);
  return evidence.verifiedMetadata;
}

export async function verifyPublicationEvidence(root, edition, status, sha, sourceHash, options = {}) {
  // Preserve callers requesting the source-page counts with the original boolean.
  const {includePageCounts, includeExcludedTitles, memberStamps} = typeof options === 'boolean' ? {includePageCounts:options} : options;
  await requireAbsent(path.join(root, '.incomplete'), 'Unfinished publication');
  const bytes = await readPublicationManifest(root);
  const {manifest, files, members, sourceReview} = publicationInventory(bytes, edition, status, sha, sourceHash);
  const pageReport = 'page-coverage.json';
  const claimsPageCount = Object.hasOwn(manifest, 'input_pages') || Object.hasOwn(manifest, 'page_coverage_report');
  if (claimsPageCount) {
    assert.ok(Number.isSafeInteger(manifest.input_pages) && manifest.input_pages >= 0 && Object.hasOwn(files, pageReport) &&
      (!Object.hasOwn(manifest, 'page_coverage_report') || manifest.page_coverage_report === pageReport),
      'Publication has no matching whole-edition page coverage');
  }
  const namespaceReport = 'namespace-coverage.json';
  const claimsDispositions = Object.hasOwn(manifest, 'namespace_coverage_report') || Object.hasOwn(manifest, 'namespace_coverage_totals');
  if (claimsDispositions) {
    assert.ok(manifest.namespace_coverage_report === namespaceReport && Object.hasOwn(files, namespaceReport) &&
      manifest.namespace_coverage_totals && typeof manifest.namespace_coverage_totals === 'object' &&
      !Array.isArray(manifest.namespace_coverage_totals), 'Missing publication namespace coverage');
  }
  const names = await checkReaderDirectory(root, '', files, status);
  if (!claimsDispositions)
    assert.ok(!names.includes(reviewFile) && !Object.hasOwn(files, reviewFile) &&
      manifest.build_inputs?.reviewed_nonlexical_sha256 == null && manifest.build_inputs?.reviewed_nonlexical_source_review_sha256 == null,
      'Reviewed publication requires namespace coverage');
  if (names.includes('languages')) {
    const directory = path.join(root, 'languages');
    assert.ok((await lstat(directory)).isDirectory(), `Invalid language directory: ${directory}`);
    await checkReaderDirectory(directory, 'languages/', files, status);
  }
  if (status === 'empty') checkEmptyCatalog(names, files);
  const declared = ['languages.tsv', 'page-coverage.json', 'namespace-coverage.json'].filter(name => Object.hasOwn(files, name));
  const evidence = {verifiedMetadata:[...declared, ...await checkRoutingSidecars(root,manifest,files)]};
  const clock = '.build-now-unix.json';
  if (Object.hasOwn(files, clock)) {
    const raw = await verifyPublishedFile(path.join(root,clock),files[clock],'Publication metadata differs',64);
    const recorded = validateBuildTime(publicationJson(raw,clock,reviveBuildTime));
    assert.equal(recorded,manifest.now_unix ?? null,'Publication build time differs from the stored expansion clock');
    evidence.verifiedMetadata.push(clock);
  }
  const envelope = '.build-inputs.json';
  if (sourceHash !== undefined && Object.hasOwn(files,envelope)) {
    const saved = await verifyPublishedFile(path.join(root,envelope),files[envelope],'Publication metadata differs',64*1024*1024);
    const identity = publicationJson(saved,envelope,reviveAuthority);
    verifySourceFiles(manifest,identity?.files,sourceHash);
    for (const key of ['source','zig_sha256']) {
      if (Object.hasOwn(identity,key) || Object.hasOwn(manifest.build_inputs,key))
        assert.ok(validDigest(identity[key]) && identity[key] === manifest.build_inputs[key],
          'Saved compiler identity differs from publication: '+key);
    }
    for (const key of ['interwiki_map_sha256','auxiliary_snapshot_sha256']) {
      if (!Object.hasOwn(identity,key) && !Object.hasOwn(manifest.build_inputs,key)) continue;
      const value = identity[key], message = 'Saved routing inputs differ from publication: '+key;
      assert.ok(Object.hasOwn(identity,key) && Object.hasOwn(manifest.build_inputs,key) &&
        (key === 'auxiliary_snapshot_sha256' ? validAuxiliaryDigests(value) : value === null || validDigest(value)), message);
      assert.deepEqual(value,manifest.build_inputs[key],message);
    }
    assert.ok(sameRecipe(identity,manifest.build_inputs,true),'Saved execution recipe differs from publication');
    evidence.verifiedMetadata.push(envelope);
  }
  if (sourceHash !== undefined && (Object.hasOwn(manifest.build_inputs,'native_tool_roles_details') ||
      Object.hasOwn(files,roleDetails))) {
    await verifyCompactRoles(root,manifest.build_inputs,files);
    evidence.verifiedMetadata.push(roleDetails);
  }
  const xmlCensus = reviewedXmlMember(manifest);
  if (includePageCounts && sourceHash!==undefined && xmlCensus?.lexical_review_inventory)
    evidence.lexicalReviewInventory=xmlCensus.lexical_review_inventory;
  if (includePageCounts && claimsPageCount) {
    evidence.pageCounts = {inputPages:manifest.input_pages};
    if (sourceHash !== undefined) {
      const name = `${edition}-${manifest.date}-page.sql.gz`;
      const selected = manifest.build_inputs.files.find(row => row[2] === name);
      if (selected) evidence.pageCounts.pageSqlSha1 = selected[4];
      const redirects=manifest.build_inputs.files.find(row=>row[2]===edition+'-'+manifest.date+'-redirect.sql.gz');
      if (redirects) evidence.pageCounts.redirectSqlSha1=redirects[4];
      if (xmlCensus) evidence.pageCounts.reviewedXmlCensus = xmlCensus;
      const prefix = edition+'-'+manifest.date+'-';
      const xml = manifest.build_inputs.files.filter(([, , filename]) => filename.startsWith(prefix) &&
        /^pages-meta-current[0-9]*\.xml(?:-p[0-9]+p[0-9]+)?\.bz2$/.test(filename.slice(prefix.length)));
      if (xml.length) evidence.pageCounts.xmlMemberSha1 = Object.fromEntries(xml.map(row=>[row[2],row[4]]));
      if(status==='empty' && xml.length===1){
        const [,,name,bytes,sha1]=xml[0];
        evidence.pageCounts.singleEmptyXml={name,bytes,sha1};
      }
    }
  }
  let namespaces, excludedTitles, coverageIndexSha;
  for (const name of declared) {
    const filename = path.join(root, name);
    const catalog = name === 'languages.tsv' && status === 'built';
    const coverage = name === pageReport && claimsPageCount;
    const dispositions = name === namespaceReport && claimsDispositions;
    const limit = catalog ? 16 * 1024 * 1024 : coverage ? 64 * 1024 : dispositions ? 8 * 1024 * 1024 : 0;
    const bytes = await verifyPublishedFile(filename, files[name], 'Publication metadata differs', limit);
    if (catalog) checkLanguageMembers(bytes, members);
    if (coverage) {
      const report=publicationJson(bytes,name);
      coverageIndexSha = checkWholePageCoverage(report, manifest.input_pages);
      if (Object.hasOwn(report,'reviewed_text_ranges')) {
        assert.ok(coverageIndexSha,'Missing index digest for reviewed text ranges');
        evidence.producerIndexTextRanges=checkedTextRanges(report.reviewed_text_ranges,xmlCensus);
        assert.equal(report.pages_seen,xmlCensus.pages,'Published index count differs from reviewed XML');
      }
      if (includePageCounts && coverageIndexSha) evidence.pageCounts.producerIndexSha256 = coverageIndexSha;
    }
    if (dispositions) {
      const report = publicationJson(bytes, name);
      evidence.namespaceCoverageTotals = checkNamespaceDispositions(report, manifest);
      namespaces = report.namespaces;
      if (includePageCounts || sourceReview || xmlCensus) {
        const observed = Object.fromEntries(report.namespaces.map(row => [row.id, row.input_rows]));
        if (includePageCounts) {
          evidence.pageCounts.namespaceRows = observed;
          if (report.registry_sha256 != null) evidence.pageCounts.namespaceRegistrySha256 = report.registry_sha256;
          evidence.pageCounts.dispositions = report.namespaces; // in-process input to the source-bound native summary check
        }
        if (sourceReview) compareNamespaceRows(observed, sourceReview.namespace_rows, 'reviewed source index');
        if (xmlCensus) compareNamespaceRows(observed,xmlCensus.namespace_rows,'reviewed XML');
      }
      if (sourceReview) {
        if (sourceReview.redirect_rows)
          evidence.reviewedSourceRedirectBounds = sourceRedirectBounds(report.namespaces,sourceReview.redirect_rows,'reviewed source index');
        for (const row of report.namespaces) {
          const unavailable = row.kind === null ? 0 : (sourceReview.rows_without_source[row.id] ?? 0);
          assert.equal(row.source_unavailable_rows, unavailable, `Namespace ${row.id} source availability differs from reviewed source index`);
        }
      }
      if (xmlCensus) {
        evidence.reviewedXmlRedirectBounds = sourceRedirectBounds(namespaces,xmlCensus.redirect_rows,'reviewed XML');
        checkMainSourceAvailability(xmlCensus,namespaces.find(row=>row.id===0)?.source_unavailable_rows??0);
      }
      if (Object.hasOwn(evidence.namespaceCoverageTotals, 'alias_pages')) {
        // Each completed fixed-kind page produces one record. Language pages
        // can produce records for multiple headings. Redirects live in aliases.
        const expected = {alias:evidence.namespaceCoverageTotals.alias_pages};
        const aliases = {};
        for (const row of report.namespaces) {
          if (row.kind !== null)
            expected[row.kind] = (expected[row.kind] ?? 0) + row.expanded_pages + row.fallback_pages - row.alias_pages;
          if (row.alias_pages) countAliasSource(aliases, row.id, row.kind, row.alias_pages);
        }
        evidence.expectedNamespaceRecords = expected;
        evidence.expectedAliasSources = aliases;
      } else {
        evidence.legacyNamespacePages = Object.fromEntries(report.namespaces.filter(row => row.kind !== null)
          .map(row => [row.id + '/' + row.kind, row.expanded_pages + row.fallback_pages]));
      }
      if (report.version === 2) {
        const raw = await verifyPublishedFile(path.join(root, reviewFile), files[reviewFile],
          'Review metadata differs from publication', 8 * 1024 * 1024);
        const execution = publicationJson(raw, reviewFile);
        excludedTitles = checkExecutionReview(execution, report, manifest);
        const archived=datedEmptyArchive(evidence.pageCounts?.singleEmptyXml);
        if(archived)evidence.pageCounts.emptyRevisionsMatch=reviewedEmptyRevisions(archived,execution.rows);
        if (coverageIndexSha !== undefined)
          assert.equal(execution.page_index_sha256, coverageIndexSha, 'Reviewed page index differs from whole-edition coverage');
        if (includeExcludedTitles) evidence.excludedTitles = excludedTitles;
        if (includePageCounts) evidence.pageCounts.reviewedExclusions = {
          pages:execution.rows.length,review_sha256:files[reviewFile].sha256};
        evidence.verifiedMetadata.push(reviewFile);
      } else {
        assert.ok(!names.includes(reviewFile) && !Object.hasOwn(files, reviewFile) &&
          manifest.build_inputs?.reviewed_nonlexical_sha256 == null && manifest.build_inputs?.reviewed_nonlexical_source_review_sha256 == null &&
          !Object.hasOwn(report, 'reviewed_nonlexical_sha256') && !Object.hasOwn(report, 'reviewed_nonlexical_page_ids'),
          'Unexpected reviewed publication');
      }
    }
  }
  const fallback = await verifyFallbackReport(root, manifest, names, namespaces, sha, memberStamps, sourceReview, excludedTitles);
  if (fallback) {
    evidence.verifiedMetadata.push(fallback.name);
    if (fallback.compilerErrors) evidence.compilerFallbackErrors = fallback.compilerErrors;
    if (includePageCounts) {
      evidence.pageCounts ??= {};
      evidence.pageCounts.fallbackPages = {pages:manifest.fallback_pages, report_sha256:files[fallback.name].sha256};
    }
  }
  // The Writer also seals compile plans and may declare metadata for which this
  // Reader has no semantic check. Authenticate those bytes without interpreting
  // them or counting them as Reader payloads. A source digest is not required
  // to verify file integrity (nor does file integrity attest the source recipe).
  const checked = new Set(evidence.verifiedMetadata);
  for (const [name, expected] of Object.entries(files)) {
    if (checked.has(name) || alternateRepresentation(name) !== null) continue;
    await observeMember(root, name, memberStamps, filename =>
      verifyPublishedFile(filename, expected, 'Publication metadata differs'));
    evidence.verifiedMetadata.push(name);
  }
  for (const [name] of members) {
    const parent = path.posix.dirname(name);
    if (parent !== '.' && parent !== 'languages') {
      try {
        const filename = await memberFilename(root, name);
        await requireAbsent(alternateRepresentation(filename), 'Unlisted dictionary representation');
        assert.ok((await lstat(filename)).isFile(), `Expected regular publication file: ${name}`);
      } catch (error) {
        if (error.code !== 'ENOENT') throw error; // Missing payloads are reported by the member scan.
      }
    }
  }
  if (memberStamps) for (const [name, stamp] of memberStamps) {
    assert.ok(Object.hasOwn(files, name), `Credited member outside selected generation: ${name}`);
    assert.equal(await memberStamp(await memberFilename(root, name)), stamp, `Credited publication member changed: ${name}`);
  }
  await requireAbsent(path.join(root, '.incomplete'), 'Unfinished publication');
  if (sourceReview && claimsPageCount)
    evidence.sourcePageCoverage = {pageIndexSha256:sourceReview.page_index_sha256, inputPages:manifest.input_pages,
      namespacesChecked:claimsDispositions};
  return evidence;
}

// The sealed build's comparison, not a new range scan by this Web consumer.
function checkedTextRanges(ranges,xml) {
  const expected=xml?.original_text_ranges;
  assert.ok(expected && ranges && typeof ranges==='object' && Object.keys(ranges).length===1,
    'Missing or ambiguous reviewed XML text range receipt');
  const [mode]=Object.keys(ranges);
  assert.ok((mode==='absolute_sum256'||mode==='shape_sum256') && ranges[mode]===expected[mode],
    'Producer text ranges differ from reviewed XML');
  return {...ranges};
}

function checkWholePageCoverage(report, inputPages) {
  assert.ok(report?.version === 1 && report.start_page === 0 && report.index_byte_offset === 0 &&
    report.requested_limit === null, 'Invalid whole-edition page selection');
  assert.ok(report.pages_seen === inputPages && report.expected_input_pages === inputPages &&
    (!Object.hasOwn(report, 'page_index_rows') || report.page_index_rows === inputPages),
    'Incomplete whole-edition page coverage');
  assert.ok(['device_major','device_minor','inode','size','mtime_ns'].every(
    key => Number.isInteger(report.page_index_identity?.[key])), 'Invalid page index identity');
  if (Object.hasOwn(report, 'page_index_sha256')) {
    assert.ok(validDigest(report.page_index_sha256), 'Invalid page index digest');
    return report.page_index_sha256;
  }
}

function checkExecutionReview(record, report, manifest) {
  const inputs = manifest.build_inputs;
  assert.ok(record?.schema === 'wikidict.reviewed-nonlexical.v1' && Object.keys(record).length === 8 &&
    record.wiki === manifest.edition && record.date === manifest.date &&
    validDigest(record.namespace_registry_sha256) && record.namespace_registry_sha256 === report.registry_sha256 &&
    validDigest(record.source_review_sha256) && record.source_review_sha256 === inputs.reviewed_nonlexical_source_review_sha256 &&
    validDigest(record.dump_sha256) && validDigest(record.page_index_sha256) &&
    Array.isArray(inputs.files) && inputs.files.length > 0 &&
    inputs.files.every(row => Array.isArray(row) && row[0] === record.wiki && row[1] === record.date) &&
    Array.isArray(record.rows) && record.rows.length > 0 && record.rows.length <= 4096, 'Invalid execution review');
  const titles = new Set(), remaining = new Set(report.reviewed_nonlexical_page_ids);
  for (const row of record.rows) {
    assert.ok(row?.namespace === 0 && Object.keys(row).length === 5 &&
      Number.isSafeInteger(row.page_id) && row.page_id > 0 && Number.isSafeInteger(row.revision_id) && row.revision_id > 0 &&
      typeof row.title === 'string' && row.title.length > 0 && validDigest(row.decoded_source_sha256), 'Invalid reviewed row');
    assert.ok(!titles.has(row.title) && !/[\t\r\n]/u.test(row.title),'Invalid reviewed title');
    titles.add(row.title);
    assert.ok(remaining.delete(row.page_id), 'Reviewed coverage IDs differ from execution');
  }
  assert.equal(remaining.size, 0, 'Reviewed coverage IDs differ from execution');
  return titles;
}

function checkNamespaceInputs(report, totals, manifest) {
  const registry = report.registry_sha256;
  const site = report.site_info_sha256;
  const usesSite = totals.site_metadata_rows > 0;
  if (registry != null) assert.ok(validDigest(registry), 'Invalid namespace registry digest');
  if (usesSite) assert.ok(validDigest(site), 'Missing site metadata coverage digest');
  else assert.ok(site == null, 'Unused site metadata authority');
  for (const source of [manifest, Object.hasOwn(manifest, 'build_inputs') ? manifest.build_inputs : {}]) {
    assert.ok(source && typeof source === 'object' && !Array.isArray(source), 'Invalid publication build inputs');
    if (!Object.hasOwn(source, 'auxiliary_snapshot_sha256')) continue;
    const pins = source.auxiliary_snapshot_sha256;
    assert.ok(pins && typeof pins === 'object' && !Array.isArray(pins), 'Invalid publication auxiliary snapshot hashes');
    if (Object.hasOwn(pins, 'namespace-registry'))
      assert.ok(registry != null && pins['namespace-registry'] === registry, 'Namespace coverage registry mismatch');
    if (usesSite && Object.hasOwn(pins, 'site-info'))
      assert.equal(pins['site-info'], site, 'Site metadata coverage authority differs');
  }
}

function checkMainSourceAvailability(census,unavailable) {
  const limit=(census.namespace_rows[0]??0)-census.verified_main_wikitext_pages;
  assert.ok(unavailable<=limit,`Published main source availability differs from reviewed XML: at most ${limit} unavailable, got ${unavailable}`);
}

function sourceRedirectBounds(rows, redirects, source, absentRedirects) {
  const bounds = {};
  for (const row of rows) {
    if (row.kind === null) continue;
    let n = redirects[row.id] ?? 0, eligible = row.input_rows;
    if (absentRedirects !== undefined) {
      n -= absentRedirects[row.id] ?? 0;
      eligible -= row.source_unavailable_rows;
    }
    const done = row.expanded_pages + row.fallback_pages;
    // At most one nonredirect is itself the canonical homepage. Other
    // metadata rows require redirect sources not available to output aliases.
    const siteRedirects = Math.max(0, (row.site_metadata_rows ?? 0) - 1);
    assert.ok(siteRedirects <= n, `Namespace ${row.id} site metadata exceeds redirects in ${source}`);
    const lo = Math.max(0, done - (eligible - n)), hi = Math.min(done,n-siteRedirects);
    if (row.alias_pages !== undefined)
      assert.ok(row.alias_pages >= lo && row.alias_pages <= hi,
        `Namespace ${row.id} redirect count differs from ${source}: expected ${lo}..${hi}, got ${row.alias_pages}`);
    bounds[row.id+'/'+row.kind] = [lo,hi];
  }
  return bounds;
}

function compareNamespaceRows(observed, expected, source) {
  for (const ns of new Set([...Object.keys(expected), ...Object.keys(observed)]))
    assert.equal(observed[ns] ?? 0, expected[ns] ?? 0, `Namespace ${ns} differs from ${source}`);
}

function checkNamespaceDispositions(report, manifest) {
  const natural = value => Number.isSafeInteger(value) && value >= 0;
  assert.ok([1, 2].includes(report?.version) && Array.isArray(report.namespaces), 'Invalid namespace coverage');
  const rows = report.namespaces;
  assert.ok(rows.every(row => row && typeof row === 'object' && !Array.isArray(row)), 'Invalid namespace coverage row');
  const counters = ['input_rows','compile_only_rows','source_unavailable_rows','dispatched_rows','expanded_pages','fallback_pages','duplicate_rows'];
  if (report.version === 2) counters.push('reviewed_nonlexical_rows');
  else assert.ok(rows.every(row => !Object.hasOwn(row, 'reviewed_nonlexical_rows')), 'Unexpected reviewed coverage');
  for (const key of ['alias_pages','site_metadata_rows']) {
    if (rows.some(row => Object.hasOwn(row, key))) {
      assert.ok(rows.every(row => Object.hasOwn(row, key)), 'Mixed namespace coverage schema');
      counters.push(key);
    }
  }
  const totals = Object.fromEntries(counters.map(key => [key, 0]));
  const ids = new Set();
  for (const row of rows) {
    const {id, name, kind} = row;
    assert.ok(natural(id) && id < 2**32 && !ids.has(id) && typeof name === 'string', 'Invalid namespace coverage identity');
    ids.add(id);
    assert.ok([null,'language','supplemental','citations','rhymes','sign_gloss','thesaurus','reconstruction'].includes(kind) &&
      (kind === 'language') === (id === 0) && (id === 0) === (name === ''), 'Invalid namespace coverage routing');
    for (const key of counters) {
      assert.ok(natural(row[key]) && natural(totals[key] + row[key]), 'Invalid namespace coverage counter');
      totals[key] += row[key];
    }
    const completed = row.expanded_pages + row.fallback_pages;
    const excluded = (row.site_metadata_rows ?? 0) + (row.reviewed_nonlexical_rows ?? 0);
    assert.ok(row.input_rows === row.compile_only_rows + row.source_unavailable_rows + excluded + row.dispatched_rows &&
      row.dispatched_rows === completed + row.duplicate_rows, 'Incomplete namespace coverage');
    assert.ok(row.compile_only_rows === (kind === null ? row.input_rows : 0) && (!excluded || id === 0) &&
      (row.alias_pages ?? 0) <= completed, 'Invalid namespace coverage disposition');
  }
  assert.equal(totals.input_rows, manifest.input_pages, 'Namespace coverage does not match selected rows');
  checkNamespaceInputs(report, totals, manifest);
  if (report.version === 2) {
    const hash = report.reviewed_nonlexical_sha256;
    assert.ok(validDigest(hash) &&
      hash === manifest.build_inputs?.reviewed_nonlexical_sha256 &&
      hash === manifest.publication_files[reviewFile]?.sha256, 'Reviewed namespace coverage identity differs');
    const ids = report.reviewed_nonlexical_page_ids;
    assert.ok(Array.isArray(ids) && ids.length === totals.reviewed_nonlexical_rows &&
      ids.every((id, i) => natural(id) && id > 0 && (!i || ids[i-1] < id)), 'Reviewed namespace coverage page IDs differ');
  }
  assert.deepEqual(totals, manifest.namespace_coverage_totals, 'Namespace totals differ from publication');
  if (Object.hasOwn(manifest, 'fallback_pages'))
    assert.equal(totals.fallback_pages, manifest.fallback_pages, 'Namespace fallback total differs from publication');
  return totals;
}

async function verifyPublishedFile(filename, expected, diagnostic, retainLimit = 0, member) {
  const file = await open(filename, constants.O_RDONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
  try {
    const info = await file.stat();
    assert.ok(info.isFile() && info.size === expected?.size, `${diagnostic}: ${filename}`);
    if (retainLimit) assert.ok(info.size <= retainLimit, `Publication metadata exceeds size limit: ${filename}`);
    // A resumed reader must not credit an older index that sniffed a different
    // representation. Retain only the fixed header from the same hashed stream.
    const bytes = retainLimit ? Buffer.allocUnsafe(info.size) : member ? Buffer.alloc(Math.min(info.size,8)) : null;
    let offset = 0;
    const hash = createHash('sha256');
    for await (const chunk of file.createReadStream()) {
      assert.ok(chunk.length <= info.size - offset, `${diagnostic}: ${filename}`);
      hash.update(chunk);
      if (bytes && offset < bytes.length) chunk.copy(bytes, offset);
      offset += chunk.length;
    }
    assert.equal(hash.digest('hex'), expected.sha256, `${diagnostic}: ${filename}`);
    assert.equal(offset, info.size, `${diagnostic}: ${filename}`);
    if (member) storageIsXz(bytes, member);
    if (retainLimit) return bytes;
  } finally {
    await file.close();
  }
}

export async function verifyCreditedMembers(root, members, names, nextMember, activeMember, stamps) {
  assert.ok(Number.isSafeInteger(nextMember) && nextMember >= 0 && nextMember <= members.length,
    'Invalid resume member position');
  if (activeMember) {
    assert.equal(members[nextMember]?.[0], activeMember.member, 'Active member differs from selected inventory');
    assert.ok(names.has(activeMember.member), 'Active member missing from committed progress');
  }
  const end = nextMember + (activeMember ? 1 : 0);
  let verified = 0;
  for (let i = 0; i < end; ++i) {
    const [name, expected] = members[i];
    if (!names.has(name)) continue; // An index failure produced no row credit.
    await observeMember(root, name, stamps, filename => verifyPublishedFile(filename, expected, 'Credited publication member differs', 0, name));
    ++verified;
  }
  assert.equal(verified, names.size, 'Progress names a member outside the committed inventory prefix');
}

function checkCensusRows(rows, total, source) {
  assert.ok(rows && typeof rows === 'object' && !Array.isArray(rows) && Object.entries(rows).every(([ns,n]) =>
    /^(0|[1-9][0-9]*)$/.test(ns) && Number(ns) < 2**32 && Number.isSafeInteger(n) && n > 0) &&
    Object.values(rows).reduce((sum,n)=>sum+n,0) === total, `Invalid native ${source} namespace counts`);
}

function validRowSubset(counts, rows) {
  return counts && typeof counts === 'object' && !Array.isArray(counts) && Object.entries(counts).every(([ns,n]) =>
    Object.hasOwn(rows,ns) && Number.isSafeInteger(n) && n > 0 && n <= rows[ns]);
}

function bothDeclaredHashesMatch(w) {
  if(!w || typeof w.observed!=='string' || !/^[0-9a-f]{40}$/.test(w.observed))return false;
  const measured=BigInt('0x'+w.observed).toString(36);
  return [w.slot,w.revision].every(h=>typeof h==='string' && /^[0-9a-z]{1,31}$/.test(h) &&
    h.replace(/^0+(?=.)/,'')===measured);
}

// The inventory selects a generation. Only the Reader itself can attest which
// generation it scanned. Older tables may contain a count without that evidence.
export async function nativeScan(row, selectedSha, directory, sourceHash, namespaceTotals, pageCounts, lexicalInventory=pageCounts?.reviewedXmlCensus?.lexical_review_inventory) {
  if (!row) return {nativeComparison: 'no-reader-row'};
  if (row.sha !== selectedSha) return {nativeComparison: 'different-selection'};
  if (!row.summary || row.summary === '-') return {nativeComparison: 'no-scan-summary'};
  assert.match(row.summarySha ?? '', /^[0-9a-f]{64}$/, 'Invalid Reader summary digest');
  const bytes = await readFile(path.resolve(directory, row.summary));
  assert.equal(digest(bytes), row.summarySha, 'Reader summary changed');
  const report = publicationJson(bytes, row.summary);
  if (report.scan_complete !== true || !['passed', 'failed'].includes(report.status)) {
    const incomplete={nativeComparison:'incomplete-native-scan'},p=report.attempted_xml_revision;
    // Identify what was being read, not the unread tail of that file. Never
    // grant positive Reader or XML coverage from a failure diagnostic.
    if(report.status==='error' && report.scan_complete===false && p && sourceHash!==undefined &&
      p.selected_manifest_sha256===selectedSha && p.selected_inventory_sha256===sourceHash &&
      typeof p.member==='string' && /^[0-9a-f]{40}$/.test(p.selected_member_sha1) &&
      Object.hasOwn(pageCounts?.xmlMemberSha1??{},p.member) && pageCounts.xmlMemberSha1[p.member]===p.selected_member_sha1 &&
      Number.isSafeInteger(p.page_id) && p.page_id>0 && Number.isSafeInteger(p.revision_id) && p.revision_id>0 &&
      Number.isInteger(p.namespace) && p.namespace>=0 && p.namespace<2**32 &&
      (p.field==='bytes' ? typeof p.declared==='string' && /^(?:0|[1-9][0-9]{0,19})$/.test(p.declared) &&
          Number.isSafeInteger(p.observed) && p.observed>=0 && String(p.observed)!==p.declared :
        ['slot_sha1','revision_sha1'].includes(p.field) && typeof p.declared==='string' && /^[0-9a-z]{1,31}$/.test(p.declared) &&
          typeof p.observed==='string' && /^[0-9a-f]{40}$/.test(p.observed) &&
          BigInt('0x'+p.observed).toString(36)!==p.declared.replace(/^0+(?=.)/,''))){
      incomplete.attemptedXmlRevision={member:p.member,selectedMemberSha1:p.selected_member_sha1,pageId:p.page_id,
        revisionId:p.revision_id,namespace:p.namespace,field:p.field,declared:p.declared,observed:p.observed};
      const w=p.matching_body_sha1;
      // A size rejection may also have measured this one body's SHA-1.
      // Both original base-36 declarations must equal the measured digest;
      // none of these fields certifies the unread tail or a completed scan.
      if(p.field==='bytes' && BigInt(p.declared)<=0xffffffffffffffffn && bothDeclaredHashesMatch(w)){
        incomplete.attemptedXmlRevision.matchingBodySha1=w.observed;
      }
      const alt=p.without_final_lf_sha1;
      if(p.field==='slot_sha1' && bothDeclaredHashesMatch(alt) && alt.slot===p.declared &&
        alt.observed!==p.observed && Number.isSafeInteger(alt.delivered_bytes) && alt.delivered_bytes>0 &&
        alt.declared_bytes===String(alt.delivered_bytes)){
        incomplete.attemptedXmlRevision.withoutFinalLf={sha1:alt.observed,deliveredBytes:alt.delivered_bytes};
      }
    }
    return incomplete;
  }
  if (report.publication_manifest_sha256 !== selectedSha)
    return {nativeComparison: 'unbound-native-generation'};
  if (sourceHash !== undefined && report.source_inventory_sha256 !== sourceHash)
    return {nativeComparison: 'unbound-native-sources'};
  assert.ok(Number.isSafeInteger(report.records) && report.records >= 0, 'Invalid native destination count');
  assert.equal(row.count, String(report.records), 'Reader count differs from scan');
  if (Object.hasOwn(report, 'namespace_coverage_totals'))
    assert.deepEqual(report.namespace_coverage_totals, namespaceTotals, 'Native namespace totals differ from publication');
  const scan = {nativeComparison:'matched', nativeScanStatus:report.status, nativeDistinctDestinations:report.records};
  if (Object.hasOwn(report,'main_title_counts') || Object.hasOwn(report,'main_title_count_mismatch')) {
    const counts=report.main_title_counts, expected=counts?.expected_distinct, observed=counts?.observed_distinct;
    const includesAliases=counts?.basis==='source_keys_including_aliases';
    assert.ok([expected,observed].every(n=>Number.isSafeInteger(n)&&n>=0) &&
      (counts.basis===undefined || includesAliases) && (includesAliases || observed<=report.records) &&
      (!Object.hasOwn(report,'main_title_count_mismatch') || report.main_title_count_mismatch===(expected!==observed)) &&
      (expected===observed || report.status==='failed'),'Invalid native distinct main-title counts');
    if(pageCounts?.dispositions){
      const main=pageCounts.dispositions.filter(row=>row.kind==='language');
      assert.equal(includesAliases,main.some(row=>!Object.hasOwn(row,'alias_pages')),'Native main-title basis differs from publication');
      assert.equal(expected,main.reduce((n,r)=>n+r.expanded_pages+r.fallback_pages-(includesAliases?0:r.alias_pages),0),
        'Native main-title expectation differs from publication');
    }
    scan.nativeMainTitles={expected,observed,includesAliases};
  }
  if (Object.hasOwn(report,'empty_language_records')) {
    const n=report.empty_language_records;
    assert.ok(Number.isSafeInteger(n) && n>=0 && n<=report.records && (!n || report.status==='failed'),
      'Invalid native empty language record count');
    scan.nativeEmptyLanguageRecords=n;
  }
  if (Object.hasOwn(report,'alias_views')) {
    assert.ok(Number.isSafeInteger(report.alias_views) && report.alias_views >= 0 &&
      (report.records > 0 || report.alias_views === 0), 'Invalid native alias view count');
    scan.nativeAliasViews = report.alias_views;
  }
  if (Object.hasOwn(report,'review_fields')) {
    assert.ok(Number.isSafeInteger(report.review_fields) && report.review_fields >= 0 &&
      (report.review_fields === 0 || report.status === 'failed'), 'Invalid native review field count');
    scan.nativeReviewFields = report.review_fields;
  }
  if (sourceHash !== undefined && ['eligible','matched','unmatched'].some(key=>Object.hasOwn(report,key))) {
    const {eligible,matched,unmatched} = report;
    assert.ok([eligible,matched,unmatched].every(count=>Number.isSafeInteger(count) && count >= 0) &&
      matched <= eligible && unmatched === eligible - matched && (unmatched === 0 || report.status === 'failed'),
      'Invalid native source definition counts');
    scan.nativeSourceDefinitions = {eligible,matched,unmatched};
  }
  if (sourceHash !== undefined && report.matched_example != null) {
    const {owner_heading,exact_title,visible_definition_witness} = report.matched_example;
    assert.ok(scan.nativeSourceDefinitions?.matched > 0 &&
      [owner_heading,exact_title,visible_definition_witness].every(v=>typeof v==='string' && v.length),
      'Invalid native matched definition example');
    // These fields identify a Web observation; the original XML coordinates
    // remain in the authenticated scan, not a claim of re-reading those bytes.
    scan.nativeDefinitionExample={owner_heading,exact_title,visible_definition_witness};
  }
  // XML-only content proofs; never use the linked inventory to attest a SQL sidecar.
  const lexicalReview=reviewedPageCounts[lexicalInventory ?? sourceHash];
  if (sourceHash!==undefined) for (const [field,scope,key] of [
    ['dated_gv_direct_nouns',lexicalReview?.direct_noun_lists,'nativeManxNouns'],
    ['dated_gv_word_parts',lexicalReview?.word_class_senses,'nativeManxParts'],
  ]) if (Object.hasOwn(report,field)) {
    const p=report[field], defs=p?.direct_definitions;
    assert.ok(scope && p && p.xml_sha1===scope.xml_sha1 && p.table_sha256===scope.table_sha256 &&
      p.titles===scope.pages && p.expected===scope.pages && defs?.expected===scope.definitions &&
      Number.isSafeInteger(p.matched) && p.matched>=0 && p.matched<=Math.min(p.expected,report.records) &&
      Number.isSafeInteger(defs.matched) && defs.matched>=p.matched && defs.matched<=defs.expected-(p.expected-p.matched) &&
      (p.matched!==0 || defs.matched===0) && (p.matched!==p.expected || defs.matched===defs.expected) &&
      (p.status==='matched' ? p.matched===p.expected && defs.matched===defs.expected :
        p.status==='different' && report.status==='failed'), 'Invalid native Manx lexical source comparison: '+field);
    scan[key]=p;
  }
  if (sourceHash !== undefined && Object.hasOwn(report,'direct_noun_lists')) {
    const scope=lexicalReview?.direct_noun_lists, nouns=report.direct_noun_lists;
    assert.ok(scope && nouns?.xml_sha1===scope.xml_sha1 && nouns.table_sha256===scope.table_sha256 && nouns.pages===scope.pages && nouns.definitions===scope.definitions &&
      scan.nativeSourceDefinitions?.eligible>=nouns.definitions && Number.isSafeInteger(nouns.organized_pages) &&
      nouns.organized_pages>=0 && nouns.organized_pages<=Math.min(nouns.pages,report.records,scan.nativeSourceDefinitions.matched) &&
      (nouns.organized_pages===nouns.pages ? scan.nativeSourceDefinitions.matched>=nouns.definitions : report.status==='failed'),
      'Invalid native source noun list comparison');
    if (Object.hasOwn(nouns,'other_language_pages')) {
      assert.ok(Number.isSafeInteger(nouns.other_language_pages) && nouns.other_language_pages>=0 &&
        nouns.other_language_pages<=nouns.pages-nouns.organized_pages &&
        nouns.other_language_pages<=report.records-nouns.organized_pages && (!nouns.other_language_pages || report.status==='failed'),
        'Invalid native single-owner noun comparison');
    }
    if (Object.hasOwn(nouns,'exclusive_sense_roles'))
      assert.ok(nouns.exclusive_sense_roles===true && Object.hasOwn(nouns,'other_language_pages'),
        'Invalid native exclusive noun sense roles');
    if (Object.hasOwn(nouns,'language_section_roots'))
      assert.ok(nouns.language_section_roots===true && nouns.exclusive_sense_roles===true,
        'Invalid native noun language section comparison');
    scan.nativeDirectNounLists=nouns;
  }
  if (scan.nativeManxParts) {
    const nouns=Math.max(scan.nativeManxNouns?.matched??0,scan.nativeDirectNounLists?.organized_pages??0);
    assert.ok(nouns+scan.nativeManxParts.matched<=report.records,'Disjoint Manx lexical counts exceed decoded records');
  }
  if (Object.hasOwn(report, 'producer_page_index')) {
    const census = report.producer_page_index;
    assert.ok(validDigest(pageCounts?.producerIndexSha256) && census?.page_index_sha256 === pageCounts.producerIndexSha256 &&
      census.input_pages === pageCounts.inputPages && census.namespaces_checked === !!pageCounts.namespaceRows,
      'Native producer page index differs from selected publication');
    const rows = census.namespace_rows;
    checkCensusRows(rows, census.input_pages, 'producer index');
    for (const counts of [census.redirect_rows, census.rows_without_source])
      assert.ok(validRowSubset(counts, rows), 'Invalid producer index subset counts');
    if (Object.hasOwn(census,'compressed_text_ranges')) {
      // Ranges are relative to each decoded XML member, not to the compressed
      // file. This is a native observation on the pinned index, not a Web decode.
      const {nonempty_rows:n,members_with_text:m,text_bytes:b,largest_end:e}=census.compressed_text_ranges??{};
      const available=census.input_pages-Object.values(census.rows_without_source).reduce((a,b)=>a+b,0);
      assert.ok([n,m,b,e].every(v=>Number.isSafeInteger(v)&&v>=0) && m<=n && n<=available && b>=n &&
        e<=128*1024*1024 && (n===0 ? m===0 && b===0 && e===0 :
          m>0 && BigInt(b)<=BigInt(m)*BigInt(e)), 'Invalid native compressed text ranges');
      scan.nativeProducerTextRanges={nonempty_rows:n,members_with_text:m,text_bytes:b,largest_end:e};
    }
    if (Object.hasOwn(census,'distinct_revision_id_rows')) {
      const n = census.distinct_revision_id_rows;
      assert.ok(Number.isSafeInteger(n) && n >= 0 && n <= census.input_pages, 'Invalid distinct producer revision count');
      scan.nativeProducerDistinctRevisionIdRows = n;
    }
    if (Object.hasOwn(census,'revision_size_proof_rows')) {
      const n = census.revision_size_proof_rows;
      const unavailable = Object.values(census.rows_without_source).reduce((a,b)=>a+b,0);
      assert.ok(Number.isSafeInteger(n) && n >= 0 && n <= census.input_pages - unavailable,
        'Invalid producer revision size proof count');
      scan.nativeProducerRevisionSizeProofRows = n;
    }
    if (Object.hasOwn(census, 'source_page_sql')) {
      const sql = census.source_page_sql;
      assert.ok(validDigest(sourceHash) && typeof pageCounts.pageSqlSha1 === 'string' && /^[0-9a-f]{40}$/.test(pageCounts.pageSqlSha1) &&
        sql?.page_sql_sha1 === pageCounts.pageSqlSha1 && sql.page_index_sha256 === census.page_index_sha256 &&
        sql.matched_pages === census.input_pages && Number.isSafeInteger(sql.matched_explicit_models) &&
        sql.matched_explicit_models >= 0 && sql.matched_explicit_models <= sql.matched_pages &&
        Number.isSafeInteger(sql.matched_single_slot_sizes) && sql.matched_single_slot_sizes === census.revision_size_proof_rows,
        'Native page SQL comparison differs from selected source or producer index');
      // The Web client verified the native report and its input bindings, not SQL bytes.
      scan.nativeProducerPageSql = {sha1:sql.page_sql_sha1, pages:sql.matched_pages,
        explicitModels:sql.matched_explicit_models, singleSlotSizes:sql.matched_single_slot_sizes};
      if (Object.hasOwn(sql,'matched_local_titles')) {
        assert.equal(sql.matched_local_titles,sql.matched_pages,'Native page SQL title population differs');
        scan.nativeProducerPageSql.localTitles=sql.matched_local_titles;
      }
      if (Object.hasOwn(sql,'namespace_prefixes')) {
        const p = sql.namespace_prefixes;
        const nonMain = census.input_pages - (rows[0] ?? 0);
        assert.ok(census.namespaces_checked && validDigest(pageCounts.namespaceRegistrySha256) &&
          p?.registry_sha256 === pageCounts.namespaceRegistrySha256 && sql.matched_local_titles === sql.matched_pages &&
          Number.isSafeInteger(p.exact) && p.exact >= 0 && p.exact <= nonMain &&
          p.other === nonMain - p.exact, 'Native namespace prefix comparison differs from publication');
        scan.nativeProducerPageSql.namespacePrefixes = {registrySha256:p.registry_sha256,exact:p.exact,other:p.other};
      }
    }
    if (Object.hasOwn(census,'source_redirect_sql')) {
      const p=census.source_redirect_sql, registry=scan.nativeProducerPageSql?.namespacePrefixes?.registrySha256;
      const count=Object.values(census.redirect_rows).reduce((total,n)=>total+n,0);
      assert.ok(registry && p?.namespace_registry_sha256===registry && p.page_index_sha256===census.page_index_sha256 &&
        /^[0-9a-f]{40}$/.test(p.redirect_sql_sha1) && p.redirect_sql_sha1===pageCounts.redirectSqlSha1 &&
        validDigest(p.redirect_sql_sha256) && p.matched_targets===count &&
        [p.interwiki_rows,p.nonmain_target_rows,p.sql_fragment_rows].every(n=>Number.isSafeInteger(n)&&n>=0&&n<=count) &&
        Number.isSafeInteger(p.checked_alias_views) && p.checked_alias_views>=0 && p.checked_alias_views===report.alias_views &&
        (count>0 || p.checked_alias_views===0) && validDigest(report.redirect_edges_sha256),
        'Native Reader redirect SQL comparison differs from selected generation or exports');
      scan.nativeSourceRedirectSql={sha1:p.redirect_sql_sha1,selectedTargets:count,checkedAliasViews:p.checked_alias_views};
      if (Object.hasOwn(p,'namespace_routes_sha256')) {
        assert.ok(validDigest(p.namespace_routes_sha256),'Invalid source redirect routing digest');
        scan.nativeSourceRedirectSql.namespaceRoutesSha256=p.namespace_routes_sha256;
      }
    }
    const overlap = census.redirect_rows_without_source;
    if (overlap !== undefined) {
      // Sparse intersection: missing keys are measured zeros only when this
      // field exists. Its union cannot exceed the namespace population.
      assert.ok(validRowSubset(overlap,census.redirect_rows) && validRowSubset(overlap,census.rows_without_source) &&
        Object.entries(census.redirect_rows).every(([ns,n]) =>
          n - (overlap[ns] ?? 0) <= rows[ns] - (census.rows_without_source[ns] ?? 0)), 'Invalid producer redirect availability');
    }
    if (Object.hasOwn(census,'reviewed_exclusions')) {
      const proof = census.reviewed_exclusions, selected = pageCounts.reviewedExclusions;
      assert.ok(census.namespaces_checked && selected && proof && Number.isSafeInteger(proof.pages) && proof.pages > 0 &&
        proof.pages <= (rows[0] ?? 0) - (census.rows_without_source[0] ?? 0) && proof.pages === selected.pages &&
        validDigest(proof.review_sha256) && proof.review_sha256 === selected.review_sha256,
        'Native producer exclusion evidence differs from publication');
      scan.nativeProducerReviewedExclusions = proof.pages;
    }
    if (Object.hasOwn(census,'fallback_pages')) {
      const proof = census.fallback_pages, selected = pageCounts.fallbackPages;
      const unavailable = Object.values(census.rows_without_source).reduce((a,b)=>a+b,0);
      assert.ok(proof && selected && Number.isSafeInteger(proof.pages) && proof.pages >= 0 &&
        proof.pages <= census.input_pages - unavailable && proof.pages === selected.pages &&
        validDigest(proof.report_sha256) && proof.report_sha256 === selected.report_sha256,
        'Native producer fallback evidence differs from publication');
      scan.nativeProducerFallbackPages = proof.pages;
    }
    const source = 'sealed producer page index';
    if (pageCounts.namespaceRows) compareNamespaceRows(pageCounts.namespaceRows, rows, source);
    if (pageCounts.dispositions) {
      sourceRedirectBounds(pageCounts.dispositions,census.redirect_rows,source,overlap);
      for (const row of pageCounts.dispositions)
        assert.equal(row.source_unavailable_rows, row.kind === null ? 0 : census.rows_without_source[row.id] ?? 0,
          `Namespace ${row.id} source availability differs from ${source}`);
    }
    const review = reviewedPageCounts[sourceHash];
    if (review) for (const key of ['namespace_rows','redirect_rows','rows_without_source'])
      if (review[key]) assert.deepEqual(census[key], review[key], `Producer ${key} differs from reviewed source index`);
    if (pageCounts.reviewedXmlCensus) {
      for (const key of ['namespace_rows','redirect_rows'])
        assert.deepEqual(census[key],pageCounts.reviewedXmlCensus[key],`Producer ${key} differs from reviewed XML`);
      checkMainSourceAvailability(pageCounts.reviewedXmlCensus,census.rows_without_source[0]??0);
    }
    if (sourceHash !== undefined && Object.hasOwn(census,'reviewed_page_identities_sha256')) {
      const xml=pageCounts.reviewedXmlCensus, hash=census.reviewed_page_identities_sha256;
      assert.ok(validDigest(hash) && xml?.page_identities_sha256===hash && xml.pages===census.input_pages,
        'Producer page identities differ from reviewed XML');
      scan.nativeProducerPageIdentitiesSha256=hash;
    }
    if (sourceHash !== undefined && Object.hasOwn(census,'reviewed_text_ranges')) {
      scan.nativeProducerTextRanges=checkedTextRanges(census.reviewed_text_ranges,pageCounts.reviewedXmlCensus);
    }
    if (sourceHash !== undefined && Object.hasOwn(census,'reviewed_xml_main_redirects')) {
      const edges=pageCounts.reviewedXmlCensus?.main_redirect_targets;
      assert.ok(edges && census.reviewed_xml_main_redirects===Object.keys(edges).length,
        'Producer main redirect count differs from reviewed XML');
      scan.nativeProducerReviewedMainRedirects=census.reviewed_xml_main_redirects;
    }
    scan.nativeProducerPageComparison = census.namespaces_checked ? 'matched-by-namespace' : 'matched-total';
    scan.nativeProducerIndexSha256 = census.page_index_sha256;
  }
  if (sourceHash !== undefined && Object.hasOwn(report, 'source_xml_page_coverage')) {
    const census = report.source_xml_page_coverage;
    assert.ok(pageCounts && census && Number.isSafeInteger(census.input_pages) && census.input_pages >= 0 &&
      census.input_pages === pageCounts.inputPages, 'Native XML page count differs from publication');
    const rows = census.namespace_rows;
    checkCensusRows(rows, census.input_pages, 'XML');
    const index = report.producer_page_index;
    if(Object.hasOwn(census,'single_empty_xml')){
      const a=census.single_empty_xml,s=pageCounts.singleEmptyXml;
      assert.ok(a && s && a.name===s.name && a.bytes===s.bytes && a.sha1===s.sha1 && validDigest(a.sha256),
        'Native empty XML archive differs from selected source');
    }
    if (Object.hasOwn(census, 'matched_page_ids_index_sha256')) {
      const pin = census.matched_page_ids_index_sha256;
      assert.ok(validDigest(pin) && pin === scan.nativeProducerIndexSha256,
        'Native XML page IDs not matched to the sealed producer index');
      scan.nativeXmlPageIdsIndexSha256 = pin;
    }
    if (Object.hasOwn(census,'namespace_headers')) {
      const h = census.namespace_headers, selected = pageCounts.xmlMemberSha1;
      assert.ok(scan.nativeXmlPageIdsIndexSha256 && selected && Object.keys(selected).length &&
        scan.nativeProducerPageSql?.namespacePrefixes && h?.registry_sha256 === pageCounts.namespaceRegistrySha256 &&
        Number.isSafeInteger(h.namespaces_per_member) && h.namespaces_per_member >= Math.max(3,Object.keys(pageCounts.namespaceRows).length),
        'Native XML namespace headers differ from selected registry or coverage');
      assert.deepEqual(h.member_sha1,selected,'Native XML namespace header members differ from selected generation');
      // The native path compared the XML declarations; the Web path binds its
      // evidence to the input selection, without claiming a second XML parse.
      scan.nativeXmlNamespaceHeaders = {members:Object.keys(selected).length,namespacesPerMember:h.namespaces_per_member,
        registrySha256:h.registry_sha256};
    }
    if (Object.hasOwn(census,'distinct_page_id_rows')) {
      const n = census.distinct_page_id_rows;
      assert.ok(Number.isSafeInteger(n) && n >= 0 && n <= census.input_pages &&
        (!scan.nativeXmlPageIdsIndexSha256 || n === census.input_pages), 'Invalid native XML distinct page ID count');
      scan.nativeXmlDistinctPageIdRows = n;
    }
    if (index) assert.deepEqual(rows, index.namespace_rows, 'Producer namespace census differs from selected XML');
    assert.equal(census.namespaces_checked, !!pageCounts.namespaceRows, 'Native XML namespace coverage scope differs');
    if (pageCounts.namespaceRows) compareNamespaceRows(pageCounts.namespaceRows, rows, 'selected XML dumps');
    if (pageCounts.reviewedXmlCensus) assert.deepEqual(rows,pageCounts.reviewedXmlCensus.namespace_rows,
      'Selected XML namespace census differs from reviewed XML');
    if (Object.hasOwn(census,'redirect_rows')) {
      const redirects = census.redirect_rows;
      assert.ok(validRowSubset(redirects,rows), 'Invalid native XML redirect counts');
      if (index) assert.deepEqual(redirects,index.redirect_rows, 'Producer redirect census differs from selected XML');
      const expected = reviewedPageCounts[sourceHash]?.redirect_rows;
      if (expected) assert.deepEqual(redirects,expected,'Selected XML redirect census differs from reviewed source index');
      if (pageCounts.reviewedXmlCensus) assert.deepEqual(redirects,pageCounts.reviewedXmlCensus.redirect_rows,
        'Selected XML redirect census differs from reviewed XML');
      if (pageCounts.dispositions)
        scan.nativeXmlRedirectBounds = sourceRedirectBounds(pageCounts.dispositions,redirects,'selected XML dumps');
    }
    if (Object.hasOwn(census,'matched_revision_id_rows')) {
      const count = census.matched_revision_id_rows;
      assert.ok(Object.hasOwn(census,'matched_page_ids_index_sha256') && Number.isSafeInteger(count) &&
        count >= 0 && count <= census.input_pages, 'Invalid native XML revision identity comparison');
      // Old partial XML may omit revision IDs; its count is not whole-edition coverage.
      scan.nativeXmlIndexedRevisionRows = count;
    }
    if (Object.hasOwn(census,'matched_redirect_edges')) {
      const count = census.matched_redirect_edges;
      assert.ok(scan.nativeXmlPageIdsIndexSha256 && Object.hasOwn(census,'redirect_rows') &&
        Number.isSafeInteger(count) && count === Object.values(census.redirect_rows).reduce((a,b)=>a+b,0),
        'Native XML redirect edges not matched to the sealed producer index');
      scan.nativeXmlIndexedRedirectEdges = count;
    }
    if (Object.hasOwn(census,'ordinary_title_fingerprint_rows')) {
      const count = census.ordinary_title_fingerprint_rows;
      assert.ok(Object.hasOwn(census,'matched_redirect_edges') && Number.isSafeInteger(count) &&
        count === census.input_pages - census.matched_redirect_edges,
        'Native XML ordinary title comparison does not cover the matched nonredirect pages');
      scan.nativeXmlOrdinaryTitleFingerprintRows = count;
    }
    if (Object.hasOwn(census,'source_availability')) {
      const counts = census.source_availability;
      assert.ok(counts && typeof counts === 'object' && !Array.isArray(counts) && Object.entries(counts).every(([ns,pair]) =>
        Object.hasOwn(rows,ns) && Array.isArray(pair) && pair.length === 2 && pair.every(n => Number.isSafeInteger(n) && n >= 0) &&
        pair[0]+pair[1] > 0 && pair[0]+pair[1] <= rows[ns]), 'Invalid native XML source availability counts');
      if (index) for (const [ns,[stored,absent]] of Object.entries(counts)) {
        const unavailable = index.rows_without_source[ns] ?? 0;
        assert.ok(absent <= unavailable && unavailable <= rows[ns]-stored, `Producer source availability differs from selected XML in namespace ${ns}`);
      }
      if (pageCounts.reviewedXmlCensus) assert.ok((counts[0]?.[0]??0)>=pageCounts.reviewedXmlCensus.verified_main_wikitext_pages,
        'Selected XML lost verified main wikitext bodies');
      if (pageCounts.dispositions) {
        for (const row of pageCounts.dispositions) {
          if (row.kind === null) continue;
          const [present,lo] = counts[row.id] ?? [0,0], hi = row.input_rows-present;
          assert.ok(row.source_unavailable_rows >= lo && row.source_unavailable_rows <= hi,
            `Namespace ${row.id} source availability differs from selected XML dumps: expected ${lo}..${hi}, got ${row.source_unavailable_rows}`);
        }
        scan.nativeXmlSourceAvailability = counts;
      }
    }
    if (Object.hasOwn(census,'matched_revision_size_rows')) {
      const n = census.matched_revision_size_rows;
      assert.ok(Object.hasOwn(census,'source_availability') && Number.isSafeInteger(n) && n >= 0 &&
        n <= scan.nativeProducerRevisionSizeProofRows && n <= scan.nativeXmlIndexedRevisionRows &&
        n <= Object.values(census.source_availability).reduce((sum,[stored])=>sum+stored,0),
        'Invalid native XML revision size comparison');
      scan.nativeXmlMatchedRevisionSizeRows = n;
    }
    if (Object.hasOwn(census,'matched_revision_sha1_rows')) {
      // This is a native measurement of single stored XML main texts, not
      // evidence that a compiled definition or a rendered body was correct.
      const n = census.matched_revision_sha1_rows;
      assert.ok(Object.hasOwn(census,'source_availability') && Number.isSafeInteger(n) && n >= 0 &&
        n <= Object.values(census.source_availability).reduce((sum,[stored])=>sum+stored,0),
        'Native XML revision checksum count exceeds stored-text evidence or is invalid');
      if (Object.hasOwn(census,'matched_revision_id_rows'))
        assert.ok(n <= census.matched_revision_id_rows, 'Native XML revision checksums exceed matched revision IDs');
      scan.nativeXmlMatchedRevisionSha1Rows = n;
    }
    if (Object.hasOwn(census,'matched_main_text_sha1_rows')) {
      // Per-slot checksums can cover other content models as well as
      // wikitext, but a known withheld page cannot witness stored bytes.
      const n = census.matched_main_text_sha1_rows;
      assert.ok(Number.isSafeInteger(n) && n >= 0 && Object.hasOwn(census,'source_availability') &&
        n <= census.input_pages - Object.values(census.source_availability).reduce((sum,[,absent])=>sum+absent,0) &&
        n <= (scan.nativeXmlIndexedRevisionRows ?? census.input_pages), 'Invalid native XML main text checksum count');
      scan.nativeXmlMatchedMainTextSha1Rows = n;
    }
    if (Object.hasOwn(census,'matched_content_model_rows')) {
      // Only paired full-format XML rows can establish the Writer's main-slot
      // model. Old partial snapshots may match revision IDs but not models.
      const n = census.matched_content_model_rows;
      assert.ok(Number.isSafeInteger(n) && n >= Math.max(scan.nativeXmlMatchedRevisionSizeRows ?? 0,
        scan.nativeXmlMatchedRevisionSha1Rows ?? 0, scan.nativeXmlMatchedMainTextSha1Rows ?? 0) && n <= scan.nativeXmlIndexedRevisionRows,
        'Invalid native XML content model comparison');
      scan.nativeXmlMatchedContentModelRows = n;
    }
    if (Object.hasOwn(census,'matched_revision_timestamp_rows')) {
      const n = census.matched_revision_timestamp_rows;
      assert.ok(Number.isSafeInteger(n) && n === scan.nativeXmlMatchedContentModelRows,
        'Invalid native XML revision timestamp comparison');
      scan.nativeXmlMatchedRevisionTimestampRows = n;
    }
    if (Object.hasOwn(census,'matched_revision_contributor_rows')) {
      const n = census.matched_revision_contributor_rows;
      assert.ok(Number.isSafeInteger(n) && n === scan.nativeXmlMatchedRevisionTimestampRows,
        'Invalid native XML revision contributor comparison');
      scan.nativeXmlMatchedRevisionContributorRows = n;
    }
    if (Object.hasOwn(census,'matched_source_availability_rows')) {
      const count = census.matched_source_availability_rows;
      assert.ok(scan.nativeXmlPageIdsIndexSha256 && Object.hasOwn(census,'source_availability') &&
        Number.isSafeInteger(count) && count === Object.values(census.source_availability).reduce((n,[stored,absent])=>n+stored+absent,0),
        'Native XML source availability not matched to individual producer pages');
      scan.nativeXmlIndexedAvailabilityRows = count;
    }
    if (Object.hasOwn(census,'matched_non_wikitext_availability_rows')) {
      const n=census.matched_non_wikitext_availability_rows;
      assert.ok(Number.isSafeInteger(n) && n >= 0 && n <= census.input_pages - scan.nativeXmlIndexedAvailabilityRows &&
        n <= scan.nativeXmlMatchedContentModelRows - Math.max(scan.nativeXmlMatchedRevisionSha1Rows ?? 0,
          scan.nativeXmlMatchedRevisionSizeRows ?? 0), 'Invalid native non-wikitext source availability comparison');
      scan.nativeXmlNonWikitextAvailabilityRows = n;
    }
    scan.nativeXmlInputPages = census.input_pages;
    scan.nativeXmlPageComparison = pageCounts.namespaceRows ? 'matched-by-namespace' : 'matched-total';
  }
  if (sourceHash !== undefined && Object.hasOwn(report,'source_xml_reviewed_exclusions')) {
    const proof = report.source_xml_reviewed_exclusions;
    assert.ok(scan.nativeXmlPageComparison === 'matched-by-namespace' && proof && Number.isSafeInteger(proof.pages) && proof.pages > 0 && validDigest(proof.review_sha256) &&
      proof.pages === pageCounts?.reviewedExclusions?.pages && proof.review_sha256 === pageCounts.reviewedExclusions.review_sha256,
      'Native XML exclusion evidence differs from publication');
    scan.nativeXmlReviewedExclusions = proof.pages;
    if (Object.hasOwn(proof,'stored_main_source_pages')) {
      assert.equal(proof.stored_main_source_pages, proof.pages, 'Native XML stored exclusion sources differ from publication');
      scan.nativeXmlStoredExclusions = proof.pages;
    }
  }
  if (sourceHash !== undefined && Object.hasOwn(report,'source_sql_main_redirect_ids')) {
    const ids=report.source_sql_main_redirect_ids, reviewed=reviewedPageCounts[sourceHash]?.main_redirect_fragments?.by_page_id;
    assert.ok(reviewed && Array.isArray(ids) && ids.length<=Object.keys(reviewed).length &&
      ids.every((id,i)=>Number.isSafeInteger(id) && Object.hasOwn(reviewed,id) && (!i || ids[i-1]<id)),
      'Invalid native reviewed SQL redirect IDs');
    scan.nativeSqlMainRedirectIds=ids;
  }
  if (sourceHash !== undefined && Object.hasOwn(report,'source_xml_main_redirect_targets')) {
    const proof=report.source_xml_main_redirect_targets, rows=report.source_xml_page_coverage?.redirect_rows;
    assert.ok(scan.nativeXmlPageComparison && rows && proof && Number.isSafeInteger(proof.selected) &&
      proof.selected >= 0 && proof.selected <= (rows[0] ?? 0) && Number.isSafeInteger(proof.ambiguous) &&
      proof.ambiguous >= 0 && proof.ambiguous <= proof.selected && Number.isSafeInteger(proof.unfollowed_checked) &&
      proof.unfollowed_checked >= 0 && proof.unfollowed_checked <= proof.selected - proof.ambiguous &&
      (proof.ambiguous ? !Object.hasOwn(proof,'sha256') :
        validDigest(proof.sha256) && (proof.selected || proof.sha256 === emptyKeys.toString('hex'))),
      'Invalid native XML main redirect target evidence');
    scan.nativeXmlMainRedirectTargets=proof;
  }
  if (sourceHash !== undefined && Object.hasOwn(report,'source_xml_fallback_pages')) {
    // An older authenticated scan may give only XML namespace totals. Do
    // not infer literal fallback title coverage from those totals.
    const proof = report.source_xml_fallback_pages;
    assert.ok(proof && Number.isSafeInteger(proof.pages) && proof.pages >= 0 && validDigest(proof.report_sha256) &&
      proof.pages === pageCounts?.fallbackPages?.pages && proof.report_sha256 === pageCounts.fallbackPages.report_sha256,
      'Native XML fallback evidence differs from publication');
    scan.nativeXmlFallbackPages = proof.pages;
    if (Object.hasOwn(proof,'stored_main_source_pages')) {
      assert.equal(proof.stored_main_source_pages, proof.pages, 'Native XML stored fallback sources differ from publication');
      scan.nativeXmlStoredFallbackPages = proof.pages;
    }
  }
  if (sourceHash !== undefined && Object.hasOwn(report,'reviewed_language_records')) {
    const review = reviewedPageCounts[sourceHash];
    const {expected,matched,cases_sha256,page_index_sha256} = report.reviewed_language_records;
    assert.ok(review?.language_cases && review.language_cases_sha256 === cases_sha256 &&
      review.page_index_sha256 === page_index_sha256, 'Native language record review differs from selected source');
    // Older native summaries cover only the original multi-owner cases.
    // Count the pinned records; never accept a denominator chosen by the report.
    const includeSingleOwner = Object.hasOwn(report.reviewed_language_records,'single_owner_cases');
    if (includeSingleOwner) assert.deepEqual(report.reviewed_language_records.single_owner_cases,
      review.single_owner_cases,'Native language record review differs from selected source');
    const includeSourceCohort = Object.hasOwn(report.reviewed_language_records,'source_marker_cohort');
    if (includeSourceCohort) assert.deepEqual(report.reviewed_language_records.source_marker_cohort,
      review.source_marker_cohort,'Native language record review differs from selected source');
    const records = await reviewedLanguageRecords(review.edition,sourceHash,{includeSingleOwner,includeSourceCohort});
    assert.ok(expected === records.length && expected > 0 && Number.isSafeInteger(matched) &&
      matched >= 0 && matched <= expected && matched <= report.records && (matched === expected || report.status === 'failed'),
      'Invalid native reviewed language record coverage');
    scan.nativeReviewedLanguageRecords = {expected,matched};
    if (includeSourceCohort) scan.nativeReviewedLanguageRecords.sourceMarkerCohort = review.source_marker_cohort;
    if (includeSingleOwner) scan.nativeReviewedLanguageRecords.singleOwnerCases = review.single_owner_cases;
    const owners = report.reviewed_language_records;
    if (Object.hasOwn(owners,'unexpected_owner_count')) {
      const count = owners.unexpected_owner_count;
      assert.ok(includeSingleOwner && Number.isSafeInteger(count) && count >= 0 && count <= report.records - matched &&
        (count === 0 || report.status === 'failed'), 'Invalid native unexpected record owner count');
      scan.nativeReviewedLanguageRecords.unexpectedOwnerCount = count;
    }
  }
  if (Object.hasOwn(report, 'language_destination_mismatches')) {
    const mismatches = report.language_destination_mismatches;
    assert.ok(Array.isArray(mismatches) && (!mismatches.length || report.status === 'failed'),
      'Invalid native language destination findings');
    const headings = new Set();
    for (const {language, ordinary_keys, distinct_destinations} of mismatches) {
      assert.ok(typeof language === 'string' && language.length && !headings.has(language) &&
        Number.isSafeInteger(ordinary_keys) && ordinary_keys >= 0 && Number.isSafeInteger(distinct_destinations) &&
        distinct_destinations > ordinary_keys && distinct_destinations <= report.records, 'Invalid native language destination count');
      headings.add(language);
    }
    scan.nativeLanguageDestinationMismatches = mismatches;
  }
  if (Object.hasOwn(report,'search_keys_sha256')) {
    assert.ok(validDigest(report.search_keys_sha256),'Invalid native search key fingerprint');
    scan.nativeSearchKeysSha256 = report.search_keys_sha256;
  }
  if (Object.hasOwn(report,'language_catalog_sha256')) {
    assert.ok(validDigest(report.language_catalog_sha256),'Invalid native language catalog fingerprint');
    scan.nativeLanguageCatalogSha256 = report.language_catalog_sha256;
  }
  for (const [key,destination,label] of [
    ['direct_body_destinations','nativeBodyDestinations','body destination'],
    ['direct_tables','nativeDirectTables','table grid'],
    ['direct_definition_runs','nativeDefinitionRuns','definition run'], ['sense_owners','nativeSenseOwners','sense owner']
  ]) if (Object.hasOwn(report,key)) {
    const proof = report[key];
    assert.ok(proof && Number.isSafeInteger(proof.count) && proof.count >= 0 && (report.records > 0 || proof.count === 0) && validDigest(proof.sha256),
      `Invalid native ${label} comparison`);
    scan[destination] = {count:proof.count,sha256:proof.sha256};
    if (key==='direct_tables' && Object.hasOwn(proof,'caption_disclosures')) {
      const controls=proof.caption_disclosures;
      assert.ok(controls && Number.isSafeInteger(controls.count) && controls.count>=0 && controls.count<=proof.count &&
        validDigest(controls.sha256),'Invalid native table caption disclosure comparison');
      scan[destination].captionDisclosures={count:controls.count,sha256:controls.sha256};
    }
    if (key==='direct_tables' && Object.hasOwn(proof,'link_languages')) {
      const tags=proof.link_languages;
      assert.ok(tags && Number.isSafeInteger(tags.count) && tags.count >= 0 &&
        (proof.count > 0 || tags.count === 0) && validDigest(tags.sha256),'Invalid native table link language comparison');
      scan[destination].linkLanguages = {count:tags.count,sha256:tags.sha256};
    }
  }
  if (Object.hasOwn(report,'section_destinations_sha256')) {
    assert.ok(validDigest(report.section_destinations_sha256),'Invalid native section destination fingerprint');
    scan.nativeSectionDestinationsSha256 = report.section_destinations_sha256;
  }
  if (Object.hasOwn(report,'direct_language_redirects')) {
    const proof=report.direct_language_redirects;
    assert.ok(proof && Number.isSafeInteger(proof.count) && proof.count>=0 &&
      proof.count<=scan.nativeAliasViews && validDigest(proof.sha256),'Invalid native direct language redirect comparison');
    scan.nativeDirectLanguageRedirects={count:proof.count,sha256:proof.sha256};
  }
  if (Object.hasOwn(report,'alias_view_counts_sha256')) {
    assert.ok(validDigest(report.alias_view_counts_sha256) && scan.nativeAliasViews!==undefined,
      'Invalid native per-view alias count fingerprint');
    scan.nativeAliasViewCountsSha256=report.alias_view_counts_sha256;
  }
  // Older compact receipts have only a total. A full current receipt can
  // still prove individual selections even if it predates the compact digest.
  if ((scan.nativeAliasViewCountsSha256 || scan.nativeDirectLanguageRedirects) && Object.hasOwn(report,'views')) {
    assert.ok(Array.isArray(report.views),'Invalid native alias count views');
    const counts=new Map(), follows=[];let total=0,hasNamed=false,hasNeutral=false;
    for(const v of report.views){
      assert.ok(v && typeof v.kind==='string' && (v.kind==='language' || (fixedMember.test(v.kind+'.wikblb') && v.kind!=='aliases')) &&
        typeof v.neutral==='boolean','Invalid native alias count view');
      const named=v.kind==='language' && !v.neutral;
      assert.ok(named ? (typeof v.language==='string' && v.language && v.language.isWellFormed() && !v.language.includes('\0')) :
        (v.language===null && (v.kind==='language' || !v.neutral)),'Invalid native alias count owner');
      hasNamed ||= named;hasNeutral ||= v.neutral;
      const key=v.kind.replace('-','_')+'\0'+(v.language ?? '');
      assert.ok(!counts.has(key),'Duplicate native alias count owner');
      const n=Object.hasOwn(v,'alias_matches') ? v.alias_matches : 0;
      assert.ok(Number.isSafeInteger(n) && n>=0 &&
        (!Object.hasOwn(v,'matches') || (Number.isSafeInteger(v.matches) && v.matches>=n)),'Invalid native per-view alias count');
      total+=n;counts.set(key,n);
      if(scan.nativeDirectLanguageRedirects){
        if(named){
          assert.ok(v.direct_language_follows<=n,'Invalid native redirect follows in language view');
          follows.push([v.language,v.direct_language_follows,v.language_follows_sha256]);
        }else assert.ok(v.direct_language_follows===0 && v.language_follows_sha256===emptyKeys.toString('hex'),
          'Nonlanguage view claims a direct language redirect');
      }
    }
    assert.ok(!(hasNamed && hasNeutral),'Neutral alias view cannot coexist with named language views');
    if(scan.nativeDirectLanguageRedirects){
      assert.deepEqual(languageFollowProof(follows),scan.nativeDirectLanguageRedirects,'Native redirect views disagree with the aggregate');
      scan.nativeDirectLanguageRedirectViews=follows;
    }
    assert.equal(total,scan.nativeAliasViews,'Native per-view alias counts disagree with total selections');
    const hash=aliasViewFingerprint(counts);
    if(scan.nativeAliasViewCountsSha256)assert.equal(hash,scan.nativeAliasViewCountsSha256,
      'Native per-view alias counts disagree with fingerprint');
    scan.nativeAliasViewCountsSha256=hash;
    scan.nativeAliasViewCounts=counts;
  }
  if (Object.hasOwn(report,'redirect_edges_sha256')) {
    assert.ok(validDigest(report.redirect_edges_sha256),'Invalid native redirect edge fingerprint');
    scan.nativeRedirectEdgesSha256 = report.redirect_edges_sha256;
  }
  const empty=pageCounts?.singleEmptyXml,archived=datedEmptyArchive(empty);
  if(sourceHash!==undefined && archived){
    const census=report.source_xml_page_coverage;
    scan.datedEmptySource=datedEmptyComparison(archived,empty,census?.single_empty_xml,census?.namespace_rows,
      pageCounts.dispositions,pageCounts.emptyRevisionsMatch,scan.nativeXmlStoredExclusions);
  }
  return scan;
}

// One row per physical language member, including zero-record members. Never
// use the count of merged search hits (which also sees shared redirects).
export function recordLanguageMember(rows, index) {
  const {kind,language,language_code} = index.metadata;
  if (kind === 'language') rows.push([language,language_code,index.rows.length]);
}

// An exact cross-heading union for small selections, bounded even in the
// resumable journal. null means over budget, never "zero distinct titles".
export function extendMainTitleUnion(state,index){
  if(state===null||index.metadata.kind!=='language')return state;
  const budget=64*1024;
  if(index.rows.length*3>budget)return null; // Even empty JSON strings need two quotes and a separator.
  const seen=new Set(state?.keys);let bytes=state?.bytes??2;
  for(const {title} of index.rows){
    if(seen.has(title))continue;
    if(title.length>budget-bytes)return null;
    bytes+=Buffer.byteLength(JSON.stringify(title))+1;
    if(bytes>budget)return null;
    seen.add(title);
  }
  return {keys:[...seen],bytes};
}

// Only the exact-count fallback for an overflowed checkpoint needs another
// index pass. Never put payloads, duplicate view keys, or the largest view
// into the scratch database. SQLite owns and removes its unnamed temporary DB.
export async function resolveMainTitleOverflow(stat,members,openIndex){
  if(stat.mainTitleUnion!==null||stat.members!==stat.completedMembers||stat.indexFailures||
      stat.decoded!==stat.indexed||stat.aliasOverlay?.collisions||members.some(([name])=>!isReaderMember(name)))return;
  const counts=new Map(stat.languageCatalog.map(([name,,n])=>[name,n]));
  const groups=new Map(),files=new Map(members);
  for(const [kind,name,hash] of stat.searchKeyIndexes.ordinary){
    if(kind!=='language'||groups.has(hash))continue;
    const count=counts.get(name);
    assert.ok(Number.isSafeInteger(count)&&count>=0,'Missing main-title member count');
    if(!count)continue;
    const stem='languages/'+digest(name)+'.wikblb',file=files.has(stem)?stem:stem+'.xz';
    assert.ok(files.has(file),'Missing main-title member identity');
    groups.set(hash,{name,file,count});
  }
  if(groups.size<=1)return; // the existing fingerprint bound is exact
  const [largest,...smaller]=[...groups.values()].sort((a,b)=>b.count-a.count);
  async function rowsFor({name,file,count}){
    const {index}=await openIndex(file,files.get(file));
    assert.ok(index.metadata.kind==='language'&&index.metadata.language===name&&index.rows.length===count,
      'Main-title member changed during comparison');
    return index.rows;
  }
  const {DatabaseSync}=await import('node:sqlite');
  const db=new DatabaseSync('');
  try {
    db.exec('PRAGMA cache_size=-2048; PRAGMA journal_mode=OFF; CREATE TABLE titles(title TEXT PRIMARY KEY) WITHOUT ROWID; BEGIN');
    const insert=db.prepare('INSERT INTO titles VALUES (?) ON CONFLICT(title) DO NOTHING');
    for(const view of smaller)for(const row of await rowsFor(view))insert.run(row.title);
    db.exec('COMMIT');
    const largestRows=await rowsFor(largest);
    let unique=largestRows.length;
    for(const {title} of db.prepare('SELECT title FROM titles').iterate())if(!findRecord(largestRows,title))unique++;
    return {ordinary:unique,distinctKeySets:groups.size};
  }finally{db.close();}
}

const emptyKeys = Buffer.alloc(32);
const emptyCounted = () => ({sha256:emptyKeys.toString('hex'),count:0});
const emptyTables = proof => ({...emptyCounted(), ...(proof?.linkLanguages && {linkLanguages:emptyCounted()}),
  ...(proof?.captionDisclosures && {captionDisclosures:emptyCounted()})});
const extendKeys = (previous,title) => createHash('sha256').update(previous).update(title,'utf8').digest();

// Mirror the native auditor's two ordered sequences per Reader view. A
// checkpoint stores only finished member digests, never the list of titles.
export function recordIndexSearchKeys(inventory, index, includeSections = false, includeDefinitions = false, includeSenseOwners = false, includeBodyIds = false, includeTables = false) {
  const {kind,language} = index.metadata;
  if (kind === 'alias') {
    const groups = new Map();
    for (const row of index.rows)
      groups.set(row.source_kind,extendKeys(groups.get(row.source_kind) ?? emptyKeys,row.title));
    for (const [sourceKind,hash] of groups) inventory.redirects[sourceKind] = hash.toString('hex');
  } else {
    let hash = emptyKeys;
    for (const row of index.rows) hash = extendKeys(hash,row.title);
    const view = [kind,language ?? '',hash.toString('hex')];
    if (includeSections || includeDefinitions || includeSenseOwners || includeBodyIds || includeTables) view.push(includeSections ? emptyKeys.toString('hex') : null);
    if (includeDefinitions || includeSenseOwners || includeBodyIds || includeTables) view.push(includeDefinitions ? emptyCounted() : null);
    if (includeSenseOwners || includeBodyIds || includeTables) view.push(includeSenseOwners ? emptyCounted() : null);
    if (includeBodyIds || includeTables) view.push(includeBodyIds ? emptyCounted() : null);
    if (includeTables) view.push(emptyTables(includeTables));
    inventory.ordinary.push(view);
  }
}

// Mirrors verify_presentation.extend_section_destinations, once per ordinary
// record in index order, never per alias destination or rendered viewport.
export function extendSectionDestinations(previous, entry) {
  const rows = [];
  for (const [i,s] of entry.sections.entries()) {
    const canonical=s.anchor, fallback=s.anchor_fallback, content=s.heading_content_destination ?? '';
    if (canonical || fallback || content) rows.push([i,s.title,canonical,fallback,content]);
  }
  if (!rows.length) return previous;
  return createHash('sha256').update(previous,'hex').update(JSON.stringify([entry.title,rows])).digest('hex');
}

const spanFields = s => [s.kind,s.text ?? '',s.trail ?? '',s.target ?? '',s.target_fragment ?? null];
const runFields = b => b.spans.map(spanFields);
const extendFrame = (hash,frame) => createHash('sha256').update(hash,'hex').update(JSON.stringify(frame)).digest('hex');

// Mirror extend_direct_tables. Each array is a complete UTF-8 JSON frame;
// never pool text across cells (which would lose ownership of moved links).
export function extendDirectTables(state, entry) {
  let {count,sha256,linkLanguages,captionDisclosures} = state;
  for (const [sec,section] of entry.sections.entries()) for (const [pos,b] of section.blocks.entries()) {
    if (b.kind !== 'table' || !b.table) continue;
    const hash = createHash('sha256').update(sha256,'hex');
    const frame = value => hash.update(JSON.stringify(value));
    let ordinal=0, languageHash, languageCount=0;
    function runs(spans) {
      return spans.map(s=>{
        if (linkLanguages) {
          if (s.language && (s.kind==='link' || s.kind==='external_link')) {
            languageHash ??= createHash('sha256').update(linkLanguages.sha256,'hex').update(JSON.stringify([entry.title,sec,pos]));
            languageHash.update(JSON.stringify([ordinal,s.language]));
            ++languageCount;
          }
          ++ordinal;
        }
        const fields = spanFields(s);
        if (s.ruby) fields.push(s.ruby.segments.map(seg=>[runs(seg.gap_before),
          seg.bases.map(b=>[runs(b.gap_before),runs(b.spans)]),
          seg.annotations.map(a=>[a.base_start,a.base_count,a.level,a.explicit_fallback,runs(a.gap_before),
            runs(a.spans),runs(a.fallback_before),runs(a.fallback_after)])]));
        return fields;
      });
    }
    const t = b.table, policy=t.caption_disclosure;
    if (captionDisclosures && policy) captionDisclosures={count:captionDisclosures.count+1,
      sha256:extendFrame(captionDisclosures.sha256,[entry.title,sec,pos,policy.initially_collapsed,policy.expand_label,policy.collapse_label])};
    frame(['table',entry.title,sec,section.title,pos,t.rows.length,runs(t.caption)]);
    for (const row of t.rows) {
      frame(['row',row.cells.length]);
      for (const c of row.cells) {
        const children = c.blocks ?? [];
        frame(['cell',c.header,c.colspan,c.rowspan,runs(c.spans),children.length]);
        for (const child of children) frame(['block',child.kind,runs(child.spans)]);
      }
    }
    if (languageHash) linkLanguages = {count:linkLanguages.count+languageCount,sha256:languageHash.digest('hex')};
    sha256 = hash.digest('hex');
    ++count;
  }
  return {sha256,count,...(linkLanguages && {linkLanguages}),...(captionDisclosures && {captionDisclosures})};
}

// Mirror extend_direct_blocks, keeping the older definition frame unchanged.
// A missing proof is not the empty chain. Visit each ordinary block just once.
export function extendDirectBlockProofs(definitions, destinations, entry) {
  const defs = definitions && {...definitions}, ids = destinations && {...destinations};
  for (const [ordinal,section] of entry.sections.entries()) for (const [index,b] of section.blocks.entries()) {
    const definition = defs && b.kind === 'definition';
    const addressed = ids && b.anchor && (b.kind === 'paragraph' || b.kind === 'definition');
    if (!definition && !addressed) continue;
    const owner = [entry.title,ordinal,section.title ?? ''];
    const body = [b.list_path ?? b.path ?? '',b.number ?? '',runFields(b)];
    if (definition) {defs.sha256 = extendFrame(defs.sha256,[...owner,...body]); ++defs.count;}
    if (addressed) {ids.sha256 = extendFrame(ids.sha256,[...owner,index,b.kind,b.anchor,...body]); ++ids.count;}
  }
  return [defs,ids];
}

export function extendDefinitionRuns(state, entry) {
  return extendDirectBlockProofs(state,null,entry)[0];
}

// The decoder has bounds-checked the compiled organization and child paths.
// Hash the attachment after its owning sense, not in section display order.
function senseBlock(section,root,path = []) {
  let block = section.blocks[root];
  for (const child of path) block = (block.description_body?.box ?? block.container).blocks[child];
  return [root,path,block.kind,block.list_path ?? block.path ?? '',block.number ?? '',runFields(block)];
}

export function extendSenseOwners(state, entry) {
  let {sha256,count} = state;
  for (const [ordinal,lexeme] of (entry.organization?.lexemes ?? []).entries()) {
    const section = entry.sections[lexeme.section];
    for (const [i,sense] of lexeme.definitions.entries()) {
      const form = sense.form;
      sha256 = extendFrame(sha256,['sense',entry.title,ordinal,lexeme.section,section.title,
        lexeme.language,lexeme.kind,lexeme.etymology ?? null,i,sense.parent ?? null,
        form ? [form.relation,form.target,form.language] : null,senseBlock(section,sense.block,sense.block_path)]);
      ++count;
      for (const [role,paths] of [['examples','example_paths'],['quotations','quotation_paths'],['notes','note_paths']])
        for (const [j,root] of sense[role].entries())
          sha256 = extendFrame(sha256,[role,senseBlock(section,root,sense[paths]?.[j])]);
    }
  }
  return {sha256,count};
}

// Source, target and fragment are validated, NUL-free DAL1 strings. Store
// one chain per source kind; the same main aliases overlay every named language.
export function recordRedirectEdge(edges, alias, sourceBound=false, routes) {
  const {source_kind,source_title,target_title,fragment,xml_target}=alias;
  if (sourceBound) assert.equal(xml_target,target_title,'Compiled XML target differs from SQL-checked destination');
  if (routes) {
    // Same NUL-free fields and order as the source-side selected route.
    // A local namespace 0 is not an absent (interwiki or virtual) namespace.
    const prior=routes[source_kind] ? Buffer.from(routes[source_kind],'hex') : emptyKeys;
    routes[source_kind]=createHash('sha256').update(prior)
      .update([source_title,alias.source_namespace,target_title,alias.target_namespace ?? '-',alias.target_kind ?? '',alias.target_key].join('\0'))
      .digest('hex');
  }
  const previous = edges[source_kind] ? Buffer.from(edges[source_kind], 'hex') : emptyKeys;
  edges[source_kind] = createHash('sha256').update(previous)
    .update(source_title + '\0' + target_title + '\0' + fragment, 'utf8').digest('hex');
}

// The native source pass looks up these exact Reader search keys in the
// selected XML. The SQL-normalized target and rendered destination are not
// substitutes for the XML target field stored in the physical DAL1 record.
export function extendXmlMainTargets(previous, alias) {
  if (alias.source_kind !== 'language') return previous;
  assert.equal(alias.source_namespace,0,'Main redirect source namespace differs');
  return createHash('sha256').update(previous,'hex').update(alias.source_title+'\0'+alias.xml_target,'utf8').digest('hex');
}

// Preserve the physical XML field's independent fingerprint. A matching
// fingerprint is not enough if the key used by readEntry routes elsewhere.
export function recordXmlMainTarget(stat, alias) {
  if (alias.source_kind !== 'language') return;
  stat.xmlMainTargetsSha256 = extendXmlMainTargets(stat.xmlMainTargetsSha256, alias);
  if (alias.target_title !== alias.xml_target) ++stat.xmlMainDestinationMismatches;
}

// DAL1 stores a source once. Reader selections count it in every matching
// view; an orphaned kind appears once in Web's neutral alias collection.
function aliasSelections(sources, physical, kinds) {
  if (!sources || !Number.isSafeInteger(physical) || physical < 0) return;
  const views=new Map(), byKind=new Map();
  for (const kind of kinds) views.set(kind,(views.get(kind) ?? 0)+1);
  let rows=0, selections=0, orphanFeature;
  for (const [key,n] of Object.entries(sources)) {
    const kind=key.split('/')[1];
    if (!kind || !Number.isSafeInteger(n) || n < 0) return;
    if (!n) continue;
    byKind.set(kind,(byKind.get(kind) ?? 0)+n);
    if (kind !== 'language' && !views.has(kind)) orphanFeature ??= kind;
    rows+=n; selections+=n*(views.get(kind) ?? 1);
  }
  if (rows===physical && Number.isSafeInteger(selections)) return {selections,byKind,orphanFeature};
}

// Same owner frame as the Reader view fingerprint; the final eight bytes
// are an unsigned big-endian selection count. Zero-count views are present.
function aliasViewFingerprint(counts){
  const hash=createHash('sha256'), size=Buffer.alloc(8);
  for(const [owner,n] of Array.from(counts,([k,n])=>[Buffer.from(k),n]).sort((a,b)=>Buffer.compare(a[0],b[0]))){
    size.writeBigUInt64BE(BigInt(n));hash.update(owner).update('\0').update(size);
  }
  return hash.digest('hex');
}

function compareAliasViewCounts(stat,scan,members,counts,reason){
  if(reason)return {nativeAliasViewCountComparison:reason};
  const names=(stat.languageCatalog ?? []).map(([name])=>name);
  if(names.length!==members.filter(([f])=>f.startsWith('languages/')).length || new Set(names).size!==names.length)
    return {nativeAliasViewCountComparison:'incomplete-web-index'};
  const web=new Map();
  const add=(kind,heading='')=>web.set(kind+'\0'+heading,counts.byKind.get(kind) ?? 0);
  for(const heading of names)add('language',heading);
  if(!names.length && counts.byKind.has('language'))add('language'); // neutral alias view
  for(const [f] of members)if(!isAliasMember(f) && !f.startsWith('languages/'))add(f.split('.')[0].replace('-','_'));
  const sha256=aliasViewFingerprint(web);
  const result={nativeAliasViewCountComparison:sha256===scan.nativeAliasViewCountsSha256?'matched':'different',
    webAliasViewCountsSha256:sha256};
  if(result.nativeAliasViewCountComparison==='different' && scan.nativeAliasViewCounts){
    const native=scan.nativeAliasViewCounts,examples=[];let views=0;
    const record=(key,w,n)=>{
      ++views;
      if(examples.length<8){const [kind,h]=key.split('\0');examples.push({kind,heading:h||null,web:w,native:n});}
    };
    for(const [key,n] of web)if(native.get(key)!==n)record(key,n,native.get(key) ?? null);
    for(const [key,n] of native)if(!web.has(key))record(key,null,n);
    result.aliasViewCountDifferences={views,examples};
  }
  return result;
}

function compareReaderViews(inventory, scan, edges, decoded, aliasSources, physicalAliasCount, routes) {
  const result = {nativeSearchKeyComparison:'unreported', nativeRedirectEdgeComparison:'unreported', nativeSectionDestinationComparison:'unreported',nativeDefinitionRunComparison:'unreported',nativeSenseOwnerComparison:'unreported',nativeDirectTableComparison:'unreported',nativeTableLinkLanguageComparison:'unreported',nativeTableCaptionComparison:'unreported',nativeBodyDestinationComparison:'unreported'};
  if (!scan.nativeSearchKeysSha256 && !scan.nativeRedirectEdgesSha256 && !scan.nativeSectionDestinationsSha256 && !scan.nativeDefinitionRuns && !scan.nativeSenseOwners && !scan.nativeBodyDestinations && !scan.nativeDirectTables) return result;
  const views = [...inventory.ordinary], kinds = new Set(views.map(([kind])=>kind));
  for (const kind of Object.keys(inventory.redirects)) {
    if (kinds.has(kind)) continue;
    if (kind !== 'language') {
      if (scan.nativeSearchKeysSha256) result.nativeSearchKeyComparison = 'unselectable-redirect-kind';
      if (scan.nativeRedirectEdgesSha256) result.nativeRedirectEdgeComparison = 'unselectable-redirect-kind';
      if (scan.nativeSectionDestinationsSha256) result.nativeSectionDestinationComparison = 'unselectable-redirect-kind';
      if (scan.nativeBodyDestinations) result.nativeBodyDestinationComparison = 'unselectable-redirect-kind';
      if (scan.nativeDirectTables?.captionDisclosures) result.nativeTableCaptionComparison = 'unselectable-redirect-kind';
      if (scan.nativeDirectTables?.linkLanguages) result.nativeTableLinkLanguageComparison = 'unselectable-redirect-kind';
      if (scan.nativeDirectTables) result.nativeDirectTableComparison = 'unselectable-redirect-kind';
      if (scan.nativeSenseOwners) result.nativeSenseOwnerComparison = 'unselectable-redirect-kind';
      if (scan.nativeDefinitionRuns) result.nativeDefinitionRunComparison = 'unselectable-redirect-kind';
      return {...result,nativeUnselectableKind:kind};
    }
    views.push([kind,'',emptyKeys.toString('hex'),emptyKeys.toString('hex'),emptyCounted(),emptyCounted(),emptyCounted(),emptyTables(scan.nativeDirectTables)]);
  }
  const descriptors = views.map(([kind,heading,ordinary,sections,definitions,senseOwners,bodyDestinations,tables]) => ({
    kind, ordinary, sections, definitions, senseOwners, bodyDestinations, tables, tableLinkLanguages:tables?.linkLanguages, tableCaptions:tables?.captionDisclosures, owner:Buffer.from(kind + '\0' + heading + '\0')
  })).sort((a,b)=>Buffer.compare(a.owner,b.owner));
  if (scan.nativeSearchKeysSha256) {
    const keys = createHash('sha256');
    for (const {kind,owner,ordinary} of descriptors) {
      keys.update(owner).update(ordinary,'hex').update(inventory.redirects[kind] ?? emptyKeys, 'hex');
    }
    result.webSearchKeysSha256 = keys.digest('hex');
    result.nativeSearchKeyComparison = result.webSearchKeysSha256 === scan.nativeSearchKeysSha256 ? 'matched' : 'different';
  }
  function compareCounted(field,proof,key,webKey,emptyStatus) {
    if (!proof) return;
    if (!decoded || descriptors.some(v=>!validDigest(v[field]?.sha256) ||
        !Number.isSafeInteger(v[field].count) || v[field].count < 0)) {
      result[key] = 'incomplete-web-decode';
      return;
    }
    const hash = createHash('sha256');
    let count = 0;
    for (const v of descriptors) {
      hash.update(v.owner).update(v[field].sha256,'hex');
      count += v[field].count;
    }
    const sha256 = hash.digest('hex');
    result[webKey] = {count,sha256};
    result[key] = count !== proof.count || sha256 !== proof.sha256 ? 'different' : count ? 'matched' : emptyStatus;
  }
  compareCounted('definitions',scan.nativeDefinitionRuns,'nativeDefinitionRunComparison','webDefinitionRuns','no-direct-definitions');
  compareCounted('bodyDestinations',scan.nativeBodyDestinations,'nativeBodyDestinationComparison','webBodyDestinations','no-direct-body-destinations');
  compareCounted('tableCaptions',scan.nativeDirectTables?.captionDisclosures,'nativeTableCaptionComparison','webTableCaptions','no-caption-disclosures');
  compareCounted('tableLinkLanguages',scan.nativeDirectTables?.linkLanguages,'nativeTableLinkLanguageComparison','webTableLinkLanguages','no-tagged-table-links');
  compareCounted('tables',scan.nativeDirectTables,'nativeDirectTableComparison','webDirectTables','no-direct-tables');
  compareCounted('senseOwners',scan.nativeSenseOwners,'nativeSenseOwnerComparison','webSenseOwners','no-organized-senses');
  if (scan.nativeSectionDestinationsSha256) {
    if (!decoded || descriptors.some(view=>!validDigest(view.sections))) result.nativeSectionDestinationComparison = 'incomplete-web-decode';
    else {
      const hash = createHash('sha256');
      for (const {owner,sections} of descriptors) hash.update(owner).update(sections,'hex');
      result.webSectionDestinationsSha256 = hash.digest('hex');
      result.nativeSectionDestinationComparison = result.webSectionDestinationsSha256 === scan.nativeSectionDestinationsSha256 ? 'matched' : 'different';
    }
  }
  if (scan.nativeRedirectEdgesSha256) {
    if (!edges) return {...result,nativeRedirectEdgeComparison:'incomplete-web-decode'};
    const hash = createHash('sha256');
    for (const {kind,owner} of descriptors) hash.update(owner).update(edges[kind] ?? emptyKeys, 'hex');
    result.webRedirectEdgesSha256 = hash.digest('hex');
    result.nativeRedirectEdgeComparison = result.webRedirectEdgesSha256 === scan.nativeRedirectEdgesSha256 ? 'matched' : 'different';
    if (scan.nativeSourceRedirectSql && aliasSources) {
      // The same main alias appears once per language view. Compare selections,
      // not the smaller physical alias count or the distinct destination count.
      const counts=aliasSelections(aliasSources,physicalAliasCount,descriptors.map(v=>v.kind));
      if (counts && [...counts.byKind.keys()].every(kind=>descriptors.some(v=>v.kind===kind))) {
        result.webSqlAliasViews=counts.selections;
        if (routes && [...counts.byKind.keys()].every(kind=>validDigest(routes[kind]))) {
          const routing=createHash('sha256');
          for (const {kind,owner} of descriptors) routing.update(owner).update(routes[kind] ?? emptyKeys,'hex');
          result.webNamespaceRoutesSha256=routing.digest('hex');
        }
      }
    }
  }
  return result;
}

export function countAliasSource(counts, namespace, kind, amount = 1) {
  const key = namespace + '/' + kind;
  counts[key] = (counts[key] ?? 0) + amount;
}

export const editionViewportWidths = Object.freeze([1000, 640]);

export function validViewportCounts(stat, persisted=false) {
  const {indexed,decoded,views,layout}=stat;
  if (!Number.isSafeInteger(indexed) || !Number.isSafeInteger(decoded) || decoded < 0 || decoded > indexed ||
      !Array.isArray(views) || views.length !== editionViewportWidths.length) return false;
  if ((persisted || layout !== undefined) && (!Array.isArray(layout) || layout.length !== views.length)) return false;
  // Iterate the declared widths, not the supplied array: every([]) and holes
  // otherwise silently turn absent evidence into a completed layout pass.
  return editionViewportWidths.every((width,i)=>Number.isSafeInteger(views[i]) && views[i] >= 0 && views[i] <= decoded &&
    (layout === undefined || layout[i]?.width === width));
}

// Distinct destinations (possibly zero) measure output, not source retention.
// nativeScan has checked the selected input total, namespace distributions and
// index seal. Keep this verdict independent of rendering and Reader findings.
function sourcePageIdentities(scan) {
  if (scan.nativeComparison !== 'matched') return 'no-bound-scan';
  if (scan.nativeXmlIndexedRevisionRows > scan.nativeProducerDistinctRevisionIdRows) return 'repeated-page-revisions';
  const pages = scan.nativeXmlInputPages;
  if (!Number.isSafeInteger(pages) || scan.nativeProducerPageComparison !== 'matched-by-namespace' ||
      scan.nativeXmlPageComparison !== 'matched-by-namespace') return 'missing-namespace-comparison';
  if (!scan.nativeProducerIndexSha256 || scan.nativeXmlPageIdsIndexSha256 !== scan.nativeProducerIndexSha256)
    return 'missing-index-membership';
  if (scan.nativeXmlDistinctPageIdRows !== pages) return 'missing-distinct-pages';
  if (scan.nativeXmlIndexedRevisionRows !== pages) return 'missing-page-revisions';
  if (scan.nativeProducerDistinctRevisionIdRows !== pages) return 'missing-distinct-revisions';
  return 'matched';
}

export function editionCoverage(stat, scan, members, mainSources) {
  assert.equal(members.length, stat.members, 'Coverage inventory size differs');
  const enumerated = stat.members === stat.completedMembers && stat.indexFailures === 0;
  const fullLayoutAtBothWidths = enumerated && members.length > 0 && validViewportCounts(stat) && stat.indexed > 0 && stat.decoded === stat.indexed &&
    stat.views.every(count => count === stat.indexed);
  const coverage = {...scan, enumerated, fullLayoutAtBothWidths,
    emptyCatalog: stat.selectedStatus === 'empty' && stat.members === 0};
  // The presentation scan excludes authored display titles from its empty
  // count. The terminal still explains those title-only bodies to readers.
  // Count stored direct records only, not every visit through an alias.
  if (stat.bodylessLanguageRecords?.count) coverage.readerReviewPending=true;
  if (scan.nativeEmptyLanguageRecords!==undefined) {
    if (!enumerated || stat.decoded!==stat.indexed) coverage.nativeEmptyLanguageComparison='incomplete-web-decode';
    else if (members.some(([name])=>!isReaderMember(name))) coverage.nativeEmptyLanguageComparison='unselectable-native-member';
    else if (stat.aliasOverlay?.collisions) coverage.nativeEmptyLanguageComparison='reader-key-collision';
    else {
      const bodies=stat.bodylessLanguageRecords;
      coverage.webEmptyLanguageRecords=bodies ? bodies.count-bodies.displayTitleOnly : 0;
      coverage.nativeEmptyLanguageComparison=coverage.webEmptyLanguageRecords===scan.nativeEmptyLanguageRecords ? 'matched' : 'different';
    }
    if (coverage.nativeEmptyLanguageComparison!=='matched') coverage.readerReviewPending=true;
  }
  if (scan.nativeDefinitionExample) {
    const views=stat.definitionExampleViews ?? editionViewportWidths.map(()=>0);
    coverage.definitionExampleViews=views;
    coverage.nativeDefinitionExampleComparison=views.length===editionViewportWidths.length && views.every(n=>n===1)
      ? 'matched' : 'not-observed';
    if (coverage.nativeDefinitionExampleComparison!=='matched') coverage.readerReviewPending=true;
  }
  if (stat.sourceInventorySha256 !== undefined) {
    coverage.sourcePageIdentities = sourcePageIdentities(scan);
    if (coverage.sourcePageIdentities === 'repeated-page-revisions') coverage.readerReviewPending = true;
    // The original prefix may be a valid normalized alias, but local SQL
    // titles alone cannot attest to its routing. Leave that evidence open.
    if (scan.nativeProducerPageSql?.namespacePrefixes?.other > 0) coverage.readerReviewPending = true;
  }
  // Rendering every row is coverage, not disposition of a known Reader finding.
  // Don't turn a missing or differently bound Reader summary into a clean scan.
  if (scan.nativeXmlMainRedirectTargets) {
    const {selected, ambiguous, sha256} = scan.nativeXmlMainRedirectTargets;
    let verdict;
    if (!enumerated || stat.decoded !== stat.indexed) verdict = 'incomplete-decode';
    else if ((stat.decodedAliasSources?.['0/language'] ?? 0) !== selected) verdict = 'different';
    else if (ambiguous) verdict = 'ambiguous-source';
    else if (stat.xmlMainTargetsSha256 !== sha256) verdict = 'different';
    else if (stat.xmlMainDestinationMismatches > 0) verdict = 'different-destination';
    else verdict = selected ? 'matched' : 'no-emitted-main-redirects';
    coverage.mainRedirectTargetComparison = verdict;
    if (verdict !== 'matched' && verdict !== 'no-emitted-main-redirects') coverage.readerReviewPending = true;
  }
  if(['different-namespace-census','different-main-dispositions','different-reviewed-revisions'].includes(scan.datedEmptySource?.comparison))
    coverage.readerReviewPending=true;
  // The scan can attest to the right generation and still contradict it.
  // No redirect or ordinary record can come from a publication with no members.
  if (coverage.emptyCatalog && scan.nativeComparison === 'matched' && scan.nativeDistinctDestinations > 0) {
    coverage.nativeRecordsInEmptyCatalog = scan.nativeDistinctDestinations;
    coverage.readerReviewPending = true;
  }
  // A successful mount can show a title at both widths but lose all expected
  // body text at one, or omit a single expected run while other text remains.
  // A missing fragment is a review candidate, not proof of a corrupt generation.
  // Visible Writer diagnostics need disposition even without a script-error
  // span; a literal quotation remains a review candidate, not a proven loss.
  // Failed paint/keyboard samples do not erase successful mounts or qualify delivery.
  if (stat.aliasOverlay?.collisions > 0 || stat.categories?.sample > 0 || stat.categories?.reviewedLanguageBannerConflicts > 0 || stat.compilerFallbackErrors || scan.nativeScanStatus === 'failed' || stat.categories?.missingHeading > 0 ||
      stat.categories?.unreachableTextNodes > 0 || stat.categories?.missingTextCandidates > 0 || stat.categories?.unresolvedLocalFragments > 0 ||
      stat.categories?.decodedScriptErrorFields > 0 || stat.categories?.visibleCompilerDiagnosticCandidates > 0 ||
      stat.categories?.visiblePropertyInvocationCandidates > 0 || stat.categories?.visiblePositionalParameterCandidates > 0 ||
      stat.categories?.citationMarkerDestinationCandidates > 0 || stat.categories?.visibleCitationMarkupCandidates > 0 || stat.categories?.emptyVisibleBody > 0 || stat.categories?.missingRepeatedSectionSenses > 0 || stat.categories?.missingSectionSenses > 0 ||
      stat.categories?.sectionSenseOrder > 0 || stat.categories?.surplusSectionSenses > 0 || stat.categories?.sectionLinkMismatches > 0 ||
      stat.categories?.visibleTableTailCandidates > 0 || stat.categories?.tableGridMismatches > 0 || stat.categories?.senseDetailMismatches > 0)
    coverage.readerReviewPending = true;
  if (stat.namespaceCoverageTotals?.reviewed_nonlexical_rows > 0)
    coverage.reviewedExclusionSources = scan.nativeXmlStoredExclusions === stat.namespaceCoverageTotals.reviewed_nonlexical_rows
      ? 'matched' : 'not-verified';
  if (enumerated && stat.namespaceCoverageTotals) {
    const mismatches = [];
    let expected = stat.expectedNamespaceRecords, observed = stat.byKind, field = 'indexed';
    const aliases = stat.decodedAliasSources;
    const decoded = stat.decoded === stat.indexed;
    if (decoded && (stat.expectedAliasSources || stat.legacyNamespacePages))
      assert.equal(Object.values(aliases).reduce((sum,n) => sum+n,0), stat.byKind.alias ?? 0,
        'Decoded redirect count differs from alias index');
    if (decoded && stat.legacyNamespacePages) {
      // Legacy reports count completed pages without splitting redirects out.
      // Add the decoded redirect sources to the ordinary records in each kind.
      expected = {};
      observed = {...stat.byKind};
      delete observed.alias;
      field = 'sourceRecords';
      for (const [key,pages] of Object.entries(stat.legacyNamespacePages)) {
        const kind = key.split('/')[1];
        expected[kind] = (expected[kind] ?? 0) + pages;
      }
      for (const [key,records] of Object.entries(aliases)) {
        const kind = key.split('/')[1];
        observed[kind] = (observed[kind] ?? 0) + records;
      }
    }
    if (expected) {
      for (const kind of new Set([...Object.keys(expected), ...Object.keys(observed)])) {
        const count = expected[kind] ?? 0, actual = observed[kind] ?? 0;
        if (kind === 'language' ? actual < count : actual !== count)
          mismatches.push({kind,relation:kind === 'language' ? 'minimum' : 'exact',expected:count,[field]:actual});
      }
    } else {
      const count = stat.namespaceCoverageTotals.expanded_pages + stat.namespaceCoverageTotals.fallback_pages;
      if (stat.indexed < count)
        mismatches.push({kind:'all',relation:'minimum',expected:count,indexed:stat.indexed});
    }
    coverage.namespaceRecordMismatches = mismatches;
    const limits = stat.expectedAliasSources ?? stat.legacyNamespacePages;
    if (decoded && limits) {
      coverage.namespaceAliasMismatches = [];
      for (const key of new Set([...Object.keys(limits), ...Object.keys(aliases)])) {
        const limit = limits[key] ?? 0, records = aliases[key] ?? 0;
        if (stat.expectedAliasSources ? records !== limit : records > limit) {
          const [namespace,kind] = key.split('/');
          coverage.namespaceAliasMismatches.push({sourceNamespace:Number(namespace),sourceKind:kind,
            [stat.expectedAliasSources ? 'expected' : 'maximum']:limit,decoded:records});
        }
      }
    }
  }
  const bounds = stat.reviewedSourceRedirectBounds ?? scan.nativeXmlRedirectBounds;
  if (bounds && stat.legacyNamespacePages && enumerated && stat.decoded === stat.indexed) {
    // A legacy report has no alias split. Compare the actual DAL1 sources to
    // the independent source census, not to an alias count invented from hits.
    for (const [key,[minimum,maximum]] of Object.entries(bounds)) {
      const count = stat.decodedAliasSources[key] ?? 0;
      if (count < minimum || count > maximum) {
        const [ns,kind] = key.split('/');
        coverage.namespaceAliasMismatches.push({sourceNamespace:Number(ns),sourceKind:kind,minimum,maximum,decoded:count,
          basis:stat.reviewedSourceRedirectBounds ? 'reviewed-source-index' : 'selected-xml'});
      }
    }
  }
  if (mainSources) {
    const proof = mainSourceCoverage(mainSources, stat.mainSourceMask, stat, enumerated);
    coverage.reviewedMainSources = proof;
    if (scan.nativeSqlMainRedirectIds) {
      coverage.nativeSqlRedirectComparison = !proof.sqlMainRedirectIds ? 'incomplete-web-decode' :
        JSON.stringify(scan.nativeSqlMainRedirectIds)!==JSON.stringify(proof.sqlMainRedirectIds) ? 'different' :
          proof.sqlMainRedirectIds.length ? 'matched-emitted' : 'no-emitted-main-redirects';
      if (['different','incomplete-web-decode'].includes(coverage.nativeSqlRedirectComparison)) coverage.readerReviewPending=true;
    } else if (proof.sqlMainRedirectIds) coverage.nativeSqlRedirectComparison='unreported';
    if (proof.status === 'count-mismatch')
      (coverage.namespaceRecordMismatches ??= []).push({kind:'language',relation:'exact',
        expected:proof.expectedCompleted,distinctMainSourceKeys:proof.indexed});
  }
  if(scan.nativeMainTitles){
    const {includesAliases,observed}=scan.nativeMainTitles;
    const catalog=stat.languageCatalog??[], keys=stat.searchKeyIndexes?.ordinary.filter(([kind])=>kind==='language')??[];
    const named=members.filter(([name])=>name.startsWith('languages/')).length;
    const sizes=new Map(catalog.map(([name,,n])=>[name,n]));
    let verdict;
    if(!enumerated||stat.decoded!==stat.indexed||keys.length!==named||sizes.size!==named||keys.some(([,name])=>!sizes.has(name)))verdict='incomplete-web-decode';
    else if(members.some(([name])=>!isReaderMember(name)))verdict='unselectable-native-member';
    else if(stat.aliasOverlay?.collisions)verdict='reader-key-collision';
    else {
      // Rows are unique and sorted within each heading. Identical ordered key
      // fingerprints represent the same title set, even for different languages.
      // Partial intersections are not an exact count: retain the bounds as such.
      const groups=new Map();
      for(const [,name,hash] of keys)groups.set(hash,sizes.get(name));
      let lower=0,upper=0,ties=0;
      for(const count of groups.values()){
        upper+=count;
        if(count>lower){lower=count;ties=1;}else if(count===lower)ties++;
      }
      if(ties>1)lower++; // different largest sets of equal size cannot coincide
      const aliases=Object.entries(stat.decodedAliasSources??{}).reduce((n,[key,count])=>n+(key.endsWith('/language')?count:0),0);
      if(stat.mainTitleUnion)lower=upper=stat.mainTitleUnion.keys.length;
      else if(stat.mainTitleOverflow)lower=upper=stat.mainTitleOverflow.ordinary;
      if(includesAliases){lower+=aliases;upper+=aliases;}
      const credited=coverage.reviewedMainSources;
      if(credited)lower=upper=credited.indexed-(includesAliases?0:aliases);
      coverage.webMainTitleBounds={minimum:lower,maximum:upper};
      verdict=observed<lower||observed>upper?'different':lower===upper?'matched':'within-bounds';
    }
    coverage.nativeMainTitleComparison=verdict;
    // A plausible count is not independent confirmation of the union.
    if(verdict!=='matched'||scan.nativeMainTitles.expected!==observed)coverage.readerReviewPending=true;
  }
  if (scan.nativeComparison === 'matched') {
    if (!enumerated) coverage.nativeComparison = 'incomplete-web-index';
    else {
      let hasAliases = false;
      // Older native summaries could finish without visiting a nonstandard member.
      for (const [name] of members) {
        if (isAliasMember(name)) hasAliases = true;
        if (!isReaderMember(name)) {
          coverage.nativeComparison = 'unselectable-native-member';
          coverage.nativeUnselectableMember = name;
          if (scan.nativeSearchKeysSha256) coverage.nativeSearchKeyComparison = 'unselectable-native-member';
          if (scan.nativeRedirectEdgesSha256) coverage.nativeRedirectEdgeComparison = 'unselectable-native-member';
          if (scan.nativeBodyDestinations) coverage.nativeBodyDestinationComparison = 'unselectable-native-member';
          if (scan.nativeDirectTables?.captionDisclosures) coverage.nativeTableCaptionComparison = 'unselectable-native-member';
          if (scan.nativeDirectTables?.linkLanguages) coverage.nativeTableLinkLanguageComparison = 'unselectable-native-member';
          if (scan.nativeDirectTables) coverage.nativeDirectTableComparison = 'unselectable-native-member';
          if (scan.nativeSenseOwners) coverage.nativeSenseOwnerComparison = 'unselectable-native-member';
          if (scan.nativeDefinitionRuns) coverage.nativeDefinitionRunComparison = 'unselectable-native-member';
          if (scan.nativeSectionDestinationsSha256) coverage.nativeSectionDestinationComparison = 'unselectable-native-member';
          break;
        }
      }
      if (coverage.nativeComparison === 'matched') {
        coverage.storedRecordsMinusNativeDestinations = stat.indexed - scan.nativeDistinctDestinations;
        // Without an alias sidecar there is no coalescing: every selectable
        // ordinary key resolves directly to its own (kind, heading, title).
        // Counting both widths or authenticating the report is not enough.
        if (stat.selectedStatus === 'built' && !hasAliases && coverage.storedRecordsMinusNativeDestinations !== 0) {
          coverage.nativeDirectRecordMismatch = {indexed:stat.indexed, nativeDistinct:scan.nativeDistinctDestinations};
          coverage.readerReviewPending = true;
        }
        Object.assign(coverage,compareReaderViews(stat.searchKeyIndexes, scan,
          stat.decoded === stat.indexed ? stat.redirectEdges : undefined, stat.decoded === stat.indexed, stat.decodedAliasSources, stat.byKind?.alias ?? 0, stat.namespaceRoutes));
      }
    }
  }
  if (stat.aliasOverlay || scan.nativeAliasViews !== undefined) {
    // An authenticated compact summary can report alias_views without the
    // optional SQL proof. Compare it without loading the search index again.
    let reason, counts;
    const physical=stat.byKind?.alias ?? 0, direct=stat.indexed-physical;
    if (!enumerated) reason='incomplete-web-index';
    else if (members.some(([name])=>!isReaderMember(name))) reason='unselectable-native-member';
    else if (stat.aliasOverlay?.collisions > 0) reason='reader-key-collision';
    else if (stat.decoded!==stat.indexed || !stat.byKind || direct<0 ||
        (members.some(([name])=>isAliasMember(name)) && stat.aliasOverlay?.checked!==direct)) reason='incomplete-web-decode';
    else {
      const kinds=[];
      for (const [name] of members) if (!isAliasMember(name)) {
        kinds.push(name.startsWith('languages/') ? 'language' : name.split('.')[0].replace('-','_'));
      }
      counts=aliasSelections(stat.decodedAliasSources,physical,kinds);
      if (!counts) reason='incomplete-web-decode';
      else {
        coverage.webAliasSelections=counts.selections;
        if (counts.orphanFeature) {
          reason='unselectable-redirect-kind';
          if (scan.nativeComparison==='matched') {
            coverage.nativeUnselectableKind=counts.orphanFeature;
            coverage.readerReviewPending=true;
          }
        }
        const join=stat.aliasDestinationState;
        if(join?.checkedMembers===members.length-1 && stat.aliasOverlay){
          if(join.invalidTargets){
            coverage.invalidAliasTargets={count:join.invalidTargets,first:join.firstInvalid};
            coverage.readerReviewPending=true;
          }else{
            coverage.webAliasDestinations=join.aliasDestinations;
            coverage.webDistinctDestinations=direct+join.aliasDestinations;
            if(!reason && scan.nativeComparison==='matched'){
              coverage.nativeDestinationCountComparison=coverage.webDistinctDestinations===scan.nativeDistinctDestinations?'matched':'different';
              if(coverage.nativeDestinationCountComparison==='different')coverage.readerReviewPending=true;
            }
          }
        }
        // Even without the route join, counts outside this interval are impossible.
        const maximum=direct+counts.selections;
        if (!reason && scan.nativeComparison==='matched' && stat.selectedStatus==='built' && stat.aliasOverlay &&
            (scan.nativeDistinctDestinations<direct || scan.nativeDistinctDestinations>maximum)) {
          coverage.nativeDestinationBoundsMismatch={minimum:direct,maximum,nativeDistinct:scan.nativeDistinctDestinations};
          coverage.readerReviewPending=true;
        }
      }
    }
    if (scan.nativeAliasViewCountsSha256) {
      Object.assign(coverage,compareAliasViewCounts(stat,scan,members,counts,reason));
      delete coverage.nativeAliasViewCounts;
      if(coverage.nativeAliasViewCountComparison!=='matched')coverage.readerReviewPending=true;
    }
    if (scan.nativeAliasViews !== undefined) {
      coverage.nativeAliasSelectionComparison=reason ?? (counts.selections===scan.nativeAliasViews ? 'matched' : 'different');
      if (coverage.nativeAliasSelectionComparison!=='matched') coverage.readerReviewPending=true;
    }
  }
  if (scan.nativeComparison === 'matched') {
    const named = members.filter(([name]) => /^languages\/[0-9a-f]{64}\.wikblb(?:\.xz)?$/.test(name)).length;
    if (!scan.nativeLanguageCatalogSha256) coverage.nativeLanguageCatalogComparison = 'unreported';
    else if (coverage.nativeComparison !== 'matched') coverage.nativeLanguageCatalogComparison = coverage.nativeComparison;
    else {
      const rows = stat.languageCatalog ?? [];
      if (rows.length !== named) coverage.nativeLanguageCatalogComparison = 'incomplete-web-index';
      else {
        // Match Python's Unicode scalar order rather than JS UTF-16 order.
        const ordered = [...rows].sort(([a],[b]) => Buffer.compare(Buffer.from(a),Buffer.from(b)));
        coverage.webLanguageCatalogSha256 = digest(JSON.stringify(ordered));
        coverage.nativeLanguageCatalogComparison = coverage.webLanguageCatalogSha256 === scan.nativeLanguageCatalogSha256
          ? 'matched' : 'different';
      }
    }
    // Preserve old diagnostic-only reports, but they cannot qualify a
    // source-bound edition's named language members for this comparison.
    if ((scan.nativeLanguageCatalogSha256 || (named && stat.sourceInventorySha256 !== undefined)) &&
        coverage.nativeLanguageCatalogComparison !== 'matched') {
      coverage.nativeLanguageCatalogIssue = coverage.nativeLanguageCatalogComparison;
      coverage.readerReviewPending = true;
    }
  }
  if (scan.nativeSourceRedirectSql) {
    const edges=coverage.nativeRedirectEdgeComparison;
    coverage.sourceRedirectSelectionComparison = edges!=='matched' ? (edges ?? (coverage.nativeComparison==='matched' ? 'incomplete-web-decode' : coverage.nativeComparison)) :
      coverage.webSqlAliasViews===undefined ? 'incomplete-web-decode' :
      coverage.webSqlAliasViews===scan.nativeSourceRedirectSql.checkedAliasViews ?
        (coverage.webSqlAliasViews ? 'matched-materialized' : 'no-materialized-redirects') : 'different-alias-view-count';
    const expected=scan.nativeSourceRedirectSql.namespaceRoutesSha256;
    const selections=coverage.sourceRedirectSelectionComparison;
    coverage.sourceRedirectRoutingComparison = !expected ? 'unreported' :
      !['matched-materialized','no-materialized-redirects'].includes(selections) ? selections :
      !coverage.webNamespaceRoutesSha256 ? 'incomplete-web-decode' :
      expected===coverage.webNamespaceRoutesSha256 ? selections : 'different-routing';
    if (!['matched-materialized','no-materialized-redirects'].includes(coverage.sourceRedirectRoutingComparison))
      coverage.readerReviewPending=true;
  }
  if (scan.nativeDefinitionRuns && !['matched','no-direct-definitions'].includes(coverage.nativeDefinitionRunComparison)) {
    coverage.nativeDefinitionRunComparison ??= coverage.nativeComparison;
    coverage.readerReviewPending = true;
  }
  if (scan.nativeBodyDestinations && !['matched','no-direct-body-destinations'].includes(coverage.nativeBodyDestinationComparison)) {
    coverage.nativeBodyDestinationComparison ??= coverage.nativeComparison;
    coverage.readerReviewPending = true;
  }
  if (scan.nativeDirectTables?.captionDisclosures && !['matched','no-caption-disclosures'].includes(coverage.nativeTableCaptionComparison)) {
    coverage.nativeTableCaptionComparison ??= coverage.nativeComparison === 'matched' ? 'incomplete-web-decode' : coverage.nativeComparison;
    coverage.readerReviewPending = true;
  }
  if (scan.nativeDirectTables?.linkLanguages && !['matched','no-tagged-table-links'].includes(coverage.nativeTableLinkLanguageComparison)) {
    coverage.nativeTableLinkLanguageComparison ??= coverage.nativeComparison === 'matched' ? 'incomplete-web-decode' : coverage.nativeComparison;
    coverage.readerReviewPending = true;
  }
  if (scan.nativeDirectTables && !['matched','no-direct-tables'].includes(coverage.nativeDirectTableComparison)) {
    coverage.nativeDirectTableComparison ??= coverage.nativeComparison;
    coverage.readerReviewPending = true;
  }
  if (scan.nativeSenseOwners && !['matched','no-organized-senses'].includes(coverage.nativeSenseOwnerComparison)) {
    coverage.nativeSenseOwnerComparison ??= coverage.nativeComparison;
    coverage.readerReviewPending = true;
  }
  if(scan.nativeDirectLanguageRedirects){
    const languageMembers=members.filter(([name])=>name.startsWith('languages/')).length;
    const views=stat.languageFollows;
    if(coverage.nativeComparison!=='matched')coverage.nativeDirectLanguageRedirectComparison=coverage.nativeComparison;
    else if(!enumerated || stat.decoded!==stat.indexed || !members.every(([name])=>isReaderMember(name)) ||
        stat.aliasOverlay?.collisions || !Array.isArray(views) || views.length!==languageMembers ||
        new Set(views.map(v=>v[0])).size!==views.length)coverage.nativeDirectLanguageRedirectComparison='incomplete-web-index';
    else{
      const proof=languageFollowProof(views);coverage.webDirectLanguageRedirects=proof;
      const matched=proof.count===scan.nativeDirectLanguageRedirects.count && proof.sha256===scan.nativeDirectLanguageRedirects.sha256;
      coverage.nativeDirectLanguageRedirectComparison=matched?'matched':'different';
      if(!matched && scan.nativeDirectLanguageRedirectViews)
        coverage.directLanguageRedirectDifferences=differentLanguageFollows(views,scan.nativeDirectLanguageRedirectViews);
    }
    delete coverage.nativeDirectLanguageRedirectViews;
    if(coverage.nativeDirectLanguageRedirectComparison!=='matched')coverage.readerReviewPending=true;
  }
  // A current paired intake needs a native scan bound to these same sources.
  // Absence is incomplete evidence, not a failed native test or a lost Web view.
  if (coverage.nativeComparison === 'no-reader-table' || (stat.sourceInventorySha256 !== undefined && coverage.nativeComparison !== 'matched'))
    coverage.nativeScanEvidenceMissing = true;
  return coverage;
}
