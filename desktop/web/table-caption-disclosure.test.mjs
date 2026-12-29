// Synthetic boundary controls; genuine native payload and browser evidence are separate.
import test from 'node:test';
import assert from 'node:assert/strict';
import {decode} from './blob.js';
import {validateTableCaptionDisclosure,validateTableDisclosure} from './validate.js';

function table() {
  return {caption:[{kind:'text',text:'caption'}],
    rows:[{cells:[{header:true,spans:[{kind:'text',text:'cell'}]}]}],
    caption_disclosure:{initially_collapsed:true,expand_label:'Tèmprakin',collapse_label:'Gulung'}};
}
test('caption disclosure owns all rows independently of historical row disclosure',()=>{
  const original=table(); validateTableCaptionDisclosure(original);
  assert.throws(()=>validateTableDisclosure(original));
  for(const key of ['disclosure','caption_viewport','rows_hidden_max_width_px','principal_viewport','block_viewport','float_viewport']){
    const changed=table(); changed[key]={}; assert.throws(()=>validateTableCaptionDisclosure(changed),key);
  }
  const rich=table();rich.caption=[];rich.caption_blocks=[{kind:'paragraph',spans:[{kind:'text',text:'caption'}]}];
  validateTableCaptionDisclosure(rich);
  const duplicate=table();duplicate.caption_blocks=rich.caption_blocks;
  assert.throws(()=>validateTableCaptionDisclosure(duplicate));
  const empty=table();empty.rows=[];assert.throws(()=>validateTableCaptionDisclosure(empty));
});
test('caption disclosure labels and boolean are strict without rewriting authored text',()=>{
  for(const label of ['', '\n', '\x7f', '\ud800']){
    for(const key of ['expand_label','collapse_label']){
      const changed=table();changed.caption_disclosure[key]=label;
      assert.throws(()=>validateTableCaptionDisclosure(changed));
    }
  }
  for(const value of [0,1,null,'true']){
    const changed=table();changed.caption_disclosure.initially_collapsed=value;
    assert.throws(()=>validateTableCaptionDisclosure(changed));
  }
  const extra=table();extra.caption_disclosure.row_modes=['always'];
  assert.throws(()=>validateTableCaptionDisclosure(extra));
  const text=table();text.caption_disclosure.expand_label='Tèmprakin\u00a0';
  validateTableCaptionDisclosure(text);assert.equal(text.caption_disclosure.expand_label,'Tèmprakin\u00a0');
});
test('caption disclosure bit31 never enters the authored DPRc inherited mask',()=>{
  for(const census of [1,2,3,4,5,6,7]){
    const bytes=Buffer.alloc(9);bytes.write('DPRc');
    bytes.writeUInt32LE((0x80000000|(census&4?0x2004:0))>>>0,4);bytes[8]=census;
    assert.throws(()=>decode(bytes,{}),/unsupported authored table inherited features/i);
  }
});
