import {loadBindings} from './bindings.mjs';

// Shared delegated mount lifetime for the three native Learn modes.
function bindLearnView(handle, host, onRequest) {
  let live = true, borrowing = false;
  function release() {
    if (borrowing || !handle) return;
    const owned = handle;
    handle = undefined;
    owned.free();
  }
  function use(fn) {
    if (!live || borrowing) return;
    borrowing = true;
    // Rebinding or replacing a focused surface can synchronously turn the
    // route through a browser focus event. Free only after the borrow ends.
    try { return fn(handle); }
    finally {
      borrowing = false;
      if (!live) release();
    }
  }
  function click(event) {
    if (!live || borrowing) return;
    onRequest(() => use(h => h.actionForClick(event)));
  }
  function dispose() {
    if (!live) return;
    live = false;
    try { host.removeEventListener('click', click); }
    finally { release(); }
  }
  try { host.addEventListener('click', click); }
  catch (error) { dispose(); throw error; }
  function focus(action) {
    const target = use(h => h.focusTarget(action));
    if (live && target?.isConnected && host.contains(target)) target.focus();
  }
  return {dispose, focus, use};
}

function bindCards(wasm, host, onRequest) {
  const {dispose, focus, use} = bindLearnView(wasm.mountCards(host), host, onRequest);
  return {
    dispose, focus,
    replaceCard: (title, clue) => use(h => h.replaceCard(title, clue)),
    setCardState: (shown, phase) => use(h => h.setCardState(shown, phase)),
    showEmpty: () => use(h => h.showEmpty()),
    showInitialRetry: () => use(h => h.showInitialRetry()),
  };
}

function bindChallenges(wasm, host, mode, onRequest) {
  const {dispose, focus, use} = bindLearnView(wasm.mountChallenges(host, mode), host, onRequest);
  return {
    dispose, focus,
    showQuiz: (progress, cue, hits, details, questionDetail) => use(h => h.showQuiz(progress, cue, hits, details, questionDetail)),
    showScramble: (title, cue) => use(h => h.showScramble(title, cue)),
    showSummary: score => use(h => h.showSummary(score)),
    showEmpty: () => use(h => h.showEmpty()),
    showUnavailable: () => use(h => h.showUnavailable()),
    setFeedback: text => use(h => h.setFeedback(text)),
    setBusy: busy => use(h => h.setBusy(busy)),
  };
}

export const __WIKIDICT_CARDS_API__ = {loadBindings, bindCards};
export const __WIKIDICT_CHALLENGES_API__ = {loadBindings, bindChallenges};
