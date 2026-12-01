// Source-data replay only. Does not launch Zig, run tests, write files, or apply source changes.
const {createHash}=require('node:crypto'),{brotliDecompressSync}=require('node:zlib'),fs=require('node:fs'),assert=require('node:assert/strict');
const pin=x=>({bytes:x.length,sha256:createHash('sha256').update(x).digest('hex')});
function checked(v,p){const x=typeof v==='string'?Buffer.from(v):v;assert.deepEqual(pin(x),{bytes:p.bytes,sha256:p.sha256});}
function decode(encoded,compressedPin,rawPin,characters,lf=true){const c=Buffer.from(encoded,'base64');checked(c,compressedPin);const b=brotliDecompressSync(c,{maxOutputLength:rawPin.bytes});checked(b,rawPin);const raw=b.toString('utf8'),p=JSON.parse(raw);assert(JSON.stringify(p)+(lf?'\n':'')===raw,'exact JSON framing');if(characters!==undefined)assert.equal(raw.length,characters);return p;}
function stableRead(path,p){const fd=fs.openSync(path,fs.constants.O_RDONLY|fs.constants.O_NOFOLLOW);try{const a=fs.fstatSync(fd,{bigint:true});assert(a.isFile()&&a.size<=8388608n);const b=fs.readFileSync(fd),z=fs.fstatSync(fd,{bigint:true}),n=fs.lstatSync(path,{bigint:true});for(const k of ['dev','ino','mode','size','mtimeNs','ctimeNs','nlink'])assert(a[k]===z[k]&&a[k]===n[k],path+':'+k);checked(b,p);return b.toString('utf8');}finally{fs.closeSync(fd);}}
function sp(text,list){for(const s of list){assert.equal(text.split(s.old).length-1,s.count??1,'unique splice '+s.old.slice(0,90));text=text.split(s.old).join(s.new);}return text;}
const inv=list=>list.slice().reverse().map(s=>({old:s.new,new:s.old,...(s.count===undefined?{}:{count:s.count})}));
const nodePath=require('node:path');
const transport=JSON.parse(stableRead(nodePath.join(__dirname,'transport.json'),{"bytes":77308,"sha256":"56d845d69b48a3bc0a3699819dedfb140f23bd6f91f7d751ae9b630163bec02b"}));
process.chdir(nodePath.resolve(__dirname,'../..'));
const packet=decode(transport.seven.base64,{bytes:33651,sha256:"fe5a7246083c573504b3cfdcc4f637e2690203121a078dda76c76c98d898984d"},{bytes:231093,sha256:"051158806ca2eead7b95d35e11125908b55af354d561500fbd8b1fc5b97b4b6a"},228554);
const {jeden,correction}=decode(transport.jeden_and_controls02.base64,{"bytes":10316,"sha256":"4548045f7ee11b1cac3d5bc62893f2eafd6366541653c0dba61e9c453fa2ddf0"},{"bytes":74992,"sha256":"9cd04351eaaa761d9206d5354e7761fa308475aeef92da3274850b4bce5d207e"});
const bold=decode(transport.bold.base64,{"bytes":13054,"sha256":"b772a7d97c9d9ce375d2b6e3bb9a6adecff565c7ef6dbce33d75e1ef95842e4d"},{"bytes":76202,"sha256":"a937f8419f1112c09ca87e9427ec1b1f2f6da55ac92c7ba229ca3197e8a2dde2"},75344,false);
for(const a of packet.controls.appends)checked(a.source,a.pin);for(const a of Object.values(jeden.controls))checked(a.source,a);

