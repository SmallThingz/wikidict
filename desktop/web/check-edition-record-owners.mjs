// Reviewed compiler cases are independent of the publication being inspected.
// A title in another heading or in the shared alias store cannot satisfy them.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {findRecord} from './library.js';

const sourceInventory = 'e3a723a02de45289713acf177f9bf0d02b861ab0ba7d08f87ba29828c5eb50e0';
const casesHash = '9b66f30cdd0496be3b30097ae32976e9ae9928d3554513ef53b3fcc56cbbdb27';
const indexHash = 'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540';

async function reviewedInput(name, sha256) {
  const url = new URL('../../compiler/tools/testdata/' + name, import.meta.url);
  const bytes = await readFile(url);
  assert.equal(createHash('sha256').update(bytes).digest('hex'), sha256, 'Changed language record review: ' + name);
  return bytes.toString('utf8');
}

// The verified discovery digest includes the edition and date in every row.
export async function reviewedLanguageRecords(edition, sourceHash) {
  if (edition !== 'gvwiktionary' || sourceHash !== sourceInventory) return null;
  const [cases, index] = await Promise.all([
    reviewedInput('gv-regional-plurals/cases.json', casesHash),
    reviewedInput('gv-regional-proper-nouns/dated-page-index.tsv', indexHash),
  ]);
  const pages = new Map();
  for (const line of index.trimEnd().split('\n')) {
    const row = line.split('\t');
    if (row[9] === '0' && row[10] === '1' && !row[3]) pages.set(row[2], row);
  }
  const records = [];
  for (const {title, raw, records: owners} of JSON.parse(cases)) {
    const page = pages.get(title);
    assert.ok(page && Number(page[13]) === Buffer.byteLength(raw), 'Source page differs: ' + title);
    const lines = new Set(raw.split('\n'));
    for (const {key: heading, code} of owners) {
      // No source language assertion is available for the unclassified record.
      if (!code) continue;
      assert.ok(lines.has('{{=' + code + '=}}'), 'Missing reviewed source heading: ' + title);
      records.push({title, heading, code, pageId:Number(page[4]), revisionId:Number(page[5])});
    }
  }
  return records;
}

// Check only the small reviewed title set. Retain enough evidence to tell a
// missing heading from a missing headword or a wrong compiled language code.
export function reviewedMember(records, index) {
  const {kind, language, language_code} = index.metadata;
  if (kind !== 'language') return null;
  const expected = records.filter(record => record.heading === language);
  if (!expected.length) return null;
  const present = expected.filter(record => findRecord(index.rows, record.title)).map(record => record.title);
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
  const result = {casesSha256:casesHash, pageIndexSha256:indexHash, expected:records.length, matched:records.length - missing.length};
  if (!enumerated) return {...result, status:'incomplete-index'};
  return {...result, status:missing.length ? 'missing' : 'matched', missing};
}
