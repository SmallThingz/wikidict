// Declared semantic controls; the genuine Nome browser capture is qualified separately.
import assert from 'node:assert/strict';
import test from 'node:test';
import {legacyAudioControlSpan} from './renderer.js';

const owner = file => 'wikidict-media-file-' + Buffer.from(file).toString('hex');
const link = (file = 'it-nome.ogg') => ({
  kind: 'link', target: 'File:' + file, text: file,
  classes: 'wikidict-media ' + owner(file), trail: '',
});
const media = new Map([['it-nome.ogg', 'audio']]);

test('one catalog-bound legacy link becomes transport without changing its source', () => {
  const span = Object.freeze(link());
  const result = legacyAudioControlSpan(span, media);
  assert.notEqual(result, span);
  assert.deepEqual(result, {...span, audio_control: {presentation: 'transport'}});
  assert.equal(Object.hasOwn(span, 'audio_control'), false);
  assert.deepEqual([...media], [['it-nome.ogg', 'audio']]);
});

test('ownership uses the full UTF-8 filename, not a language or title allowlist', () => {
  const file = 'Pronuncia-語.ogg';
  const span = link(file);
  assert.equal(legacyAudioControlSpan(span, new Map([[file, 'audio']])).target, 'File:' + file);
  assert.equal(legacyAudioControlSpan({...span, classes: 'wikidict-media ' + owner('Pronuncia-語.wav')}, new Map([[file, 'audio']])), null);
});

test('ordinary File links and missing, nonaudio or ambiguous catalog entries stay links', () => {
  assert.equal(legacyAudioControlSpan({...link(), classes: ''}, media), null);
  for (const catalog of [new Map(), new Map([['it-nome.ogg', 'image']]), new Map([['it-nome.ogg', null]])]) {
    assert.equal(legacyAudioControlSpan(link(), catalog), null);
  }
  assert.equal(legacyAudioControlSpan({...link(), target: 'File:other.ogg', text: 'other.ogg'}, media), null);
});

test('exact media ownership refuses extra, duplicate and malformed class tokens', () => {
  const fileOwner = owner('it-nome.ogg');
  for (const classes of [
    'wikidict-media', fileOwner, 'wikidict-media other',
    'wikidict-media wikidict-media ' + fileOwner,
    'wikidict-media ' + fileOwner + ' ' + fileOwner,
    'wikidict-media ' + fileOwner + ' authored-extra',
    'wikidict-media\v' + fileOwner,
    'wikidict-media ' + fileOwner + '\v',
    'wikidict-media ' + fileOwner.toUpperCase(),
  ]) assert.equal(legacyAudioControlSpan({...link(), classes}, media), null, JSON.stringify(classes));
});

test('authored actions and formatted children cannot be replaced by a transport', () => {
  const modifications = [
    {kind: 'external_link'}, {text: 'Listen'}, {target: 'File:', text: ''},
    {explanation: 'pronunciation'}, {explanation: ' '}, {trail: 'suffix'},
    {target_fragment: 'section'}, {image: {}}, {ruby: {}},
    {inline_padding_group: {}}, {inline_action_group: {}}, {inline_box_group: {}},
    {clipped_absolute: {}}, {link_paint: {}},
  ];
  for (const change of modifications) {
    assert.equal(legacyAudioControlSpan({...link(), ...change}, media), null, JSON.stringify(change));
  }
});

test('an explicit control keeps its existing presentation and authored geometry', () => {
  const control = Object.freeze({presentation: 'transport', width: {unit: 'px', value: 175}});
  const span = Object.freeze({...link(), audio_control: control});
  assert.equal(legacyAudioControlSpan(span, media), null);
  assert.equal(span.audio_control, control);
  assert.equal(span.audio_control.width.value, 175);
});
