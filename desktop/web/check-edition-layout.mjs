// node check-edition-layout.mjs <local-editions.tsv> <new-output-dir> <edition> [...]
// Writes a summary per edition and one JSON line per failed/candidate check.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {constants, createReadStream} from 'node:fs';
import {lstat, mkdir, open, readFile, realpath, rename, writeFile} from 'node:fs/promises';
import path from 'node:path';
import {createInterface} from 'node:readline';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {chromium} from 'playwright';
import {build} from 'esbuild';
import {emptyLanguageBody} from './entry-body.js';
import {decode, decodeAlias} from './blob.js';
import {activateLink,parityObservation} from './check-edition-viewport.mjs';
import {inspectBatch,inspectScroll} from './check-edition-batch.js';
import {verifySourceBodyFragment, verifySourceHeadingFragment, verifySourceLookup, verifySourceTableCell, verifyMemberLookup, verifySiblingLookup, siblingCatalogFor, verifyMemberFragments, verifySourceSense, reviewedBannerCheck, reviewedNativeLookup, bodyImageInput, datedBodyImages, datedDirectTitles, datedPartitionInput, datedSourcePartitions, betawiTableInput, datedBetawiLiteralTables, iuTranslationInput, datedIuTranslationTables, zaInterlanguageInput, datedInterlanguageBodyActions, sourcePartitionReview, reviewedLanguageRecords, manxLexicalInputs, creditMainSources, checkReviewedMainEdge, checkMainRedirect, reviewedMember, reviewedRecordCoverage, nativeOwnerReviewIssue, observeDirectNoun, directNounCoverage, observeWordPart, wordPartCoverage} from './check-edition-record-owners.mjs';
import {isAliasMember, isReaderMember, directLanguageFollows, aliasDestinationJoin, aliasOverlayKeys, aliasOverlayCollisions, extendMainTitleUnion, resolveMainTitleOverflow, recordLanguageMember, openPublicationIndex, readPublicationManifest, verifiedPublicationBlob, verifyPublicationEvidence, verifyPublicationMetadata, verifyCreditedMembers, publicationInventory, reviewedXmlMember, publicationMembers, nativeScan, countAliasSource, recordIndexSearchKeys, extendSectionDestinations, extendDirectBlockProofs, extendSenseOwners, extendDirectTables, recordRedirectEdge, recordXmlMainTarget, editionCoverage, editionViewportWidths as widths, validViewportCounts} from './check-edition-publication.mjs';

const web = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(web, '../..');
if (process.argv.slice(2).join(' ') === '--help') {
  console.log('node desktop/web/check-edition-layout.mjs INVENTORY.tsv NEW_OUTPUT_DIR EDITION... [--resume] [--require-source-pages] [--compare-transport] [--verify-viewport-parity] [--pause-after-members N] [--checkpoint-rows N] [--pause-after-rows N] [--scroll-review CASES.json] [--source-partitions FILE.json] [--figure-witness FILE.json]');
  console.log('If local-edition-reader-checks.tsv is absent, Web inspection still runs. The report records no-reader-table and exits incomplete (2); a present but invalid table is an error.');
  console.log('Atomic checkpoints retain each completed member and at most 2048 processed rows within a member. --resume requires the same inputs and renderer. --checkpoint-rows N (1..2048) selects a smaller interval; --pause-after-rows N stops at the next checkpoint. Pause options exit 75.');
  console.log('--require-source-pages requires source-bound selections and a distinct page and revision ID for every selected XML page, matched to the sealed producer index by page and counted by namespace. This does not attest content fidelity.');
  console.log('A --scroll-review row may specify sourceSense:{heading,code,section,text} for one directly owned visible definition. Add etymology (a compiled section anchor or explicit null for no origin) to require its recorded lexical owner. Its group must also match sourceInventorySha256 in the inventory.');
  console.log('An optional sourceLookup:{heading,code,section,name,target} checks one visible and keyboard-accessible lookup against the same source selection. Add fragment to require the exact dispatched section or sense; this does not attest that the destination exists. Optional tableCell:[table,row,cell] uses one-based direct section table, physical row and cell positions (not expanded spans).');
  console.log('When supplied, alias_view_counts_sha256 binds the number of selections in each named, fixed or neutral Reader view, including zero. Compact reports without it verify only the available comparisons.');
  console.log('When the native scan reports direct_language_redirects, compare the incoming redirects that actually arrive at ordinary records in each named language. Matching stored edges and total counts alone do not prove these per-language arrivals. Alias-to-alias and feature results are excluded.');
  console.log('When the native scan reports direct_tables.caption_disclosures, the edition scan compares the initial state and both button labels on each owning direct table. A grid match from an older scan does not cover caption controls.');
  console.log('When the native scan reports direct_tables.link_languages, the edition scan also compares explicit language tags on links in the covered tables, including ruby readings. Older grid fingerprints alone do not check these tags.');
  console.log('A sourceTableCell:{heading,code,section,tableCell:[table,row,cell],text,header,rowspan,colspan} checks the drawn text and shape of one physical cell, including unlinked forms. Indices are one-based; nested tables and neighboring cells cannot supply the text.');
  console.log('--source-partitions reads [{edition,completeHash,sourceInventorySha256,titles:[{title,owners:[{code,section}],exhaustive:false}]}]. Each code needs one direct record with its own literal section (owner.level defaults to 2) and no other reviewed owner’s section. Set exhaustive only if all source owners are known. Results are in editions.jsonl and issues.jsonl; not source derivation or layout evidence. An optional owner.heading also requires the exact Reader language name, which can differ from the authored heading. Dated Betawi, Cherokee, Inupiaq and Zhuang banner coverage runs independently for its matching source; Inupiaq checks the authored owners and first glosses. Where a Zhuang banner has reviewed direct definitions, their order, text, links and emphasis must match within that section. Reviewed Lithuanian and Tswana cases are in desktop/web/testdata/{lt,tn}-20261001-source-partitions.json; supply a matching private selection, not a guessed digest.');
  console.log('The reviewed Manx XML selects 206 direct noun lists and 32 separate part-of-speech checks even with different SQL sidecars. These lexical checks do not certify SQL redirect fragments. Older native summaries without the word-part check are not evidence of a match.');
  console.log('For the reviewed Inuktitut XML, datedIuTranslationTables checks the ordered language and term actions in both columns after each of seven placeholder glosses. It does not verify prose or pixel layout.');
  console.log('For the reviewed Betawi XML, datedBetawiLiteralTables checks the six authored grids, independently of definitions: language and caption, initial state and localized labels, cell positions, spans, emphasis and local link destinations.');
  console.log('An exact reviewed XML member with required_direct_titles also checks each declared headword against its directly decoded language code. Alias follows and same-title records under another code do not count.');
  console.log('A standalone scroll-review row nativeLookup:{file,sha256,memberSha256} compares a pinned native exact-lookup JSON with the selected ordinary record at width. The group must bind sourceInventorySha256. file is relative to the review file (or absolute). Checks initial Web disclosures, accessibility and viewport pixels, then expanded text, inherited reading languages, paint, ordered links and visible internal keyboard actions; not a new native run or native UI parity.');
  console.log('A standalone memberFragments:true scroll-review row checks distinct visible cross-record fragment links after expansion within that language member. It presses Enter and checks the actual addressed record and visible focus. Absent titles are counted separately, not attested; a miss in this member does not imply a sibling lacks the destination. No matching links or an unreached destination leaves the review incomplete.');
  console.log('A standalone siblingLookup uses the memberLookup fields and destination.member. It checks the actual keyboard route across the dated selection’s canonical Reader members, the destination row and visible focus. Matching alias routes and installation-order-dependent owners are not credited. This is a compiled route, not whole-edition or native UI acceptance.');
  console.log('A memberLookup uses the sourceLookup fields with a required fragment and destination:{ordinal,offset,length,focusedId}. It follows the keyboard dispatch to that exact direct record in the same selected language member, and verifies visible focus. This compiled-route check does not compare source pages or search sibling members.');
  console.log('A sourceHeadingFragment:{heading,code,section,label,fragment} requires the literal source destination to navigate to the visible, focused section heading in that entry.');
  console.log('A sourceBodyFragment:{heading,code,section,kind,fragment,text} checks one addressed direct definition or paragraph against its source and visible focus target.');
  console.log('Reads an existing local edition inventory and its sibling Reader checks, then writes editions.jsonl, issues.jsonl, progress.jsonl and sampled viewport PNGs. Exit 2 means edition checks remain incomplete, including an absent or mismatched Reader scan for a source-bound inventory, a failed Reader audit, or marked script errors.');
  process.exit(0);
}
const [inventory, destination, ...editions] = process.argv.slice(2);
function option(name, takesValue = false) {
  const index = editions.indexOf(name);
  if (index < 0) return null;
  const removed = editions.splice(index, takesValue ? 2 : 1);
  if (takesValue) assert(removed[1], `Missing value for ${name}`);
  return takesValue ? removed[1] : true;
}
const partitionFile = option('--source-partitions',true);
const partitionCases = partitionFile ? JSON.parse(await readFile(partitionFile,'utf8')) : null;
if (partitionFile) assert.ok(Array.isArray(partitionCases) && partitionCases.length,'Expected source partition reviews');
const scrollFile = option('--scroll-review',true);
const scrollCases = scrollFile ? JSON.parse(await readFile(scrollFile,'utf8')) : null;
const compareTransport=option('--compare-transport');
const resume = option('--resume');
const requireSourcePages = !!option('--require-source-pages');
const verifyViewport = !!option('--verify-viewport-parity');
const pause = option('--pause-after-members', true);
if (pause !== null) assert(/^[1-9]\d*$/.test(pause) && Number.isSafeInteger(Number(pause)));
const checkpointRowsOption = option('--checkpoint-rows', true);
const checkpointRows = checkpointRowsOption === null ? 2048 : Number(checkpointRowsOption);
assert(Number.isSafeInteger(checkpointRows) && checkpointRows > 0 && checkpointRows <= 2048);
const pauseRows = option('--pause-after-rows', true);
if (pauseRows !== null) assert(/^[1-9]\d*$/.test(pauseRows) && Number.isSafeInteger(Number(pauseRows)));
let processedThisInvocation = 0;
let processedRowsThisInvocation = 0;
let figureWitness;
const flag = editions.indexOf('--figure-witness');
if (flag >= 0) {
  assert(flag === editions.length - 2, '--figure-witness requires a final JSON file argument');
  const [, file] = editions.splice(flag, 2);
  figureWitness = JSON.parse(await readFile(file, 'utf8'));
}
assert(inventory && destination && editions.length && new Set(editions).size === editions.length,
  'Expected inventory TSV, fresh output directory, and distinct edition names');
