import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import path from 'node:path';

const digest = bytes => createHash('sha256').update(bytes).digest('hex');

export function publicationMembers(bytes, edition, status, sha) {
  assert.equal(digest(bytes), sha, `Published manifest changed for ${edition}`);
  const manifest = JSON.parse(bytes);
  assert.equal(manifest.edition, edition, 'Publication edition differs');
  assert.equal(manifest.status, status, 'Publication status differs');
  assert.equal(typeof manifest.date, 'string');
  assert.match(manifest.date, /^\d{8}$/, 'Invalid publication date');
  const files = manifest.publication_files;
  assert.ok(files && typeof files === 'object' && !Array.isArray(files), 'Missing publication inventory');
  assert.ok(!Object.hasOwn(files, '.incomplete'), 'Unfinished publication');
  const members = Object.entries(files).filter(([name]) => /\.wikblb(?:\.xz)?$/.test(name));
  assert.equal(manifest.blobs, members.length, 'Publication blob count differs');
  assert.equal(status, members.length ? 'built' : 'empty', 'Publication blob count contradicts status');
  return members;
}

// The inventory selects a generation. Only the Reader itself can attest which
// generation it scanned. Older tables may contain a count without that evidence.
export async function nativeScan(row, selectedSha, directory) {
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
  assert.ok(Number.isSafeInteger(report.records) && report.records >= 0, 'Invalid native destination count');
  assert.equal(row.count, String(report.records), 'Reader count differs from scan');
  return {nativeComparison: 'matched', nativeScanStatus: report.status, nativeDistinctDestinations: report.records};
}

export function editionCoverage(stat, scan) {
  const enumerated = stat.members === stat.completedMembers && stat.indexFailures === 0;
  const fullLayoutAtBothWidths = enumerated && stat.indexed > 0 && stat.decoded === stat.indexed &&
    stat.views.every(count => count === stat.indexed);
  const coverage = {...scan, enumerated, fullLayoutAtBothWidths,
    emptyCatalog: stat.selectedStatus === 'empty' && stat.members === 0};
  if (scan.nativeComparison === 'matched') {
    if (enumerated) coverage.storedRecordsMinusNativeDestinations = stat.indexed - scan.nativeDistinctDestinations;
    else coverage.nativeComparison = 'incomplete-web-index';
  }
  return coverage;
}
