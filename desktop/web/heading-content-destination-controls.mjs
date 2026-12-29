import assert from 'node:assert/strict';
// Caller supplies an actual native-produced original entry and owns the browser.
// This helper never downloads, launches or changes records.
export async function verifyHeadingContentDestination(page,{generated,expectedAuthor='toc'}){
 const result=await page.evaluate(({generated,expectedAuthor})=>{
  const root=document.querySelector('.entry');
  if(!root||typeof window.revealFragment!=='function')throw Error('Bound actual renderer required');
  const before=[...root.querySelectorAll('[id]')].filter(n=>n.id===(expectedAuthor??'toc'));
  if(expectedAuthor===null)return {absent:before.length===0&&!window.revealFragment(root,'toc'),generated:window.revealFragment(root,generated)};
  const target=before[0];
  const owner=target?.closest('details');if(owner)owner.open=false;
  const author=window.revealFragment(root,expectedAuthor);
  const rect=target?.getBoundingClientRect();
  const focused=document.activeElement===target;
  const generatedResult=window.revealFragment(root,generated);
  return {author,focused,count:before.length,tag:target?.tagName,
   parent:target?.parentElement?.tagName,open:owner?.open,rect:rect&&{width:rect.width,height:rect.height},
   generated:generatedResult,generatedFocused:document.activeElement?.id===generated};
 },{generated,expectedAuthor});
 if(expectedAuthor===null){assert.equal(result.absent,true);assert.equal(result.generated,true);return result;}
 assert.equal(result.count,1);assert.equal(result.tag,'DIV');assert.match(result.parent,/^H[1-6]$/);
 assert.equal(result.author,true);assert.equal(result.focused,true);assert.equal(result.open,true);
 assert(result.rect.width>0&&result.rect.height>0);assert.equal(result.generated,true);assert.equal(result.generatedFocused,true);
 return result;
}
