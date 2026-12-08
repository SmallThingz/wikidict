import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {mkdtemp, rm, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {publicationMembers, nativeScan, editionCoverage} from './check-edition-publication.mjs';

const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const edition = 'testwiktionary';
const files = {'languages.tsv': {size: 0, sha256: sha('')}, 'aliases.wikblb.xz': {size: 3, sha256: sha('one')}};
const manifest = {edition, date: '20261001', status: 'built', blobs: 1, publication_files: files};

test('selection binds the exact generation, edition, status and declared member count', () => {
  function members(value, expectedStatus = 'built', selected = sha(JSON.stringify(value))) {
    return publicationMembers(Buffer.from(JSON.stringify(value)), edition, expectedStatus, selected);
  }
  assert.deepEqual(members(manifest), [['aliases.wikblb.xz', files['aliases.wikblb.xz']]]);
  assert.throws(() => members({...manifest, date: '20261101'}, 'built', sha(JSON.stringify(manifest))), /manifest changed/);
  assert.throws(() => members({...manifest, edition:'otherwiktionary'}), /edition differs/);
  assert.throws(() => members({...manifest, status:'empty'}), /status differs/);
  assert.throws(() => members({...manifest, publication_files:{'languages.tsv': files['languages.tsv']}}), /blob count differs/);
  assert.throws(() => members({...manifest, blobs:0, publication_files:{}}), /contradicts status/);
  assert.deepEqual(members({...manifest, status:'empty', blobs:0, publication_files:{}}, 'empty'), []);
});

test('native counts need a completed scan of the selected bytes even when two generations have equal counts', async t => {
  const dir = await mkdtemp(path.join(tmpdir(), 'edition-summary-'));
  t.after(() => rm(dir, {recursive:true, force:true}));
  const selected = sha(JSON.stringify(manifest));
  const other = sha(JSON.stringify({...manifest, date:'20261101'}));
  const row = {sha:selected, count:'2', summary:'result.json'};
  const complete = {status:'passed', scan_complete:true, records:2, publication_manifest_sha256:selected};
  async function scan(report, changes = {}) {
    const bytes = JSON.stringify(report);
    await writeFile(path.join(dir, row.summary), bytes);
    return nativeScan({...row, summarySha:sha(bytes), ...changes}, selected, dir);
  }
  for (const status of ['passed','failed']) {
    assert.deepEqual(await scan({...complete, status}), {
      nativeComparison:'matched', nativeScanStatus:status, nativeDistinctDestinations:2
    });
  }
  assert.equal((await scan({...complete, publication_manifest_sha256:other})).nativeComparison, 'unbound-native-generation');
  assert.equal((await scan({...complete, scan_complete:false})).nativeComparison, 'incomplete-native-scan');
  assert.equal((await scan({status:'error', scan_complete:false})).nativeComparison, 'incomplete-native-scan');
  assert.equal((await nativeScan({sha:other, count:'2'}, selected, dir)).nativeComparison, 'different-selection');
  assert.equal((await nativeScan({sha:selected, count:'2'}, selected, dir)).nativeComparison, 'no-scan-summary');
  await assert.rejects(scan(complete, {summarySha:other}), /summary changed/);
  await assert.rejects(scan(complete, {count:'3'}), /count differs/);
  await assert.rejects(scan({...complete, records:-1}), /Invalid native destination count/);
});

test('only a complete Web index can compare stored rows with distinct native destinations', () => {
  const native = {nativeComparison:'matched', nativeScanStatus:'passed', nativeDistinctDestinations:2};
  const web = {selectedStatus:'built', members:2, completedMembers:2, indexFailures:0, indexed:3, decoded:3, views:[3,3]};
  const partial = editionCoverage({...web, indexFailures:1, completedMembers:1}, native);
  assert.equal(partial.nativeComparison, 'incomplete-web-index');
  assert.equal(partial.nativeDistinctDestinations, 2);
  assert.equal(Object.hasOwn(partial, 'storedRecordsMinusNativeDestinations'), false);
  assert.equal(partial.fullLayoutAtBothWidths, false);
  const full = editionCoverage(web, native);
  assert.equal(full.storedRecordsMinusNativeDestinations, 1);
  assert.equal(full.fullLayoutAtBothWidths, true);
  for (const incomplete of [{decoded:2}, {views:[3,2]}, {indexed:0, decoded:0, views:[0,0]}]) {
    assert.equal(editionCoverage({...web, ...incomplete}, native).fullLayoutAtBothWidths, false);
  }
  const unbound = editionCoverage(web, {nativeComparison:'unbound-native-generation'});
  assert.equal(unbound.fullLayoutAtBothWidths, true);
  assert.equal(Object.hasOwn(unbound, 'storedRecordsMinusNativeDestinations'), false);
  const empty = editionCoverage({...web, selectedStatus:'empty', members:0, completedMembers:0, indexed:0,
    decoded:0, views:[0,0]}, {nativeComparison:'no-reader-row'});
  assert.equal(empty.emptyCatalog, true);
  assert.equal(empty.fullLayoutAtBothWidths, false);
});
