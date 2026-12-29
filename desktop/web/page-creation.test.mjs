import assert from 'node:assert/strict';
import test from 'node:test';
import {buildIndex, decode, RawSource} from './blob.js';
import {dictionaryBlob, presentation} from './alias-fixtures.mjs';
import {createFormPresentation, sourceFormCases} from './page-creation-fixtures.mjs';

test('raw index and decoder preserve every source form field and legacy records', async () => {
  for (const {control, title, cell} of sourceFormCases) {
    const entry = createFormPresentation(control, {cell});
    const source = new RawSource(new Blob([dictionaryBlob(7, [[title, entry]])]));
    const {rows} = await buildIndex(source);
    const result = decode(await source.read(rows[0].offset, rows[0].length), {title});
    const block = result.sections[0].blocks[0];
    const spans = cell ? block.table.rows[0].cells[0].spans : block.spans;
    assert.deepEqual(spans[0].inputbox_create, control);
  }
  assert.equal(decode(presentation('Legacy'), {}).sections[0].blocks[0].spans[0].text, 'Legacy');
});

test('page creation controls round-trip all presence flags and reject illegal field combinations', async () => {
  const opts = {...sourceFormCases[0].control, title_label:'Title', placeholder:'', direction:'rtl', required:true, background:'#F0F0FF'};
  const read = data => decode(data, {}).sections[0].blocks[0].spans[0].inputbox_create;
  assert.deepEqual(read(createFormPresentation(opts)), opts);
  const missing = new RawSource(new Blob([dictionaryBlob(7, [['Bad',Buffer.from('DPRe\x01DPR', 'binary')]])]));
  await assert.rejects(buildIndex(missing));
  for (const bad of [{presence:0},{presence:2},{revision:2},{inner:'DPRe'},{extraFlags:64},{ownerText:'duplicate'}]) {
    assert.throws(() => read(createFormPresentation(opts,bad)));
  }
  for (const fields of [{size_chars:0},{size_chars:257},{button_label:''},{button_label:'a'.repeat(513)},
        {background:'#ffeezz'},{title_label:'<title>'},{action_url:'https://example.org/w/index.php'},
        {action_url:opts.action_url+'?action=delete'},{action_url:opts.action_url+'\n'}]) {
    assert.throws(() => read(createFormPresentation({...opts,...fields})));
  }
  const compiled = createFormPresentation(opts);
  assert.throws(() => read(compiled.subarray(0,-1)));
  assert.throws(() => read(Buffer.concat([compiled,Buffer.alloc(1)])));
});