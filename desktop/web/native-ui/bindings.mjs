let bindings;

// This module is bundled into app.js. Don't resolve against the document
// base, the worker, or a source-tree path; both deployed assets are beside app.js.
export function loadBindings(origin) {
  const glue = new URL('./native-article/wikidict_web_native_ui.js', import.meta.url);
  if (glue.origin === 'null' || glue.origin !== origin) throw Error('Expected same-origin native UI bindings.');
  return bindings ??= (async () => {
    const wasm = await import(glue.href);
    await wasm.default({module_or_path: new URL('wikidict_web_native_ui_bg.wasm', glue)});
    return wasm;
  })().catch(error => { bindings = undefined; throw error; });
}
