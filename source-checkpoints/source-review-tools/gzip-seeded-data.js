
function gzipSeededData(input,dictionary,chainLimit=1024) {
 const seed=Uint8Array.from(dictionary).slice(-32768);
 const bytes=new Uint8Array(seed.length+input.length);bytes.set(seed);bytes.set(input,seed.length);
 if (!(bytes instanceof Uint8Array) || bytes.length>1048576) throw Error('gzip input bound');
 const lb=[3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
 const le=[0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
 const db=[1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
 const de=[0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
 const head=new Int32Array(65536).fill(-1),prev=new Int32Array(bytes.length).fill(-1);
 const hash=i=>((bytes[i]*251+bytes[i+1])*251+bytes[i+2])&65535;
 function insert(i){if(i+2<bytes.length){const h=hash(i);prev[i]=head[h];head[h]=i;}}
 function match(i) {
  if(i+2>=bytes.length)return [0,0];
  let at=head[hash(i)],length=2,distance=0,steps=0;
  const max=Math.min(258,bytes.length-i);
  while(at>=0 && i-at<=32768 && steps++<chainLimit) {
   if(bytes[at]===bytes[i] && bytes[at+length]===bytes[i+length]) {
    let n=0;while(n<max && bytes[at+n]===bytes[i+n])n++;
    if(n>length){length=n;distance=i-at;if(n===max)break;}
   }
   at=prev[at];
  }
  return distance?[length,distance]:[0,0];
 }
 const tokens=[],lf=new Array(286).fill(0),df=new Array(30).fill(0);lf[256]=1;
 for(let i=0;i<seed.length;i++)insert(i);
 let pos=seed.length;
 while(pos<bytes.length) {
  const [len,dist]=match(pos);insert(pos);
  const next=len>=3&&len<258?match(pos+1)[0]:0;
  if(len<3 || next>len+1){tokens.push(bytes[pos]);lf[bytes[pos++]]++;continue;}
  let li=lb.length-1;while(lb[li]>len)li--;
  let di=db.length-1;while(db[di]>dist)di--;
  tokens.push([li,di,len-lb[li],dist-db[di]]);lf[257+li]++;df[di]++;
  for(let k=1;k<len;k++)insert(pos+k);
  pos+=len;
 }
 function lengths(freq,max) {
  const nodes=[];for(let i=0;i<freq.length;i++)if(freq[i])nodes.push({weight:freq[i],symbol:i});
  if(!nodes.length)nodes.push({weight:1,symbol:0});
  if(nodes.length===1){const a=new Array(freq.length).fill(0);a[nodes[0].symbol]=1;return a;}
  while(nodes.length>1){nodes.sort((a,b)=>a.weight-b.weight);const a=nodes.shift(),b=nodes.shift();nodes.push({weight:a.weight+b.weight,a,b});}
  const result=new Array(freq.length).fill(0);
  function visit(n,d){if(n.symbol!==undefined)result[n.symbol]=d;else{visit(n.a,d+1);visit(n.b,d+1);}}
  visit(nodes[0],0);if(Math.max(...result)>max)return null;return result;
 }
 function codes(length) {
  const counts=new Array(16).fill(0),next=new Array(16).fill(0);for(const n of length)if(n)counts[n]++;
  let code=0;for(let n=1;n<=15;n++){code=(code+counts[n-1])<<1;next[n]=code;}
  return length.map(n=>{if(!n)return 0;let v=next[n]++,r=0;for(let k=0;k<n;k++){r=(r<<1)|(v&1);v>>>=1;}return r;});
 }
 const out=[31,139,8,0,0,0,0,0,0,255];let accumulator=0,bits=0;
 function put(value,count){accumulator|=value<<bits;bits+=count;while(bits>=8){out.push(accumulator&255);accumulator>>>=8;bits-=8;}}
 function symbol(value,ls,cs){if(!ls[value])throw Error('missing Huffman symbol');put(cs[value],ls[value]);}
 let ll=lengths(lf,15),dl=lengths(df,15);
 const dynamic=ll!==null&&dl!==null;
 if(dynamic) {
  let nl=286,nd=30;while(nl>257&&!ll[nl-1])nl--;while(nd>1&&!dl[nd-1])nd--;
  const seq=[...ll.slice(0,nl),...dl.slice(0,nd)],runs=[],cf=new Array(19).fill(0);
  const add=(s,v=0,n=0)=>{runs.push([s,v,n]);cf[s]++;};
  for(let i=0;i<seq.length;){
   const value=seq[i];let count=1;while(i+count<seq.length&&seq[i+count]===value)count++;
   i+=count;
   if(value===0){while(count>=11){const n=Math.min(138,count);add(18,n-11,7);count-=n;}if(count>=3){add(17,count-3,3);count=0;}while(count-->0)add(0);}
   else{add(value);count--;while(count>=3){const n=Math.min(6,count);add(16,n-3,2);count-=n;}while(count-->0)add(value);}
  }
  let cl=lengths(cf,7);
  if(cl===null)cl=Array.from({length:19},(_,i)=>i<13?4:5);
  const order=[16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];let nc=19;while(nc>4&&!cl[order[nc-1]])nc--;
  put(1,1);put(2,2);put(nl-257,5);put(nd-1,5);put(nc-4,4);
  for(let i=0;i<nc;i++)put(cl[order[i]],3);
  const cc=codes(cl);for(const[s,v,n]of runs){symbol(s,cl,cc);put(v,n);}
 } else {
  ll=Array.from({length:288},(_,i)=>i<144?8:i<256?9:i<280?7:8);dl=new Array(32).fill(5);
  put(1,1);put(1,2);
 }
 const lc=codes(ll),dc=codes(dl);
 for(const t of tokens){if(typeof t==='number')symbol(t,ll,lc);else{const[li,di,lv,dv]=t;symbol(257+li,ll,lc);put(lv,le[li]);symbol(di,dl,dc);put(dv,de[di]);}}
 symbol(256,ll,lc);if(bits)out.push(accumulator&255);
 let crc=0xffffffff;for(const b of input){crc^=b;for(let k=0;k<8;k++)crc=(crc>>>1)^((crc&1)?0xedb88320:0);}
 crc=(crc^0xffffffff)>>>0;for(const n of [crc,input.length])for(let k=0;k<4;k++)out.push((n>>>(8*k))&255);
 return Uint8Array.from(out);
}
function utf8Bytes(text) {
 const out=[];
 for(const char of text){const n=char.codePointAt(0);if(n<=127)out.push(n);else if(n<=2047)out.push(192|(n>>6),128|(n&63));else if(n<=65535)out.push(224|(n>>12),128|((n>>6)&63),128|(n&63));else out.push(240|(n>>18),128|((n>>12)&63),128|((n>>6)&63),128|(n&63));}
 return Uint8Array.from(out);
}
