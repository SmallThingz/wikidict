import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {inspectBatch} from './check-edition-batch.js';

export async function activateLink(page,link) {
    const {href,fragment,actionsAtFocus,hashAtFocus}=await link.evaluate(el=>({
      href:el.getAttribute('href'),fragment:el.dataset.localFragment??null,
      actionsAtFocus:window.auditActions.length,hashAtFocus:location.hash
    }));
    await link.focus();
    assert(await link.evaluate(el => el === document.activeElement));
    const state = () => ({actions:window.auditActions.slice(), hash:location.hash, focused:document.activeElement?.id || null});
    const before = await page.evaluate(state);
    await page.keyboard.press('Enter');
    const after = await page.evaluate(state);
    const actions = after.actions.slice(before.actions.length);
    const expectedParts = href.slice(1).split('#').map(decodeURIComponent);
    const [call] = actions;
    // A word and a local section can serialize to exactly the same href. Only
    // a real local binding may be satisfied by local dispatch, focus or hash.
    const local = fragment!==null && (expectedParts.length===1 && expectedParts[0]===fragment ||
      expectedParts.length===2 && expectedParts[0]==='' && expectedParts[1]===fragment);
    const exactDispatch = actions.length===1 && Array.isArray(call) && (fragment===null ?
      call.length===expectedParts.length && call.every((v,i)=>v===expectedParts[i]) :
      local && (call.length===1 && call[0]==='#'+fragment || call.length===2 && call[0]==='' && call[1]===fragment));
    const exactLocalFocus = !actions.length && local && before.focused!==after.focused && after.focused===fragment &&
      await page.evaluate(id=>!!document.activeElement?.closest('main') && document.getElementById(id)===document.activeElement,fragment);
    const exactLocalHash = !actions.length && local && before.hash!==after.hash &&
      decodeURIComponent(after.hash.slice(1))===fragment && await page.evaluate(id=>!!document.getElementById(id)?.closest('main'),fragment);
    const focusWasPassive = before.actions.length===actionsAtFocus && before.hash===hashAtFocus;
    const confirmedBy = !focusWasPassive ? null : exactDispatch ? 'matching dispatch' :
      exactLocalFocus ? 'focus moved to target' : exactLocalHash ? 'hash moved to target' : null;
    return {href,before,after,expectedParts,...(fragment!==null&&{localFragment:fragment}),confirmedBy,unconfirmed:!confirmedBy};
}