const builderPath='compiler/src/encoder/blob_builder.zig', toolsPath='compiler/tools/blob_build.zig';
const base=new Map(),products=new Map(),tests=new Map(),out=[];
for(const f of packet.product.files)base.set(f.path,stableRead(f.path,f.pre));
const ap=bold.checkpoint.directory;
const patch=stableRead(ap+'candidate.patch',bold.checkpoint.product_patch);
const reverse=stableRead(ap+'candidate.inverse.patch',bold.checkpoint.product_inverse);
stableRead(ap+'source-bindings.json',bold.checkpoint.source_bindings);
function parseUnified(text){
 const chunks=[];let old=null,now=null;
 for(const line of text.match(/[^\n]*\n/g)||[]){
  if(line.startsWith('--- ')||line.startsWith('+++ '))continue;
  if(line.startsWith('@@ ')){if(old!==null)chunks.push({old,new:now,count:1});old='';now='';continue;}
  assert(old!==null,'unexpected patch preamble');
  if(line[0]===' '){old+=line.slice(1);now+=line.slice(1);}
  else if(line[0]==='-')old+=line.slice(1);
  else if(line[0]==='+')now+=line.slice(1); else throw Error('unexpected patch line');
 }
 if(old!==null)chunks.push({old,new:now,count:1});assert.equal(chunks.length,2);return chunks;
}
const reserved=parseUnified(patch),reservedInverse=parseUnified(reverse);
const reservedStandalone=sp(base.get(builderPath),reserved);
checked(reservedStandalone,bold.checkpoint.reserved_standalone_product);
assert.equal(sp(reservedStandalone,reservedInverse),base.get(builderPath));
const boldStandalone=sp(reservedStandalone,bold.product.forward_splices);
checked(boldStandalone,bold.product.standalone_post);
assert.equal(sp(boldStandalone,bold.product.inverse_splices),reservedStandalone);
function matcher(source){
 const start=source.indexOf('const TigrinyaSingleTranslationField = struct {');
 assert(start>=0);const end=source.indexOf('\nfn unsectionedTigrinyaSingleTranslationLanguage(',start);
 assert(end>start);const result=source.slice(start,end+1);return result;
}
const oldMatcher=matcher(reservedStandalone),newMatcher=matcher(boldStandalone);
assert.equal(oldMatcher,newMatcher);
const expectedMatcher=bold.product.preserved_matcher.pin;
let matcherBytes=oldMatcher;

