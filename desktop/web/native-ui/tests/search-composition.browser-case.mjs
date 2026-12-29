// Chromium's IME path updates the retained searchbox while the real worker replies.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';

export async function searchComposition(page, cdp) {
  await page.getByRole('navigation', {name: 'Main navigation'}).getByRole('button', {name: 'Search', exact: true}).click();
  const field = page.getByRole('searchbox', {name: 'Find a word', exact: true});
  const status = page.locator('#status');
  const empty = 'Add a dictionary in Settings.';
  await page.waitForFunction(message => document.getElementById('status').textContent === message, empty);
  const editor = await field.elementHandle();
  const witness = await editor.evaluateHandle(input => {
    const status = document.getElementById('status');
    const events = [];
    const record = event => events.push([event.type, event.data]);
    for (const type of ['compositionstart', 'compositionend']) input.addEventListener(type, record);
    const updates = [];
    const observer = new MutationObserver(() => updates.push(status.textContent));
    observer.observe(status, {childList: true, subtree: true, characterData: true});
    return {events, updates, stop() {
      observer.disconnect();
      for (const type of ['compositionstart', 'compositionend']) input.removeEventListener(type, record);
    }};
  });
  async function checkReply(text, previous) {
    // A settled message can have the same text before and after an edit.
    // Require its new publication and the actual worker reply for this query.
    await page.waitForFunction(({text, previous, witness, empty}) => {
      const post = window.settingsPosts.find(item => item.type === 'search' && item.query === text);
      return post && window.settingsReplies.includes(post.id) && witness.updates.slice(previous).includes(empty);
    }, {text, previous, witness, empty});
    assert.deepEqual(await editor.evaluate(el => [
      el.isConnected && el === document.activeElement, el.value, el.selectionStart, el.selectionEnd,
    ]), [true, text, text.length, text.length]);
    assert.equal(await status.textContent(), empty);
  }
  try {
    await cdp.send('Input.imeSetComposition', {text: 'にほん', selectionStart: 3, selectionEnd: 3});
    await checkReply('にほん', 0);
    const beforeCommit = await witness.evaluate(w => w.updates.length);
    await cdp.send('Input.insertText', {text: '日本語'});
    await checkReply('日本語', beforeCommit);
    assert.deepEqual(await witness.evaluate(w => w.events), [
      ['compositionstart', ''], ['compositionend', '日本語'],
    ]);
    await page.mouse.move(0, 0);
    await page.evaluate(() => document.fonts.ready.then(() => undefined));
    const screenshot = await page.screenshot({animations: 'disabled', caret: 'hide'});
    return createHash('sha256').update(screenshot).digest('hex');
  } finally {
    await witness.evaluate(w => w.stop());
    await witness.dispose();
    await editor.dispose();
  }
}