const out = path.resolve(destination);
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
async function fileDigest(file) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(file)) hash.update(chunk);
  return hash.digest('hex');
}
function indexDigest(index) {
  const hash = createHash('sha256').update(JSON.stringify(index.metadata) + '\n');
  for (const row of index.rows) hash.update(JSON.stringify(row) + '\n');
  return hash.digest('hex');
}
const inventoryBytes = await readFile(inventory);
const [header, ...lines] = inventoryBytes.toString('utf8').trimEnd().split('\n');
const legacyHeader = 'edition\tstatus\toutput_directory\tcomplete_sha256';
const hasSourceHashes = header === legacyHeader + '\tsource_inventory_sha256';
assert.ok(hasSourceHashes || header === legacyHeader, 'Invalid edition inventory header');
assert.ok(!requireSourcePages || hasSourceHashes, '--require-source-pages needs a source-bound edition inventory');
const selections = new Map(lines.map(line => { const row = line.split('\t'); return [row[0], row]; }));
assert.equal(selections.size, lines.length, 'Duplicate edition selection');
function selectedSourceHash(edition) {
  if (!hasSourceHashes) return undefined;
  const hash = selections.get(edition)?.[4];
  assert.ok(typeof hash === 'string' && /^[0-9a-f]{64}$/.test(hash), `Missing source inventory digest for ${edition}`);
  return hash;
}
// Native Reader counts distinct resolved destinations. Web coverage visits each stored body, including redirect envelopes.
const readerPath = path.join(path.dirname(inventory), 'local-edition-reader-checks.tsv');
// A missing companion is not a missing Web input. A dangling link or an
// unreadable, malformed or changed companion must still fail normally.
const hasReaderTable = await lstat(readerPath).then(()=>true,error=>{if(error.code==='ENOENT')return false;throw error;});
const readerTable = hasReaderTable ? await readFile(readerPath) : null;
const readerDigest = readerTable===null ? null : digest(readerTable);
function parseReaderRows(bytes) {
  const [readerHead, ...readerLines] = bytes.toString('utf8').trimEnd().split('\n');
  const columns = readerHead.split('\t');
  const readColumn = key => {const i = columns.indexOf(key); assert(i >= 0); return i;};
  const [editionCol, hashCol, countCol] = ['edition','selected_complete_sha256','records'].map(readColumn);
  const summaryCol = columns.indexOf('scan_summary'), summaryShaCol = columns.indexOf('scan_summary_sha256');
  const rows = new Map(readerLines.map(line => {
    const fields = line.split('\t');
    return [fields[editionCol], {sha: fields[hashCol], count: fields[countCol], summary: fields[summaryCol], summarySha: fields[summaryShaCol]}];
  }));
  assert.equal(rows.size, readerLines.length, 'Duplicate Reader edition row');
  return rows;
}
const readerRows = readerTable===null ? null : parseReaderRows(readerTable);
const selected = editions.map(id => {
  assert(/^[a-z0-9_-]+wiktionary$/.test(id));
  const row = selections.get(id);
  assert(row && ['built','empty'].includes(row[1]) && /^[0-9a-f]{64}$/.test(row[3]), `Missing built selection ${id}`);
  return row;
});
const scans = new Map();
const exclusions = new Map();
function openEditionIndex(edition, root, name, authority, onAlias) {
  return openPublicationIndex(root, name, authority, memberStamps.get(edition), exclusions.get(edition), onAlias);
}
// Read the one shared overlay before its consuming members without changing
// the order within either group. Resume uses exactly the same member prefix.
function aliasFirst(members) {
  const i=members.findIndex(([name])=>isAliasMember(name));
  if(i>0)members.unshift(...members.splice(i,1));
  return members;
}
const memberStamps = new Map(selected.map(([edition]) => [edition,new Map()]));
function finishPublication(edition) {
  const [,status,relative,sha] = selections.get(edition);
  return verifyPublicationEvidence(path.resolve(repo,relative), edition, status, sha,
    selectedSourceHash(edition), {memberStamps:memberStamps.get(edition)});
}
for (const [edition, status, relative, sha] of selected) {
  const root = path.resolve(repo, relative);
  const sourceHash = selectedSourceHash(edition);
  const evidence = await verifyPublicationEvidence(root, edition, status, sha, sourceHash,
    {includePageCounts:true, includeExcludedTitles:true, memberStamps:memberStamps.get(edition)});
  if (evidence.excludedTitles) exclusions.set(edition,evidence.excludedTitles);
  scans.set(edition, readerRows===null ? {nativeComparison:'no-reader-table'} : await nativeScan(readerRows.get(edition), sha, path.dirname(inventory), sourceHash,
    evidence.namespaceCoverageTotals, evidence.pageCounts, evidence.lexicalReviewInventory));
}