checked(matcherBytes,expectedMatcher);
const modified=new Map();
for(const c of bold.controls.old_append_successors){
 const old=stableRead(c.path,c.pre),now=sp(old,c.forward_splices);checked(now,c.post);
 assert.equal(sp(now,c.inverse_splices),old);
 const target=c.path.includes('blob_builder.')?builderPath:toolsPath;modified.set(target,now);
}
for(const a of bold.controls.appends)checked(a.source,a.pin);
checked(jeden.controls[correction.changed_file].source,correction.base_control_pin);
checked(correction.replacement_control.source,correction.replacement_control);
assert.equal(sp(jeden.controls[correction.changed_file].source,correction.forward_splices.splices),correction.replacement_control.source);
assert.equal(sp(correction.replacement_control.source,correction.inverse_splices.splices),jeden.controls[correction.changed_file].source);
for(const f of packet.product.files){
 const pre=base.get(f.path),jf=jeden.files.find(x=>x.path===f.path),binding=packet.product.bindings.find(x=>x.path===f.path);
 const seven=sp(pre,f.splices);checked(seven,binding.post);
 let product=jf?sp(seven,jf.product_splices):seven;
 if(jf){checked(sp(pre,jf.product_splices),jf.post);assert.equal(product,sp(sp(pre,jf.product_splices),f.splices));}
 if(f.path===builderPath){
  product=sp(sp(product,reserved),bold.product.forward_splices);
  const opposite=sp(sp(boldStandalone,f.splices),jf.product_splices);assert.equal(product,opposite);
  assert.equal(matcher(product),newMatcher);
 }
 products.set(f.path,product);
 let restored=product;
 if(f.path===builderPath){restored=sp(restored,bold.product.inverse_splices);restored=sp(restored,reservedInverse);}
 if(jf)restored=sp(restored,jf.inverse_product_splices||inv(jf.product_splices));
 restored=sp(restored,inv(f.splices));assert.equal(restored,pre);
 let test=product;const ph=packet.controls.test_only_hook;
 if(ph.path===f.path)test=sp(test,[ph]);
 if(f.path===builderPath)test=sp(test,bold.controls.replacement_hooks);
 const suffixes=packet.controls.appends.filter(a=>a.path===f.path).map(a=>a.source);
 if(jeden.controls[f.path])suffixes.push(f.path===correction.changed_file?correction.replacement_control.source:jeden.controls[f.path].source);
 if(modified.has(f.path))suffixes.push(modified.get(f.path));
 for(const a of bold.controls.appends.filter(a=>a.path===f.path))suffixes.push(a.source);
 for(const a of suffixes)test+=a;
 let undone=test;
 for(const a of suffixes.slice().reverse()){assert(undone.endsWith(a));undone=undone.slice(0,-a.length);}
 if(f.path===builderPath)undone=sp(undone,bold.controls.replacement_hook_inverse);
 if(ph.path===f.path)undone=sp(undone,[packet.controls.test_only_hook_inverse]);
 assert.equal(undone,product);
 tests.set(f.path,test);
 out.push({path:f.path,pre:f.pre,product_post:pin(Buffer.from(product)),test_post:pin(Buffer.from(test)),product_inverse_exact:true,control_suffix_hook_inverse_exact:true});
}
const soloBuilder=sp(boldStandalone,bold.controls.replacement_hooks)+modified.get(builderPath)+bold.controls.appends.find(x=>x.path===builderPath).source;
const soloTools=base.get(toolsPath)+modified.get(toolsPath)+bold.controls.appends.find(x=>x.path===toolsPath).source;
checked(soloBuilder,bold.controls.standalone_test_post.builder);checked(soloTools,bold.controls.standalone_test_post.tools);
const names=[...packet.controls.selectors.map(x=>x.name),...Object.values(jeden.controls).flatMap(x=>x.selectors),...bold.controls.selectors];
assert.equal(new Set(names).size,names.length);assert(names.every(x=>x.startsWith('source ')));
checked(bold.controls.selectors.join('\n')+'\n',bold.controls.selector_ledger);
const census=names.map(name=>{let total=0,path=null;for(const [p,t]of tests){const n=t.split('test "'+name+'"').length-1;if(n){total+=n;path=p;}}assert.equal(total,1,name);return {path,name};});
for(const [p,t]of products){assert(!t.includes('tigrinyaInlineLabelledHeadword'));assert(!t.includes('TiInlineQualification'));}
for(const f of packet.product.files)assert.equal(stableRead(f.path,f.pre),base.get(f.path));
const joinReceipt = {
 schema:'wikidict.ti-seven-jeden-bold-reconciled-source-join.v1',status:'EXACT_SOURCE_JOIN_UNRUN',
 seven_packet:pin(Buffer.from(JSON.stringify(packet)+'\n')),jeden_packet:pin(Buffer.from(JSON.stringify(jeden)+'\n')),
 jeden_controls02:pin(Buffer.from(correction.replacement_control.source)),bold_packet:pin(Buffer.from(JSON.stringify(bold))),bold_packet_framing:'JSON.stringify(packet), no terminal LF',bold_selector_ledger_framing:'names joined with LF plus final LF',
 all7:out,standalone_bold_product:pin(Buffer.from(boldStandalone)),standalone_bold_test:{builder:pin(Buffer.from(soloBuilder)),tools:pin(Buffer.from(soloTools))},
 preserved_matcher:pin(Buffer.from(matcherBytes)),all_product_orders_equal:true,all_inverses_exact:true,
 selectors:census,selector_ledger:pin(Buffer.from(JSON.stringify(names)+'\n')),
 controls_append_order:['seven packet retained order','jeden controls02','modified reserved bold controls','supplemental bold controls'],
 hook_order:['retained peer hook','replacement bold hooks only'],
 scope:'Stable full source reads, bounded decompression, exact string joins and hashes only. No inline03 product. No AST, discovery, tests, Worker, native, admission, filesystem writes or publication credit.'
};


