function parseAndApplyUnified(diff, bases, reverse=false) {
 const lines=diff.match(/[^\n]*\n|[^\n]+$/g)||[];let i=0;const result={},counts={};
 const split=s=>s.match(/[^\n]*\n|[^\n]+$/g)||[];
 while(i<lines.length){
  if(!lines[i].startsWith("--- a/"))throw Error("file header at "+i);
  const name=lines[i++].slice(6).trimEnd();
  if(lines[i++]!=="+++ b/"+name+"\n")throw Error("post header "+name);
  const old=split(bases[name]??"");let at=0,out=[],hc=0;
  while(i<lines.length&&!lines[i].startsWith("--- a/")){
   const m=/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(lines[i++]);
   if(!m)throw Error("hunk header "+name+" line "+i);
   let [a,ac,b,bc]=[+m[1],m[2]===undefined?1:+m[2],+m[3],m[4]===undefined?1:+m[4]];
   if(reverse)[a,ac,b,bc]=[b,bc,a,ac];
   const target=ac===0?a:a-1,newtarget=bc===0?b:b-1;
   if(target<at||target>old.length)throw Error("position "+name);
   out.push(...old.slice(at,target));at=target;
   if(out.length!==newtarget)throw Error("new position "+name);
   let consumed=0,produced=0;
   while(consumed<ac||produced<bc){
    const line=lines[i++];if(line===undefined)throw Error("short hunk");
    let op=line[0];const payload=line.slice(1);if(reverse)op=op==="+"?"-":op==="-"?"+":op;
    if(op===" "||op==="-"){if(old[at++]!==payload)throw Error("exact operand "+name+" line "+at);consumed++;}
    if(op===" "||op==="+"){out.push(payload);produced++;}
    if(![" ","+","-"].includes(op)||consumed>ac||produced>bc)throw Error("hunk count "+name);
   }hc++;
  }
  out.push(...old.slice(at));result[name]=out.join("");counts[name]=hc;
 }return {files:result,hunks:counts};
}
