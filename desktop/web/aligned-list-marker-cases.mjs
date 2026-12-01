import assert from 'node:assert/strict';

// Reduced consumer fixtures preserve the relevant p885 table -> two-column
// container -> list_item shape. They exercise Product.renderEntry with the
// product stylesheet; they do not replace genuine Writer/publication evidence.
// The caller is the maintained table-float-fit browser test and owns Chromium.
export async function checkAlignedListMarkers(page) {
  const viewport = page.viewportSize();
  const priorDirection = await page.locator('#entry').getAttribute('dir');
  const results = {};
  try {
    await page.setViewportSize({width: 1180, height: 900});
    const fonts = await page.evaluate(async () => (await document.fonts.load('18px Reader')).length);
    assert.ok(fonts > 0, 'Production Reader font loaded before geometry capture');
    await page.evaluate(() => document.fonts.ready);
    for (const name of ['negative', 'current']) {
      await page.evaluate(negative => {
        document.querySelector('#marker-block-body-negative')?.remove();
        const host = document.querySelector('#entry');
        host.replaceChildren(); host.removeAttribute('dir');
        if (negative) {
          // Recreate the former aligned block/body behavior. Keep the real
          // renderer and all other CSS, including native list markers, intact.
          const style = document.createElement('style');
          style.id = 'marker-block-body-negative';
          style.textContent = '#entry .block.compiled-aligned-block{display:block}' +
            '#entry .block.compiled-aligned-block>.body{display:block;width:100%}';
          document.head.append(style);
        }
      }, name === 'negative');
      results[name] = await page.evaluate(() => {
        const host = document.querySelector('#entry');
        const text = value => ({kind: 'text', text: value, trail: ''});
        const edges = (value = 0) => Object.fromEntries(['top', 'right', 'bottom', 'left'].map(k => [k, {unit: 'px', value}]));
        const block = (kind, label, number = '', path = '*', align) => ({
          kind, depth: path.length, path, number, spans: [text(label)], ...(align ? {text_align: align} : {}),
        });
        const container = (style, blocks) => ({kind: 'container', depth: 0, level: 0, spans: [], container: {style, blocks}});
        const rect = r => ({x: r.x, y: r.y, width: r.width, height: r.height, right: r.right, bottom: r.bottom});
        const glyph = element => {
          const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
          let node;
          while (node = walker.nextNode()) {
            const offset = node.data.search(/\S/); if (offset < 0) continue;
            const range = document.createRange(); range.setStart(node, offset); range.setEnd(node, offset + 1);
            return rect(range.getBoundingClientRect());
          }
          throw Error('Missing marker-control text');
        };
        const relative = (value, owner) => ({x: value.x - owner.x, y: value.y - owner.y, width: value.width, height: value.height});
        const row = element => {
          const prefix = element.querySelector(':scope > .prefix'), body = element.querySelector(':scope > .body');
          const own = rect(element.getBoundingClientRect()), cs = getComputedStyle(element);
          const bodyRect = rect(body.getBoundingClientRect());
          return {
            classes: element.className, text: body.textContent, prefix: prefix?.textContent ?? null,
            prefixHidden: prefix?.getAttribute('aria-hidden') ?? null,
            parsedPrefixChildren: prefix?.childElementCount ?? 0,
            value: element.closest('li')?.getAttribute('value') ?? null,
            display: cs.display, bodyDisplay: getComputedStyle(body).display,
            textAlign: cs.textAlign, direction: cs.direction, fontSize: cs.fontSize,
            marker: prefix ? relative(glyph(prefix), own) : null,
            firstText: relative(glyph(body), own), bodyBox: relative(bodyRect, own),
            prefixBox: prefix ? relative(rect(prefix.getBoundingClientRect()), own) : null,
            prefixMarginEnd: prefix ? parseFloat(getComputedStyle(prefix).marginInlineEnd) : null,
            rowHeight: own.height,
          };
        };
        const render = (entry, direction, width = 700) => {
          const mount = document.createElement('section'); mount.dir = direction;
          mount.style.width = width + 'px'; mount.style.maxWidth = '100%';
          host.append(mount);
          const before = JSON.stringify(entry);
          mount.append(Product.renderEntry(entry, () => {}, {collapseOtherSections: false, collapseDetails: false}));
          if (JSON.stringify(entry) !== before) throw Error('Conservation fixture was mutated');
          return mount;
        };
        const output = {ordinary: [], native: [], floats: [], support: []};
        for (const direction of ['ltr', 'rtl']) {
          const labels = ['3', '8', '0', '3.1', 'AA', 'iii', '<i>'];
          const title = number => direction === 'rtl' ? 'מספר ' + number : 'Number ' + number;
          const ordered = labels.map(n => block('list_item', title(n), n, '#'));
          ordered.push(block('list_item', direction === 'rtl' ? 'תבליט' : 'Bullet', '', '*'));
          const mount = render({title: 'Aligned numbering control', sections: [{title: 'Rows', blocks: [
            {kind: 'table', table: {rows: [{cells: [{spans: [], blocks: ordered}]}]}},
          ]}]}, direction);
          const cell = mount.querySelector('td');
          output.ordinary.push({direction,
            lists: [...cell.querySelectorAll(':scope > .compiled-list')].map(list => ({tag: list.tagName, role: list.getAttribute('role'), marker: getComputedStyle(list).listStyleType})),
            rows: [...cell.querySelectorAll('.block.list_item')].map(row),
          });

          const orderedNative = container({layout: 'ordered_list', ordered_marker_weight: 'bold', margins: edges(), padding: {...edges(), left: {unit: 'px', value: 32}}}, [
            container({margins: edges(), padding: edges()}, [block('definition', 'Native definition', '1', '#', 'right')]),
            container({margins: edges(), padding: edges()}, [block('list_item', 'Native list item', '2', '#', 'right')]),
          ]);
          const native = render({title: 'Native numbering control', presentation_version: 'DPRa', sections: [{title: 'Rows', blocks: [orderedNative]}]}, direction);
          const ol = native.querySelector('ol.compiled-ordered-list');
          output.native.push({direction, tag: ol.tagName, role: ol.getAttribute('role'), start: ol.start,
            items: [...ol.children].map(li => ({value: li.getAttribute('value'), display: getComputedStyle(li).display,
              marker: getComputedStyle(li).listStyleType, markerWeight: getComputedStyle(li, '::marker').fontWeight,
              prefixes: li.querySelectorAll(':scope > .block > .prefix').length, head: row(li.querySelector(':scope > .block'))})),
          });

          // Aligned paragraphs and compound sense labels retain their existing
          // full-width/native-marker routes, including the deliberately retained
          // compound prefix. Rich inline-flow bodies use a DIV, not a text SPAN.
          const support = render({title: 'Unaffected support controls', sections: [{title: 'Rows', blocks: [
            {kind: 'table', table: {rows: [{cells: [{spans: [], blocks: [
              block('paragraph', 'Centered paragraph', '', '', 'center'),
              block('definition', 'Native sense', '3', '#'),
              block('definition', 'Compound sense', '3.1', '##'),
              {kind: 'list_item', path: '*', depth: 1, number: '', spans: [], flow: [{kind: 'inline', spans: [text('Rich flow text')]}]},
            ]}]}]}},
          ]}]}, direction);
          output.support.push({direction, rows: [...support.querySelectorAll('td .block')].map(row)});

          for (const width of [420, 700]) for (const side of ['left', 'right']) {
            const label = direction === 'rtl'
              ? 'טקסט מספור שומר על מרווח לצד הטבלה ונשבר בשורות לפי הרוחב הזמין.'
              : 'Numbered text keeps its spacing beside the table and wraps within the available width.';
            const margins = edges(); margins[side === 'left' ? 'right' : 'left'] = {unit: 'px', value: 20};
            const float = {kind: 'table', table: {geometry: {width: {unit: 'px', value: 130}}, style: {float_side: side, margins}, rows: [{cells: [{spans: [text('Float control')]}]}]}};
            const entry = {title: 'Float-flow marker control', sections: [{title: 'Rows', blocks: [float,
              block('list_item', label, '3', '#', direction === 'rtl' ? 'right' : 'left'),
              block('list_item', label, '3', '#'),
            ]}]};
            const mounted = render(entry, direction, width), table = mounted.querySelector('table');
            table.rows[0].cells[0].style.height = '360px'; // Synthetic live exclusion window.
            const floatBox = rect(table.parentElement.getBoundingClientRect());
            const items = [...mounted.querySelectorAll('.block.list_item')];
            if (items.length !== 2) throw Error('Expected aligned and ordinary float-flow rows');
            const ranges = element => {
              const range = document.createRange(); range.selectNodeContents(element.querySelector(':scope > .body'));
              return [...range.getClientRects()].filter(r => r.width > 0 && r.height > 0).map(rect);
            };
            output.floats.push({direction, width, side, floatBox,
              aligned: row(items[0]), reference: row(items[1]),
              alignedTextRects: ranges(items[0]), referenceTextRects: ranges(items[1]),
              hasFlowRoot: !!mounted.querySelector('.compiled-table-flow'),
            });
          }
        }
        return output;
      });
      results[name].columns = await captureColumnMarkers(page);
    }
    for (const view of results.negative.columns) {
      assert.ok(view.rows.some(row => !sameLine(row)),
        'Former block-body CSS must reproduce the marker/first-line failure');
    }
    for (const view of results.current.columns) {
      assert.equal(view.count, '2'); assert.equal(view.rows.length, 5);
      assert.equal(view.origins.length, 2, 'Items occupy both authored columns');
      assert.ok(Math.abs(view.columnWidth - view.cellWidth) < 1.5, 'Column owner retains 100% width');
      assert.ok(Math.abs(view.origins[1] - view.origins[0] - (view.columnWidth + view.gap) / 2) < 2);
      for (const row of view.rows) {
        assert.equal(row.prefix, '•'); assert.equal(row.hidden, 'true');
        assert.ok(sameLine(row), 'Marker and first text glyph share a line: ' + row.text);
        assert.ok(row.marker.x + row.marker.width <= row.firstText.x + .5, 'Marker precedes text');
      }
    }
    assert.ok(results.current.columns[0].columnWidth > results.current.columns[1].columnWidth + 100,
      'The same column owner reflows across viewport resize');
    assertMarkerConservation(results);
    return [{name: 'aligned-list-markers', ...results}];
  } finally {
    await page.evaluate(direction => {
      document.querySelector('#marker-block-body-negative')?.remove();
      const host = document.querySelector('#entry'); host.replaceChildren();
      if (direction === null) host.removeAttribute('dir'); else host.setAttribute('dir', direction);
    }, priorDirection);
    if (viewport) await page.setViewportSize(viewport);
  }
}

