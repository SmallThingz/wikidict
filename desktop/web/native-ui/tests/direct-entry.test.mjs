// Bridge controls with a labelled ABI double. NOT native DOM/keyboard proof.
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {mountDecodedDirect} from '../direct-entry.mjs';

const fixture = name => JSON.parse(readFileSync(new URL(
  '../../../../renderer/native-ui/tests/fixtures/chr-direct/' + name + '.json', import.meta.url), 'utf8'));
const entry = fixture('entry'), hit = fixture('hit');
function slot() {
  let listener;
  return {
    addEventListener(k, fn) { assert.equal(k, 'click'); assert.equal(listener, undefined); listener = fn; },
    removeEventListener(k, fn) { assert.equal(k, 'click'); assert.equal(fn, listener); listener = undefined; },
    get click() { return listener; },
  };
}
class MountedDirectLexical {
  frees = 0;
  constructor(resolve) { this.resolve = resolve; }
  actionForClick(event) { assert.equal(this.frees, 0); return this.resolve(event); }
  free() { assert.equal(this.frees++, 0); }
}
const moduleFor = mountDirectLexical => ({mountDirectLexical, MountedDirectLexical});
const options = {hit, isCurrent:()=>true, onLink:()=>assert.fail('unexpected navigation')};

test('direct: outside/terminal/fault preserve the original arguments and never publish a listener', () => {
  const host = slot();
  const mount = work => mountDecodedDirect(moduleFor((h,e,i)=>{
    assert.equal(h, host); assert.deepEqual(JSON.parse(e), entry); assert.deepEqual(JSON.parse(i), hit);
    return work();
  }),host,entry,options);
  assert.deepEqual(mount(()=>null), {status:'outside'});
  const denied = Object.assign(new Error('occupied profile'), {name:'UnsupportedDirect'});
  assert.deepEqual(mount(()=>{throw denied;}), {status:'unsupported',reason:'occupied profile'});
  const malformed = new TypeError('invalid run');
  assert.throws(()=>mount(()=>{throw malformed;}), e=>e===malformed);
  const dom = new Error('DOM failure');
  assert.throws(()=>mount(()=>{throw dom;}), e=>e===dom);
  let freed=0;
  assert.throws(()=>mount(()=>({free(){++freed;}})), /Unknown native direct receiver ABI/);
  assert.equal(freed, 1);
  assert.equal(host.click, undefined);
});

test('direct: only current typed delivery; no alias mark, paging or blanket closed-body gate', () => {
  const host = slot(), events = [], delivered = [];
  const label = 'ᏗᏲᎯᏍᏗ';
  const heading = Object.freeze({kind:'internal',target:'ᎩᎵᏏ',fragment:null});
  const sense1 = Object.freeze({kind:'internal',target:label,fragment:null});
  const sense2 = Object.freeze({kind:'internal',target:'abuse',fragment:null});
  const published = new Map([[{},heading],[{},sense1],[{},sense2]]);
  const [headEvent, body1, body2] = published.keys();
  let current, closed=false;
  const handle = new MountedDirectLexical(e=>{
    events.push(e);
    return closed && e===body1 ? null : published.get(e) ?? null;
  });
  const controller=mountDecodedDirect(moduleFor(()=>handle), host, entry,
    {hit,isCurrent:c=>current===c,onLink:(...args)=>delivered.push(args)});
  const click=host.click;
  click(headEvent); // not installed
  current=controller;
  click(headEvent); click(body1); click(body2);
  closed=true; click(body1); click(headEvent); click(body2); click({});
  assert.deepEqual(delivered, [[heading],[sense1],[sense2],[heading],[sense2]]);
  assert.equal(events.length, 7);
  assert.deepEqual(Object.keys(controller).sort(), ['activatingAnchor','dispose','status']);
  controller.dispose(); click(body2); controller.dispose();
  assert.equal(handle.frees, 1); assert.equal(host.click, undefined);
  assert.equal(delivered.length, 5);
});

test('direct: reentrant retirement during resolver discards the payload, frees after return', () => {
  const host=slot(); let current;
  const handle=new MountedDirectLexical(()=> {
    current.dispose(); assert.equal(handle.frees, 0);
    return {kind:'internal',target:'abuse',fragment:null};
  });
  current=mountDecodedDirect(moduleFor(()=>handle),host,entry,
    {hit,isCurrent:c=>c===current,onLink:()=>assert.fail('retired receiver dispatched')});
  host.click({});
  assert.equal(handle.frees,1); assert.equal(host.click,undefined);
});
