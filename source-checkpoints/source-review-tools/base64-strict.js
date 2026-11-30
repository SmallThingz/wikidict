function decodeBase64Strict(s,limit=1048576){
 if(typeof s!=="string"||s.length%4||!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(s))throw Error("invalid base64");
 const alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
 const len=s.length/4*3-(s.endsWith("==")?2:s.endsWith("=")?1:0);if(len>limit)throw Error("base64 bound");
 const out=new Uint8Array(len);let at=0;
 for(let i=0;i<s.length;i+=4){const a=alphabet.indexOf(s[i]),b=alphabet.indexOf(s[i+1]),c=s[i+2]==="="?0:alphabet.indexOf(s[i+2]),d=s[i+3]==="="?0:alphabet.indexOf(s[i+3]);const n=(a<<18)|(b<<12)|(c<<6)|d;if(at<len)out[at++]=n>>>16;if(at<len)out[at++]=n>>>8;if(at<len)out[at++]=n;
 if(s[i+2]==="="&&(b&15))throw Error("noncanonical pad");if(s[i+3]==="="&&s[i+2]!=="="&&(c&3))throw Error("noncanonical pad");}
 return out;
}
