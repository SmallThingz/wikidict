import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';

export async function checkEtymologyFolding(page) {
  const fixtureRoot = new URL('../../compiler/src/encoder/testdata/fr-reader13-organization/', import.meta.url);
  for (const name of ['desaparecido-fr', 'desaparecido-it', 'desaparecido-es']) {
    const {entries: [entry]} = JSON.parse(await readFile(new URL(name + '.json', fixtureRoot)));
    const [lexeme] = entry.organization.lexemes;
    assert.equal(entry.sections[lexeme.etymology].title, 'Étymologie');
    for (const collapseEtymology of [true, false]) {
      for (const assigned of [true, false]) {
        const states = await page.evaluate(({entry, collapseEtymology, assigned}) => {
          const [lexeme] = entry.organization.lexemes;
          const origin = entry.sections[lexeme.etymology], noun = entry.sections[lexeme.section];
          const other = entry.sections.find(section => section.title === 'Voir aussi');
          if (!assigned) for (const sense of entry.organization.lexemes) sense.etymology = null;
          const view = WikidictRendererQA.renderEntry(entry, () => {}, {
            collapseEtymology, collapseOtherSections: !collapseEtymology
          });
          const disclosure = section => view.querySelector('details#' + CSS.escape(section.anchor));
          return [origin, other, noun].map(section => disclosure(section).open);
        }, {entry, assigned, collapseEtymology});
        // Even without a lexeme pointer, Étymologie is a recognized literal source heading.
        assert.deepEqual(states, [!collapseEtymology, collapseEtymology, true],
          name + ' assigned=' + assigned + ' collapseEtymology=' + collapseEtymology);
      }
    }
  }
}
