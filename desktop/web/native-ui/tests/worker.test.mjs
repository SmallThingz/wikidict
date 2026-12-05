import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {test} from 'node:test';
import {buildIndex, RawSource} from '../../blob.js';
import {collections, exact, readEntry} from '../../library.js';

const fixtures = new URL('../../../tests/fixtures/', import.meta.url);
const cases = [
  {
    blob: 'supplemental.wikblb',
    snapshot: 'supplemental-ecole.json',
    title: 'Annexe:école',
    id: '00000000-0000-4000-8000-000000000001',
  },
  {
    blob: 'abbreviation-interop/languages/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb',
    snapshot: 'legacy-abbreviation.json',
    title: 'Legacy format abbreviation control',
    id: '00000000-0000-4000-8000-000000000000',
  },
];

async function indexDictionary({blob, id}) {
  const source = new RawSource(new Blob([await readFile(new URL(blob, fixtures))]));
  return {
    id,
    name: blob.split('/').at(-1),
    source,
    ...await buildIndex(source),
  };
}

test('indexed Web reads match the plain and rich native bridge snapshots', async () => {
  const dictionaries = await Promise.all(cases.map(indexDictionary));
  const views = collections(dictionaries);
  const load = (dictionary, {offset, length}) => dictionary.source.read(offset, length);

  // Rust consumes these same fixture snapshots. Compare provenance and navigation
  // along with all decoded content without rewriting any expected fields.
  for (const {title, id, snapshot} of cases) {
    const hit = exact(views, {title});
    assert.ok(hit, 'missing indexed hit: ' + title);
    assert.deepEqual([hit.dictionary, hit.context], [id, id]);
    const expected = JSON.parse(await readFile(new URL(snapshot, import.meta.url), 'utf8'));
    assert.deepEqual(await readEntry(dictionaries, hit, load), expected, title);
  }
});
