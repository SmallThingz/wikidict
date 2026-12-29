// These describe the returned record. They are not links: reading an alias
// that points to another alias must not activate the next hop.
export function appendRedirectNotices(parent, entry) {
  const edge = entry.redirect;
  if (!edge) return;
  function add(label, value, cls) {
    if (typeof value.target_title !== 'string' || !value.target_title ||
        (value.fragment != null && typeof value.fragment !== 'string')) return;
    const el = parent.ownerDocument.createElement('p');
    el.className = cls;
    el.textContent = label + value.target_title + (value.fragment ? '#' + value.fragment : '');
    parent.append(el);
  }
  if (edge.followed === false) add('Redirect to ', edge, 'entry-redirect');
  if (edge.followed === true && typeof edge.source_title === 'string' && edge.source_title) {
    add('Redirected from ' + edge.source_title + ' to ', edge, 'entry-redirect');
    if (entry.alias) add('Redirect to ', entry.alias, 'entry-alias');
  }
}
