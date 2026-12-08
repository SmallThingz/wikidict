// Capture the actual packaged dock on the same browser, font stack and display.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';

export async function dockAppearance(page, cdp) {
  const dock = page.getByRole('navigation', {name: 'Main navigation', exact: true});
  const names = ['Saved', 'History', 'Search', 'Learn', 'Settings'];
  const button = name => dock.getByRole('button', {name, exact: true});
  const captures = {};
  const capture = async key => {
    await page.mouse.move(0, 0);
    const image = await dock.screenshot({animations: 'disabled'});
    captures[key] = createHash('sha256').update(image).digest('hex');
  };

  for (const [width, scheme] of [[320, 'dark'], [390, 'light'], [1030, 'dark']]) {
    await page.setViewportSize({width, height: 800});
    await button('Settings').click();
    const panel = page.locator('#panel');
    const choice = {name: scheme, exact: true};
    await panel.getByRole('button', choice).or(panel.getByRole('radio', choice)).click();
    await page.waitForFunction(theme => document.documentElement.dataset.theme === theme, scheme);
    const {root} = await cdp.send('DOM.getDocument');
    const {nodeId} = await cdp.send('DOM.querySelector', {nodeId: root.nodeId, selector: '#dock'});
    const {nodes} = await cdp.send('Accessibility.queryAXTree', {nodeId, role: 'button'});
    assert.deepEqual(nodes.filter(node => !node.ignored).map(node => node.name.value), names);

    for (const name of names) {
      const tab = button(name);
      await tab.click();
      await page.locator('#panel').getByRole('heading', {
        name: name === 'Search' ? 'Find a word' : name, level: 1, exact: true,
      }).waitFor();
      assert.equal(await tab.getAttribute('aria-current'), 'page');
      await capture(width + '/' + name);
    }

    await button('Saved').focus();
    await page.keyboard.press('Tab');
    assert.ok(await button('History').evaluate(el => el === document.activeElement && el.matches(':focus-visible')));
    await capture(width + '/keyboard-focus');
    await page.keyboard.press('Enter');
    await page.locator('#panel').getByRole('heading', {name: 'History', level: 1, exact: true}).waitFor();
    assert.equal(await button('History').getAttribute('aria-current'), 'page');
  }
  if (await dock.getAttribute('data-native-dock') === 'ready') {
    await page.setViewportSize({width: 320, height: 800});
    const gutter = 320 - await dock.evaluate(el => el.clientWidth);
    await page.setViewportSize({width: 240 + gutter, height: 800});
    // Let ResizeObserver publish the resized retained frame before hit-testing.
    await page.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))));
    assert.equal(await dock.evaluate(el => el.clientWidth), 240);
    const targets = await dock.evaluate(el => {
      const bounds = el.getBoundingClientRect();
      let previousRight = bounds.left;
      return Array.from(el.querySelectorAll('button'), button => {
        const rect = button.getBoundingClientRect();
        const center = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
        const fits = rect.left >= previousRight && rect.right <= bounds.right &&
          rect.width >= 48 && rect.height >= 48 && button.contains(center);
        previousRight = rect.right;
        return fits;
      });
    });
    assert.deepEqual(targets, names.map(() => true));

    await page.setViewportSize({width: 239 + gutter, height: 800});
    const warning = page.getByText('Navigation requires at least 240 CSS pixels of width.', {exact: true});
    await warning.waitFor({state: 'visible'});
    assert.ok(await page.locator('#dock').evaluate(el => el.inert));
    await page.setViewportSize({width: 320, height: 800});
    await warning.waitFor({state: 'hidden'});
    await button('Search').click();
    await page.locator('#panel').getByRole('heading', {name: 'Find a word', exact: true}).waitFor();
    assert.equal(await button('Search').getAttribute('aria-current'), 'page');
  }
  return captures;
}