const sha256=data=>createHash('sha256').update(data).digest('hex');
// An accessibility snapshot gives a phrase its name but does not expose
// its inherited HTML language. Record language boundaries in DOM text order
// without transferring a second article or storing a per-node inventory.
async function readingLanguages(page) {
  const {textUnits,boundaries}=await page.evaluate(()=>{
    const root=document.querySelector('main'),walker=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);
    const range=document.createRange(),boundaries=[];
    let textUnits=0,node;
    while ((node=walker.nextNode())) {
      const length=node.data.replace(/\s+/gu,'').length;
      if (!length) continue;
      const owner=node.parentElement;
      if (owner.closest('script,style,[hidden],[inert],[aria-hidden="true" i]') ||
          getComputedStyle(owner).visibility!=='visible') continue;
      range.selectNodeContents(node);
      if (![...range.getClientRects()].some(r=>r.width>0 && r.height>0)) continue;
      const language=owner.closest('[lang]')?.getAttribute('lang').toLowerCase() ?? '';
      if (boundaries.at(-1)?.[1]!==language) boundaries.push([textUnits,language]);
      textUnits+=length;
    }
    return {textUnits,boundaries};
  });
  return {textUnits,runs:boundaries.length,sha256:sha256(JSON.stringify(boundaries))};
}
export async function parityObservation(page, edition, entry, {reviewAllLinks=false}={}) {
  let opening,observed;
  const payload={edition,entries:[entry],measureFigure:true};
  if(reviewAllLinks){
    // The ordinary geometry pass opens disclosures. First capture the actual
    // default view, including nested controls initially behind a closed fold.
    // Reuse the transferred record, not a second serialized article.
    const model=await page.evaluateHandle(v=>v,payload);
    try{
      const state=await page.evaluate(async({entries,edition})=>{
        const main=document.querySelector('main');Product.mountAuditEntry(main,entries[0],edition);
        await document.fonts.ready;
        return {text:main.innerText,disclosures:[...main.querySelectorAll('details,button[aria-expanded]')].map(el=>[
          el.localName,el.id,el.getAttribute('aria-controls'),el.localName==='details'?el.open:el.getAttribute('aria-expanded'),
          (el.localName==='details'?el.querySelector(':scope > summary'):el)?.textContent,el.getClientRects().length>0])};
      },model);
      opening={readingLanguages:await readingLanguages(page),textSha256:sha256(state.text),disclosures:state.disclosures.length,
        disclosuresSha256:sha256(JSON.stringify(state.disclosures)),accessibilitySha256:sha256(await page.locator('main').ariaSnapshot()),
        viewportPngSha256:sha256(await page.screenshot({animations:'disabled',caret:'hide'}))};
      [observed]=await page.evaluate(inspectBatch,model);
    }finally{await model.dispose();}
  }else [observed]=await page.evaluate(inspectBatch,payload);
  assert(observed?.problems && !observed.error && !observed.problems.missingHeading && !observed.problems.emptyVisibleBody,
    `Viewport parity requires a rendered entry: ${edition}/${entry.title}: ${observed?.error || 'missing heading or expected article body'}`);
  const {batchExecutionMs,...metrics}=observed;
  const geometry=await page.evaluate(async function viewportGeometry() {
    await document.fonts.ready;
    const root=document.querySelector('main'); const box=root.getBoundingClientRect();
    return {width:innerWidth,font:document.fonts.check('16px Reader'),rect:[box.x,box.y,box.width,box.height],text:root.innerText};
  });
  // Compare the painted viewport before keyboard focus can scroll it. Keep
  // just the digest, not duplicate screenshots for the fresh and reused page.
  const viewportPngSha256=createHash('sha256').update(await page.screenshot({animations:'disabled',caret:'hide'})).digest('hex');
  if (reviewAllLinks) {
    const languages=await readingLanguages(page);
    const anchors=page.locator('main a');
    const links=await anchors.evaluateAll(all=>all.map(a=>[
      a.getAttribute('href'),a.dataset.localFragment??null,a.textContent,a.getAttribute('aria-label'),
      a.getAttribute('title'),a.getClientRects().length>0
    ]));
    const hash=createHash('sha256');let keyboardLinks=0;
    for(const [i,descriptor] of links.entries()){
      const [href,,,,,visible]=descriptor;
      let action=null;
      // Never activate external destinations. Hidden links still own their
      // ordered addresses, but aren't keyboard witnesses in this disclosure state.
      if(visible && href?.startsWith('#')){
        await page.evaluate(()=>{window.auditActions.length=0;});
        const result=await activateLink(page,anchors.nth(i));
        assert(!result.unconfirmed,`Keyboard activation unconfirmed: ${edition}/${entry.title} link ${i}: ${href}`);
        action=[result.confirmedBy,result.after.actions,result.after.focused,result.after.hash];
        ++keyboardLinks;
      }
      hash.update(JSON.stringify([descriptor,action])+'\n');
    }
    return {opening,readingLanguages:languages,viewportPngSha256,visibleTextSha256:sha256(geometry.text),
      geometry:{font:geometry.font,rect:geometry.rect,width:geometry.width},metrics,
      links:links.length,keyboardLinks,linksSha256:hash.digest('hex')};
  }
  const link=page.locator('main a[href^="#"]:visible').filter({hasText:/\S/}).first();
  const activation=await link.count()?await activateLink(page,link):null;
  assert(!activation?.unconfirmed,`Keyboard activation unconfirmed: ${edition}/${entry.title}: ${activation?.href}`);
  return {metrics,geometry,viewportPngSha256,activation};
}