async function captureColumnMarkers(page) {
  await page.evaluate(() => {
    const host = document.querySelector('#entry'); host.replaceChildren(); host.removeAttribute('dir');
    const labels = ['αγγλικά : pea (en)', 'γαλλικά : pois (fr)',
      'γερμανικά : Erbse (de) θηλυκό', 'εβραϊκά : אפונה (he)', 'πολωνικά : groch (pl)'];
    const entry = {title: 'μπιζέλι', presentation_version: 'DPRa', sections: [{title: 'Μεταφράσεις', blocks: [
      {kind: 'table', spans: [], table: {style: {collapse: 'collapse', width: {unit: 'percent', value: 100}},
        rows: [{cells: [{spans: [], blocks: [{kind: 'container', spans: [], container: {
          style: {width: {length: {unit: 'percent', value: 100}}, owner_font_scale: .95,
            columns: {count: 2, gap: {unit: 'em', value: .95}}},
          blocks: labels.map(text => ({kind: 'list_item', depth: 1, path: '*', number: '',
            spans: [{kind: 'text', text, trail: ''}]})),
        }}]}]}]},
    }]}]};
    const original = JSON.stringify(entry);
    host.append(Product.renderEntry(entry, () => {}, {collapseOtherSections: false}));
    if (JSON.stringify(entry) !== original) throw Error('Column fixture was mutated');
  });
  const views = [];
  for (const width of [1180, 640]) {
    await page.setViewportSize({width, height: 900});
    views.push(await page.evaluate(width => {
      const column = document.querySelector('#entry td .compiled-container');
      const style = getComputedStyle(column), cell = column.closest('td'), cellStyle = getComputedStyle(cell);
      const rect = r => ({x: r.x, y: r.y, width: r.width, height: r.height});
      const glyph = element => {
        const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
        let node;
        while (node = walker.nextNode()) {
          const offset = node.data.search(/\S/); if (offset < 0) continue;
          const range = document.createRange(); range.setStart(node, offset); range.setEnd(node, offset + 1);
          return rect(range.getBoundingClientRect());
        }
        throw Error('Missing column marker/text glyph');
      };
      const rows = [...column.querySelectorAll(':scope > ul.compiled-list > li')].map(li => {
        const prefix = li.querySelector('.block > .prefix'), body = li.querySelector('.block > .body');
        return {text: body.textContent, prefix: prefix.textContent, hidden: prefix.getAttribute('aria-hidden'),
          marker: glyph(prefix), firstText: glyph(body), fragments: [...li.getClientRects()].map(rect)};
      });
      const origins = [];
      for (const row of rows) for (const r of row.fragments)
        if (!origins.some(x => Math.abs(x - r.x) < 2)) origins.push(r.x);
      origins.sort((a, b) => a - b);
      return {width, count: style.columnCount, columnWidth: column.getBoundingClientRect().width,
        cellWidth: cell.clientWidth - parseFloat(cellStyle.paddingLeft) - parseFloat(cellStyle.paddingRight),
        gap: parseFloat(style.columnGap), origins, rows};
    }, width));
  }
  await page.setViewportSize({width: 1180, height: 900});
  return views;
}

