import {validate} from '../validate.js';

// Only the real retained document resolves events. It also independently owns
// anchor default cancellation. There is no JavaScript disclosure/key handler.
function bind(host, handle, isCurrent, onLink) {
  let reading = false, activatingAnchor = null;
  const live = () => !!handle && isCurrent(controller) === true && !!handle;
  function click(event) {
    if (reading || !live()) return;
    const owned = handle;
    let link;
    reading = true;
    try { link = owned.actionForClick(event); }
    finally {
      reading = false;
      if (owned !== handle) owned.free();
    }
    if (link === null || !live()) return;
    // Only the native resolver authorizes the action. Keep its DOM origin
    // available during delivery even when pointer/AT activation kept focus
    // elsewhere. Never derive a navigation target from this anchor.
    const previous = activatingAnchor;
    try {
      activatingAnchor = event.composedPath?.().find(el=>el?.localName==='a' && host.contains(el)) ?? null;
      onLink(link); // exactly one payload, never an alias history mark
    } finally {
      activatingAnchor = previous;
      if (handle && !live()) controller.dispose();
    }
  }
  const controller = {
    status:'mounted',
    get activatingAnchor() { return handle && activatingAnchor; },
    dispose() {
      if (!handle) return;
      const owned = handle;
      handle = null;
      try { host.removeEventListener('click', click); }
      finally {
        host = isCurrent = onLink = null;
        if (!reading) owned.free();
      }
    },
  };
  try { host.addEventListener('click', click); }
  catch (error) { controller.dispose(); throw error; }
  return controller;
}

export function mountDecodedDirect(wasm, host, entry, {hit, isCurrent, onLink}) {
  const mount = wasm?.mountDirectLexical;
  if (typeof mount !== 'function') throw new TypeError('Missing mountDirectLexical binding.');
  if (typeof isCurrent !== 'function' || typeof onLink !== 'function')
    throw new TypeError('Direct navigation needs a current receiver and a link handler.');
  validate({schema:'dict.results.v1', entries:[entry]});
  const record = JSON.stringify(entry), selection = JSON.stringify(hit ?? null);
  let result;
  try { result = mount.call(wasm, host, record, selection); }
  catch (error) {
    if ((Error.isError?.(error) ?? error instanceof Error) && error.name === 'UnsupportedDirect')
      return {status:'unsupported', reason:error.message};
    throw error;
  }
  if (result === null) return {status:'outside'};
  if (typeof wasm.MountedDirectLexical !== 'function' || !(result instanceof wasm.MountedDirectLexical)) {
    result?.free?.();
    throw new TypeError('Unknown native direct receiver ABI.');
  }
  return bind(host, result, isCurrent, onLink);
}
