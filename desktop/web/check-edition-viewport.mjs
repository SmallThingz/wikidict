import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {inspectBatch} from './check-edition-batch.js';

export async function activateLink(page,link) {
    await link.focus();
    const href = await link.getAttribute('href');
    assert(await link.evaluate(el => el === document.activeElement));
    const state = () => ({actions:window.auditActions.slice(), hash:location.hash, focused:document.activeElement?.id || null});
    const before = await page.evaluate(state);
    await page.keyboard.press('Enter');
    const after = await page.evaluate(state);
    const actions = after.actions.slice(before.actions.length);
    const expectedParts = href.slice(1).split('#').map(decodeURIComponent);
    const [call] = actions;
    const exactDispatch = actions.length === 1 && Array.isArray(call) && (
      (call.length === expectedParts.length && call.every((v,i)=>v === expectedParts[i])) ||
      (expectedParts.length === 1 && call.length === 2 && call[0] === '' && call[1] === expectedParts[0])
    );
    const localTarget = expectedParts.length === 1 ? expectedParts[0] : expectedParts[0] === '' ? expectedParts[1] : null;
    const exactLocalFocus = actions.length === 0 && localTarget && before.focused !== after.focused && after.focused === localTarget &&
      await page.evaluate(id => document.getElementById(id) === document.activeElement, localTarget);
    const exactLocalHash = actions.length === 0 && localTarget && before.hash !== after.hash &&
      decodeURIComponent(after.hash.slice(1)) === localTarget && await page.evaluate(id=>!!document.getElementById(id),localTarget);

    return {href, before, after, expectedParts, confirmedBy: exactDispatch ? 'matching dispatch' : exactLocalFocus ? 'focus moved to target' : exactLocalHash ? 'hash moved to target' : null,
      unconfirmed: !(exactDispatch || exactLocalFocus || exactLocalHash)};
}

export async function parityObservation(page, edition, entry) {
  const [observed] = await page.evaluate(inspectBatch,{edition,entries:[entry],measureFigure:true});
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
  const link=page.locator('main a[href^="#"]').filter({hasText:/\S/}).first();
  const activation=await link.count()?await activateLink(page,link):null;
  assert(!activation?.unconfirmed,`Keyboard activation unconfirmed: ${edition}/${entry.title}: ${activation?.href}`);
  return {metrics,geometry,viewportPngSha256,activation};
}
