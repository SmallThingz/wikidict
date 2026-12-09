// The shell owns attribution even when the native article itself cannot mount.
export function articleCredit(doc, entry) {
  const footer = doc.createElement('footer');
  const edition = /^[a-z0-9_-]+wiktionary$/.test(entry.source_edition || '') ?
    entry.source_edition.slice(0, -10).replaceAll('_', '-') : '';
  const source = edition ? 'https://' + edition + '.wiktionary.org/' +
    (entry.source_title ? 'wiki/' + encodeURIComponent(entry.source_title) : '') : 'https://www.wiktionary.org/';
  for (const [name, url] of [['Wiktionary contributors', source], ['CC BY-SA 4.0', 'https://creativecommons.org/licenses/by-sa/4.0/']]) {
    const link = doc.createElement('a');
    link.textContent = name;
    link.href = url;
    link.target = '_blank';
    link.rel = 'noopener noreferrer';
    footer.append(link);
  }
  return footer;
}
