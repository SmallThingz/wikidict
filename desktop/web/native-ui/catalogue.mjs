// Only the current retained surface may permit default actions for marked
// Catalogue anchors. Keep the guard between visits for reattached marked
// originals/clones. It never navigates or guards unrelated, unmarked links.
const linkGuards = new WeakMap();
function linkGuard(document) {
  if (linkGuards.has(document)) return linkGuards.get(document);
  const slot = {allows: null}, markedEvents = new WeakSet();
  const ElementType = document.defaultView.Element;
  const matches = ElementType.prototype.matches;
  function protect(event) {
    if (!markedEvents.has(event)) {
      if (!event.composedPath().some(node =>
        node instanceof ElementType && matches.call(node, 'a[data-native-catalogue-link]'))) return;
      markedEvents.add(event);
    }
    if (!slot.allows?.(event)) event.preventDefault();
  }
  for (const type of ['click', 'auxclick', 'contextmenu']) {
    document.addEventListener(type, protect, true);
    // Target listeners can retire an initially current anchor before its
    // default activation. Recheck in bubble; retirement also revokes href.
    document.addEventListener(type, protect);
  }
  linkGuards.set(document, slot);
  return slot;
}

function bindCatalogue(wasm, host, onAction) {
  const slot = linkGuard(host.ownerDocument);
  if (slot.allows) throw Error('Catalogue already mounted');
  let handle = wasm.mountCatalogue(host);
  let live = true, borrowing = false;
  function release() {
    if (borrowing || !handle) return;
    const owned = handle;
    handle = undefined;
    owned.free();
  }
  function use(operation) {
    if (!live || borrowing) return;
    borrowing = true;
    try { return operation(handle); }
    finally { borrowing = false; if (!live) release(); }
  }
  function dispatch(event, fromKey) {
    const action = use(h => fromKey ? h.actionForKey(event) : h.actionForClick(event));
    if (!action || !live) return;
    if (fromKey) event.preventDefault();
    onAction(action);
  }
  const click = event => dispatch(event, false), key = event => dispatch(event, true);
  const input = event => use(h => h.inputChanged(event));
  const allows = event => use(h => h.allowsLink(event)) && live;
  function dispose() {
    if (!live) return;
    live = false;
    if (slot.allows === allows) slot.allows = null;
    try {
      host.removeEventListener('click', click);
      host.removeEventListener('keydown', key);
      host.removeEventListener('input', input);
    }
    finally { release(); }
  }
  try {
    host.addEventListener('click', click);
    host.addEventListener('keydown', key);
    host.addEventListener('input', input);
    slot.allows = allows;
  } catch (error) { dispose(); throw error; }
  return {
    dispose,
    replaceSources: rows => use(h => h.replaceSources(rows)),
    replaceResults: rows => use(h => h.replaceResults(rows)),
    appendError: text => use(h => h.appendError(text)),
    setFallback: (id, label, href) => use(h => h.setFallback(id, label, href)),
    setStatus: (text, error = false) => use(h => h.setStatus(text, error)),
    setInputError: text => use(h => h.setInputError(text)),
    clearInput: () => use(h => h.clearInput()),
    containsFocus: () => use(h => h.containsFocus()),
    containsSourceFocus: () => use(h => h.containsSourceFocus()),
    focus(kind, index = 0) {
      const target = use(h => h.focusTarget(kind, index));
      if (live && target?.isConnected && host.contains(target)) target.focus();
    },
  };
}

export const __WIKIDICT_CATALOGUE_API__ = {bindCatalogue};
