import assert from 'node:assert/strict';
import {isUtf8} from 'node:buffer';
import {createHash} from 'node:crypto';
import {constants, openAsBlob} from 'node:fs';
import {lstat, open, readdir, readFile, realpath} from 'node:fs/promises';
import path from 'node:path';
import {buildIndex} from './blob.js';
import {publicationMemberStem, validPublicationDate} from './library.js';
import {openSource} from './xz.js';

const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const fixedMember = /^(aliases|supplemental|thesaurus|citations|reconstruction|rhymes|sign-gloss)\.wikblb$/;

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

function verifySourceInventory(manifest, expected) {
  const rows = manifest.build_inputs?.files;
  assert.ok(Array.isArray(rows) && rows.length, 'Publication has no source inventory');
  const names = new Set();
  for (const row of rows) {
    assert.ok(Array.isArray(row) && row.length === 5 && row[0] === manifest.edition && row[1] === manifest.date &&
      typeof row[2] === 'string' && /^[A-Za-z0-9_.-]+$/.test(row[2]) && !['.', '..'].includes(row[2]) &&
      Number.isSafeInteger(row[3]) && row[3] > 0 && typeof row[4] === 'string' && /^[0-9a-f]{40}$/.test(row[4]) &&
      !names.has(row[2]), 'Invalid publication source inventory row');
    names.add(row[2]);
  }
  // The edition and date are constant. Unique ASCII filenames order these rows.
  const ordered = [...rows].sort((a, b) => a[2] < b[2] ? -1 : a[2] > b[2] ? 1 : 0);
  assert.equal(digest(JSON.stringify(ordered)), expected, 'Publication source inventory differs from discovery');
}

function publicationInventory(bytes, edition, status, sha, sourceHash) {
  assert.equal(digest(bytes), sha, `Published manifest changed for ${edition}`);
  const manifest = JSON.parse(bytes);
  assert.equal(manifest.edition, edition, 'Publication edition differs');
  assert.equal(manifest.status, status, 'Publication status differs');
  assert.ok(validPublicationDate(manifest.date), 'Invalid publication date');
  if (sourceHash !== undefined) verifySourceInventory(manifest, sourceHash);
  const files = manifest.publication_files;
  assert.ok(files && typeof files === 'object' && !Array.isArray(files), 'Missing publication inventory');
  assert.ok(!Object.hasOwn(files, '.incomplete'), 'Unfinished publication');
  const members = [];
  for (const [name, entry] of Object.entries(files)) {
    assert.ok(!name.includes('\0') && name.split('/').every(part => part && part !== '.' && part !== '..'),
      `Invalid publication member path: ${name}`);
    const alternate = alternateRepresentation(name);
    if (alternate === null) continue;
    assert.ok(!Object.hasOwn(files, alternate), `Publication declares both dictionary representations: ${name} and ${alternate}`);
    members.push([name, entry]);
  }
  assert.equal(manifest.blobs, members.length, 'Publication blob count differs');
  assert.equal(status, members.length ? 'built' : 'empty', 'Publication blob count contradicts status');
  return {manifest, files, members};
}

export function publicationMembers(bytes, edition, status, sha) {
  return publicationInventory(bytes, edition, status, sha).members;
}

