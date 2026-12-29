import assert from 'node:assert/strict';
import test from 'node:test';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {RawSource, buildIndex, decode} from './blob.js';
import {collections, search, readEntry} from './library.js';
import {dictionaryBlob} from './alias-fixtures.mjs';

const sha=value=>createHash('sha256').update(value).digest('hex');
const original=await readFile(new URL('../../android/app/src/test/resources/zh-cheng-khi-minimum229.wikblb',import.meta.url));
assert.deepEqual([original.length,sha(original)],[880,'8ace2c6c99c42a29e1fd49e78616873a9f107c58bd3782a58c2adea42dcea8e6']);
const payload=original.subarray(41),metadata={kind:'language',language:'泉漳話',language_code:'nan-hbl',title:'chèng-khì'};
const encodedMinimum=Buffer.from([2,0,0,140,66]);
const at=payload.indexOf(encodedMinimum);assert.ok(at>0);assert.equal(payload.indexOf(encodedMinimum,at+1),-1);
const tableStyle=Buffer.concat([Buffer.from([1,10,64,1,0,0,0,128,63,7,0,0,0]),Buffer.from('#797979'),Buffer.from([0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,128,63]),encodedMinimum]);
const style=payload.indexOf(tableStyle);assert.ok(style>=0,'independent original border/margins/minimum wire');assert.equal(style+tableStyle.length-5,at);
const readOriginalBody=p=>decode(p,metadata);
const min=e=>e.sections[0].blocks[0].table.style.min_width;

test('table minimum: genuine Writer229 record retains its complete table',async()=>{
 const raw=new RawSource(new Blob([original])),index=await buildIndex(raw);
 assert.deepEqual([index.metadata.kind,index.metadata.language,index.metadata.language_code],['language','泉漳話','nan-hbl']);
 assert.deepEqual(index.rows.map(({title,offset,length})=>[title,offset,length]),[['chèng-khì',41,839]]);
 const owner={id:'test-local-original-zh-minimum',name:'zhwiktionary-20261001-'+sha('泉漳話')+'.wikblb',source:raw,...index};
 const hits=search(collections([owner]),'chèng-khì');assert.equal(hits.length,1);assert.equal(hits[0].context,owner.id);assert.equal(hits[0].raw_key,'chèng-khì');
 const loads=[];const entry=await readEntry([owner],hits[0],async(member,row)=>{assert.equal(member,owner);const b=await raw.read(row.offset,row.length);loads.push({offset:row.offset,length:row.length,sha256:sha(b)});return b;});
 assert.deepEqual([entry.title,entry.language,entry.language_code,entry.source_edition],['chèng-khì','泉漳話','nan-hbl','zhwiktionary']);
 assert.equal(entry.sections.length,1);assert.equal(entry.sections[0].blocks.length,1);const table=entry.sections[0].blocks[0].table;assert.equal(table.rows.length,1);assert.equal(table.rows[0].cells.length,1);
 assert.deepEqual(min(entry),{unit:'percent',value:70});assert.equal(Object.hasOwn(table.style,'width'),false);
 const cell=table.rows[0].cells[0];assert.deepEqual(cell.style.padding.left,{unit:'em',value:.5});assert.equal(cell.spans.length,11);
 assert.deepEqual(cell.spans.filter(span=>span.kind==='link').map(span=>span.target),['正氣#漢語','正氣#漢語','白話字']);
 assert.equal(cell.spans.map(span=>span.text+span.trail).join(''),'關於「chèng-khì」的發音和釋義，請見「正氣」。\n（此詞是「正氣」的白話字。）');
 assert.deepEqual(loads,[{offset:41,length:839,sha256:'51afcf8efa708281fb4fe388cd8385e980626c5e99b6b17fe3f04d0d66610fb1'}]);
});