const controlDelta=[{"old":"            5 => registry.source_snapshot_sha256 = [_]u8{0} ** 32,\n","new":"            5 => registry.source_snapshot_sha256 = @as([32]u8, @splat(0)),\n","count":1}],controlInverse=[{"old":"            5 => registry.source_snapshot_sha256 = @as([32]u8, @splat(0)),\n","new":"            5 => registry.source_snapshot_sha256 = [_]u8{0} ** 32,\n","count":1}];
const oldControl=correction.replacement_control.source,newControl=sp(oldControl,controlDelta);checked(newControl,{"bytes":19693,"sha256":"2326d56b8e2b6e4946f1ad2ee11483c5a215a05d1a4e8dc0f05488cc5be274b7"});assert.equal(sp(newControl,controlInverse),oldControl);
const oldTest=tests.get(toolsPath),newTest=sp(oldTest,controlDelta);assert.equal(sp(newTest,controlInverse),oldTest);
assert.equal(oldTest.split(oldControl).length-1,1);assert.equal(newTest,oldTest.replace(oldControl,newControl));tests.set(toolsPath,newTest);
for(const name of names){let total=0;for(const t of tests.values())total+=t.split('test "'+name+'"').length-1;assert.equal(total,1);}
const successorJoin={...joinReceipt,schema:'wikidict.ti-seven-jeden-controls03-bold-source-join.v1',jeden_controls03:pin(Buffer.from(newControl)),jeden_controls03_forward:controlDelta,jeden_controls03_inverse:controlInverse,all7:joinReceipt.all7.map(x=>x.path===toolsPath?{...x,test_post:pin(Buffer.from(newTest))}:x),controls_append_order:['seven packet retained order','jeden controls03','modified reserved bold controls','supplemental bold controls'],predecessor_data_join:'b40ca4',first_ast_failure:'f6bbd5',control_correction_inverse_exact:true};

const captureDelta={"old":"            defer if (table_authority) |*authority| authority.deinit();\n","new":"            defer if (table_authority) |*table_proof| table_proof.deinit();\n","count":1};
const peerAppend=packet.controls.appends.find(x=>x.candidate==='peer03'&&x.path===toolsPath),boldRetained=modified.get(toolsPath);
assert(peerAppend);const peerFixed=sp(peerAppend.source,[captureDelta]),boldFixed=sp(boldRetained,[captureDelta]);
assert.equal(sp(peerFixed,inv([captureDelta])),peerAppend.source);assert.equal(sp(boldFixed,inv([captureDelta])),boldRetained);
const beforeCapture=tests.get(toolsPath),afterCapture=sp(beforeCapture,[{...captureDelta,count:2}]);
assert.equal(sp(afterCapture,inv([{...captureDelta,count:2}])),beforeCapture);
assert.equal(beforeCapture.split(peerAppend.source).length-1,1);assert.equal(beforeCapture.split(boldRetained).length-1,1);
assert.equal(afterCapture,beforeCapture.replace(peerAppend.source,peerFixed).replace(boldRetained,boldFixed));
tests.set(toolsPath,afterCapture);
successorJoin.schema='wikidict.ti-seven-jeden-bold-syntax-corrected-source-join.v1';
successorJoin.control_capture_corrections=[
 {candidate:'peer03',pre:peerAppend.pin,post:pin(Buffer.from(peerFixed)),forward:[captureDelta],inverse:inv([captureDelta])},
 {candidate:'bold-retained-successor',pre:pin(Buffer.from(boldRetained)),post:pin(Buffer.from(boldFixed)),forward:[captureDelta],inverse:inv([captureDelta])}
];
successorJoin.all7=successorJoin.all7.map(x=>x.path===toolsPath?{...x,test_post:pin(Buffer.from(afterCapture))}:x);
successorJoin.control_correction_inverse_exact=true;
for(const name of names){let total=0;for(const t of tests.values())total+=t.split('test "'+name+'"').length-1;assert.equal(total,1);}

process.stdout.write(JSON.stringify(successorJoin)+'\n');