const sameLine = row => Math.max(row.marker.y, row.firstText.y) < Math.min(row.marker.y + row.marker.height, row.firstText.y + row.firstText.height);
const markerSpacing = row => row.direction === 'rtl'
  ? row.prefixBox.x - (row.firstText.x + row.firstText.width)
  : row.firstText.x - (row.prefixBox.x + row.prefixBox.width);
const near = (a, b, message) => assert.ok(Math.abs(a - b) < .75, message + ` (${a}, ${b})`);

function assertMarkerConservation(results) {
  const {negative, current} = results;
  assert.equal(current.ordinary.length, 2);
  for (let i = 0; i < current.ordinary.length; i++) {
    const before = negative.ordinary[i], after = current.ordinary[i];
    assert.deepEqual(after.lists, [{tag: 'OL', role: 'list', marker: 'none'}, {tag: 'UL', role: 'list', marker: 'none'}]);
    assert.deepEqual(after.rows.map(r => r.prefix), ['3.', '8.', '0.', '3.1.', 'AA.', 'iii.', '<i>.', '•']);
    assert.deepEqual(after.rows.map(r => r.value), ['3', '8', '0', null, null, null, null, null]);
    assert.deepEqual(after.rows.map(r => r.prefixHidden), [null, null, null, null, null, null, null, 'true']);
    for (let j = 0; j < after.rows.length; j++) {
      const prior = before.rows[j], row = after.rows[j];
      for (const key of ['classes', 'text', 'prefix', 'prefixHidden', 'parsedPrefixChildren', 'value', 'textAlign', 'direction', 'fontSize'])
        assert.deepEqual(row[key], prior[key], 'Aligned numbering retains ' + key);
      assert.equal(row.parsedPrefixChildren, 0, 'Authored label remains literal text');
      assert.equal(row.display, 'block', 'Preserve aligned block formatting');
      assert.equal(row.bodyDisplay, 'inline'); assert.ok(sameLine(row), 'Number or bullet shares the first text line');
      near(markerSpacing(row), 10, 'Single marker-end spacing');
    }
  }
  // These complete geometry/style snapshots must be unchanged; native ordered
  // owners have no custom prefix and must never acquire this product treatment.
  assert.deepEqual(current.native, negative.native, 'Native ordered markers and head geometry unchanged');
  for (const list of current.native) {
    assert.deepEqual([list.tag, list.role, list.start], ['OL', 'list', 1]);
    assert.equal(list.items.length, 2);
    for (const item of list.items) {
      assert.equal(item.value, null); assert.equal(item.display, 'list-item');
      assert.equal(item.marker, 'decimal'); assert.equal(item.markerWeight, '700');
      assert.equal(item.prefixes, 0); assert.equal(item.head.prefix, null);
      assert.equal(item.head.display, 'block'); assert.equal(item.head.bodyDisplay, 'block');
    }
  }
  assert.deepEqual(current.support, negative.support, 'Paragraphs, senses and rich-flow bodies unchanged');
  assert.equal(current.floats.length, 8);
  for (let i = 0; i < current.floats.length; i++) {
    const actual = current.floats[i], before = negative.floats[i];
    assert.ok(actual.hasFlowRoot);
    assert.equal(actual.aligned.display, 'block'); assert.equal(actual.aligned.bodyDisplay, 'inline');
    assert.ok(sameLine(actual.aligned)); assert.ok(sameLine(actual.reference));
    near(actual.aligned.prefixMarginEnd, 10, 'Retain float-flow prefix margin');
    near(markerSpacing(actual.aligned), markerSpacing(actual.reference), 'Aligned and ordinary float-flow spacing agrees');
    near(markerSpacing(actual.aligned), 10, 'No flex-gap plus margin accumulation');
    for (const key of ['text', 'prefix', 'prefixHidden', 'value', 'direction', 'fontSize'])
      assert.deepEqual(actual.aligned[key], before.aligned[key], 'Float-flow row content is unchanged');
    assert.deepEqual(actual.reference, before.reference, 'Ordinary float-flow row remains unchanged');
    let beside = 0;
    for (const text of actual.alignedTextRects) if (text.y < actual.floatBox.bottom) {
      beside++;
      if (actual.side === 'left') assert.ok(text.x >= actual.floatBox.right + 19, 'Text respects left float exclusion');
      else assert.ok(text.right <= actual.floatBox.x - 19, 'Text respects right float exclusion');
    }
    assert.ok(beside > 0, 'Aligned text actually lays out beside the live float');
  }
}