test('table minimum: only finite nonnegative typed lengths are accepted',()=>{
 for(const [unit,name]of [[0,'px'],[1,'em'],[2,'percent']])for(const value of [0,-0,.5,70,101,3.4028234663852886e38]){
  const b=Buffer.from(payload);b[at]=unit;b.writeFloatLE(value,at+1);assert.deepEqual(min(readOriginalBody(b)),{unit:name,value});
 }
 for(const unit of [3,255]){const b=Buffer.from(payload);b[at]=unit;assert.throws(()=>readOriginalBody(b));}
 for(const value of [-1,-Infinity,Infinity,NaN]){const b=Buffer.from(payload);b.writeFloatLE(value,at+1);assert.throws(()=>readOriginalBody(b),/Invalid table minimum width/);}
 for(let count=0;count<5;count++)assert.throws(()=>readOriginalBody(payload.subarray(0,at+count)));
 assert.throws(()=>readOriginalBody(Buffer.concat([payload,Buffer.from([0])])));
 assert.equal(sha(original),'8ace2c6c99c42a29e1fd49e78616873a9f107c58bd3782a58c2adea42dcea8e6');
});

test('table minimum: an advertised feature requires an occurrence',()=>{
 const missing=Buffer.concat([payload.subarray(0,at),payload.subarray(at+5)]);missing[style+2]=0;
 assert.throws(()=>readOriginalBody(missing),/Invalid table minimum width feature census/);
 for(const bit of [8,16,32,128]){const b=Buffer.from(payload);b[style+2]|=bit;assert.throws(()=>readOriginalBody(b));}
 for(const flag of [0,4,0x400,0x8200]){const b=Buffer.from(payload);b.writeUInt16LE(flag,4);assert.throws(()=>readOriginalBody(b),/Unsupported extended audio features/);}
 const old=Buffer.from(payload);old[3]=89;assert.throws(()=>readOriginalBody(old),/Unsupported owner geometry features/);
});

// Hand-framed boundary data only, following the retained typed-content.test.mjs
// fixed-width framing. These bytes are not an edition or a producer golden.
const cat=(...parts)=>Buffer.concat(parts.map(part=>Array.isArray(part)?Buffer.from(part):part));
const u=n=>{const b=Buffer.alloc(4);b.writeUInt32LE(n);return b;},short=n=>Buffer.from([n&255,n>>8]);
const f=n=>{const b=Buffer.alloc(4);b.writeFloatLE(n);return b;};
const s=x=>cat(u(Buffer.byteLength(x)),Buffer.from(x)),list=values=>cat(u(values.length),...values),length=(unit,value)=>cat([unit],f(value));
const cell=(nested=null,style=[0])=>cat([0,1,0,1,0,0],u(0),nested??[0],[0],style);
const table=(style=[0],nested=null,cellStyle=[0])=>cat([1,0],u(0),list([list([cell(nested,cellStyle)])]),style,[0]);
const block=(value=null,policy=null)=>cat([value?12:0,0,0],u(0),[0],s(''),s(''),value??[0],s(''),s(''),[0,0,0,0],policy===null?[]:[policy]);
const wire=(flags,body)=>cat(Buffer.from('DPRZ'),short(flags),u(0),u(1),[2],s('S'),s('S'),s(''),list(body),u(0),u(0),u(0),u(0),u(0),[0]);
const minimum=(unit,value)=>cat([1,0,64],length(unit,value));
const read=bytes=>decode(bytes,{title:'Synthetic boundary',kind:'supplemental'});

test('table minimum: an admitted independent header cannot grant a table minimum',()=>{
 const baseline=wire(0x1000,[block(null,2),block(table(),0)]);
 const old=read(baseline);assert.equal(old.sections[0].blocks[0].column_break_inside,'avoid');assert.equal(old.sections[0].blocks[1].table.style,undefined);
 const both=wire(0x1200,[block(null,2),block(table(minimum(2,70)),0)]);
 assert.deepEqual(read(both).sections[0].blocks[1].table.style.min_width,{unit:'percent',value:70});
 const missing=Buffer.from(both);missing.writeUInt16LE(0x1000,4);
 assert.throws(()=>read(missing),error=>error.message==='Invalid compiled dictionary','must fail the table extension, not a final missing-feature census');
});