// Optional reviews can cover an edition outside the whole-edition selection.
const reviewPublications = new Map();
async function bindReview(edition, sha, names) {
  const row = selections.get(edition);
  assert.ok(row && row[1] === 'built' && row[3] === sha, `Review edition selection differs: ${edition}`);
  if (!reviewPublications.has(edition)) {
    const root = path.resolve(repo, row[2]);
    if (!memberStamps.has(edition)) memberStamps.set(edition,new Map());
    if (!scans.has(edition)) {
      const evidence = await verifyPublicationEvidence(root, edition, row[1], sha, selectedSourceHash(edition),
        {includeExcludedTitles:true, memberStamps:memberStamps.get(edition)});
      if (evidence.excludedTitles) exclusions.set(edition,evidence.excludedTitles);
    }
    const {manifest,members} = publicationInventory(await readPublicationManifest(root), edition, row[1], sha);
    reviewPublications.set(edition, {root, members:new Map(members), date:manifest.date, sha});
  }
  const publication = reviewPublications.get(edition);
  for (const name of names) assert.ok(publication.members.has(name), `Review member missing from ${edition}: ${name}`);
}
const sourceChecks = [['sourceSense',verifySourceSense],['sourceLookup',verifySourceLookup],['sourceTableCell',verifySourceTableCell],['sourceHeadingFragment',verifySourceHeadingFragment],['sourceBodyFragment',verifySourceBodyFragment]];
const hasSourceCheck = row => sourceChecks.some(([key])=>Object.hasOwn(row,key));
const partitionsByEdition=new Map();
for (const {edition,completeHash,sourceInventorySha256,titles} of partitionCases ?? []) {
  assert.ok(editions.includes(edition) && !partitionsByEdition.has(edition),
    'Source partitions require one review for a fully selected edition');
  assert.equal(completeHash,selections.get(edition)[3],'Source partition publication differs from selection');
  assert.match(sourceInventorySha256 ?? '',/^[0-9a-f]{64}$/,'Source partitions require a discovery digest');
  assert.equal(sourceInventorySha256,selectedSourceHash(edition),'Source partition inventory differs from discovery');
  partitionsByEdition.set(edition,sourcePartitionReview(titles));
}
const nativeReceipts=new Map(); // external, reviewer-selected inputs; no edition copy
for (const group of scrollCases ?? []) {
  if (Object.values(group.members).some(items=>items.some(j=>hasSourceCheck(j)||Object.hasOwn(j,'nativeLookup')))) {
    assert.match(group.sourceInventorySha256 ?? '', /^[0-9a-f]{64}$/, 'Source-bound review requires its discovery digest');
    assert.equal(selectedSourceHash(group.edition),group.sourceInventorySha256,'Source-bound selection differs from discovery');
  }
  await bindReview(group.edition, group.completeHash, Object.keys(group.members));
  for(const items of Object.values(group.members)) for(const j of items) if(Object.hasOwn(j,'siblingLookup')){
    assert.ok(Number.isSafeInteger(j.width) && j.width>0 && j.width<=2147483647 &&
      Object.keys(j).every(k=>['ordinal','title','offset','length','width','siblingLookup'].includes(k)),
      'Sibling lookup requires a separate row with a valid width');
    assert.ok([...reviewPublications.get(group.edition).members.keys()].every(isReaderMember),
      'Sibling lookup requires canonical Reader member paths');
  }
  for(const items of Object.values(group.members)) for(const j of items) if(Object.hasOwn(j,'memberFragments')){
    assert.ok(j.memberFragments===true && Number.isSafeInteger(j.width) && j.width>0 && j.width<=2147483647 &&
      Object.keys(j).every(k=>['ordinal','title','offset','length','width','memberFragments'].includes(k)),
      'Member fragment survey requires a separate row with a valid width');
  }
  for(const [member,items] of Object.entries(group.members)) for(const j of items) if(Object.hasOwn(j,'nativeLookup')){
    assert.ok(Object.keys(j).every(k=>['ordinal','title','offset','length','width','nativeLookup'].includes(k))&&
      Number.isSafeInteger(j.width)&&j.width>0&&j.width<=2147483647,'Native lookup requires a separate row with a valid viewport width');
    const spec=j.nativeLookup;
    assert.ok(spec&&typeof spec.file==='string'&&spec.file.length&&/^[a-f0-9]{64}$/.test(spec.sha256),'Invalid native lookup receipt');
    assert.equal(spec.memberSha256,reviewPublications.get(group.edition).members.get(member).sha256,'Native lookup member digest differs');
    const file=path.resolve(path.dirname(scrollFile),spec.file);
    if(nativeReceipts.has(file))assert.equal(nativeReceipts.get(file),spec.sha256,'Conflicting native receipt digests');
    nativeReceipts.set(file,spec.sha256);
  }
}
if (figureWitness) {
  assert.ok(!editions.includes(figureWitness.edition), 'Figure witness requires a separate edition');
  await bindReview(figureWitness.edition, figureWitness.completeSha256, [figureWitness.member]);
}
// Never create audit files inside an edition, including through a symlink.
const parent = await realpath(path.dirname(out));
const outputPath = path.join(parent, path.basename(out));
const outputAncestors = new Set();
for (let dir = outputPath; !outputAncestors.has(dir); dir = path.dirname(dir)) outputAncestors.add(dir);
for (const [, , relative] of selections.values()) {
  if (!relative || relative === '-') continue;
  const root = path.resolve(repo, relative);
  if (outputAncestors.has(root)) throw Error('Output inside edition');
  let physicalRoot;
  try {
    physicalRoot = await realpath(root);
  } catch (error) {
    if (error.code === 'ENOENT' || error.code === 'ENOTDIR') continue;
    throw error;
  }
  if (outputAncestors.has(physicalRoot)) throw Error('Output inside edition');
}
if (!resume) await mkdir(out, {mode: 0o700});
assert.equal(await realpath(out), outputPath, 'Output directory must not be a symlink');
const directory = await open(out, 'r');
// flock(1) locks the inherited open file description, which this process retains.
const lock = spawnSync('flock', ['-n','3'], {stdio:['ignore','ignore','inherit',directory.fd]});
assert.equal(lock.status, 0, 'Layout output is in use or cannot be locked');
const checkpointPath = path.join(out, 'checkpoint.json');
const selectionBinding = {selected, inventory:digest(inventoryBytes), reader:readerDigest};
let saved;
if (resume) {
  const {state, sha256} = JSON.parse(await readFile(checkpointPath,'utf8'));
  assert.equal(digest(JSON.stringify(state)),sha256,'Damaged checkpoint');
  assert.equal(state.binding.requireSourcePages ?? false,requireSourcePages,'Resume source page requirement changed');
  for (const [key, value] of Object.entries(selectionBinding)) {
    assert.deepEqual(state.binding[key], value, `Resume edition input changed: ${key}`);
  }
  assert.deepEqual(state.binding.figureWitness ?? null, figureWitness ?? null, 'Resume figure witness changed');
  assert.equal(state.binding.scrollCasesSha256 ?? null, scrollCases ? digest(JSON.stringify(scrollCases)) : null,
    'Resume scroll review changed');
  // A report digest authenticates the saved measurements. Bind their source
  // bytes independently before opening any progress journal.
  const reviewed = new Map();
  if (state.scrollDigest) {
    assert.ok(scrollCases, 'Missing committed scroll review selection');
    for(const [file,pin] of nativeReceipts)assert.equal(await fileDigest(file),pin,'Committed native lookup receipt changed');
    for (const group of scrollCases) {
      if (!reviewed.has(group.edition)) reviewed.set(group.edition, new Set());
      const allPeers=Object.values(group.members).some(items=>items.some(j=>Object.hasOwn(j,'siblingLookup')));
      for (const name of allPeers ? reviewPublications.get(group.edition).members.keys() : Object.keys(group.members))
        reviewed.get(group.edition).add(name);
    }
  }
  if (state.witnessDigest) {
    assert.ok(figureWitness, 'Missing committed figure selection');
    if (!reviewed.has(figureWitness.edition)) reviewed.set(figureWitness.edition, new Set());
    reviewed.get(figureWitness.edition).add(figureWitness.member);
  }
  for (const [edition, names] of reviewed) {
    const {root, members} = reviewPublications.get(edition);
    for (const name of names) await verifiedPublicationBlob(root, name, members.get(name), memberStamps.get(edition));
  }
  saved=state;
}
const journals = {};
async function journal(name, readRow) {
  const filename = path.join(out, `${name}.jsonl`);
  const handle = await open(filename, resume ? constants.O_RDWR | constants.O_APPEND : 'wx');
  const hash = createHash('sha256');
  const prefix = saved?.logs[name];
  let bytes = 0;
  if (resume) {
    assert(Number.isSafeInteger(prefix?.bytes) && prefix.bytes >= 0 && prefix.bytes <= (await handle.stat()).size);
    if (prefix.bytes) {
      const input = createReadStream(filename, {end:prefix.bytes-1});
      if (readRow) {
        const lines = createInterface({input, crlfDelay:Infinity});
        input.on('data', chunk => hash.update(chunk));
        for await (const line of lines) readRow(JSON.parse(line));
      } else {
        for await (const chunk of input) hash.update(chunk);
      }
    }
    assert.equal(hash.copy().digest('hex'), prefix.sha256, `Committed ${name} journal changed`);
    bytes = prefix.bytes;
  }
  return journals[name] = {
    handle, async writeFile(line) {await handle.writeFile(line); hash.update(line); bytes += Buffer.byteLength(line);},
    sync: () => handle.sync(), close: () => handle.close(),
    position: () => ({bytes, sha256:hash.copy().digest('hex')})
  };
}
const credited = [];
const creditedNames = new Map();
const failures = await journal('issues');
const summary = await journal('editions', row => credited.push(row));
const progress = await journal('progress', ({edition, member, completeHash}) => {
  assert.equal(selections.get(edition)?.[3], completeHash, 'Committed progress generation differs');
  if (!creditedNames.has(edition)) creditedNames.set(edition, new Set());
  creditedNames.get(edition).add(member);
});
if (saved) {
  assert(Number.isSafeInteger(saved.editionIndex) && saved.editionIndex >= 0 && saved.editionIndex <= selected.length);
  assert.deepEqual(credited.map(row => row.edition), editions.slice(0, saved.editionIndex));
  if (saved.stat) {
    assert.equal(saved.stat.edition, editions[saved.editionIndex]);
    credited.push(saved.stat);
  }
  for (const row of credited) {
    const [edition, status, relative, sha] = selections.get(row.edition);
    assert.equal(row.completeHash, sha, 'Committed edition generation differs');
    assert.ok(validViewportCounts(row,true), 'Committed viewport counts or widths differ');
    const root = path.resolve(repo, relative);
    const members = aliasFirst(publicationMembers(await readPublicationManifest(root), edition, status, sha));
    const partial = row === saved.stat;
    const nextMember = partial ? saved.nextMember : members.length;
    const activeMember = partial ? saved.activeMember : null;
    const names = creditedNames.get(edition) ?? new Set();
    assert.equal(row.completedMembers + row.indexFailures, nextMember, 'Committed member count differs');
    assert.equal(names.size, row.completedMembers + (activeMember ? 1 : 0), 'Committed progress count differs');
    await verifyCreditedMembers(root, members, names, nextMember, activeMember, memberStamps.get(edition));
    creditedNames.delete(edition);
  }
  assert.equal(creditedNames.size, 0, 'Progress names an uncommitted edition');
}
const productBundle = await build({stdin: {contents: "export {linkNameCandidate} from './check-edition-link-name.js'; export {mountAuditEntry,drawsDefinitionExample,observeSourceBodyFragment,observeSourceHeadingFragment,observeSourceLookup,observeSourceTableCell,observeSourceSense,articleGeometryText,measureOutsideRange,hasRenderedHeading,entryTextProblems,expandArticleForInspection,normalizeVisibleText,unnamedLinksForInspection} from './check-edition-text.js'; export {renderEntry,revealFragment,unresolvedLocalFragments,validateInlineDestinationLayout} from './renderer.js'; export {mediaView,loadInlineImage,inlineImageActionURL} from './media.js';", resolveDir: web}, bundle: true, format: 'iife', globalName: 'Product', write: false});
const js = productBundle.outputFiles[0].text;
const css = await readFile(path.join(web, 'style.css'), 'utf8');
const font = await readFile(path.join(web, 'reader.ttf'));
const browser = await chromium.launch({executablePath: process.env.CHROMIUM || '/opt/brave-bin/brave', headless: true, args: ['--no-sandbox']});

async function inspectEntries(page, edition, entries, definitionExample, encoded=JSON.stringify({edition,entries,definitionExample})) {
  try { return await page.evaluate(inspectBatch, encoded); }
  catch (e) {
    if (page.isClosed() || !browser.isConnected()) throw e;
    if (entries.length === 1) return [{error: String(e.message || e)}];
    const half = Math.ceil(entries.length / 2);
    return [...await inspectEntries(page, edition, entries.slice(0, half),definitionExample),
      ...await inspectEntries(page, edition, entries.slice(half),definitionExample)];
  }
}


async function sample(page, payload, filename, keyboard) {
  const [rendered] = await page.evaluate(inspectBatch, payload);
  await page.evaluate(async () => {scrollTo(0, 0); await document.fonts.ready; await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));});
  const bytes = await page.screenshot({path: path.join(out, filename)});
  // Inspect the sampled compositor image. Count changed pixels against the
  // main surface; the layout assertions above operate on DOM geometry only.
  const frameHandle=await open(path.join(out,filename),'r'); try {await frameHandle.sync();} finally {await frameHandle.close();}
  const pixels = await page.evaluate(async encoded => {
    const data = Uint8Array.from(atob(encoded), char => char.charCodeAt(0));
    const image = await createImageBitmap(new Blob([data], {type:'image/png'}));
    const canvas = document.createElement('canvas'); canvas.width=image.width; canvas.height=image.height;
    const ctx=canvas.getContext('2d'); ctx.drawImage(image,0,0); image.close();
    const rgb=ctx.getImageData(0,0,canvas.width,canvas.height).data;
    let contrasting=0;
    for(let y=0;y<canvas.height;y++) for(let x=0;x<canvas.width-20;x++) {
      const i=(y*canvas.width+x)*4;
      if(Math.max(Math.abs(rgb[i]-rgb[0]),Math.abs(rgb[i+1]-rgb[1]),Math.abs(rgb[i+2]-rgb[2]))>40) ++contrasting;
    }
    return {width:canvas.width,height:canvas.height,contrasting};
  }, bytes.toString('base64'));
  if (!rendered.error) assert(pixels.contrasting>0,'Sampled viewport has no contrasting pixels');
  const result = {filename, sha256: digest(bytes), bytes: bytes.length, pixels};
  if (rendered.error) return {...result, renderError:rendered.error};
  if (keyboard) {
    result.keyboard=await activateLink(page,page.locator('main a[href^="#"]:visible').filter({hasText:/\S/}).first());
    result.href=result.keyboard.href;
  }
  return result;
}

