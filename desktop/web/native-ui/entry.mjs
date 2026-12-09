import {validate} from '../validate.js';

function checkPage(width, height, firstRow) {
  // WASM accepts f64; Rust also checks these bounds and integrality before converting to i32/u32.
  if (!Number.isInteger(width) || width < 1 || width > 0x7fffffff ||
      !Number.isInteger(height) || height < 1 || height > 0x7fffffff)
    throw new RangeError('Page dimensions must be positive i32 CSS pixels.');
  if (!Number.isInteger(firstRow) || firstRow < 0 || firstRow > 0xffffffff)
    throw new RangeError('First row must be a u32.');
}

// Keep the retained controller separate from the decoded record and JSON.
function bindArticle(host, handle, onLink) {
  let disposed = false, borrowing = false;
  function live() {
    if (disposed) throw new Error('Article has been disposed.');
    if (borrowing) throw new Error('Article is being updated.');
    return handle;
  }
  function release() {
    if (!handle || borrowing) return;
    const owned = handle;
    handle = null;
    owned.free();
  }
  function use(fn) {
    const owned = live();
    borrowing = true;
    try { return fn(owned); }
    finally {
      borrowing = false;
      if (disposed) release();
    }
  }
  function click(event) {
    if (disposed || borrowing) return;
    const link = use(h => h.actionForClick(event));
    if (!disposed && link !== null) {
      event.preventDefault();
      onLink(link);
    }
  }
  try {
    host.addEventListener('click', click);
  } catch (error) {
    disposed = true;
    release();
    throw error;
  }
  return {
    status: 'mounted',
    get firstRow() { return live().firstRow; },
    get endRow() { return live().endRow; },
    get rowCount() { return live().rowCount; },
    showPage(width, height, firstRow) {
      checkPage(width, height, firstRow);
      // Dropping the focused old page can synchronously route away during
      // Rust's mutable borrow. Detach immediately; free only after it unwinds.
      use(h => h.showPage(width, height, firstRow));
    },
    dispose() {
      if (disposed) return;
      disposed = true;
      try {
        host.removeEventListener('click', click);
      } finally {
        host = onLink = null;
        release();
      }
    },
  };
}

/**
 * Validate and forward the worker's `read` result unchanged to initialized WASM.
 * The caller owns a dedicated, empty, connected, visible host and canonical link navigation.
 * {status: 'unsupported', reason} leaves the host empty. A successful mount displays
 * [firstRow, endRow); call showPage(width, height, endRow) when endRow < rowCount,
 * and dispose() when finished.
 */
export function mountDecodedEntry(wasm, host, entry, {width, height, firstRow = 0, onLink}) {
  const mountArticle = wasm?.mountArticle;
  if (typeof mountArticle !== 'function') throw new TypeError('Expected mountArticle from initialized WASM bindings.');
  if (typeof onLink !== 'function') throw new TypeError('A link handler is required.');
  const HostElement = host?.ownerDocument?.defaultView?.HTMLElement;
  if (!HostElement || !(host instanceof HostElement) || !host.isConnected || host.firstChild)
    throw new TypeError('Article host must be an empty, connected HTMLElement.');
  checkPage(width, height, firstRow);
  validate({schema: 'dict.results.v1', entries: [entry]});
  const json = JSON.stringify(entry);
  let handle;
  try {
    handle = mountArticle.call(wasm, host, json, width, height, firstRow);
  } catch (error) {
    if ((Error.isError?.(error) ?? error instanceof Error) && error.name === 'UnsupportedEntry')
      return {status: 'unsupported', reason: error.message};
    throw error;
  }
  return bindArticle(host, handle, onLink);
}