test('table minimum: ordinary width and cell minimum do not satisfy the table census',()=>{
 const width=cat([1,32,0],length(0,10)),cellMinimum=cat([1,64],length(1,1));
 const bytes=wire(0x1000,[block(null,2),block(table(width,null,cellMinimum),0)]),decoded=read(bytes).sections[0].blocks[1].table;
 assert.deepEqual(decoded.style.width,{unit:'px',value:10});assert.equal(decoded.style.min_width,undefined);assert.deepEqual(decoded.rows[0].cells[0].style.min_width,{unit:'em',value:1});
 const advertised=Buffer.from(bytes);advertised.writeUInt16LE(0x1200,4);assert.throws(()=>read(advertised),/Invalid table minimum width feature census/);
});

test('table minimum: nested and multiple table minima preserve their independent owners',()=>{
 const child=table(minimum(1,.5));
 const one=read(wire(0x200,[block(table([0],child))])).sections[0].blocks[0].table;
 assert.equal(one.style,undefined);assert.deepEqual(one.rows[0].cells[0].nested_table.style.min_width,{unit:'em',value:.5});
 const both=read(wire(0x200,[block(table(minimum(2,101),child))])).sections[0].blocks[0].table;
 assert.deepEqual(both.style.min_width,{unit:'percent',value:101});assert.deepEqual(both.rows[0].cells[0].nested_table.style.min_width,{unit:'em',value:.5});
});

test('table minimum: DPRb and DPRc retain their own inherited masks',async()=>{
 for(const [magic,flags,extra]of [['DPRb',0,[1]],['DPRc',0,[2]]]){
  const header=cat(Buffer.from(magic),u(flags),extra);
  const indexed=bytes=>buildIndex(new RawSource(new Blob([cat(Buffer.from('WIKBLB08'),[7],Buffer.from('Entry\0'),[bytes.length],bytes)])));
  assert.equal((await indexed(header)).rows.length,1,'header-only indexing baseline');
  const forbidden=Buffer.from(header);forbidden.writeUInt32LE(flags|0x200,4);await assert.rejects(()=>indexed(forbidden));
 }
});

test('DPRa table minimum: the responsive caption and ordinary sibling keep separate features',async()=>{
 const fixture=await readFile(new URL('./testdata/hu-caption/containing-ltr-grid-rtl.dpr',import.meta.url));
 assert.equal(sha(fixture),'3b8854a010b12e796e17861c9daec775ca35cc110485b3b38b9b1ad878c4d135');
 const captionBit=0x02000000, prefix=cat(Buffer.from('DPRa'),u(captionBit),u(0),u(1),[2],s('body'),s(''),s(''));
 assert.deepEqual(fixture.subarray(0,prefix.length+4),cat(prefix,u(1)));
 const baseline=read(fixture),expected=baseline.sections[0].blocks[0];
 assert.equal(expected.table.caption_viewport.grid_direction,'rtl');
 assert.equal(expected.table.style.min_width,undefined);

 // The original frame has one section and one block. Insert a synthetic
 // ordinary sibling; the responsive caption and its pending font byte stay intact.
 const pair=(flags,sibling)=>cat(prefix.subarray(0,4),u(flags),prefix.subarray(8),
   u(2),block(sibling),fixture.subarray(prefix.length+4));
 const both=captionBit|0x200;
 const mixed=pair(both,table(minimum(0,24)));
 const index=bytes=>buildIndex(new RawSource(new Blob([dictionaryBlob(7,[['Mixed',bytes]])])));
 const indexed=await index(mixed);assert.deepEqual(indexed.rows.map(r=>[r.title,r.length]),[['Mixed',mixed.length]]);
 const entry=read(mixed);
 assert.deepEqual(entry.sections[0].blocks.shift().table.style.min_width,{unit:'px',value:24});
 assert.deepEqual(entry,baseline);
 assert.throws(()=>read(pair(captionBit,table(minimum(0,24)))),/Invalid compiled dictionary/);
 assert.throws(()=>read(pair(both,table())),/Invalid table minimum width feature census/);
 // Neither a real minimum nor the header bit can stand in for a wide feature.
 const narrow=wire(0x200,[block(table(minimum(0,24)))]);
 const wide=flags=>cat(Buffer.from('DPRa'),u(flags),narrow.subarray(6));
 await assert.rejects(()=>index(wide(0x200)),/Unsupported responsive presentation features/);
 assert.throws(()=>read(wide(0x200)),/Unsupported responsive presentation features/);
 assert.throws(()=>read(wide(both)),/Invalid responsive caption table feature census/);
});