let issueCount = 0, incompleteEditions = 0;
try {
  const inputPaths = ['check-edition-layout.mjs','check-edition-batch.js','check-edition-viewport.mjs','check-edition-publication.mjs','check-edition-fallback.mjs','check-edition-empty-source.mjs','../../compiler/docs/empty-source-audit-2026-11-26.json','check-edition-record-owners.mjs','../../compiler/tools/reviewed_source_page_counts.json','blob.js','library.js','entry-body.js','validate.js','xz.js','package.json','pnpm-lock.yaml'];
  for(const edition of editions){
    if(edition==='zawiktionary')inputPaths.push('../../compiler/tools/testdata/'+zaInterlanguageInput);
    if(edition==='gvwiktionary')for(const name of manxLexicalInputs)inputPaths.push('../../compiler/tools/testdata/'+name);
    if(edition==='iuwiktionary')inputPaths.push('../../compiler/tools/testdata/'+iuTranslationInput);
    if(edition==='bewwiktionary')inputPaths.push('../../compiler/tools/testdata/'+betawiTableInput);
    if(edition==='chrwiktionary')inputPaths.push('../../compiler/tools/testdata/'+bodyImageInput);
    const source=datedPartitionInput(edition);
    if(source && selections.has(edition))inputPaths.push('../../compiler/tools/testdata/'+source);
  }
  const sources = {};
  for (const file of inputPaths) sources[file] = await fileDigest(path.join(web,file));
  const binding = {version:1, ...selectionBinding, ...(partitionCases && {sourcePartitionsSha256:digest(JSON.stringify(partitionCases))}), requireSourcePages, sources,
    bundle:digest(js), css:digest(css), font:digest(font), browser:browser.version(),
    executable:await fileDigest(process.env.CHROMIUM || '/opt/brave-bin/brave'), node:process.version, widths, checkpointRows, verifyViewport, compareTransport:!!compareTransport, scrollCasesSha256:scrollCases ? digest(JSON.stringify(scrollCases)) : null, figureWitness:figureWitness ?? null};
  let parityDigest = saved?.parityDigest ?? null;
  let scrollDigest=saved?.scrollDigest ?? null;
  let witnessDigest = saved?.witnessDigest ?? null;
  const syncFile = async filename => {const f=await open(filename,'r'); try {await f.sync();} finally {await f.close();}};
  async function commit(editionIndex, nextMember, stat, screens, activeMember = null) {
    const logs = {};
    for (const [name,log] of Object.entries(journals)) {await log.sync(); logs[name]=log.position();}
    const state = {binding,parityDigest,witnessDigest,scrollDigest,editionIndex,nextMember,activeMember,stat,screens:screens?.map(v=>[...v]) ?? null,issueCount,incompleteEditions,logs};
    const tmp = `${checkpointPath}.next`;
    await writeFile(tmp,JSON.stringify({state,sha256:digest(JSON.stringify(state))})+'\n'); await syncFile(tmp);
    await rename(tmp,checkpointPath); await directory.sync();
  }
  if (saved) {
    assert.deepEqual(saved.binding,binding,'Resume input or renderer changed');
    for (const row of credited) for (const sample of row.samples) if (sample.filename) {
      assert.equal(path.basename(sample.filename),sample.filename);
      assert.equal(await fileDigest(path.join(out,sample.filename)),sample.sha256,'Committed sample changed');
    }
    credited.length = 0;
    if (parityDigest) assert.equal(await fileDigest(path.join(out,'viewport-parity.json')),parityDigest);
    if (scrollDigest) assert.equal(await fileDigest(path.join(out,'scroll-review.jsonl')),scrollDigest);
    if (witnessDigest) assert.equal(await fileDigest(path.join(out,'figure-witness.json')),witnessDigest);
    // Discard only uncredited tail writes, after validating every journal and input.
    for (const log of Object.values(journals)) await log.handle.truncate(log.position().bytes);
    issueCount=saved.issueCount; incompleteEditions=saved.incompleteEditions;
  } else await commit(0,0,null,null);
  let activePage;
  let rowsOnPage = 0;
  async function openViewport(width) {
    const page = await browser.newPage({viewport: {width, height: 800}});
    await page.route('**/*', route => route.request().url() === 'https://reader.invalid/reader.ttf' ? route.fulfill({body: font, contentType:'font/ttf',headers:{'access-control-allow-origin':'*'}}) : route.abort());
    await page.setContent('<base href="https://reader.invalid/"><style>' + css + '</style><main></main>');
    await page.addScriptTag({content: js});
    await page.evaluate(async () => { const faces = await document.fonts.load('16px Reader'); await document.fonts.ready; if (!faces.length || faces.some(face => face.status !== 'loaded') || !document.fonts.check('16px Reader')) throw Error('Product Reader font failed to load'); });
    return page;
  }
  async function reopenPage() {
    if (activePage) await activePage.close();
    activePage = await openViewport(widths[0]);
    rowsOnPage = 0;
  }
  async function viewport(width) {
    if (activePage.viewportSize().width !== width) {
      await activePage.evaluate(() => {
        document.querySelector('main').replaceChildren();
        if (document.activeElement instanceof HTMLElement) document.activeElement.blur();
        if (location.hash) history.replaceState(null, '', location.href.split('#')[0]);
        window.auditActions = [];
        scrollTo(0, 0);
      });
      await activePage.setViewportSize({width,height:800});
    }
    return activePage;
  }

  const fragmentSurveys=new Map();
  function creditSurvey(edition,seen) {
    const totals=fragmentSurveys.get(edition) ?? {rows:0,rowsWithoutTargets:0,destinations:0,reached:0,unreached:0};
    ++totals.rows;
    if(!seen.destinations) ++totals.rowsWithoutTargets;
    for(const k of ['destinations','reached','unreached']) totals[k]+=seen[k];
    fragmentSurveys.set(edition,totals);
  }
  if (saved?.scrollDigest && scrollCases.some(g=>Object.values(g.members).some(rows=>rows.some(j=>j.memberFragments)))) {
    // The journal digest and original members have already been reauthenticated.
    // Restore outcomes, not browser activations or decoded bodies.
    const lines=createInterface({input:createReadStream(path.join(out,'scroll-review.jsonl')),crlfDelay:Infinity});
    for await(const line of lines) {
      const row=JSON.parse(line);
      if(row.memberFragments===true) creditSurvey(row.edition,row.seen);
    }
  }
  await reopenPage();
  if (scrollCases && !saved?.scrollDigest) {
    const target=path.join(out,'scroll-review.jsonl');
    const reviewed=await open(target,'w');
    try {
    for (const group of scrollCases) {
      const {root, members} = reviewPublications.get(group.edition);
      for (const [member,items] of Object.entries(group.members)) {
        const {source, index} = await openEditionIndex(group.edition, root, member, members.get(member));
        const catalogFor=siblingCatalogFor(member,{edition:group.edition,members,date:reviewPublications.get(group.edition).date,
          openIndex:id=>id===member?{source,index}:openEditionIndex(group.edition,root,id,members.get(id))});
        for (const j of items) {
          const row=index.rows[j.ordinal]; assert.equal(row.title,j.title); assert.equal(row.offset,j.offset); assert.equal(row.length,j.length);
          const payload=await source.read(row.offset,row.length);
          assert(index.metadata.kind==='language' || (j.namedActions && index.metadata.kind==='alias'));
          const alias=index.metadata.kind==='alias' ? decodeAlias(payload,row.raw_key ?? row.title) : null;
          const entry=alias ? alias.entry : decode(payload,{...index.metadata,title:row.title});
          entry.source_title=alias ? alias.alias.source_title : row.title;
          entry.source_edition=group.edition;
          if(Object.hasOwn(j,'nativeLookup')){
            const spec=j.nativeLookup, file=path.resolve(path.dirname(scrollFile),spec.file);
            const native=reviewedNativeLookup(await readFile(file),spec.sha256,index,entry);
            const observe=async body=>{
              const p=await openViewport(j.width);
              try{return await parityObservation(p,group.edition,body,{reviewAllLinks:true});}
              finally{await p.close();}
            };
            const reference=await observe(native),wire=await observe(entry);
            assert.deepEqual(wire.opening,reference.opening,'Native lookup initial reading state differs');
            assert.deepEqual(wire.readingLanguages,reference.readingLanguages,'Native lookup expanded reading languages differ');
            assert.equal(wire.linksSha256,reference.linksSha256,'Native lookup ordered link destinations or keyboard actions differ');
            assert.deepEqual(wire,reference,'Native lookup Web presentation differs');
            await reviewed.writeFile(JSON.stringify({edition:group.edition,completeHash:group.completeHash,
              sourceInventorySha256:group.sourceInventorySha256,member,memberSha256:spec.memberSha256,nativeLookupSha256:spec.sha256,
              ordinal:j.ordinal,title:row.title,offset:row.offset,length:row.length,presentationVersion:entry.presentation_version,
              width:j.width,webComparison:wire})+'\n');
            continue;
          }
          const page=await viewport(j.width);
          const [layout]=await page.evaluate(inspectBatch,{entries:[entry],edition:group.edition});
          if (Object.hasOwn(j,'siblingLookup')) {
            assert.equal(layout.error,undefined);
            const seen=await verifySiblingLookup(page,entry,member,group.edition,members,catalogFor,j.siblingLookup);
            await reviewed.writeFile(JSON.stringify({edition:group.edition,completeHash:group.completeHash,member,
              memberSha256:members.get(member).sha256,...j,seen})+'\n');
            continue;
          }
          if (j.memberFragments) {
            assert.equal(layout.error,undefined);
            const seen=await verifyMemberFragments(page,entry,{source,...index,id:member,name:member});
            await reviewed.writeFile(JSON.stringify({edition:group.edition,completeHash:group.completeHash,member,
              memberSha256:members.get(member).sha256,...j,seen})+'\n');
            creditSurvey(group.edition,seen);
            continue;
          }
          if (hasSourceCheck(j)) {
            assert.equal(layout.error,undefined);
            for(const [key,verify] of sourceChecks) {
              if (!Object.hasOwn(j,key)) continue;
              const seen=await verify(page,entry,j[key]);
              await reviewed.writeFile(JSON.stringify({edition:group.edition,member,ordinal:j.ordinal,title:row.title,
                width:j.width,completeHash:group.completeHash,sourceInventorySha256:group.sourceInventorySha256,
                memberSha256:members.get(member).sha256,offset:row.offset,length:row.length,[key]:j[key],seen})+'\n');
            }
            // An existing geometry/action review on the same row must still run.
            if (!('expected' in j || j.namedActions || j.fileAction || j.unnamedLinks || Object.hasOwn(j,'memberLookup'))) continue;
          }
          if (Object.hasOwn(j,'memberLookup')) {
            assert.equal(layout.error,undefined);
            const seen=await verifyMemberLookup(page,entry,{source,...index,id:member,name:member},j.memberLookup);
            await reviewed.writeFile(JSON.stringify({edition:group.edition,completeHash:group.completeHash,member,
              memberSha256:members.get(member).sha256,ordinal:j.ordinal,title:row.title,offset:row.offset,length:row.length,
              width:j.width,memberLookup:j.memberLookup,seen})+'\n');
            if (!('expected' in j || j.namedActions || j.fileAction || j.unnamedLinks)) continue;
            // Route traversal replaced the mounted source; further checks own the original row.
            const [restored]=await page.evaluate(inspectBatch,{entries:[entry],edition:group.edition});
            assert.equal(restored.error,undefined);
          }
          if (j.namedActions) {
            assert.equal(layout.error,undefined);
            assert.equal(layout.problems.unnamedLinkCandidates ?? 0,0);
            for (const {target,text,count} of j.namedActions) {
              const links=page.getByRole('link',{name:target,exact:true}).and(page.locator('main a[aria-label]'));
              assert.equal(await links.count(),count);
              for (const link of await links.all()) {
                const geometry=await link.evaluate(a=>{
                  const label=a.getAttribute('aria-label');
                  const box=a.getBoundingClientRect().toJSON();
                  a.removeAttribute('aria-label');
                  try {return {box,withoutLabel:a.getBoundingClientRect().toJSON()};}
                  finally {a.setAttribute('aria-label',label);}
                });
                assert.deepEqual(geometry.box,geometry.withoutLabel);
                assert(geometry.box.height>0);
                assert.equal(await link.textContent(),text);
                assert.equal(await link.getAttribute('href'),'#'+encodeURIComponent(target));
                const accessibility=await link.ariaSnapshot();
                const activation=await activateLink(page,link);
                assert.equal(activation.unconfirmed,false);
                await reviewed.writeFile(JSON.stringify({edition:group.edition,member,ordinal:j.ordinal,width:j.width,
                  title:row.title,target,box:geometry.box,accessibility,activation})+'\n');
              }
            }
            continue;
          }
          if (j.fileAction) {
            const {href,name,box}=j.fileAction;
            assert.equal(layout.problems.unnamedLinkCandidates ?? 0,0);
            const link=page.getByRole('link',{name,exact:true});assert.equal(await link.count(),1);
            const details=await link.evaluate(a=>({href:a.getAttribute('href'),text:a.textContent,box:a.getBoundingClientRect().toJSON(),label:a.getAttribute('aria-label')}));
            assert.equal(details.href,href);assert.equal(details.label,name);assert.equal(details.text,' ');
            for (const key of ['x','y','width','height']) assert.equal(details.box[key],box[key]);
            const accessibility=await link.ariaSnapshot();const activation=await activateLink(page,link);assert.equal(activation.confirmedBy,'matching dispatch');
            const fileSpans=[]; let inlineImages=0;
            function visit(value) {
              if (!value || typeof value!=='object') return;
              if (value.image?.file===name.slice(5)) ++inlineImages;
              if (value.kind==='link' && value.target===name) fileSpans.push({text:value.text,trail:value.trail,inlineImage:value.image?.file ?? null});
              for (const child of Object.values(value)) visit(child);
            }
            visit(entry);const media=(entry.media || []).filter(item=>item.file===name.slice(5));
            await reviewed.writeFile(JSON.stringify({edition:group.edition,member,...j,details,accessibility,activation,fileSpans,inlineImages,media})+'\n');
            continue;
          }
          if (j.unnamedLinks) {
            assert.equal(layout.problems.unnamedLinkCandidates,j.unnamedLinks);
            const links=page.locator('main a');
            const steps=await page.evaluateHandle(()=>Product.unnamedLinksForInspection(document.querySelector('main')));
            let count=0;
            try {
              for (let index;(index=await steps.evaluate(it=>it.next().value??null))!==null;) {
                const link=links.nth(index);
                const details=await link.evaluate(a=>{
                  if (!a.getClientRects().length || Product.linkNameCandidate(a)) throw Error('Reviewed link changed');
                  return {href:a.getAttribute('href'),tooltip:a.title,outer:a.outerHTML.slice(0,2048),bounds:a.getBoundingClientRect().toJSON()};
                });
                details.accessibility=await link.ariaSnapshot();
                await link.focus(); details.receivesFocus=await link.evaluate(a=>document.activeElement===a);
                if (details.href?.startsWith('#')) details.activation=await activateLink(page,link);
                await reviewed.writeFile(JSON.stringify({edition:group.edition,member,...j,index,...details})+'\n');
                ++count;
              }
            } finally {
              try {await steps.evaluate(it=>{it.return()});} finally {await steps.dispose();}
            }
            assert.equal(count,j.unnamedLinks);
            continue;
          }
          assert.equal(layout.problems.outsideViewportCandidates,j.expected);
          const measured=await page.evaluate(inspectScroll);assert.equal(measured.outsideNodes,j.expected);
          if (measured.keyboardTarget) {
            const link=page.locator('main a[href^="#"]').nth(measured.keyboardTarget.index);
            assert.equal(await link.getAttribute('href'),measured.keyboardTarget.href);
            await link.focus(); measured.focusInViewport=await link.evaluate(el=>{const r=el.getBoundingClientRect();return document.activeElement===el && r.right>0 && r.left<innerWidth && r.bottom>0 && r.top<innerHeight;});
            measured.activation=await activateLink(page,link);
          }
          await reviewed.writeFile(JSON.stringify({edition:group.edition,member,...j,...measured})+'\n');
        }
      }
    }
    } finally {await reviewed.close();}
    await syncFile(target);scrollDigest=await fileDigest(target);
  }
  if (figureWitness && !witnessDigest) {
    const w = figureWitness;
    const {root, members} = reviewPublications.get(w.edition);
    const {source, index} = await openEditionIndex(w.edition, root, w.member, members.get(w.member));
    const row = index.rows.find(r=>r.title===w.title); assert(row && index.metadata.kind==='language');
    const entry = decode(await source.read(row.offset,row.length),{...index.metadata,title:row.title});
    entry.source_edition=w.edition; entry.source_title=row.title;
    const views = [];
    for (const [i,width] of widths.entries()) {
      const page=await viewport(width);
      const [result] = await page.evaluate(inspectBatch,{entries:[entry],edition:w.edition,measureFigure:true});
      views.push({width:widths[i],...result});
    }
    await writeFile(path.join(out,'figure-witness.json'),JSON.stringify({selection:w,views})+'\n');
    for (const {figure} of views) {
      assert.equal(figure?.caption,w.caption); assert.equal(figure?.imageBoxWidth,w.imageBoxWidth);
      assert(figure.words.length && figure.words.every(word=>word.lines===1));
    }
  }
  if (figureWitness && !witnessDigest) {
    const filename = path.join(out,'figure-witness.json'); await syncFile(filename); witnessDigest=await fileDigest(filename);
  }
  for (const [edition, {root, sha}] of reviewPublications)
    await verifyPublicationMetadata(root, edition, 'built', sha, selectedSourceHash(edition),
      {memberStamps:memberStamps.get(edition)});
  for (let editionIndex=saved?.editionIndex ?? 0; editionIndex < selected.length; ++editionIndex) {
    const [edition,selectedStatus,relative,completeHash]=selected[editionIndex];
    const previous=saved?.editionIndex===editionIndex ? saved : null;
    const started = performance.now();
    const stat = previous?.stat ?? {edition, selectedStatus, completeHash, indexed: 0, decoded: 0, views: [0,0], members: 0, completedMembers: 0, byKind: {}, decodedAliasSources: {}, issues: 0, categories: {}, samples: [], indexFailures: 0};
    async function issue(identity, problems) {
      ++stat.issues; ++issueCount;
      for (const k of Object.keys(problems)) stat.categories[k] = (stat.categories[k] || 0) + 1;
      await failures.writeFile(JSON.stringify({...identity, edition, problems})+'\n');
    }
    const root = path.resolve(repo, relative);
    const sourceHash = selectedSourceHash(edition);
    const {members,manifest} = publicationInventory(await readPublicationManifest(root),edition,selectedStatus,completeHash,sourceHash);
    const {date}=manifest;
    aliasFirst(members);
    let overlayKeys, destinations, languageFollows;
    const canonical=members.every(([name])=>isReaderMember(name));
    async function openOverlay(name,pin){
      const routes=canonical ? [] : null;
      const opened=await openEditionIndex(edition,root,name,pin,routes ? a=>routes.push(a) : undefined);
      overlayKeys=aliasOverlayKeys(opened.index);
      if(routes){
        if(scan.nativeDirectLanguageRedirects)languageFollows=directLanguageFollows(routes,overlayKeys);
        destinations=aliasDestinationJoin(routes,overlayKeys,members,stat.aliasDestinationState);
        stat.aliasDestinationState=destinations.state;
      }
      return opened;
    }

    const xmlCensus = reviewedXmlMember(manifest);
    const checkBanner = reviewedBannerCheck(edition,date);
    const partitionChecks = [];
    for (const [plan,rows,report] of [
      [partitionsByEdition.get(edition),'partitionRows','sourcePartitions'],
      [await datedSourcePartitions(edition,date,sourceHash,xmlCensus),'datedPartitionRows','datedSourcePartitions'],
      [await datedInterlanguageBodyActions(edition,date,xmlCensus),'interlanguageBodyActionRows','datedInterlanguageBodyActions'],
      [await datedIuTranslationTables(edition,date,xmlCensus),'translationTableRows','datedIuTranslationTables'],
      [await datedBetawiLiteralTables(edition,date,xmlCensus),'literalTableRows','datedBetawiLiteralTables'],
      [await datedDirectTitles(xmlCensus),'datedDirectTitleRows','datedDirectTitles'],
      [await datedBodyImages(edition,date,sourceHash,xmlCensus),'bodyImageRows','datedBodyImages'],
    ]) if (plan) {
      if (previous?.stat) plan.validate(stat[rows],stat.decoded);
      else stat[rows]=plan.start();
      partitionChecks.push({plan,rows,report});
    }
    if (checkBanner) stat.reviewedLanguageBanners ??= {checked:0,conflicts:0};
    stat.members = members.length;
    const mainSources = new Map(), directNouns = new Map(), wordParts = new Map();
    const reviewed = await reviewedLanguageRecords(edition, sourceHash, {mainSources,includeSourceCohort:true,directNouns,wordParts,xmlCensus});
    if (reviewed) stat.reviewedMembers ??= [];
    if (directNouns.size) stat.directNounRows ??= {};
    if (wordParts.size) stat.wordPartRows ??= {};
    const scan = scans.get(edition);
    if(scan.nativeDirectLanguageRedirects)stat.languageFollows ??= [];
    for (const s of mainSources.values()) if (Object.hasOwn(s,'sqlPageId')) {
      stat.sqlMainRedirectIds ??= [];
      break;
    }
    const keepMainTitles=scan.nativeMainTitles&&!reviewed&&members.filter(([name])=>name.startsWith('languages/')).length>1;
    const nativeReview = scan.nativeReviewedLanguageRecords;
    if (scan.nativeLanguageCatalogSha256 || scan.nativeMainTitles || scan.nativeAliasViewCountsSha256) stat.languageCatalog ??= [];
    if (scan.nativeMainTitles || scan.nativeSearchKeysSha256 || scan.nativeRedirectEdgesSha256 || scan.nativeSectionDestinationsSha256 || scan.nativeDefinitionRuns || scan.nativeSenseOwners || scan.nativeDirectTables || scan.nativeBodyDestinations) stat.searchKeyIndexes ??= {ordinary:[],redirects:{}};
    if (scan.nativeRedirectEdgesSha256) stat.redirectEdges ??= {};
    if (scan.nativeSourceRedirectSql?.namespaceRoutesSha256) stat.namespaceRoutes ??= {};
    if (scan.nativeXmlMainRedirectTargets) {
      stat.xmlMainTargetsSha256 ??= '00'.repeat(32);
      stat.xmlMainDestinationMismatches ??= 0;
    }
    const screens = widths.map((_,i) => new Set(previous?.screens?.[i]));
    stat.layout ??= widths.map(width => ({width, bodyTextNodes:0, visibleLinks:0, tableCells:0, emptyBodyViews:0}));
    const priorSeconds=stat.elapsedSeconds ?? 0;
    const costs=stat.costMs ??= {memberInput:0,readAndDecode:0,batchWall:0,batchBrowser:0,samples:0,batches:0};
    const firstMember = previous?.nextMember ?? 0;
    assert(Number.isSafeInteger(firstMember) && firstMember >= 0 && firstMember <= members.length);
    assert.equal(stat.completedMembers + stat.indexFailures,firstMember);
    for (let mi=firstMember; mi<members.length; ++mi) {
      const [member,authority]=members[mi];
      const active = mi === firstMember ? previous?.activeMember : null;
      let source, index;
      const memberStarted=performance.now();
      try {
        const opened = isAliasMember(member) ? await openOverlay(member,authority) : await openEditionIndex(edition,root,member,authority);
        if (reviewed && !active) stat.mainSourceMask = creditMainSources(mainSources,opened.index,stat.mainSourceMask);
        ({source,index} = opened);
      } catch(e) {
        if (active) throw e; // Never replace credited rows with a new index-failure result.
        ++stat.indexFailures; await issue({member}, {archiveOrIndex: String(e.message||e)});
      }
      costs.memberInput+=performance.now()-memberStarted;
      if (index) {
        const kind = index.metadata.kind;
        if (isAliasMember(member)) {
          stat.aliasOverlay ??= {member,sha256:authority.sha256,checked:0,collisions:0};
        } else if (!active && stat.aliasOverlay && isReaderMember(member)) {
          // On a later invocation re-open only the previously credited alias
          // index when another direct index needs it. No repeated row renders.
          if(!overlayKeys){
            const [name,pin]=members[0];
            assert.equal(name,stat.aliasOverlay.member);assert.equal(pin.sha256,stat.aliasOverlay.sha256);
            await openOverlay(name,pin);
          }
          destinations?.observe(index);
          const result=aliasOverlayCollisions(overlayKeys,index);
          stat.aliasOverlay.checked+=index.rows.length;
          stat.aliasOverlay.collisions+=result.count;
          if(result.count)await issue({completeHash,member,memberSha256:authority.sha256},{aliasOverlayCollision:result});
        }
        if(!active && scan.nativeDirectLanguageRedirects && canonical && kind==='language' &&
            (languageFollows || !isAliasMember(members[0][0])))
          stat.languageFollows.push(languageFollows ? languageFollows(index) : [index.metadata.language,0,'00'.repeat(32)]);
        const memberIdentity = {member, size:authority.size, sha256:authority.sha256,
          sourceSize:source.size, indexSha256:indexDigest(index), rows:index.rows.length, kind};
        const firstOrdinal = active?.nextOrdinal ?? 0;
        if (active) {
          const {nextOrdinal, ...identity} = active;
          assert.deepEqual(identity,memberIdentity,'Resumed member or index changed');
          assert(Number.isSafeInteger(nextOrdinal) && nextOrdinal > 0 && nextOrdinal < index.rows.length);
        } else {
          stat.indexed += index.rows.length;
          stat.byKind[kind] = (stat.byKind[kind] || 0) + index.rows.length;
          if (reviewed && member.startsWith('languages/')) {
            const evidence = reviewedMember(reviewed, index);
            if (evidence) stat.reviewedMembers.push(evidence);
          }
          if(keepMainTitles&&kind==='language')stat.mainTitleUnion=extendMainTitleUnion(stat.mainTitleUnion,index);
          if (stat.languageCatalog) recordLanguageMember(stat.languageCatalog,index);
          if (stat.searchKeyIndexes) recordIndexSearchKeys(stat.searchKeyIndexes,index,!!scan.nativeSectionDestinationsSha256,!!scan.nativeDefinitionRuns,!!scan.nativeSenseOwners,!!scan.nativeBodyDestinations,scan.nativeDirectTables);
        }
        // The current ordinary member is the last indexed view, including on
        // resume. Checkpoint section/body IDs, definitions and sense owners at the same cursor.
        const decodedView = (scan.nativeSectionDestinationsSha256 || scan.nativeDefinitionRuns || scan.nativeSenseOwners || scan.nativeDirectTables || scan.nativeBodyDestinations) && kind !== 'alias' ? stat.searchKeyIndexes.ordinary.at(-1) : null;
        let batch = [], batchBytes = 0, checkpoint = firstOrdinal;
        async function checkpointThrough(ordinal) {
          await progress.writeFile(JSON.stringify({edition, member, ordinal, completeHash, indexed:stat.indexed,
            decoded:stat.decoded, views:stat.views, issues:stat.issues, elapsedSeconds:(performance.now()-started)/1000})+'\n');
        }
        async function flush() {
          if (!batch.length) return;
          if (rowsOnPage + batch.length > 256) await reopenPage();
          rowsOnPage += batch.length;
          const entries=batch.map(r=>r.entry);
          const encodeStarted=performance.now();
          const witness=scan.nativeDefinitionExample;
          const definitionExample=witness && kind==='language' && isReaderMember(member) && index.metadata.language===witness.owner_heading &&
            entries.some(e=>e.title===witness.exact_title) ? witness : undefined;
          const model={edition,entries,definitionExample},encoded=JSON.stringify(model);
          costs.encode=(costs.encode || 0)+performance.now()-encodeStarted;
          if (verifyViewport && !parityDigest) {
            const results=[];
            for(const width of widths) {
              const original=await openViewport(width);
              let reference;
              try {reference=await parityObservation(original,edition,entries[0]);} finally {await original.close();}
              const observed=await parityObservation(await viewport(width),edition,entries[0]);
              assert.deepEqual(observed,reference,'Viewport reuse changed genuine entry metrics, geometry, pixels or keyboard action');
              results.push({width,viewportPngSha256:observed.viewportPngSha256,metrics:observed.metrics,geometry:{...observed.geometry,text:digest(observed.geometry.text)},activation:observed.activation});
            }
            const report = path.join(out, 'viewport-parity.json');
            await writeFile(report, JSON.stringify({edition,identity:batch[0].identity,results}) + '\n');
            await syncFile(report);
            parityDigest = await fileDigest(report);
          }
          for (const [i,width] of widths.entries()) {
            const page=await viewport(width);
            const batchStarted=performance.now();
            const rows = await inspectEntries(page,edition,entries,definitionExample,encoded);
            const encodedMs=performance.now()-batchStarted;
            if (compareTransport && entries.length>=12 && !stat.transportParity?.some(v=>v.width===width)) {
              const referenceStart=performance.now(),reference=await page.evaluate(inspectBatch,model);
              const objectMs=performance.now()-referenceStart;
              const metricsOnly=rows=>rows.map(({batchExecutionMs,...metrics})=>metrics);
              assert.deepEqual(metricsOnly(rows),metricsOnly(reference),'Batch transport changed layout');
              (stat.transportParity ??= []).push({width,member,rows:rows.length,encodedBytes:Buffer.byteLength(encoded),encodedMs,objectMs,
                encodedBrowserMs:rows[0].batchExecutionMs,objectBrowserMs:reference[0].batchExecutionMs});
            }
            costs.batchWall+=encodedMs; ++costs.batches;
            for (const metrics of rows) costs.batchBrowser+=metrics.batchExecutionMs || 0;
            assert.equal(rows.length, batch.length);
            for (const [n, metrics] of rows.entries()) {
              const {entry, identity} = batch[n];
              const where = {...identity, width};
              if (metrics.error) {
                await issue(where, {renderError:metrics.error});
                if (!screens[i].has('render-error')) {
                  screens[i].add('render-error');
                  try {
                    const frame=await sample(page,{edition,entries:[entry]},`${edition}-${width}-render-error.png`,false);
                    stat.samples.push({...where,reason:'render-error',...frame});
                  } catch(e) { await issue(where,{sample:String(e.message || e)}); }
                }
                continue;
              }
              if (metrics.drawnDefinitionExample) {
                stat.definitionExampleViews ??= widths.map(()=>0); ++stat.definitionExampleViews[i];
              }
              ++stat.views[i];
              stat.layout[i].bodyTextNodes += metrics.bodyNodes;
              stat.layout[i].visibleLinks += metrics.links;
              stat.layout[i].tableCells += metrics.cells;
              if (!metrics.bodyNodes) ++stat.layout[i].emptyBodyViews;
              const bad = Object.keys(metrics.problems).length > 0;
              if (bad) await issue(where, metrics.problems);
              const reason = bad && !screens[i].has('issue') ? 'issue' : metrics.keyboardLink && !screens[i].has('keyboard') ? 'keyboard' : !screens[i].has('first') ? 'first' : null;
              if (!reason) continue;
              screens[i].add('first'); screens[i].add(reason);
              if (metrics.keyboardLink) screens[i].add('keyboard');
              try {
                const sampleStarted=performance.now();
                const frame = await sample(page, {edition, entries:[entry]}, `${edition}-${width}-${reason}.png`, metrics.keyboardLink);
                costs.samples+=performance.now()-sampleStarted;
                stat.samples.push({...where, reason, ...frame});
                if (frame.renderError || frame.keyboard?.unconfirmed) await issue(where, {sample: frame.renderError || 'Keyboard activation unconfirmed'});
              } catch(e) {await issue(where, {sample: String(e.message || e)});}
            }
          }
          batch = []; batchBytes = 0;
        }
        for (let ordinal=firstOrdinal; ordinal<index.rows.length; ++ordinal) {
          const row = index.rows[ordinal];
          const identity = {member, ordinal, title:row.title, offset:row.offset, length:row.length};
          // A single oversized entry still gets its own batch.
          if (batch.length && (batch.length >= 24 || batchBytes + row.length > 256*1024)) await flush();
          let bannerIssue;
          try {
            const readStarted=performance.now();
            const payload = await source.read(row.offset,row.length);
            const alias = index.metadata.kind === 'alias' ? decodeAlias(payload, row.raw_key ?? row.title) : null;
            checkReviewedMainEdge(xmlCensus?.main_redirect_targets,index.metadata.kind,row.title,alias?.alias);
            if (alias) {
              if (reviewed) {
                const id=checkMainRedirect(mainSources,alias.alias);
                if (id!==undefined) stat.sqlMainRedirectIds.push(id);
              }
              if (scan.nativeXmlMainRedirectTargets) recordXmlMainTarget(stat,alias.alias);
              countAliasSource(stat.decodedAliasSources, alias.alias.source_namespace, alias.alias.source_kind);
              if (stat.redirectEdges) recordRedirectEdge(stat.redirectEdges, alias.alias, !!scan.nativeSourceRedirectSql, stat.namespaceRoutes);
            }
            const entry = alias ? alias.entry : decode(payload, {...index.metadata, title:row.title});
            if (member.startsWith('languages/')) {
              if (directNouns.size) observeDirectNoun(directNouns,stat.directNounRows,entry);
              if (wordParts.size) observeWordPart(wordParts,stat.wordPartRows,entry);
            }
            if (decodedView && scan.nativeSectionDestinationsSha256) decodedView[3] = extendSectionDestinations(decodedView[3],entry);
            if (decodedView && (scan.nativeDefinitionRuns || scan.nativeBodyDestinations)) {
              const [defs,ids] = extendDirectBlockProofs(decodedView[4],decodedView[6],entry);
              if (scan.nativeDefinitionRuns) decodedView[4] = defs;
              if (scan.nativeBodyDestinations) decodedView[6] = ids;
            }
            if (decodedView && scan.nativeDirectTables) decodedView[7] = extendDirectTables(decodedView[7],entry);
            if (decodedView && scan.nativeSenseOwners) decodedView[5] = extendSenseOwners(decodedView[5],entry);
            // A raw alias presentation and its destination have distinct stored bodies.
            entry.source_edition = edition;
            entry.source_title = alias ? alias.alias.source_title : ['language','supplemental'].includes(index.metadata.kind) ? row.title : null;
            for (const {plan,rows} of partitionChecks) plan.observe(stat[rows],entry,member);
            const banners = checkBanner?.(entry);
            if (banners) {
              stat.reviewedLanguageBanners.checked += banners.checked;
              stat.reviewedLanguageBanners.conflicts += banners.conflicts;
              if (banners.conflicts) bannerIssue = {count:banners.conflicts,
                observedCode:entry.language_code,observedLanguage:entry.language,examples:banners.examples};
            }
            if (emptyLanguageBody(entry)) {
              const bodies=stat.bodylessLanguageRecords ??= {count:0,displayTitleOnly:0,first:identity};
              ++bodies.count;
              if (entry.display_title.length) ++bodies.displayTitleOnly;
            }
            batch.push({entry,identity}); batchBytes += row.length; ++stat.decoded;
            costs.readAndDecode+=performance.now()-readStarted;
          } catch(e) {await issue(identity,{decodeError: String(e.message || e)});}
          if (bannerIssue) await issue({...identity,completeHash,memberSha256:authority.sha256},{reviewedLanguageBannerConflicts:bannerIssue});
          ++processedRowsThisInvocation;
          const nextOrdinal = ordinal + 1;
          if (nextOrdinal - checkpoint >= checkpointRows && nextOrdinal < index.rows.length) {
            // Commit only after both widths and every decode failure in this prefix.
            // This also bounds replay when every row fails before entering a batch.
            await flush(); await checkpointThrough(ordinal);
            stat.elapsedSeconds=priorSeconds+(performance.now()-started)/1000;
            await commit(editionIndex,mi,stat,screens,{...memberIdentity,nextOrdinal});
            checkpoint=nextOrdinal;
            if (pauseRows !== null && processedRowsThisInvocation >= Number(pauseRows)) {
              console.log(JSON.stringify({paused:true,edition,nextMember:mi,nextOrdinal}));
              process.exitCode=75; break;
            }
          }
        }
        if (process.exitCode === 75) break;
        await flush(); ++stat.completedMembers; await checkpointThrough(index.rows.length - 1);
      }
      stat.elapsedSeconds=priorSeconds+(performance.now()-started)/1000;
      await commit(editionIndex,mi+1,stat,screens);
      if (++processedThisInvocation === Number(pause) || (pauseRows !== null && processedRowsThisInvocation >= Number(pauseRows))) {
        console.log(JSON.stringify({paused:true,edition,nextMember:mi+1})); process.exitCode=75; break;
      }
    }
    if (process.exitCode === 75) break;
    Object.assign(stat, await finishPublication(edition));
    if (sourceHash !== undefined) stat.sourceInventorySha256 = sourceHash;
    if(keepMainTitles&&stat.mainTitleUnion===null){
      const exact=await resolveMainTitleOverflow(stat,members,(name,pin)=>openEditionIndex(edition,root,name,pin));
      if(exact)stat.mainTitleOverflow=exact;
    }
    Object.assign(stat, editionCoverage(stat, scan, members, reviewed ? mainSources : undefined));
    const survey=fragmentSurveys.get(edition);
    if(survey){
      stat.memberFragmentSurvey=survey;
      if(survey.rowsWithoutTargets || survey.unreached){
        stat.readerReviewPending=true;
        await issue({completeHash},{memberFragmentSurvey:survey});
      }
    }
    for (const {plan,rows,report} of partitionChecks) {
      const result=plan.finish(stat[rows],stat.enumerated && stat.indexed===stat.decoded);
      delete stat[rows];
      const {issues,...counts}=result;
      stat[report]={casesSha256:plan.casesSha256,...counts};
      if (result.status!=='matched') {
        stat.readerReviewPending=true;
        await issue({completeHash,sourceInventorySha256:sourceHash},{[report]:result});
      }
    }
    if (reviewed) {
      delete stat.mainSourceMask;
      stat.reviewedLanguageRecords = reviewedRecordCoverage(reviewed, stat.reviewedMembers, stat.enumerated);
      delete stat.reviewedMembers;
      if (stat.reviewedLanguageRecords.status === 'missing')
        await issue({completeHash}, {missingReviewedLanguageRecords:stat.reviewedLanguageRecords.missing});
      if (stat.reviewedLanguageRecords.unexpectedOwnerCount)
        await issue({completeHash}, {unexpectedLanguageOwners:stat.reviewedLanguageRecords.unexpectedOwnerCount,
          examples:stat.reviewedLanguageRecords.unexpectedOwnerExamples});
    }
    if (wordParts.size) {
      stat.wordPartCoverage=wordPartCoverage(wordParts,stat.wordPartRows);
      delete stat.wordPartRows;
      stat.nativeWordPartOwnership=scan.nativeManxParts?.status ?? 'not-checked';
      if(stat.nativeWordPartOwnership!=='matched')
        await issue({completeHash},{nativeWordPartOwnership:scan.nativeManxParts ?? 'not-checked'});
      if (stat.wordPartCoverage.missing.length)
        await issue({completeHash},{wordPartSourceMismatches:stat.wordPartCoverage.missing});
    }
    if (directNouns.size) {
      stat.directNounCoverage=directNounCoverage(directNouns,stat.directNounRows);
      delete stat.directNounRows;
      const raw=scan.nativeDirectNounLists;
      const compared=raw?.language_section_roots===true ? raw.organized_pages===directNouns.size : null;
      stat.nativeNounOrganization=(compared===false || scan.nativeManxNouns?.status==='different') ? 'incomplete' :
        (compared===true || scan.nativeManxNouns?.status==='matched') ? 'matched' : 'not-checked';
      if (stat.nativeNounOrganization!=='matched')
        await issue({completeHash},{nativeNounOrganization:raw ?? 'not-checked',...(scan.nativeManxNouns && {datedNativeNouns:scan.nativeManxNouns})});
      if (stat.directNounCoverage.missing.length)
        await issue({completeHash},{directNounSourceMismatches:stat.directNounCoverage.missing});
    }
    if (stat.compilerFallbackErrors)
      await issue({completeHash},{compilerFallbackErrors:stat.compilerFallbackErrors});
    if (stat.nativeScanEvidenceMissing)
      await issue({completeHash,...(stat.attemptedXmlRevision && {sourceInventorySha256:sourceHash})},
        {nativeScanEvidenceMissing:stat.nativeComparison,...(stat.attemptedXmlRevision && {attemptedXmlRevision:stat.attemptedXmlRevision})});
    if (stat.bodylessLanguageRecords) {
      const {count,displayTitleOnly,first}=stat.bodylessLanguageRecords;
      const [,pin]=members.find(([name])=>name===first.member);
      await issue({completeHash,...first,memberSha256:pin.sha256},{bodylessLanguageRecords:{count,displayTitleOnly}});
    }
    if (stat.nativeEmptyLanguageComparison==='different')
      await issue({completeHash},{nativeEmptyLanguageMismatch:{native:stat.nativeEmptyLanguageRecords,web:stat.webEmptyLanguageRecords}});
    if(stat.nativeMainTitles && (stat.nativeMainTitleComparison!=='matched' || stat.nativeMainTitles.expected!==stat.nativeMainTitles.observed))
      await issue({completeHash,sourceInventorySha256:sourceHash},{nativeMainTitles:stat.nativeMainTitles,
        webMainTitleBounds:stat.webMainTitleBounds,comparison:stat.nativeMainTitleComparison});
    if (stat.nativeDirectRecordMismatch)
      await issue({completeHash},{nativeDirectRecordMismatch:stat.nativeDirectRecordMismatch});
    if(stat.nativeDestinationCountComparison==='different')
      await issue({completeHash},{nativeDestinationCountMismatch:{web:stat.webDistinctDestinations,native:scan.nativeDistinctDestinations}});
    if(stat.invalidAliasTargets)
      await issue({completeHash,member:stat.aliasOverlay.member,memberSha256:stat.aliasOverlay.sha256},{invalidAliasTargets:stat.invalidAliasTargets});
    if(scan.nativeDirectLanguageRedirects && stat.nativeDirectLanguageRedirectComparison!=='matched')
      await issue({completeHash,sourceInventorySha256:sourceHash},{directLanguageRedirects:{comparison:stat.nativeDirectLanguageRedirectComparison,
        native:scan.nativeDirectLanguageRedirects,web:stat.webDirectLanguageRedirects,
        ...(stat.directLanguageRedirectDifferences && {differences:stat.directLanguageRedirectDifferences})}});
    delete stat.languageFollows;
    delete stat.aliasDestinationState;
    if (stat.nativeDestinationBoundsMismatch)
      await issue({completeHash},{nativeDestinationBoundsMismatch:stat.nativeDestinationBoundsMismatch});
    if (stat.nativeAliasViewCountComparison && stat.nativeAliasViewCountComparison!=='matched')
      await issue({completeHash,sourceInventorySha256:sourceHash},{aliasViewCounts:{comparison:stat.nativeAliasViewCountComparison,
        native:stat.nativeAliasViewCountsSha256,web:stat.webAliasViewCountsSha256,
        ...(stat.aliasViewCountDifferences && {differences:stat.aliasViewCountDifferences})}});
    if (stat.nativeAliasSelectionComparison && stat.nativeAliasSelectionComparison!=='matched')
      await issue({completeHash},{nativeAliasSelectionComparison:stat.nativeAliasSelectionComparison,
        nativeAliasViews:stat.nativeAliasViews,webAliasSelections:stat.webAliasSelections,nativeUnselectableKind:stat.nativeUnselectableKind});
    else if (stat.nativeUnselectableKind)
      await issue({completeHash},{nativeUnselectableKind:stat.nativeUnselectableKind});
    if (stat.nativeRecordsInEmptyCatalog)
      await issue({completeHash},{nativeRecordsInEmptyCatalog:stat.nativeRecordsInEmptyCatalog});
    if (stat.nativeReviewFields > 0)
      await issue({completeHash},{nativePresentationFieldsRequiringReview:stat.nativeReviewFields});
    const nativeMissingRecords = nativeOwnerReviewIssue(reviewed,nativeReview);
    if (nativeMissingRecords) await issue({completeHash},nativeMissingRecords);
    if (stat.reviewedExclusionSources === 'not-verified')
      await issue({completeHash},{reviewedExclusionSourcesNotVerified:stat.namespaceCoverageTotals.reviewed_nonlexical_rows});
    const pendingDefinitions = stat.nativeSourceDefinitions?.unmatched > 0;
    if (stat.nativeDefinitionExampleComparison==='not-observed')
      await issue({completeHash,sourceInventorySha256:sourceHash},{nativeDefinitionExample:stat.nativeDefinitionExample,views:stat.definitionExampleViews});
    if (pendingDefinitions)
      await issue({completeHash},{nativeSourceDefinitionsRequiringReview:stat.nativeSourceDefinitions});
    delete stat.mainTitleUnion;
    delete stat.languageCatalog;
    delete stat.searchKeyIndexes;
    delete stat.redirectEdges;
    delete stat.namespaceRoutes;
    if (scan.nativeSourceRedirectSql && !['matched-materialized','no-materialized-redirects'].includes(stat.sourceRedirectRoutingComparison))
      await issue({completeHash},{sourceRedirectRouting:stat.sourceRedirectRoutingComparison});
    if (scan.nativeBodyDestinations && !['matched','no-direct-body-destinations'].includes(stat.nativeBodyDestinationComparison))
      await issue({completeHash},{nativeBodyDestinations:stat.nativeBodyDestinationComparison});
    if (scan.nativeDefinitionRuns && !['matched','no-direct-definitions'].includes(stat.nativeDefinitionRunComparison))
      await issue({completeHash},{nativeDefinitionRuns:stat.nativeDefinitionRunComparison});
    if (scan.nativeDirectTables?.captionDisclosures && !['matched','no-caption-disclosures'].includes(stat.nativeTableCaptionComparison))
      await issue({completeHash},{nativeTableCaptions:stat.nativeTableCaptionComparison});
    if (scan.nativeDirectTables?.linkLanguages && !['matched','no-tagged-table-links'].includes(stat.nativeTableLinkLanguageComparison))
      await issue({completeHash},{nativeTableLinkLanguages:stat.nativeTableLinkLanguageComparison});
    if (scan.nativeDirectTables && !['matched','no-direct-tables'].includes(stat.nativeDirectTableComparison))
      await issue({completeHash},{nativeDirectTables:stat.nativeDirectTableComparison});
    if (scan.nativeSenseOwners && !['matched','no-organized-senses'].includes(stat.nativeSenseOwnerComparison))
      await issue({completeHash},{nativeSenseOwners:stat.nativeSenseOwnerComparison});
    if (stat.nativeLanguageCatalogIssue)
      await issue({completeHash},{nativeLanguageCatalog:stat.nativeLanguageCatalogIssue});
    if (stat.nativeLanguageDestinationMismatches?.length)
      await issue({completeHash},{nativeLanguageDestinations:stat.nativeLanguageDestinationMismatches});
    const edgeMismatch = ['different','incomplete-web-decode','unselectable-redirect-kind','unselectable-native-member'].includes(stat.nativeRedirectEdgeComparison);
    const sectionMismatch = ['different','incomplete-web-decode','unselectable-redirect-kind','unselectable-native-member'].includes(stat.nativeSectionDestinationComparison);
    if (sectionMismatch) await issue({completeHash},{nativeSectionDestinations:stat.nativeSectionDestinationComparison});
    if (edgeMismatch) await issue({completeHash},{nativeRedirectEdges:stat.nativeRedirectEdgeComparison});
    if (stat.mainRedirectTargetComparison && !['matched','no-emitted-main-redirects'].includes(stat.mainRedirectTargetComparison))
      await issue({completeHash},{xmlMainRedirectTargets:stat.mainRedirectTargetComparison});
    const keyMismatch = ['different','unselectable-redirect-kind','unselectable-native-member'].includes(stat.nativeSearchKeyComparison);
    if (keyMismatch) await issue({completeHash},{nativeSearchKeys:stat.nativeSearchKeyComparison});
    if (stat.namespaceRecordMismatches?.length)
      await issue({completeHash}, {namespaceRecordCounts:stat.namespaceRecordMismatches});
    if (stat.namespaceAliasMismatches?.length)
      await issue({completeHash}, {namespaceAliasCounts:stat.namespaceAliasMismatches});
    const missingSourcePages = requireSourcePages && stat.sourcePageIdentities !== 'matched';
    if(stat.datedEmptySource && stat.datedEmptySource.comparison!=='matched'){
      if(requireSourcePages)stat.readerReviewPending=true;
      await issue({completeHash,sourceInventorySha256:sourceHash},{datedEmptySource:stat.datedEmptySource});
    }
    if (missingSourcePages) await issue({completeHash},{sourcePageIdentities:stat.sourcePageIdentities});
    if (missingSourcePages || !(stat.fullLayoutAtBothWidths || stat.emptyCatalog) || stat.nativeScanEvidenceMissing || stat.readerReviewPending || stat.categories.missingHeading ||
        stat.namespaceRecordMismatches?.length || stat.namespaceAliasMismatches?.length || stat.reviewedLanguageRecords?.status === 'missing' ||
        stat.reviewedExclusionSources === 'not-verified' || stat.reviewedLanguageRecords?.unexpectedOwnerCount || nativeMissingRecords || pendingDefinitions || stat.directNounCoverage?.missing.length || stat.wordPartCoverage?.missing.length ||
        (stat.wordPartCoverage && stat.nativeWordPartOwnership!=='matched') || (stat.directNounCoverage && stat.nativeNounOrganization!=='matched') || stat.nativeLanguageDestinationMismatches?.length || keyMismatch || edgeMismatch || sectionMismatch) ++incompleteEditions;
    stat.elapsedSeconds = priorSeconds+(performance.now()-started)/1000;
    await summary.writeFile(JSON.stringify(stat)+'\n'); await summary.sync(); await failures.sync();
    await commit(editionIndex+1,0,null,null);
    console.log(JSON.stringify({edition,indexed:stat.indexed,views:stat.views,issues:stat.issues,elapsedSeconds:stat.elapsedSeconds}));
  }
  if (process.exitCode !== 75) {
    // Earlier editions (including fully resumed ones) and separate review
    // witnesses may have changed while later editions were being rendered.
    for (const edition of memberStamps.keys()) await finishPublication(edition);
    await writeFile(path.join(out,'run.json'),JSON.stringify({editions,widths,requireSourcePages,...(fragmentSurveys.size && {memberFragmentSurveys:Object.fromEntries(fragmentSurveys)}),...(partitionCases && {sourcePartitionsSha256:binding.sourcePartitionsSha256}),inventorySha256:digest(inventoryBytes),readerTableSha256:readerDigest,productBundleSha256:digest(js),cssSha256:digest(css),fontSha256:digest(font),browser:browser.version(),issues:issueCount,incompleteEditions})+'\n');
  }
  if (process.exitCode !== 75 && (incompleteEditions || [...fragmentSurveys.values()].some(s=>s.unreached || s.rowsWithoutTargets))) process.exitCode = 2;
} finally {await browser.close(); await summary.close(); await failures.close(); await progress.close(); await directory.close();}