async function checkReaderDirectory(directory, prefix, files, status) {
  const entries = await readdir(directory, {withFileTypes:true});
  for (const entry of entries) {
    const name = entry.name;
    const member = prefix + name;
    if (Object.hasOwn(files, member)) {
      assert.ok(entry.isFile(), `Expected regular publication file: ${member}`);
      continue;
    }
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
  let offset = 0;
  do {
    const lf = bytes.indexOf(10, offset);
    const end = lf === -1 ? bytes.length : lf;
    const field = bytes.subarray(offset, end);
    if (offset === 0) {
      assert.ok(field.equals(Buffer.from('heading')), 'Invalid authenticated language inventory');
    } else {
      assert.ok(field.length && isUtf8(field), 'Invalid authenticated language inventory');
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

// Hash the same file-backed Blob that the index and range reader will use.
export async function verifiedPublicationBlob(root, name, expected) {
  const filename = await memberFilename(root, name);
  assert.ok((await lstat(filename)).isFile(), `Expected regular publication file: ${name}`);
  const blob = await openAsBlob(filename);
  assert.equal(blob.size, expected?.size, `Publication member size differs: ${name}`);
  const hash = createHash('sha256');
  for await (const chunk of blob.stream()) hash.update(chunk);
  assert.equal(hash.digest('hex'), expected.sha256, `Publication member digest differs: ${name}`);
  return blob;
}

export async function openPublicationIndex(root, name, expected) {
  const source = await openSource(await verifiedPublicationBlob(root, name, expected));
  const index = await buildIndex(source);
  const logical = name.replace(/\.xz$/, '');
  if (logical.startsWith('languages/') || fixedMember.test(logical)) {
    const prefix = index.metadata.kind === 'language' ? 'languages/' : '';
    assert.equal(logical, prefix + publicationMemberStem(index.metadata) + '.wikblb',
      `Publication member does not match its compiled header: ${name}`);
  }
  return {source, index};
}

// Older layout selections may inventory only blobs. Authenticate each declared
// catalogue and coverage report alongside the independently checked payloads.
export async function verifyPublicationMetadata(root, edition, status, sha, sourceHash) {
  await requireAbsent(path.join(root, '.incomplete'), 'Unfinished publication');
  const bytes = await readPublicationManifest(root);
  const {manifest, files, members} = publicationInventory(bytes, edition, status, sha, sourceHash);
  const pageReport = 'page-coverage.json';
  const claimsPageCount = Object.hasOwn(manifest, 'input_pages') || Object.hasOwn(manifest, 'page_coverage_report');
  if (claimsPageCount) {
    assert.ok(Number.isSafeInteger(manifest.input_pages) && manifest.input_pages >= 0 && Object.hasOwn(files, pageReport) &&
      (!Object.hasOwn(manifest, 'page_coverage_report') || manifest.page_coverage_report === pageReport),
      'Publication has no matching whole-edition page coverage');
  }
  const names = await checkReaderDirectory(root, '', files, status);
  if (names.includes('languages')) {
    const directory = path.join(root, 'languages');
    assert.ok((await lstat(directory)).isDirectory(), `Invalid language directory: ${directory}`);
    await checkReaderDirectory(directory, 'languages/', files, status);
  }
  if (status === 'empty') checkEmptyCatalog(names, files);
  const declared = ['languages.tsv', 'page-coverage.json', 'namespace-coverage.json'].filter(name => Object.hasOwn(files, name));
  for (const name of declared) {
    const filename = path.join(root, name);
    const catalog = name === 'languages.tsv' && status === 'built';
    const coverage = name === pageReport && claimsPageCount;
    const limit = catalog ? 16 * 1024 * 1024 : coverage ? 64 * 1024 : 0;
    const bytes = await verifyPublishedFile(filename, files[name], 'Publication metadata differs', limit);
    if (catalog) checkLanguageMembers(bytes, members);
    if (coverage) checkWholePageCoverage(JSON.parse(bytes), manifest.input_pages);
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
  await requireAbsent(path.join(root, '.incomplete'), 'Unfinished publication');
  return declared;
}

function checkWholePageCoverage(report, inputPages) {
  assert.ok(report?.version === 1 && report.start_page === 0 && report.index_byte_offset === 0 &&
    report.requested_limit === null, 'Invalid whole-edition page selection');
  assert.ok(report.pages_seen === inputPages && report.expected_input_pages === inputPages &&
    (!Object.hasOwn(report, 'page_index_rows') || report.page_index_rows === inputPages),
    'Incomplete whole-edition page coverage');
  assert.ok(['device_major','device_minor','inode','size','mtime_ns'].every(
    key => Number.isInteger(report.page_index_identity?.[key])), 'Invalid page index identity');
}

async function verifyPublishedFile(filename, expected, diagnostic, retainLimit = 0) {
  const file = await open(filename, constants.O_RDONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
  try {
    const info = await file.stat();
    assert.ok(info.isFile() && info.size === expected?.size, `${diagnostic}: ${filename}`);
    if (retainLimit) assert.ok(info.size <= retainLimit, `Publication metadata exceeds size limit: ${filename}`);
    const bytes = retainLimit ? Buffer.allocUnsafe(info.size) : null;
    let offset = 0;
    const hash = createHash('sha256');
    for await (const chunk of file.createReadStream()) {
      hash.update(chunk);
      if (bytes) {
        assert.ok(offset + chunk.length <= bytes.length, `${diagnostic}: ${filename}`);
        offset += chunk.copy(bytes, offset);
      }
    }
    assert.equal(hash.digest('hex'), expected.sha256, `${diagnostic}: ${filename}`);
    if (bytes) {
      assert.equal(offset, bytes.length, `${diagnostic}: ${filename}`);
      return bytes;
    }
  } finally {
    await file.close();
  }
}

export async function verifyCreditedMembers(root, members, names, nextMember, activeMember) {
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
    await verifyPublishedFile(await memberFilename(root, name), expected, 'Credited publication member differs');
    ++verified;
  }
  assert.equal(verified, names.size, 'Progress names a member outside the committed inventory prefix');
}

// The inventory selects a generation. Only the Reader itself can attest which
// generation it scanned. Older tables may contain a count without that evidence.
export async function nativeScan(row, selectedSha, directory, sourceHash) {
  if (!row) return {nativeComparison: 'no-reader-row'};
  if (row.sha !== selectedSha) return {nativeComparison: 'different-selection'};
  if (!row.summary || row.summary === '-') return {nativeComparison: 'no-scan-summary'};
  assert.match(row.summarySha ?? '', /^[0-9a-f]{64}$/, 'Invalid Reader summary digest');
  const bytes = await readFile(path.resolve(directory, row.summary));
  assert.equal(digest(bytes), row.summarySha, 'Reader summary changed');
  const report = JSON.parse(bytes);
  if (report.scan_complete !== true || !['passed', 'failed'].includes(report.status))
    return {nativeComparison: 'incomplete-native-scan'};
  if (report.publication_manifest_sha256 !== selectedSha)
    return {nativeComparison: 'unbound-native-generation'};
  if (sourceHash !== undefined && report.source_inventory_sha256 !== sourceHash)
    return {nativeComparison: 'unbound-native-sources'};
  assert.ok(Number.isSafeInteger(report.records) && report.records >= 0, 'Invalid native destination count');
  assert.equal(row.count, String(report.records), 'Reader count differs from scan');
  return {nativeComparison: 'matched', nativeScanStatus: report.status, nativeDistinctDestinations: report.records};
}

export function editionCoverage(stat, scan, members) {
  assert.equal(members.length, stat.members, 'Coverage inventory size differs');
  const enumerated = stat.members === stat.completedMembers && stat.indexFailures === 0;
  const fullLayoutAtBothWidths = enumerated && stat.indexed > 0 && stat.decoded === stat.indexed &&
    stat.views.every(count => count === stat.indexed);
  const coverage = {...scan, enumerated, fullLayoutAtBothWidths,
    emptyCatalog: stat.selectedStatus === 'empty' && stat.members === 0};
  if (scan.nativeComparison === 'matched') {
    if (!enumerated) coverage.nativeComparison = 'incomplete-web-index';
    else {
      // Older native summaries could finish without visiting a nonstandard member.
      for (const [name] of members) {
        const logical = name.replace(/\.xz$/, '');
        if (!fixedMember.test(logical) && !/^languages\/[0-9a-f]{64}\.wikblb$/.test(logical)) {
          coverage.nativeComparison = 'unselectable-native-member';
          coverage.nativeUnselectableMember = name;
          return coverage;
        }
      }
      coverage.storedRecordsMinusNativeDestinations = stat.indexed - scan.nativeDistinctDestinations;
    }
  }
  return coverage;
}
