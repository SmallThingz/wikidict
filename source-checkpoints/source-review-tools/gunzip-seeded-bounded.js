function gunzipSeededBounded(input,expectedSize,dictionary,maxSize=1048576){
 const b=Uint8Array.from(input);
 if(b.length<18||b[0]!==31||b[1]!==139||b[2]!==8||b[3]!==0)throw Error("unsupported gzip header");
 const u32=i=>(b[i]|b[i+1]<<8|b[i+2]<<16|b[i+3]<<24)>>>0;
 const end=b.length-8,sz=u32(end+4);
 if(sz!==expectedSize||sz>maxSize)throw Error("gzip output bound");
 const seed=Uint8Array.from(dictionary).slice(-32768),total=sz+seed.length;
 let bit=80,used=seed.length,final=false;const out=new Uint8Array(total);out.set(seed);
 function bits(n){if(bit+n>end*8)throw Error("short deflate");let v=0;for(let i=0;i<n;i++,bit++)v|=((b[bit>>>3]>>>(bit&7))&1)<<i;return v;}
 function huffman(lengths){
  const count=Array(16).fill(0),next=Array(16).fill(0),maps=Array.from({length:16},()=>new Map());
  for(const n of lengths){if(!Number.isInteger(n)||n<0||n>15)throw Error("code length");if(n)count[n]++;}
  let left=1,code=0,max=0;for(let n=1;n<=15;n++){left=left*2-count[n];if(left<0)throw Error("oversubscribed tree");code=(code+(count[n-1]||0))*2;next[n]=code;if(count[n])max=n;}
  lengths.forEach((n,s)=>{if(n){let x=next[n]++,r=0;for(let k=0;k<n;k++){r=(r<<1)|(x&1);x>>>=1;}maps[n].set(r,s);}});
  return {maps,max};
 }
 function symbol(tree){let c=0;for(let n=1;n<=tree.max;n++){c|=bits(1)<<(n-1);if(tree.maps[n].has(c))return tree.maps[n].get(c);}throw Error("invalid deflate symbol");}
 function emit(v){if(used>=total)throw Error("output overrun");out[used++]=v;}
 const lb=[3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
 const le=[0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
 const db=[1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
 const de=[0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
 while(!final){
  final=!!bits(1);const type=bits(2);
  if(type===0){bit=(bit+7)&~7;const n=bits(16),inverse=bits(16);if((n^65535)!==inverse)throw Error("stored block length");for(let i=0;i<n;i++)emit(bits(8));continue;}
  let lit,dist;
  if(type===1){lit=huffman(Array.from({length:288},(_,i)=>i<144?8:i<256?9:i<280?7:8));dist=huffman(Array(32).fill(5));}
  else if(type===2){
   const nl=bits(5)+257,nd=bits(5)+1,nc=bits(4)+4;
   const actualOrder=[16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
   const cl=Array(19).fill(0);for(let i=0;i<nc;i++)cl[actualOrder[i]]=bits(3);
   const tree=huffman(cl),lengths=[];
   while(lengths.length<nl+nd){const s=symbol(tree);if(s<16)lengths.push(s);else{let repeat,value=0;if(s===16){if(!lengths.length)throw Error("repeat without predecessor");repeat=bits(2)+3;value=lengths[lengths.length-1];}else if(s===17)repeat=bits(3)+3;else if(s===18)repeat=bits(7)+11;else throw Error("invalid repeat");if(lengths.length+repeat>nl+nd)throw Error("repeat overrun");for(let i=0;i<repeat;i++)lengths.push(value);}}
   if(!lengths[256])throw Error("missing end symbol");lit=huffman(lengths.slice(0,nl));dist=huffman(lengths.slice(nl));
  }else throw Error("reserved block");
  for(;;){const s=symbol(lit);if(s<256){emit(s);continue;}if(s===256)break;if(s<257||s>285)throw Error("reserved length");const l=lb[s-257]+bits(le[s-257]),d=symbol(dist);if(d>29)throw Error("reserved distance");const distance=db[d]+bits(de[d]);if(distance>used||used+l>total)throw Error("copy boundary");for(let i=0;i<l;i++)emit(out[used-distance]);}
 }
 if(used!==total||Math.ceil(bit/8)!==end)throw Error("gzip extent mismatch");
 let crc=0xffffffff;for(const x of out.subarray(seed.length)){crc^=x;for(let i=0;i<8;i++)crc=(crc>>>1)^((crc&1)?0xedb88320:0);}
 if(((crc^0xffffffff)>>>0)!==u32(end))throw Error("gzip CRC mismatch");
 return out.slice(seed.length);
}
