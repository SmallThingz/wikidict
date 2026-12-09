import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';
import {createHash} from 'node:crypto';
import {articleDefaults} from '../../article-defaults.js';
import {mediaView,trimMedia,loadInlineImage,inlineImageActionURL} from '../../media.js';
import {__WIKIDICT_SETTINGS_API__ as settingsAPI} from '../settings.mjs';
import {buildIndex, decode, RawSource} from '../../blob.js';
import {openSource} from '../../xz.js';
import {collections, exact, search, readingLink, readEntry} from '../../library.js';
import {entryClue as clue, hitKey as key, refreshSavedClue,sameListedWord} from '../../preview.js';
import {readingLinkParts, sourceSpecialPageURL, isSourceSpecialPageTitle, safeURL} from '../../validate.js';
import {renderEntry, revealFragment, revealReadingAncestors, readingDisclosureState, restoreReadingDisclosures, validateInlineDestinationLayout} from '../../renderer.js';
import {declensionRows, checkCrepansRows} from '../../table-float-body-cases.mjs';
import {createArticleRoute} from '../article-route.mjs';
import {bindSearch} from '../results-adapter.mjs';
import {__WIKIDICT_WORD_LIST_API__ as wordListAPI} from '../word-lists.mjs';

const bounded = (name, fn) => test(name, {timeout: 1500}, fn);
const origin = 'Annexe:école', target = 'Appendix:école', url = 'https://example.org/word';
const bytes = await readFile(new URL('../../../tests/fixtures/supplemental.wikblb', import.meta.url));
const source = new RawSource(new Blob([bytes]));
const dict = {id: 'supplemental', name: 'supplemental.wikblb', ...await buildIndex(source)};
const dictionaries = [dict];

// As in reading-back.test.mjs, evaluate app.js with controlled browser I/O.
// Keep the route functions, worker message plumbing and dock handlers together;
// omit module imports; ordinary unit cases omit only the bootstrap invocation.
// Supplied-state cases execute that exact invocation and original implementation.
const app = (await readFile(new URL('../../app.js', import.meta.url), 'utf8')).replace(/^import .*;$/gm, '');
const boot = app.lastIndexOf("\nawait initialize();");
assert.ok(boot > 0, 'locate app startup');
const script = new vm.Script(app.slice(0, boot), {filename: 'app.js'});
const startup = new vm.Script('(async()=>{'+app.slice(boot)+'})()', {filename: 'app-startup.js'});

// Tree ownership, events and fixed CSS-pixel dimensions only; no layout emulator.
class Element extends EventTarget {
  constructor(tag, doc) { super(); this.tagName = tag.toUpperCase(); this.ownerDocument = doc; }
  children = []; attrs = new Map(); value = ''; style = {
    setProperty(name,value){this[name]=String(value);},
    getPropertyValue(name){return this[name]??'';},
    removeProperty(name){const previous=this[name]??'';delete this[name];return previous;},
  }; dataset = {}; text = '';
  clientWidth = 320; clientHeight = 240; className = '';
  classList = {
    contains: token => this.className.split(/\s+/).includes(token),
    add: (...tokens) => {this.className=[...new Set([...this.className.split(/\s+/).filter(Boolean),...tokens])].join(' ');},
    remove: (...tokens) => {this.className=this.className.split(/\s+/).filter(token=>token&&!tokens.includes(token)).join(' ');},
    toggle: (token,force) => {const add=force??!this.classList.contains(token);this.classList[add?'add':'remove'](token);return add;},
  };
  setAttribute(k, v) { this.attrs.set(k, String(v)); }
  getAttribute(k) { return this.attrs.get(k); }
  removeAttribute(k) { this.attrs.delete(k); }
  cloneNode(deep) {
    assert.equal(deep,false);
    const copy=new Element(this.tagName,this.ownerDocument);copy.attrs=new Map(this.attrs);
    for(const name of ['id','type','accept','hidden'])copy[name]=this[name];
    return copy;
  }
  replaceWith(next) {
    const parent=this.parentNode;assert.ok(parent);next.remove();
    parent.children.splice(parent.children.indexOf(this),1,next);next.parentNode=parent;this.parentNode=null;
  }
  insertAdjacentElement(position, next) {
    assert.equal(position,'afterend');const parent=this.parentNode;if(!parent)return null;
    next.remove();parent.children.splice(parent.children.indexOf(this)+1,0,next);next.parentNode=parent;return next;
  }
  get textContent() { return this.text + this.children.map(n => n.textContent).join(''); }
  set textContent(v) { this.replaceChildren(); this.text = v; }
  get childElementCount() { return this.children.filter(n => n.tagName !== '#TEXT').length; }
  get firstChild() { return this.children[0] ?? null; }
  get firstElementChild() { return this.children.find(n => n.tagName !== '#TEXT') ?? null; }
  get lastElementChild() { return this.children.findLast(n => n.tagName !== '#TEXT') ?? null; }
  get parentElement() { return this.parentNode ?? null; }
  get isConnected() { return this === this.ownerDocument.body || !!this.parentNode?.isConnected; }
  remove() {
    if (this.parentNode) this.parentNode.children.splice(this.parentNode.children.indexOf(this), 1);
    this.parentNode = null;
  }
  append(...nodes) {
    for (const value of nodes) {
      const n = typeof value === 'string' ? this.ownerDocument.createTextNode(value) : value;
      if (n.tagName === '#FRAGMENT') this.append(...n.children);
      else { n.remove(); this.children.push(n); n.parentNode = this; }
    }
  }
  prepend(n) { n.remove(); this.children.unshift(n); n.parentNode = this; }
  replaceChildren(...nodes) { for (const n of [...this.children]) n.remove(); this.text = ''; this.append(...nodes); }
  contains(n) { return this === n || this.children.some(child => child.contains(n)); }
  descendants() { return this.children.flatMap(child => [child, ...child.descendants()]); }
  querySelectorAll(s) {
    return this.descendants().filter(n => s.startsWith('.') ? n.className?.split(' ').includes(s.slice(1)) : n.tagName === s.toUpperCase());
  }
  querySelector(s) { return this.querySelectorAll(s)[0] ?? null; }
  focus() {}
}
function control(root, label) {
  const matches = root.descendants().filter(n => (n.getAttribute('aria-label') ?? n.textContent) === label &&
    (n.tagName === 'INPUT' || n.tagName === 'BUTTON'));
  assert.equal(matches.length, 1, label);
  return matches[0];
}
function click(host, kind, target, fragment, leaf = host.firstChild) {
  const event = Object.assign(new Event('click', {cancelable: true}), {leaf, link: {kind, target, fragment}});
  host.dispatchEvent(event);
  return event.defaultPrevented;
}

function harness({native = true, load = async wasm => wasm, mountError, beforeTurn, capacity = () => 4, holdRemove, fetchSource, holdImport, holdSearch, holdRead, clearCachedMedia, holdSave, dictionaryInputs=dictionaries, holdExact, beforeRemove, holdList, storedState, holdState, systemDark=false, searchBinder, wordLists, settings, trimCachedMedia, figureDOM=false, focusPort, scrollPort, onFrame} = {}) {
  const requests = [], replies = [], legacy = [], attempts = [], handles = [], opened = [], linkActions = [], importActions = [];
  const inlineImages=[];
  let resize, frame, searchBoundary;
  let members = dictionaryInputs.slice(), timerId = 0;
  const readMember=hit=>readEntry(members,hit,(member,row)=>(member.source??source).read(row.offset,row.length),{restoreSelection:true});
  const timers = new Map(); // Deferred save timers, not real persistence or elapsed-time evidence.
  const scheme=Object.assign(new EventTarget(),{matches:systemDark,media:'(prefers-color-scheme:dark)'});
  const mediaQueries=[],mediaListeners=[],themeWrites=[],addMediaListener=scheme.addEventListener.bind(scheme);
  scheme.addEventListener=(type,listener,options)=>{assert.equal(type,'change');mediaListeners.push(listener);addMediaListener(type,listener,options);};
  const windowEvents = new EventTarget();
  const window = {addEventListener:windowEvents.addEventListener.bind(windowEvents), removeEventListener:windowEvents.removeEventListener.bind(windowEvents), scrollTo(...position) {scrollPort?.(...position);}, scrollX: 0, scrollY: 0, open: (...args) => opened.push(args),
    location: {origin: 'https://reader.example'}, HTMLElement: Element, getComputedStyle: () => ({visibility: 'visible'}),
    requestAnimationFrame(cb) { frame = cb; onFrame?.(); return 1; }, cancelAnimationFrame() { frame = null; },
    ResizeObserver: class { constructor(cb) { resize = cb; } observe() {} disconnect() {} }};
  const document = {defaultView: window, createElement(tag) {
    const el=new Element(tag,document);
    if(focusPort){
      // This port models focus ownership, not visible boxes or scrolling into a cell.
      el.getClientRects=()=>[];
      el.focus=options=>focusPort(el,options);
      // These Back controls need the raw href attribute that a browser reflects.
      Object.defineProperty(el,'href',{get:()=>el.getAttribute('href'),set:value=>el.setAttribute('href',value)});
    }
    if(figureDOM)el.getBoundingClientRect=()=>({left:0,top:0,width:el.clientWidth,height:el.clientHeight,right:el.clientWidth,bottom:el.clientHeight});
    return el;
  },
    getElementById: id => document.body.descendants().find(n=>n.id===id) ?? null, querySelectorAll: () => [tab, settingsTab, historyTab, savedTab, learnTab],
    createDocumentFragment: () => document.createElement('#fragment'),
    createTextNode: text => Object.assign(document.createElement('#text'), {textContent: text})};
  const definitions=new Map(),customElements={get:name=>definitions.get(name),define(name,type){
    assert.equal(name,'wikidict-preformatted-scroll');assert.equal(definitions.has(name),false);definitions.set(name,type);
  }}; // Registration only: no connection, frame/layout or scroll-gutter lifecycle is simulated.
  const el = document.createElement, panel = el('main'), entry = el('article'), tab = el('button'), settingsTab = el('button'), historyTab = el('button'), savedTab = el('button'), learnTab = el('button');
  tab.dataset.page = 'search'; settingsTab.dataset.page = 'settings'; historyTab.dataset.page = 'history'; savedTab.dataset.page = 'saved'; learnTab.dataset.page = 'learn';
  const shell = {panel, entry, status: el('p'), dock: el('nav'), file: el('input')};
  for(const [id,node] of Object.entries(shell))node.id=id;
  document.documentElement = el('html'); document.documentElement.dataset=new Proxy({}, {set(object,name,value){if(name==='theme')themeWrites.push(value);object[name]=value;return true;}}); document.body = el('body'); document.body.append(...Object.values(shell)); if(!native)shell.dock.append(tab, settingsTab, historyTab, savedTab, learnTab);
  let requestSearch=()=>tab.onclick(),requestRoute=route=>({search:tab,settings:settingsTab,history:historyTab,saved:savedTab,learn:learnTab})[route].onclick();
  const reports = new EventTarget(); // Wait for a real route transition after a DOM click, not a timer.
  entry.dataset = new Proxy({}, {set(obj, k, v) {
    obj[k] = v; if (k === 'nativeArticle') reports.dispatchEvent(new Event(v)); return true;
  }});
  class Worker {
    async postMessage({id, type, args}) {
      requests.push({type, args});
      try {
        let value;
        switch (type) {
          case 'state': assert.notEqual(storedState,undefined,'Unexpected startup read');value=storedState;if(holdState)await holdState();break;
          case 'search': {
            const hits = search(collections(members), args.query);
            value = args.includeCollectionState === true ? {hits, hasDictionaries: members.length > 0} : hits;
            await holdSearch?.(args, value); // Hold delivery, not collection evaluation.
            break;
          }
          case 'exact': value = await readingLink(collections(members), args, readMember); await holdExact?.(args,value); break;
          case 'read': value = await readMember(args); replies.push(value); await holdRead?.(args, value); break;
          case 'saveState': value = true; await holdSave?.(args); break;
          case 'list': value = members.map(({id,name,metadata,rows}) => ({id,name,...metadata,count:rows.length,bytes:bytes.length})); if(holdList)await holdList(); break;
          case 'import':
            assert.ok(holdImport,'Unexpected modeled import');value=await holdImport(args);break;
          case 'remove':
            if(beforeRemove)await beforeRemove(args);
            assert.equal(members.some(member=>member.id===args.id),true);
            members = members.filter(member=>member.id!==args.id);
            value = true; await holdRemove?.(); break;
          default: throw Error('Unexpected worker request: ' + type);
        }
        this.onmessage({data: {id, value}});
      } catch (e) { this.onmessage({data: {id, error: e.message}}); }
    }
  }
  const wasm = {mountArticle(host, json, w, h, row) {
    attempts.push({entry: JSON.parse(json), row, w, h});
    const refusal = typeof mountError === 'function' ? mountError(w,h,row) : mountError;
    if (refusal) throw refusal;
    // One action token per committed ABI page, not a layout implementation.
    const publish = () => host.replaceChildren(el('button'));
    publish();
    let span = capacity(w, h);
    const handle = {host, firstRow: row, rowCount: 10, freed: 0,
      lastPage: null, get endRow() { return Math.min(this.rowCount, this.firstRow + span); },
      showPage(w, h, first) {
        beforeTurn?.(first); // As in Rust: a failed page does not replace the published DOM.
        this.lastPage = [w, h, first]; this.firstRow = first; span = capacity(w, h); publish();
      },
      actionForClick(event) { return event.leaf === host.firstChild ? event.link : null; },
      free() { this.freed++; host.replaceChildren(); }};
    handles.push(handle); return handle;
  }};
  const runtime={document, window, Worker, URL, File, Blob, fetch:fetchSource,
    requestAnimationFrame:callback=>window.requestAnimationFrame(callback),
    matchMedia:query=>{assert.equal(query,scheme.media);mediaQueries.push(query);return scheme;},
    mediaView(media,settings,...rest){assert.equal(settings[media.kind==='image'?'allowImages':'allowAudio'],false,'Only original disabled-media fixture path admitted');return mediaView(media,settings,...rest);},
    loadInlineImage(el,image,settings,edition,occurrence){
      assert.equal(settings.allowImages,false,'Only disabled original inline images admitted');
      inlineImages.push({el,image,edition,occurrence});return loadInlineImage(el,image,settings,edition,occurrence);
    },inlineImageActionURL,
    clearMedia:()=>{assert.ok(clearCachedMedia,'Unexpected cache mutation');return clearCachedMedia();},
    trimMedia:mb=>{assert.ok(trimCachedMedia,'Unexpected cache trim');return trimCachedMedia(mb);},
    setTimeout(fn) {const id=++timerId;timers.set(id,fn);return id;},clearTimeout(id) {timers.delete(id);},
    articleDefaults,clue, key, refreshSavedClue,sameListedWord,
    readingLinkParts, sourceSpecialPageURL, isSourceSpecialPageTitle, safeURL, revealFragment, revealReadingAncestors, readingDisclosureState, restoreReadingDisclosures,
    validateInlineDestinationLayout, speechSynthesis: {cancel() {}},
    renderEntry(...args) {
      legacy.push(args[0]);
      const previous=new Map(['document','HTMLElement','customElements'].map(name=>[name,globalThis[name]]));
      try {
        Object.assign(globalThis,{document,HTMLElement:Element,customElements});
        const [value,onLink,...rest]=args;
        return renderEntry(value,(...target)=>{const result=onLink(...target);linkActions.push(result);return result;},...rest); // Observe completion; retain the actual renderer listener and app callback.
      }
      finally {for(const [name,value] of previous)if(value===undefined)delete globalThis[name];else globalThis[name]=value;}
    },
    ...(native ? {location: window.location, __WIKIDICT_SEARCH_API__: {
      async loadBindings(origin) { assert.equal(origin, window.location.origin); return wasm; },
      bindSearch(bindings, host, callbacks) {
        assert.equal(bindings, wasm);
        assert.equal(host, panel);
        const boundary = searchBoundary = {...callbacks, hits: null};
        if(searchBinder){
          const binding=searchBinder(host,callbacks);
          return {replace(hits,labels){assert.equal(searchBoundary,boundary);boundary.hits=hits;binding.replace(hits,labels);},
            dispose(){assert.equal(searchBoundary,boundary);searchBoundary=undefined;binding.dispose();}};
        }
        return {
          replace(hits) { assert.equal(searchBoundary, boundary); boundary.hits = hits; },
          dispose() { assert.equal(searchBoundary, boundary); searchBoundary = undefined; },
        };
      },
    }, __WIKIDICT_START_DOCK__(_host,_page,navigate) {
      // This fixture exercises the article owner; its dock boundary only forwards requests.
      requestSearch=()=>navigate('search');requestRoute=route=>navigate(route);
      return {select() {}};
    }, __WIKIDICT_NATIVE_MODE__: true, __WIKIDICT_NATIVE_ARTICLE__: createArticleRoute(() => load(wasm))} : {}),
  };
  if(wordLists)runtime.__WIKIDICT_WORD_LIST_API__=wordLists;
  if(settings)runtime.__WIKIDICT_SETTINGS_API__=settings;
  const context=vm.createContext(runtime);script.runInContext(context);
  const importFile=runtime.importFile;
  runtime.importFile=(...args)=>{const result=importFile(...args);importActions.push(result);return result;}; // Observe the real helper completion; do not emulate its admission, refresh or route work.
  const ready=storedState===undefined?Promise.resolve():startup.runInContext(context);
  async function openHit(title = origin, edition) {
    await requestSearch();
    if (native) {
      assert.equal(edition,undefined,'Edition selection is a legacy source-port control');
      const boundary = searchBoundary;
      boundary.hits = null; // Do not select from the initial empty-query response.
      await boundary.onQuery(title);
      assert.ok(boundary.hits, 'query published its worker results');
      const matches = boundary.hits.filter(hit => hit.title === title);
      assert.equal(matches.length, 1, title);
      return boundary.onHit(matches[0]);
    }
    const input = control(panel, 'Find a word');
    input.value = title; await input.oninput();
    if(edition){
      const rows=panel.querySelectorAll('.word').filter(row=>row.getAttribute('aria-label')==='Open '+title&&row.textContent.includes(edition+'.wiktionary.org'));
      assert.equal(rows.length,1);await rows[0].onclick();
    }else await control(panel, 'Open ' + title).onclick();
  }
  return {ready, document, openHit, requestRoute:route=>requestRoute(route), requestSearch:()=>requestSearch(), requestSettings:()=>settingsTab.onclick(), requestLearn:()=>learnTab.onclick(), panel,
    requestWordList(which) {
      assert.equal(native,false); assert.ok(['history','saved'].includes(which));
      return (which==='history'?historyTab:savedTab).onclick();
    },
    get deferredTimers() {return timers.size;},
    get searchPort() {return searchBoundary;}, mediaQueries,mediaListeners,themeWrites,
    systemAppearance(dark) {if(scheme.matches===dark)return;scheme.matches=dark;scheme.dispatchEvent(Object.assign(new Event('change'),{matches:dark,media:scheme.media}));},
    async openDictionaries() {
      assert.equal(native,false);if(storedState===undefined)await runtime.refresh();await settingsTab.onclick();
      await control(panel,'Dictionaries').onclick();
    }, entry, status: shell.status, requests, replies, attempts, handles, legacy, opened, linkActions, importActions, inlineImages,
    notifyResize() { resize(); }, viewportHeight(height) { window.innerHeight=height;windowEvents.dispatchEvent(new Event('resize')); }, paint() { const cb = frame; frame = null; cb?.(); },
    reported: state => new Promise(resolve => reports.addEventListener(state, resolve, {once: true}))};
}

bounded('without either define a search hit renders the decoded word with the stock renderer', async () => {
  const h = harness({native: false});
  await h.openHit();
  assert.deepEqual(h.requests.filter(r => r.type === 'read').map(r => r.args.title), [origin]);
  assert.equal(h.legacy.length, 1);
  assert.equal(h.legacy[0], h.replies[0]);
  assert.equal(h.status.textContent, '');
  assert.equal(h.entry.querySelector('h1').textContent, origin);
  control(h.entry, 'Bookmark');
});

bounded('native clicks use normal link lookup once; Back restores the row and detaches the old host', async () => {
  const h = harness();
  await h.openHit();
  assert.equal(h.entry.dataset.nativeArticle, 'native');
  assert.deepEqual(h.attempts[0].entry, h.replies[0]);
  const [{host}] = h.handles;
  const bookmark = control(h.entry, 'Bookmark');
  await bookmark.onclick();
  assert.equal(bookmark.getAttribute('aria-pressed'), 'true');
  assert.deepEqual([h.attempts[0].w, h.attempts[0].h], [320, 240]);
  host.clientWidth = 296; host.clientHeight = 192;
  h.notifyResize(); h.paint();
  assert.deepEqual(h.handles[0].lastPage, [296,192,0]);
  control(h.entry, 'Next page').onclick();
  assert.equal(h.handles[0].firstRow, 4);
  assert.ok(click(host, 'external', 'javascript:void(0)'));
  assert.ok(click(host, 'external', url));
  assert.deepEqual(h.opened, [[url, '_blank', 'noopener,noreferrer']]);

  // Matching the word does not mean its section opened. Keep the accepted
  // native body readable and announce the fallback rather than hiding it.
  const arrived = h.reported('native');
  assert.ok(click(host, 'internal', target, 'Supplemental'));
  await arrived;
  assert.equal(h.entry.querySelector('h1').textContent, target);
  assert.match(h.entry.textContent, /requested section could not be opened/i);
  assert.equal(h.handles.at(-1).firstRow,0);
  assert.ok(h.handles.at(-1).host.firstChild);
  assert.equal(h.attempts.at(-1).entry.title,target);
  assert.equal(h.handles[0].freed, 1);
  const saves = h.requests.filter(r => r.type === 'saveState').length;
  await bookmark.onclick();
  assert.equal(h.requests.filter(r => r.type === 'saveState').length, saves);
  assert.equal(click(host, 'external', url), false);
  assert.equal(click(host, 'internal', target), false);
  await control(h.entry, 'Back').onclick();
  assert.equal(h.entry.dataset.nativeArticle, 'native');
  assert.deepEqual(h.attempts.map(m => [m.entry.title, m.row]), [[origin, 0], [target, 0], [origin, 4]]);
  await h.requestSearch();
  assert.deepEqual(h.handles.map(handle => handle.freed), [1, 1, 1]);
  assert.deepEqual(h.requests.filter(r => r.type === 'exact').map(({args}) => [args.title, args.fragment, args.context]),
    [[target, 'Supplemental', dict.id]]);
  assert.deepEqual(h.requests.filter(r => r.type === 'read').map(r => r.args.title), [origin, target, origin]);
  assert.equal(h.opened.length, 1);
  assert.deepEqual(h.legacy, []);
});

bounded('Previous on a restored short tail makes one atomic turn; failure preserves the actionable page', async () => {
  const turns = [];
  let fail = false;
  const h = harness({beforeTurn(row) {
    turns.push(row);
    // Deliberately let the predecessor's row-zero probe succeed.
    if (fail && row !== 0) { fail = false; throw Error('page does not fit'); }
  }});
  await h.openHit();
  const next = control(h.entry, 'Next page');
  next.onclick(); next.onclick(); // [8,10) in a four-row viewport.
  const arrived = h.reported('native');
  assert.ok(click(h.handles[0].host, 'internal', target, 'Supplemental'));
  await arrived;
  await control(h.entry, 'Back').onclick(); // Fresh handle, no known full stride.
  const restored = h.handles.at(-1), host = restored.host, oldAction = host.firstChild;
  assert.deepEqual([restored.firstRow, restored.endRow], [8, 10]);
  const previous = control(h.entry, 'Previous page');
  turns.length = 0; fail = true;
  previous.onclick();
  assert.equal(h.entry.dataset.nativeArticle, 'page-error');
  assert.match(h.entry.textContent, /Still showing rows 9–10 of 10/);
  assert.deepEqual(turns, [6]); // No intermediate publication, even a successful one.
  assert.deepEqual([restored.firstRow, restored.endRow], [8, 10]);
  assert.equal(host.firstChild, oldAction);
  assert.equal(previous.disabled, false);
  assert.equal(control(h.entry, 'Next page').disabled, true);
  assert.ok(click(host, 'external', url, undefined, oldAction));

  previous.onclick(); // Retry the same destination; only success revokes the old action.
  assert.deepEqual(turns, [6, 6]);
  assert.equal(h.entry.dataset.nativeArticle, 'native');
  assert.deepEqual([restored.firstRow, restored.endRow], [6, 10]);
  assert.notEqual(host.firstChild, oldAction);
  assert.equal(click(host, 'external', url, undefined, oldAction), false);
  assert.ok(click(host, 'external', url));
  assert.deepEqual(h.opened, [[url, '_blank', 'noopener,noreferrer'], [url, '_blank', 'noopener,noreferrer']]);
  await h.requestSearch();
});

for (const [state, options, reason, attempts] of [
  ['unsupported', {mountError: Object.assign(Error('unknown block'), {name: 'UnsupportedEntry'})}, /unknown block/, 1],
  ['error', {load: async () => { throw Error('initialization failed'); }}, /initialization failed/, 0],
]) bounded('native ' + state + ' reports the failure without legacy fallback', async () => {
  const h = harness(options);
  await h.openHit();
  assert.equal(h.entry.dataset.nativeArticle, state);
  assert.match(h.entry.textContent, reason);
  assert.equal(h.attempts.length, attempts);
  assert.deepEqual(h.legacy, []);
  const find=control(h.entry,'Find a word');
  assert.equal(find.hidden,false);
  const exit=find.onclick;
  await exit();
  assert.equal(h.entry.children.length,0);assert.equal(find.isConnected,false);
  const search=h.searchPort,requests=h.requests.length;
  await exit(); // Retired article cannot restart search.
  assert.equal(h.searchPort,search);assert.equal(h.requests.length,requests);
});

bounded('a layout refusal can recover the same article on resize without another lookup or stale remount',async()=>{
  const refused=Object.assign(Error('row no longer fits'),{name:'ArticleLayoutError'});
  let reject=true;
  const h=harness({mountError:()=>reject?refused:null,beforeTurn:()=>{if(reject)throw refused;}});
  await h.openHit();
  const root=h.entry.firstChild,{pager,next}=pagingControls(h),host=pager.parentNode.children[1];
  assert.equal(h.entry.dataset.nativeArticle,'error');assert.equal(host.hidden,true);
  h.notifyResize();assert.equal(h.attempts.length,1,'ignore the observer’s initial delivery');
  const find=control(h.entry,'Find a word');
  assert.equal(find.hidden,false);h.document.activeElement=find;
  h.entry.focus=()=>{h.document.activeElement=h.entry;};
  reject=false;root.clientWidth=host.clientWidth=600;h.notifyResize();
  assert.equal(h.entry.firstChild,root);assert.equal(h.entry.dataset.nativeArticle,'native');
  assert.equal(find.hidden,true);assert.equal(h.document.activeElement,h.entry);
  const requests=h.requests.length;await find.onclick();assert.equal(h.requests.length,requests);
  next.onclick();const row=h.handles[0].firstRow;assert.ok(row>0);
  reject=true;root.clientWidth=host.clientWidth=240;h.notifyResize();h.paint();
  assert.equal(h.entry.dataset.nativeArticle,'error');assert.equal(h.handles[0].freed,1);
  reject=false;host.clientHeight=300;h.viewportHeight(740);
  assert.equal(h.attempts.at(-1).row,row);assert.equal(h.entry.dataset.nativeArticle,'native');
  reject=true;root.clientWidth=host.clientWidth=220;h.notifyResize();h.paint();
  assert.equal(h.entry.dataset.nativeArticle,'error');
  await h.requestSearch();root.clientWidth=host.clientWidth=620;h.notifyResize();h.viewportHeight(760);
  assert.equal(h.attempts.length,3,'a queued resize cannot revive a disposed route');
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[origin]);
  assert.deepEqual(h.legacy,[]);
});

bounded('a fragment refusal survives passive reflow, but not a successful page turn',async()=>{
  const h=harness();await h.openHit();
  const arrived=h.reported('native');
  assert.ok(click(h.handles[0].host,'internal',target,'Supplemental'));await arrived;
  const {host}=h.handles.at(-1),root=h.entry.firstChild,{next,feedback}=pagingControls(h);
  const message='The requested section could not be opened. Showing the beginning of the entry.';
  assert.ok(feedback.textContent.startsWith(message));
  host.clientWidth=root.clientWidth=360;h.notifyResize();h.paint();
  assert.ok(feedback.textContent.startsWith(message));
  next.onclick();const row=h.handles.at(-1).firstRow;
  assert.ok(row>0);assert.ok(!feedback.textContent.includes(message));
  // The pane disappears and reappears with the same article still selected.
  host.clientWidth=root.clientWidth=0;h.notifyResize();h.paint();
  assert.equal(h.entry.dataset.nativeArticle,'error');h.notifyResize();
  assert.equal(h.attempts.length,2);
  host.clientWidth=root.clientWidth=360;h.notifyResize();
  assert.equal(h.entry.dataset.nativeArticle,'native');assert.equal(h.attempts.at(-1).row,row);
  assert.ok(!feedback.textContent.includes(message));assert.match(feedback.textContent,/Rows 5–8 of 10/);
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[origin,target]);
});

bounded('a late bindings load cannot mount over a newer search result', async () => {
  let start, finish;
  const started = new Promise(resolve => { start = resolve; });
  const release = new Promise(resolve => { finish = resolve; });
  let first = true;
  const h = harness({load: async wasm => {
    if (first) { first = false; start(); await release; }
    return wasm;
  }});
  const old = h.openHit();
  try {
    await started;
    assert.equal(h.entry.dataset.nativeArticle, 'pending');
    await h.openHit(target);
    assert.equal(h.entry.dataset.nativeArticle, 'native');
  } finally { finish(); await old; }
  assert.deepEqual(h.attempts.map(m => m.entry.title), [target]);
  assert.equal(h.entry.querySelector('h1').textContent, target);
  assert.equal(h.entry.dataset.nativeArticle, 'native');
  assert.deepEqual(h.handles.map(handle => handle.freed), [0]);
  await h.requestSearch();
  assert.equal(h.handles[0].freed, 1);
  assert.deepEqual(h.legacy, []);
});

function latch() {
  let resolve;
  const promise = new Promise(yes => { resolve = yes; });
  return {promise,resolve};
}

function pagingControls(h) {
  const previous = control(h.entry,'Previous page'), next = control(h.entry,'Next page');
  const pager = next.parentNode, feedback = h.entry.descendants().find(n=>n.getAttribute('role')==='status');
  assert.equal(previous.parentNode,pager); assert.equal(pager.getAttribute('aria-label'),'Article pages');
  assert.equal(feedback.getAttribute('aria-atomic'),'true');
  return {pager,previous,next,feedback};
}
function resize(h,host,height) { host.clientHeight=height; h.notifyResize(); h.paint(); }

bounded('complete-range pager: only verified complete success suppresses controls and row notice', async () => {
  const loading=latch(), ready=latch(); let refuse=true;
  const h=harness({capacity:(_,height)=>height>=240?10:6, load:async wasm=>{
    loading.resolve(); await ready.promise; return wasm;
  }, beforeTurn:row=>{if(row===6&&refuse){refuse=false;throw Error('turn refused');}}});
  const opening=h.openHit();
  await loading.promise;
  const {pager,previous,next,feedback}=pagingControls(h);
  assert.equal(pager.hidden,true); assert.equal(feedback.textContent,'Opening native article…');
  ready.resolve(); await opening;
  const host=h.handles[0].host;
  const view=(hidden,back,forward,message)=>{
    assert.equal(pager.hidden,hidden); assert.equal(previous.disabled,back); assert.equal(next.disabled,forward);
    assert.equal(feedback.textContent,message); assert.notEqual(feedback.hidden,true);
    assert.equal(feedback.style.margin, message ? '' : '0');
  };
  view(true,true,true,'');
  resize(h,host,150); view(false,true,false,'Rows 1–6 of 10.');
  const old=host.firstChild; next.onclick();
  assert.equal(h.entry.dataset.nativeArticle,'page-error'); assert.equal(host.firstChild,old);
  view(false,true,false,'Native page unavailable: turn refused. Still showing rows 1–6 of 10.');
  next.onclick(); view(false,false,true,'Rows 7–10 of 10.');
  assert.notEqual(host.firstChild,old);
  resize(h,host,240); view(false,false,true,'Rows 7–10 of 10.'); // capacity fits; current range does not
  previous.onclick(); view(false,false,true,'Rows 3–10 of 10.');
  let moves=0;
  h.document.activeElement=previous;
  h.entry.focus=opts=>{assert.deepEqual(opts,{preventScroll:true});moves++;h.document.activeElement=h.entry;};
  previous.onclick(); view(true,true,true,''); assert.equal(moves,1); assert.equal(h.document.activeElement,h.entry);
  resize(h,host,150); h.document.activeElement=control(h.entry,'Bookmark');
  resize(h,host,240); view(true,true,true,''); assert.equal(moves,1);
});

for (const origin of ['pager','article','toolbar','moved during release'])
  bounded('native size refusal preserves keyboard ownership: '+origin,async()=>{
    const h=harness(); await h.openHit();
    const handle=h.handles[0], {next,pager,feedback}=pagingControls(h);
    const toolbar=control(h.entry,'Bookmark');
    const focused=origin==='toolbar'?toolbar:origin==='pager'?next:handle.host.firstChild;
    h.document.activeElement=focused;
    const free=handle.free.bind(handle);
    handle.free=()=>{
      free();
      if(origin==='moved during release') h.document.activeElement=toolbar;
      else if(origin==='article') h.document.activeElement=h.document.body; // browser drops removed focus
    };
    const handoffs=[];
    h.entry.focus=opts=>{handoffs.push(opts);h.document.activeElement=h.entry;};
    resize(h,handle.host,0);
    assert.equal(h.entry.dataset.nativeArticle,'error');
    assert.equal(handle.freed,1);
    assert.ok(handle.host.hidden && pager.hidden);
    assert.match(feedback.textContent,/visible, nonempty page area/);
    const returnToEntry=origin==='pager'||origin==='article';
    assert.ok(h.document.activeElement===(returnToEntry?h.entry:toolbar),origin);
    assert.deepEqual(handoffs,returnToEntry?[{preventScroll:true}]:[]);
  });

bounded('native size refusal cannot report or reclaim focus after release navigates away',async()=>{
  const h=harness(); await h.openHit();
  const handle=h.handles[0];
  h.document.activeElement=pagingControls(h).next;
  const free=handle.free.bind(handle);
  let left;
  handle.free=()=>{free(); left=h.requestSearch();};
  h.entry.focus=()=>assert.fail('retired article reclaimed focus');
  resize(h,handle.host,0);
  await left;
  assert.equal(handle.freed,1); assert.ok(!handle.host.isConnected);
  assert.equal(h.entry.dataset.nativeArticle,undefined);
});

bounded('article pager keeps keyboard focus on the available return direction at both boundaries', async()=>{
  const h=harness({capacity:()=>6});
  await h.openHit();
  const {previous,next,feedback}=pagingControls(h);
  const moved=[];
  for(const el of [previous,next]) el.focus=opts=>{
    assert.deepEqual(opts,{preventScroll:true});
    assert.equal(el.disabled,false);
    moved.push(el);
    h.document.activeElement=el;
  };
  h.document.activeElement=next;
  next.onclick();
  assert.equal(feedback.textContent,'Rows 7–10 of 10.');
  assert.equal(h.document.activeElement,previous);
  previous.onclick();
  assert.equal(feedback.textContent,'Rows 1–6 of 10.');
  assert.equal(h.document.activeElement,next);
  const bookmark=control(h.entry,'Bookmark');
  h.document.activeElement=bookmark;
  next.onclick();
  assert.equal(h.document.activeElement,bookmark);
  assert.deepEqual(moved,[previous,next]);
});

bounded('article pager cannot disable the return control of a newer range after a focus handoff',async()=>{
  const h=harness({capacity:()=>6});
  await h.openHit();
  const {previous,next,feedback}=pagingControls(h);
  h.document.activeElement=next;
  previous.focus=()=>{
    h.document.activeElement=previous;
    previous.onclick();
  };
  next.focus=()=>{h.document.activeElement=next;};
  next.onclick();
  assert.equal(h.handles[0].firstRow,0);
  assert.equal(feedback.textContent,'Rows 1–6 of 10.');
  assert.equal(previous.disabled,true);
  assert.equal(next.disabled,false);
  assert.equal(h.document.activeElement,next);
});

bounded('complete-range pager: reentrant handoff cannot hide a newer partial page error', async () => {
  const h=harness({capacity:(_,height)=>height>=300?10:4,
    beforeTurn:row=>{if(row===4)throw Error('newer turn refused');}});
  await h.openHit();
  const {host}=h.handles[0], {pager,next,feedback}=pagingControls(h);
  h.document.activeElement=next;
  h.entry.focus=()=>{
    h.document.activeElement=h.entry;
    resize(h,host,240); next.onclick();
  };
  resize(h,host,300);
  assert.equal(h.entry.dataset.nativeArticle,'page-error');
  assert.equal(pager.hidden,false); assert.equal(next.disabled,false);
  assert.match(feedback.textContent,/newer turn refused/);
});

bounded('complete-range pager: a same-window ABA reflow gets no second publication from stale focus', async () => {
  const h=harness({capacity:(_,height)=>height>=300?10:4});
  await h.openHit();
  const {host}=h.handles[0], {pager,next,feedback}=pagingControls(h);
  let writes=0;
  h.entry.dataset=new Proxy(h.entry.dataset,{set(obj,k,v){
    if(k==='nativeArticle')writes++;return Reflect.set(obj,k,v);
  }});
  h.document.activeElement=next;
  h.entry.focus=()=>{
    h.document.activeElement=h.entry;
    resize(h,host,240); resize(h,host,300); // same owner, bounds, range and pixels as the outer publication
  };
  resize(h,host,300);
  assert.equal(writes,2); assert.equal(pager.hidden,true); assert.equal(feedback.textContent,'');
});

bounded('complete-range pager: failed reflow re-exposes the live error', async () => {
  const bad=harness({capacity:(_,height)=>height===240?10:0});await bad.openHit();
  const f=pagingControls(bad).feedback; assert.equal(f.textContent,'');
  resize(bad,bad.handles[0].host,239);
  assert.equal(bad.entry.dataset.nativeArticle,'error'); assert.match(f.textContent,/Invalid native article row window/);
  assert.notEqual(f.hidden,true); assert.equal(f.style.margin,'');
});


bounded('legacy accepted removal refreshes shared data without replacing the later Search editor', async () => {
  const published=latch(),release=latch();
  const h=harness({native:false,holdRemove:()=>{published.resolve();return release.promise;}});
  await h.openDictionaries();
  const deleting=control(h.panel,'Remove supplemental').onclick();
  await published.promise;
  try {
    await h.requestSearch();
    const query=control(h.panel,'Find a word'),raw=" \uFEFFuninstalled-control ";
    query.value=raw;await query.oninput();
    assert.equal(h.requests.findLast(request=>request.type==='search').args.query,raw.slice(1,-1));
    assert.equal(h.status.textContent,'Add a dictionary in Settings.');
    const lists=h.requests.filter(request=>request.type==='list').length;
    release.resolve();await deleting;
    assert.equal(h.requests.filter(request=>request.type==='list').length,lists+1);
    assert.equal(control(h.panel,'Find a word'),query);assert.equal(query.isConnected,true);
    assert.equal(query.value,raw);assert.equal(h.status.textContent,'Add a dictionary in Settings.');
    assert.deepEqual(h.requests.filter(request=>request.type==='remove').map(request=>request.args.id),[dict.id]);
  } finally {release.resolve();await deleting;}
});


bounded('legacy file choice retains its original picker and visit across real route changes', async()=>{
  const h=harness({native:false});await h.openDictionaries();
  const old=h.document.getElementById('file'),changed=old.onchange;
  await h.requestSearch();
  const query=control(h.panel,'Find a word'),raw=" \uFEFFuninstalled-control ";
  query.value=raw;await query.oninput();
  old.files=[{name:'retired-choice'}];changed({currentTarget:old});
  assert.equal(control(h.panel,'Find a word'),query);assert.equal(query.value,raw);
  assert.equal(h.requests.some(request=>request.type==='import'),false);
  await h.openDictionaries();
  const current=h.document.getElementById('file');
  assert.notEqual(current,old);assert.equal(current.isConnected,true);assert.equal(old.isConnected,false);
  assert.equal(old.onchange,null);current.files=[{name:'new-choice'}];current.value='fresh selection';
  changed({currentTarget:old});
  assert.equal(h.requests.some(request=>request.type==='import'),false);
  assert.equal(current.value,'fresh selection');assert.equal(current.files[0].name,'new-choice');
});


async function catalogue(h){
  await h.openDictionaries();control(h.panel,'Catalogue URL').value='https://catalogue.example/list';
  await control(h.panel,'Add list').onclick();await control(h.panel,'Refresh lists').onclick();
  return control(h.panel,'Download Controlled offer');
}
const catalogueRow='https://catalogue.example/controlled.wikblb\tControlled offer\t3\t'+'ab'.repeat(32);
const downloaded=()=>({ok:true,headers:{get:()=> '3'},blob:async()=>new Blob(['abc'])});

bounded('legacy retired catalogue download cannot submit from the later raw Search field',async()=>{
  const arrived=latch(),release=latch();
  const h=harness({native:false,fetchSource:async url=>{
    if(url==='https://catalogue.example/list')return {ok:true,text:async()=>catalogueRow};
    assert.equal(url,'https://catalogue.example/controlled.wikblb');arrived.resolve();await release.promise;return downloaded();
  }});
  const action=await catalogue(h),done=action.onclick();await arrived.promise;
  try {
    await h.requestSearch();const query=control(h.panel,'Find a word'),raw=" \uFEFFcatalogue-query ";
    query.value=raw;await query.oninput();const status=h.status.textContent;
    release.resolve();await done;
    assert.equal(h.requests.some(r=>r.type==='import'),false);
    assert.equal(control(h.panel,'Find a word'),query);assert.equal(query.isConnected,true);
    assert.equal(query.value,raw);assert.equal(h.status.textContent,status);
  } finally {release.resolve();await done;}
});

bounded('legacy accepted catalogue import refreshes without replacing a later Search editor',async()=>{
  const arrived=latch(),release=latch();
  const h=harness({native:false,fetchSource:async url=>url==='https://catalogue.example/list'
    ? {ok:true,text:async()=>catalogueRow}:downloaded(),holdImport:async args=>{
      assert.equal(args.file.name,'controlled.wikblb');assert.equal(args.sha256,'ab'.repeat(32));
      assert.equal(await args.file.text(),'abc');arrived.resolve();await release.promise;return 'modeled-owner';
    }});
  const action=await catalogue(h),done=action.onclick();await arrived.promise;
  try {
    await h.requestSearch();const query=control(h.panel,'Find a word'),raw=" \uFEFFcatalogue-query ";
    query.value=raw;await query.oninput();const status=h.status.textContent;
    const lists=h.requests.filter(r=>r.type==='list').length;release.resolve();await done;
    assert.equal(h.requests.filter(r=>r.type==='list').length,lists+1);
    assert.equal(h.requests.filter(r=>r.type==='import').length,1);
    assert.equal(control(h.panel,'Find a word'),query);assert.equal(query.isConnected,true);
    assert.equal(query.value,raw);assert.equal(h.status.textContent,status);
  } finally {release.resolve();await done;}
});


bounded('legacy search owner: retired input cannot replace a fresh raw query or issue work', async () => {
  const h = harness({native:false});
  await h.requestSearch();
  const old = control(h.panel, 'Find a word'), input = old.oninput;
  old.value = origin; await input();
  await h.requestSearch();
  const current = control(h.panel, 'Find a word'), raw = " \uFEFF's-Gravenhage ";
  assert.notEqual(current, old); assert.equal(old.isConnected, false);
  current.value = raw; await current.oninput();
  assert.equal(h.requests.findLast(r => r.type === 'search').args.query, raw.slice(1, -1));
  assert.equal(h.status.textContent, 'No matches.');
  const before = h.requests.length, shown = h.panel.textContent;
  old.value = target; await input();
  assert.equal(h.requests.length, before, 'retired input must not post a search');
  assert.equal(h.panel.textContent, shown); assert.equal(h.status.textContent, 'No matches.');
  assert.equal(control(h.panel, 'Find a word'), current); assert.equal(current.value, raw);
  current.value = origin; await current.oninput();
  assert.equal(h.requests.length, before + 1);
  await control(h.panel, 'Open ' + origin).onclick();
  assert.equal(h.entry.querySelector('h1').textContent, origin);
});

bounded('legacy search owner: a replaced occurrence cannot open even on the same Search visit', async () => {
  const h = harness({native:false}); await h.requestSearch();
  const input = control(h.panel, 'Find a word');
  input.value = origin; await input.oninput();
  const old = control(h.panel, 'Open ' + origin);
  // The new page has the SAME caption and record. Equality is not row ownership.
  await input.oninput();
  const current = control(h.panel, 'Open ' + origin);
  assert.notEqual(old, current); assert.equal(old.isConnected, false);
  const before = h.requests.length;
  await old.onclick();
  assert.equal(h.requests.length, before, 'retired result must not post a read or save');
  assert.equal(control(h.panel, 'Find a word'), input); assert.equal(input.value, origin);
  await current.onclick();
  assert.deepEqual(h.requests.filter(r => r.type === 'read').map(r => r.args.title), [origin]);
  assert.equal(h.entry.querySelector('h1').textContent, origin);
});

for (const reject of [false, true]) {
  bounded('legacy search owner: late prior-visit ' + (reject ? 'failure' : 'success') + ' cannot announce on return', async () => {
    const evaluated = latch(), release = latch(); let held = false;
    const h = harness({native:false, holdSearch:async (args, value) => {
      if (args.query !== origin || held) return;
      held = true;
      assert.equal(value.hits.some(hit => hit.title === origin), true);
      evaluated.resolve(); await release.promise;
      if (reject) throw Error('retired search failure');
    }});
    await h.requestSearch();
    const old = control(h.panel, 'Find a word'); old.value = origin;
    const pending = old.oninput(); await evaluated.promise;
    try {
      await h.requestSearch();
      const current = control(h.panel, 'Find a word'), raw = " \uFEFFmissing ";
      assert.notEqual(current, old); current.value = raw; await current.oninput();
      const shown = h.panel.textContent, count = h.requests.length;
      assert.equal(h.status.textContent, 'No matches.');
      release.resolve(); await pending;
      assert.equal(h.requests.length, count); assert.equal(h.panel.textContent, shown);
      assert.equal(h.status.textContent, 'No matches.');
      assert.equal(control(h.panel, 'Find a word'), current); assert.equal(current.value, raw);
    } finally { release.resolve(); await pending; }
  });
}


for (const retired of [true, false]) {
  bounded('legacy search read owner: ' + (retired ? 'retired input cannot cancel the current read' : 'the live raw editor still cancels an obsolete read'), async () => {
    const evaluated = latch(), release = latch();
    const h = harness({native:false, holdRead:async (hit, entry) => {
      assert.equal(hit.title, origin); assert.equal(entry.title, origin);
      evaluated.resolve(); await release.promise;
    }});
    await h.requestSearch();
    const old = control(h.panel, 'Find a word');
    if (retired) await h.requestSearch();
    const current = control(h.panel, 'Find a word');
    current.value = origin; await current.oninput();
    const opening = control(h.panel, 'Open ' + origin).onclick();
    await evaluated.promise;
    try {
      const input = retired ? old : current, raw = " \uFEFFmissing ";
      const before = h.requests.length;
      input.value = raw; await input.oninput();
      assert.equal(h.requests.length, before + (retired ? 0 : 1));
      release.resolve(); await opening;
      assert.deepEqual(h.requests.filter(r => r.type === 'read').map(r => r.args.title), [origin]);
      if (retired) {
        assert.equal(h.entry.querySelector('h1').textContent, origin);
        assert.equal(h.legacy.length, 1);
      } else {
        assert.equal(control(h.panel, 'Find a word'), current);
        assert.equal(current.value, raw); assert.equal(h.status.textContent, 'No matches.');
        assert.equal(h.requests.findLast(r => r.type === 'search').args.query, raw.slice(1, -1));
        assert.equal(h.legacy.length, 0); assert.equal(h.entry.children.length, 0);
        assert.equal(h.requests.some(r => r.type === 'saveState'), false);
      }
    } finally { release.resolve(); await opening; }
  });
}


for (const which of ['history', 'saved']) {
  async function populated() {
    const h = harness({native:false}); await h.openHit();
    if (which === 'saved') await control(h.entry, 'Bookmark').onclick();
    await h.requestWordList(which);
    return h;
  }
  bounded('legacy word-list owner: retired ' + which + ' Open cannot displace Search', async () => {
    const h = await populated(), old = control(h.panel, 'Open ' + origin);
    await h.requestSearch();
    const input = control(h.panel, 'Find a word'), raw = " \uFEFFmissing ";
    input.value = raw; await input.oninput();
    assert.equal(old.isConnected, false);
    const before = h.requests.length, timers = h.deferredTimers;
    await old.onclick();
    assert.equal(h.requests.length, before, 'retired list row must not read/save');
    assert.equal(h.deferredTimers, timers);
    assert.equal(control(h.panel, 'Find a word'), input); assert.equal(input.value, raw);
    assert.equal(h.status.textContent, 'No matches.');
    await h.requestWordList(which);
    await control(h.panel, 'Open ' + origin).onclick();
    assert.equal(h.entry.querySelector('h1').textContent, origin);
    assert.equal(h.requests.filter(r => r.type === 'read').length, 2);
  });
  bounded('legacy word-list owner: retired ' + which + ' Remove cannot consume a replacement row', async () => {
    const h = await populated(), old = control(h.panel, 'Remove ' + origin);
    await h.requestWordList(which); // same route, caption, owner and record key
    const current = control(h.panel, 'Remove ' + origin);
    assert.notEqual(old, current); assert.equal(old.isConnected, false);
    const before = h.requests.length, timers = h.deferredTimers;
    await old.onclick();
    assert.equal(h.requests.length, before);
    assert.equal(h.deferredTimers, timers, 'retired removal must not schedule persistence');
    assert.equal(control(h.panel, 'Remove ' + origin), current);
    control(h.panel, 'Open ' + origin);
    await current.onclick();
    assert.equal(h.requests.length, before + 1);
    assert.equal(h.requests.at(-1).type, 'saveState');
    assert.deepEqual(Array.from(h.requests.at(-1).args[which]), []);
    assert.equal(h.panel.querySelectorAll('.word-row').length, 0);
    assert.match(h.panel.textContent, which === 'history' ? /Words you open will appear here/ : /Bookmark a word to keep it here/);
  });
}


function preference(h, label) {
  const rows = h.panel.querySelectorAll('label').filter(row => row.textContent === label);
  assert.equal(rows.length, 1, label);
  const inputs = rows[0].querySelectorAll('input'); assert.equal(inputs.length, 1);
  return inputs[0]; // source label ownership, not a computed accessibility name
}

bounded('legacy settings owner: a retired toggle cannot change the replacement preference', async () => {
  const h = harness({native:false}); await h.requestSettings();
  const old = preference(h, 'Pronunciation'); assert.equal(old.checked, true);
  await h.requestSettings(); const current = preference(h, 'Pronunciation');
  assert.notEqual(old, current); assert.equal(old.isConnected, false);
  const timers = h.deferredTimers; old.checked = false; old.onchange();
  assert.equal(h.deferredTimers, timers, 'retired toggle must not schedule persistence');
  assert.equal(preference(h, 'Pronunciation'), current); assert.equal(current.checked, true);
  await h.requestSettings(); const fresh = preference(h, 'Pronunciation');
  assert.equal(fresh.checked, true); fresh.checked = false; fresh.onchange();
  assert.equal(h.deferredTimers, timers + 1);
  await h.requestSettings(); assert.equal(preference(h, 'Pronunciation').checked, false);
});

for (const [label, inputValue, initialValue, display] of [
  ['Questions per round', '17', 10, '17'],
  ['Remember words', '0', Math.log1p(100) / Math.log1p(100000), 'Off'],
]) {
  bounded('legacy settings owner: retired ' + label + ' callbacks cannot edit state or output', async () => {
    const h = harness({native:false}); await h.requestSettings();
    const old = control(h.panel, label), output = old.parentNode.querySelector('output');
    const oldLabel = output.textContent; await h.requestSearch();
    const query = control(h.panel, 'Find a word'), raw = " \uFEFFsettings-query ";
    query.value = raw; await query.oninput();
    const timers = h.deferredTimers; old.value = inputValue; old.oninput(); old.onchange();
    assert.equal(h.deferredTimers, timers, 'retired range must not schedule persistence');
    assert.equal(output.textContent, oldLabel);
    assert.equal(control(h.panel, 'Find a word'), query); assert.equal(query.value, raw);
    assert.equal(h.status.textContent, 'No matches.');
    await h.requestSettings(); const current = control(h.panel, label);
    assert.equal(Number(current.value), initialValue); current.value = inputValue;
    current.oninput(); assert.equal(current.parentNode.querySelector('output').textContent, display);
    current.onchange(); assert.equal(h.deferredTimers, timers + 1);
    await h.requestSettings(); assert.equal(Number(control(h.panel, label).value), Number(inputValue));
  });
}

for (const [oldChoice, initialChoice, freshChoice] of [['dark', 'system', 'light'], ['saved', 'all', 'history']]) {
  bounded('legacy settings owner: retired ' + oldChoice + ' segment cannot change or reenter Settings', async () => {
    const h = harness({native:false}); await h.requestSettings();
    const old = control(h.panel, oldChoice); await h.requestSearch();
    const query = control(h.panel, 'Find a word'), raw = " \uFEFFsettings-query ";
    query.value = raw; await query.oninput(); const timers = h.deferredTimers;
    await old.onclick();
    assert.equal(h.deferredTimers, timers, 'retired segment must not schedule persistence');
    assert.equal(control(h.panel, 'Find a word'), query); assert.equal(query.value, raw);
    assert.equal(h.status.textContent, 'No matches.');
    assert.equal(h.document.documentElement.dataset.theme, undefined);
    await h.requestSettings(); assert.equal(control(h.panel, initialChoice).getAttribute('aria-pressed'), 'true');
    await control(h.panel, freshChoice).onclick();
    assert.equal(control(h.panel, freshChoice).getAttribute('aria-pressed'), 'true');
    assert.equal(h.deferredTimers, timers + 1);
    if (freshChoice === 'light') assert.equal(h.document.documentElement.dataset.theme, 'light');
  });
}

bounded('legacy settings owner: retired Clear history leaves the actual reading history intact', async () => {
  const h = harness({native:false}); await h.openHit(); await h.requestSettings();
  const old = control(h.panel, 'Clear history'); await h.requestSearch();
  const query = control(h.panel, 'Find a word'), raw = " \uFEFFsettings-query ";
  query.value = raw; await query.oninput(); const timers = h.deferredTimers;
  await old.onclick();
  assert.equal(h.deferredTimers, timers, 'retired clear must not schedule persistence');
  assert.equal(control(h.panel, 'Find a word'), query); assert.equal(query.value, raw);
  assert.equal(h.status.textContent, 'No matches.');
  await h.requestWordList('history'); control(h.panel, 'Open ' + origin);
  await h.requestSettings(); await control(h.panel, 'Clear history').onclick();
  assert.equal(h.status.textContent, 'History cleared.'); assert.equal(h.deferredTimers, timers + 1);
  await h.requestWordList('history'); assert.equal(h.panel.querySelectorAll('.word-row').length, 0);
});

for (const failure of [false, true]) {
  bounded('legacy settings owner: cache command checks admission but preserves accepted ' + (failure ? 'failure' : 'success'), async () => {
    const entered = latch(), release = latch(); let calls = 0;
    const h = harness({native:false, clearCachedMedia:async () => {
      calls++; entered.resolve(); await release.promise;
      if (failure) throw Error('accepted cache clear failed');
    }});
    await h.requestSettings(); const old = control(h.panel, 'Clear cached media');
    await h.requestSearch(); const declined = old.onclick();
    if (calls) release.resolve(); // Let the bad preimage settle; never leak a held port.
    await declined; assert.equal(calls, 0, 'retired cache command must not be submitted');
    await h.requestSettings(); const accepted = control(h.panel, 'Clear cached media').onclick();
    await entered.promise;
    try {
      await h.requestSearch(); const query = control(h.panel, 'Find a word'), raw = " \uFEFFcache-query ";
      query.value = raw; await query.oninput();
      release.resolve(); await accepted;
      assert.equal(calls, 1); assert.equal(control(h.panel, 'Find a word'), query); assert.equal(query.value, raw);
      assert.equal(h.status.textContent, failure ? 'accepted cache clear failed' : 'No matches.');
    } finally {release.resolve(); await accepted;}
  });
}

async function practice(h, mode='Cards') {
  await h.requestSettings(); await control(h.panel, 'history').onclick();
  await h.openHit(); // Populate history by the original supplemental record/read path.
  await h.requestLearn();
  if(mode!=='Cards')await control(h.panel, mode).onclick();
  assert.equal(h.deferredTimers, 0); // Original article open flushed the preference save.
}
function practiceAnswer(h, mode) {
  if(mode==='Cards')return control(h.panel, 'Got it');
  if(mode==='Quiz')return control(h.panel, origin);
  control(h.panel, 'Your answer').value=origin;
  return control(h.panel, 'Check');
}
async function revealCard(h) {
  const card=h.panel.querySelector('.flashcard'); assert.ok(card);
  await card.onclick(); assert.equal(card.getAttribute('aria-expanded'),'true');
  return card;
}

bounded('Scramble scores the literal Afrikaans redirect spelling, not the distinct target', async () => {
  const name='afwiktionary-20261001-aliases.wikblb.xz', title="\uFEFF's-Gravenhage", target="'s-Gravenhage";
  const data=await readFile(new URL('../../../../android/app/src/androidTest/assets/af-aliases.wikblb.xz',import.meta.url));
  assert.equal(createHash('sha256').update(data).digest('hex'),'06f33dd2749511ea03cac4efe3814590cfbb91415ce66aa613007302ce993845');
  const source=await openSource(new Blob([data]),name),member={source,id:name,name,...await buildIndex(source)};
  const h=harness({native:false,dictionaryInputs:[member]});
  await h.requestSettings();await control(h.panel,'history').onclick();await h.openHit(title);
  assert.equal(h.replies.at(-1).redirect.target_title,target);
  await h.requestLearn();await control(h.panel,'Scramble').onclick();
  for(const [answer,expected] of [[title,'Correct.'],[target,'Answer: '+title]]) {
    assert.equal(h.panel.querySelector('h2').textContent,"egahnevarG-s'\uFEFF");
    control(h.panel,'Your answer').value=answer;
    await control(h.panel,'Check').onclick();
    assert.ok(h.panel.querySelectorAll('p').some(p=>p.textContent===expected),JSON.stringify(expected));
    await control(h.panel,'Next').onclick();
  }
  await h.openHit(title); // Flush the in-memory save through the actual route.
  const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
  assert.deepEqual(Object.keys(scores),[JSON.stringify([name,name,'1\t'+title])]);
  assert.equal(Object.values(scores)[0].right,1);assert.equal(Object.values(scores)[0].wrong,1);
});

bounded('legacy learn owner: retired mode cannot reclaim Search', async () => {
  const h=harness({native:false}); await practice(h);
  const old=control(h.panel,'Scramble'); await h.requestSearch();
  const input=control(h.panel,'Find a word'),raw=' \uFEFFlearn-miss ';
  input.value=raw;await input.oninput();const before=h.requests.length;
  await old.onclick();
  assert.equal(h.requests.length,before,'retired mode must not start a read');
  assert.equal(control(h.panel,'Find a word'),input);assert.equal(input.value,raw);
  assert.equal(h.status.textContent,'No matches.');
  await h.requestLearn();await control(h.panel,'Scramble').onclick();
  control(h.panel,'Your answer');
});

bounded('legacy learn owner: retired flip cannot change its detached card', async () => {
  const h=harness({native:false});await practice(h);
  const old=h.panel.querySelector('.flashcard'),name=old.getAttribute('aria-label');
  await h.requestLearn();const current=h.panel.querySelector('.flashcard');
  assert.notEqual(old,current);assert.equal(old.isConnected,false);
  await old.onclick();assert.equal(old.getAttribute('aria-expanded'),'false');
  assert.equal(old.getAttribute('aria-label'),name);await revealCard(h);
  assert.equal(h.panel.querySelector('.flashcard'),current);
});

bounded('legacy learn owner: retired Read cannot open the same retained hit', async () => {
  const h=harness({native:false});await practice(h);await revealCard(h);
  const old=control(h.panel,'Read');await h.requestSearch();
  const input=control(h.panel,'Find a word'),before=h.requests.length;
  await old.onclick();assert.equal(h.requests.length,before,'retired Read must not read/save');
  assert.equal(control(h.panel,'Find a word'),input);
  await h.requestLearn();await revealCard(h);await control(h.panel,'Read').onclick();
  assert.equal(h.entry.querySelector('h1').textContent,origin);
});

for(const mode of ['Cards','Quiz','Scramble']) {
  bounded('legacy learn owner: retired '+mode+' answer cannot score a replacement visit',async()=>{
    const h=harness({native:false});await practice(h,mode);
    if(mode==='Cards')await revealCard(h);
    const old=practiceAnswer(h,mode);await h.requestLearn();
    const current=practiceAnswer(h,mode),before=h.requests.length;
    assert.notEqual(old,current);assert.equal(old.isConnected,false);
    await old.onclick();assert.equal(h.deferredTimers,0,'retired answer must not score/save');
    assert.equal(h.requests.length,before);assert.equal(practiceAnswer(h,mode),current);
    if(mode==='Cards')await revealCard(h);
    await current.onclick();assert.equal(h.deferredTimers,1);
    if(mode!=='Cards')assert.match(h.panel.textContent,/Correct\./);
  });
  bounded('legacy learn owner: retired '+mode+' advance cannot replace a new round',async()=>{
    const h=harness({native:false});await practice(h,mode);
    if(mode==='Cards')await revealCard(h);
    const answered=practiceAnswer(h,mode);await answered.onclick();
    const old=mode==='Cards'?answered:control(h.panel,'Next');
    if(mode!=='Cards')await old.onclick();
    assert.equal(old.isConnected,false);
    const current=practiceAnswer(h,mode),before=h.requests.length;
    await old.onclick();assert.equal(h.requests.length,before,'retired advance must not read');
    assert.equal(practiceAnswer(h,mode),current);
    if(mode==='Cards')await revealCard(h);
    await current.onclick();if(mode!=='Cards')await control(h.panel,'Next').onclick();
    assert.equal(h.requests.length,before+1,'current advance reads exactly once');
  });
}

for(const failure of [false,true]) {
  bounded('legacy learn owner: accepted Cards advance cannot overwrite later Search on '+(failure?'failure':'success'),async()=>{
    const entered=latch(),release=latch();let hold=false;
    const h=harness({native:false,holdRead:async()=>{if(!hold)return;entered.resolve();await release.promise;if(failure)throw Error('retired next-card failure');}});
    await practice(h);await revealCard(h);hold=true;
    const answer=control(h.panel,'Got it'),pending=answer.onclick();await entered.promise;
    try{
      assert.equal(h.deferredTimers,1);const before=h.requests.length;
      await answer.onclick();assert.equal(h.requests.length,before,'pending answer cannot duplicate');
      await h.requestSearch();const input=control(h.panel,'Find a word'),raw=' \uFEFFlearn-miss ';
      input.value=raw;await input.oninput();release.resolve();await pending;
      assert.equal(control(h.panel,'Find a word'),input);assert.equal(input.value,raw);
      assert.equal(h.status.textContent,'No matches.');hold=false;
      await h.openHit();const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
      assert.equal(Object.keys(scores).length,1);
      assert.equal(Object.values(scores)[0].right,1);assert.equal(Object.values(scores)[0].wrong,0);
    }finally{release.resolve();await pending;}
  });
}

bounded('legacy learn owner: current Cards failure retries once without rescoring',async()=>{
  const failed=latch(),retryEntered=latch(),release=latch();let reads=0,hold=false;
  const h=harness({native:false,holdRead:async()=>{
    if(!hold)return;
    if(++reads===1){failed.resolve();throw Error('current next-card failure');}
    retryEntered.resolve();await release.promise;
  }});
  await practice(h);const card=await revealCard(h);hold=true;
  await control(h.panel,'Got it').onclick();await failed.promise;
  assert.equal(h.panel.querySelector('.flashcard'),card);
  assert.equal(h.status.textContent,'current next-card failure');
  const retry=control(h.panel,'Retry next card');assert.equal(retry.hidden,false);
  const pending=retry.onclick();await retryEntered.promise;
  try{
    await retry.onclick();await control(h.panel,'Again').onclick();
    assert.equal(reads,2,'retry/pending duplicate cannot issue another read');
    release.resolve();await pending;
    assert.notEqual(h.panel.querySelector('.flashcard'),card);assert.equal(h.status.textContent,'');
    hold=false;await h.openHit();const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
    assert.equal(Object.keys(scores).length,1);assert.equal(Object.values(scores)[0].right,1);assert.equal(Object.values(scores)[0].wrong,0);
  }finally{release.resolve();await pending;}
});

for(const mode of ['Quiz','Scramble'])for(const failure of [false,true]) {
  bounded('legacy learn advance: '+mode+' admits one pending Next and recovers from '+(failure?'failure':'success'),async()=>{
    const entered=latch(),release=latch();let hold=false,reads=0;
    const h=harness({native:false,holdRead:async()=>{
      if(!hold)return;
      const first=++reads===1;entered.resolve();await release.promise;
      if(first&&failure)throw Error('current challenge read failed');
    }});
    await practice(h,mode);await practiceAnswer(h,mode).onclick();
    const old=control(h.panel,'Next');hold=true;
    const submitted=h.requests.filter(r=>r.type==='read').length;
    const pending=old.onclick();await entered.promise;const duplicate=old.onclick();
    try{
      assert.equal(h.requests.filter(r=>r.type==='read').length,submitted+1,'one mounted Next must not submit concurrent reads');
      release.resolve();await Promise.all([pending,duplicate]);
      if(failure){
        assert.equal(control(h.panel,'Next'),old);assert.equal(h.status.textContent,'current challenge read failed');
        await old.onclick();assert.equal(reads,2,'current failed Next can retry once');
      }
      assert.equal(old.isConnected,false);
      assert.equal(h.status.textContent,'','accepted retry clears the current read error');
      const before=reads;await practiceAnswer(h,mode).onclick();await control(h.panel,'Next').onclick();
      assert.equal(reads,before+1,'new question still advances');
      hold=false;await h.openHit();const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
      assert.equal(Object.keys(scores).length,1);assert.equal(Object.values(scores)[0].right,2);assert.equal(Object.values(scores)[0].wrong,0);
    }finally{release.resolve();await Promise.all([pending,duplicate]);}
  });
}

for(const failure of [false,true]) {
  bounded('legacy learn advance: a new mode stays live while old Next ends in '+(failure?'failure':'success'),async()=>{
    const entered=latch(),release=latch();let hold=false,reads=0;
    const h=harness({native:false,holdRead:async()=>{
      if(!hold||++reads!==1)return;
      entered.resolve();await release.promise;if(failure)throw Error('retired challenge read failed');
    }});
    await practice(h,'Quiz');await practiceAnswer(h,'Quiz').onclick();hold=true;
    const pending=control(h.panel,'Next').onclick();await entered.promise;
    try{
      await control(h.panel,'Scramble').onclick();const input=control(h.panel,'Your answer');
      assert.equal(reads,2,'busy old visit cannot block the new mode');
      input.value=' \uFEFFunsubmitted ';release.resolve();await pending;
      assert.equal(control(h.panel,'Your answer'),input);assert.equal(input.value,' \uFEFFunsubmitted ');
      assert.equal(h.status.textContent,'');
      await practiceAnswer(h,'Scramble').onclick();await control(h.panel,'Next').onclick();
      assert.equal(reads,3);hold=false;await h.openHit();
      const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
      assert.equal(Object.keys(scores).length,1);assert.equal(Object.values(scores)[0].right,2);assert.equal(Object.values(scores)[0].wrong,0);
    }finally{release.resolve();await pending;}
  });
}

for(const title of [origin,target]) {
  bounded('legacy article owner: retired Bookmark cannot modify '+(title===origin?'a same-hit replacement':'another record'),async()=>{
    const h=harness({native:false});await h.openHit();const old=control(h.entry,'Bookmark');
    await h.openHit(title);const current=control(h.entry,'Bookmark');
    assert.notEqual(old,current);assert.equal(old.isConnected,false);
    const before=h.requests.length;await old.onclick();
    assert.equal(h.requests.length,before,'retired article must not save the current hit');
    assert.equal(old.getAttribute('aria-pressed'),'false');assert.equal(current.getAttribute('aria-pressed'),'false');
    assert.equal(h.entry.querySelector('h1').textContent,title);
    await current.onclick();assert.equal(current.getAttribute('aria-pressed'),'true');
    const saved=h.requests.findLast(r=>r.type==='saveState').args.saved;
    assert.equal(saved.length,1);assert.equal(saved[0].title,title);
    assert.equal(saved[0].dictionary,dict.id);assert.equal(saved[0].context,dict.id);
    await h.requestWordList('saved');control(h.panel,'Open '+title);
  });
}

bounded('legacy article owner: retired offline pronunciation cannot overwrite raw Search feedback',async()=>{
  const h=harness({native:false});await h.openHit();
  assert.ok(!h.replies[0].language_code||h.replies[0].language_code==='und');
  const old=control(h.entry,'Pronounce word offline');await h.requestSearch();
  const input=control(h.panel,'Find a word'),raw=' \uFEFFarticle-miss ';
  input.value=raw;await input.oninput();const before=h.requests.length;
  await old.onclick();assert.equal(h.requests.length,before);
  assert.equal(control(h.panel,'Find a word'),input);assert.equal(input.value,raw);
  assert.equal(h.status.textContent,'No matches.');
  await h.openHit();await control(h.entry,'Pronounce word offline').onclick();
  assert.equal(h.status.textContent,'No language is identified for offline pronunciation.');
});

for(const failure of [false,true]) {
  bounded('legacy article owner: accepted bookmark '+(failure?'failure rolls back':'success commits')+' after navigation',async()=>{
    const entered=latch(),release=latch(),writes=[];let hold=false;
    const h=harness({native:false,holdSave:async state=>{
      if(!hold)return;
      writes.push(state.saved.map(hit=>[hit.dictionary,hit.context,hit.title]));
      entered.resolve();await release.promise;if(failure)throw Error('accepted bookmark save failed');
    }});
    await h.openHit();const old=control(h.entry,'Bookmark');hold=true;
    const accepted=old.onclick();await entered.promise;
    try{
      assert.equal(old.getAttribute('aria-disabled'),'true');
      const before=h.requests.length;await old.onclick();assert.equal(h.requests.length,before,'one accepted bookmark write only');
      await h.requestSearch();const input=control(h.panel,'Find a word'),raw=' \uFEFFbookmark-miss ';
      input.value=raw;await input.oninput();release.resolve();await accepted;
      assert.equal(control(h.panel,'Find a word'),input);assert.equal(input.value,raw);
      assert.equal(h.status.textContent,failure?'accepted bookmark save failed':'No matches.');
      assert.equal(writes.length,1);assert.equal(JSON.stringify(writes[0]),JSON.stringify([[dict.id,dict.id,origin]]));
      hold=false;await h.requestWordList('saved');
      if(failure)assert.equal(h.panel.querySelectorAll('.word-row').length,0);
      else control(h.panel,'Open '+origin);
    }finally{release.resolve();await accepted;}
  });
}

// Original production-challenges.browser recipe: identical authenticated
// supplemental bytes under test-local en/fr names. No real installation/UUID.
function quizTwins() {
  return ['en','fr'].map(edition=>({...dict,id:'quiz-'+edition,name:edition+'wiktionary-20250101-supplemental.wikblb'}));
}
const quizDetail=hit=>'supplemental · '+hit.source_edition.slice(0,-10)+'.wiktionary.org';
async function savedQuiz(titles) {
  const h=harness({native:false,dictionaryInputs:quizTwins()});
  await h.requestSettings();await control(h.panel,'saved').onclick();
  const saved=[];
  for(const title of titles)for(const edition of ['en','fr']) {
    await h.openHit(title,edition);saved.push(h.requests.findLast(r=>r.type==='read').args);
    await control(h.entry,'Bookmark').onclick();
  }
  assert.equal(new Set(saved.map(key)).size,titles.length*2);
  await h.requestLearn();await control(h.panel,'Quiz').onclick();
  return {h,saved};
}
function quizChoices(h) {
  return h.panel.querySelector('.practice').querySelectorAll('button').filter(b=>b.getAttribute('aria-label')!=='Next');
}
function inspectQuiz(h,saved) {
  const hit=h.requests.findLast(r=>r.type==='read').args,choices=quizChoices(h);
  assert.ok(saved.some(value=>key(value)===key(hit)),'question is an original saved hit');
  assert.equal(choices.length,saved.length);
  const actual=choices.map(b=>{
    const detail=b.querySelector('.challenge-option-detail');assert.ok(detail,'visible option source');
    assert.equal(detail.getAttribute('aria-hidden'),'true'); // Attribute contract, not computed AX/speech.
    assert.equal(b.getAttribute('aria-description'),detail.textContent);
    assert.equal(b.getAttribute('dir'),'auto');
    return [b.getAttribute('aria-label'),detail.textContent];
  }).sort();
  assert.deepEqual(actual,saved.map(hit=>[hit.title,quizDetail(hit)]).sort());
  const provenance=h.panel.querySelector('.challenge-question-detail');
  assert.ok(provenance,'same-title question needs its own visible source');
  assert.equal(provenance.textContent,quizDetail(hit));
  return {hit,choices};
}

bounded('legacy quiz identity: original same-title twins are distinguishable and score exact hits once',async()=>{
  const {h,saved}=await savedQuiz([origin]),expected=new Map();let retired,previous;
  for(let turn=0;turn<2;turn++) {
    const {hit,choices}=inspectQuiz(h,saved);
    if(previous)assert.notEqual(key(hit),previous,'avoid repeating the exact previous hit');
    if(retired){const before=h.requests.length;await retired.onclick();assert.equal(h.requests.length,before);assert.equal(h.panel.querySelectorAll('.challenge-question-detail').length,1);}
    const correct=turn===1,chosen=choices.find(b=>(b.getAttribute('aria-description')===quizDetail(hit))===correct);
    assert.ok(chosen);await chosen.onclick();await chosen.onclick();
    const message=correct?'Correct.':'Answer: '+hit.title+' ('+quizDetail(hit)+')';
    const paragraphs=h.panel.querySelector('.practice').querySelectorAll('p').filter(p=>p.textContent===message);
    assert.equal(paragraphs.length,1,'feedback identifies the correct occurrence and publishes once');
    expected.set(key(hit),{right:correct?1:0,wrong:correct?0:1});
    previous=key(hit);retired=chosen;await control(h.panel,'Next').onclick();
  }
  await h.openHit(origin,'en');const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
  assert.deepEqual(JSON.parse(JSON.stringify(scores)),Object.fromEntries(expected));
});

bounded('legacy quiz identity: four original saved occurrences keep literal titles and visible sources',async()=>{
  const {h,saved}=await savedQuiz([origin,target]);const {hit,choices}=inspectQuiz(h,saved);
  const correct=choices.filter(b=>b.getAttribute('aria-label')===hit.title&&b.getAttribute('aria-description')===quizDetail(hit));
  assert.equal(correct.length,1);await correct[0].onclick();
  assert.equal(h.panel.querySelector('.practice').querySelectorAll('p').filter(p=>p.textContent==='Correct.').length,1);
  await h.openHit(origin,'en');const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
  assert.deepEqual(JSON.parse(JSON.stringify(scores)),{[key(hit)]:{right:1,wrong:0}});
});

async function sameOriginQuiz(titles) {
  // Two test-local acquisition dates for the SAME original bytes. These are
  // modeled duplicate-visible-origin saved entries, not captured editions.
  const members=['20250101','20250102'].map((date,index)=>({...dict,id:'quiz-date-'+index,name:'enwiktionary-'+date+'-supplemental.wikblb'}));
  const h=harness({native:false,dictionaryInputs:members}),saved=[];
  await h.requestSettings();await control(h.panel,'saved').onclick();
  for(const title of titles)for(let index=0;index<2;index++){
    await h.requestSearch();const input=control(h.panel,'Find a word');input.value=title;await input.oninput();
    const buttons=h.panel.querySelectorAll('.word').filter(b=>b.getAttribute('aria-label')==='Open '+title);
    assert.equal(buttons.length,2);await buttons[index].onclick(); // Actual published control, never a fabricated hit dispatch.
    saved.push(h.requests.findLast(r=>r.type==='read').args);
    await control(h.entry,'Bookmark').onclick();
  }
  assert.equal(new Set(saved.map(key)).size,titles.length*2);
  await h.requestLearn();await control(h.panel,'Quiz').onclick();return {h,saved};
}

bounded('legacy quiz collision: identical visible origins retain the actual question identity',async()=>{
  const {h,saved}=await sameOriginQuiz([origin]),expected={};let previous;
  for(let turn=0;turn<2;turn++){
    const hit=h.requests.findLast(r=>r.type==='read').args,choices=quizChoices(h);
    assert.ok(saved.some(candidate=>key(candidate)===key(hit)));
    if(previous)assert.notEqual(key(hit),previous);
    assert.equal(choices.length,1,'no indistinguishable alternative from another raw identity');
    assert.equal(choices[0].getAttribute('aria-label'),origin);
    assert.equal(choices[0].getAttribute('aria-description'),'supplemental · en.wiktionary.org');
    assert.equal(h.panel.querySelector('.challenge-question-detail'),null,'no invented distinction between dates');
    await choices[0].onclick();await choices[0].onclick();
    assert.equal(h.panel.querySelector('.practice').querySelectorAll('p').filter(p=>p.textContent==='Correct.').length,1);
    expected[key(hit)]={right:1,wrong:0};previous=key(hit);await control(h.panel,'Next').onclick();
  }
  // Use a real current result action to flush the accepted score state.
  await h.requestSearch();const input=control(h.panel,'Find a word');input.value=origin;await input.oninput();
  await h.panel.querySelector('.word').onclick();
  const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
  assert.deepEqual(JSON.parse(JSON.stringify(scores)),expected);assert.equal(Object.keys(scores).length,2);
});

bounded('legacy quiz collision: distinct literal titles survive duplicate-origin exclusion',async()=>{
  const {h,saved}=await sameOriginQuiz([origin,target]);const hit=h.requests.findLast(r=>r.type==='read').args,choices=quizChoices(h);
  assert.ok(saved.some(candidate=>key(candidate)===key(hit)));assert.equal(choices.length,2);
  assert.deepEqual(choices.map(b=>b.getAttribute('aria-label')).sort(),[origin,target].sort());
  for(const b of choices)assert.equal(b.getAttribute('aria-description'),'supplemental · en.wiktionary.org');
  assert.equal(h.panel.querySelector('.challenge-question-detail'),null);
  await choices.find(b=>b.getAttribute('aria-label')!==hit.title).onclick();
  assert.equal(h.panel.querySelector('.practice').querySelectorAll('p').filter(p=>p.textContent==='Answer: '+hit.title).length,1);
  await h.requestSearch();const input=control(h.panel,'Find a word');input.value=origin;await input.oninput();await h.panel.querySelector('.word').onclick();
  const scores=h.requests.findLast(r=>r.type==='saveState').args.scores;
  assert.deepEqual(JSON.parse(JSON.stringify(scores)),{[key(hit)]:{right:0,wrong:1}});
});

let englishFixture;
function linkedEnglish() {
  return englishFixture??=(async()=>{
    const bytes=await readFile(new URL('../../../tests/fixtures/languages/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb',import.meta.url));
    assert.equal(bytes.length,262092);
    assert.equal(createHash('sha256').update(bytes).digest('hex'),'db3c875bf3f4415ccd2df7bf174bddbd8df188071f4e4c38df2aa28ddbb49fd4');
    const source=new RawSource(new Blob([bytes])),index=await buildIndex(source);
    assert.equal(index.rows.length,182);assert.equal(index.metadata.kind,'language');assert.equal(index.metadata.language,'English');
    assert.equal(index.rows.some(row=>row.title==='école'),false); // Original fixture's intentional missing link, no invented target.
    return {id:'original-english',name:'ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb',source,...index};
  })();
}
function ecoleLink(h,title) {
  assert.equal(h.status.textContent,'','original linked article rendered without a setup error');
  assert.equal(h.entry.querySelector('h1')?.textContent,title);
  const links=h.entry.querySelectorAll('a').filter(link=>link.href==='#%C3%A9cole');
  assert.equal(links.length,1);assert.equal(links[0].textContent,'école');
  assert.match(h.entry.textContent,/Enable online images in Settings\./);
  assert.match(h.entry.textContent,/Enable online audio in Settings\./);
  return links[0];
}
function followEcole(h,link) {
  const before=h.linkActions.length;
  const event=new Event('click',{cancelable:true});link.dispatchEvent(event);
  assert.equal(event.defaultPrevented,true,'actual renderer link handler received the event');
  assert.equal(h.linkActions.length,before+1,'actual app callback reached exactly once');return h.linkActions.at(-1);
}
const missingEnglishLink='Word is not installed in this dictionary.';

for(const destination of ['search','dog']) {
  bounded('legacy body link: retired cat link cannot affect '+destination,async()=>{
    const member=await linkedEnglish(),h=harness({native:false,dictionaryInputs:[member]});
    await h.openHit('cat');const old=ecoleLink(h,'cat');let input;
    if(destination==='search'){
      await h.requestSearch();input=control(h.panel,'Find a word');input.value=' \uFEFFlink-miss ';await input.oninput();
    }else await h.openHit('dog');
    assert.equal(old.isConnected,false);const before=h.requests.length;await followEcole(h,old);
    assert.equal(h.requests.length,before,'retired compiled link must not send an exact lookup');
    if(input){assert.equal(control(h.panel,'Find a word'),input);assert.equal(input.value,' \uFEFFlink-miss ');assert.equal(h.status.textContent,'No matches.');await h.openHit('dog');}
    const live=ecoleLink(h,'dog');await followEcole(h,live);assert.equal(h.status.textContent,missingEnglishLink);
    const lookup=h.requests.findLast(r=>r.type==='exact');assert.equal(lookup.args.title,'école');assert.equal(lookup.args.context,member.id);
    assert.equal(h.entry.querySelector('h1').textContent,'dog');
  });
}

bounded('legacy body link: retired link cannot cancel an admitted new article read',async()=>{
  const member=await linkedEnglish(),entered=latch(),release=latch();
  const h=harness({native:false,dictionaryInputs:[member],holdRead:async args=>{if(args.title==='dog'){entered.resolve();await release.promise;}}});
  await h.openHit('cat');const old=ecoleLink(h,'cat'),opening=h.openHit('dog');await entered.promise;
  try{
    const before=h.requests.length;await followEcole(h,old);assert.equal(h.requests.length,before);
    release.resolve();await opening;ecoleLink(h,'dog');
  }finally{release.resolve();await opening;}
});

for(const failure of [false,true]) {
  bounded('legacy body link: accepted lookup '+(failure?'failure':'miss')+' is silent after Search replacement',async()=>{
    const member=await linkedEnglish(),entered=latch(),release=latch();
    const h=harness({native:false,dictionaryInputs:[member],holdExact:async(args,value)=>{
      assert.equal(args.title,'école');assert.equal(value,null);entered.resolve();await release.promise;
      if(failure)throw Error('retired link lookup failed');
    }});
    await h.openHit('cat');const old=ecoleLink(h,'cat'),lookup=followEcole(h,old);await entered.promise;
    try{
      await h.requestSearch();const input=control(h.panel,'Find a word');input.value=' \uFEFFlink-miss ';await input.oninput();
      release.resolve();await lookup;assert.equal(control(h.panel,'Find a word'),input);assert.equal(input.value,' \uFEFFlink-miss ');
      assert.equal(h.status.textContent,'No matches.');assert.equal(h.requests.filter(r=>r.type==='exact').length,1);
    }finally{release.resolve();await lookup;}
  });
}

bounded('legacy body link: current link survives a failed lookup and repeated genuine misses',async()=>{
  const member=await linkedEnglish();let attempts=0;
  const h=harness({native:false,dictionaryInputs:[member],holdExact:async(args,value)=>{
    assert.equal(args.title,'école');assert.equal(value,null);if(++attempts===1)throw Error('current link lookup failed');
  }});
  await h.openHit('cat');const link=ecoleLink(h,'cat');
  for(const message of ['current link lookup failed',missingEnglishLink,missingEnglishLink]){
    // Await this exact app action, not equality with an old status string.
    const before=h.requests.filter(r=>r.type==='exact').length;
    await followEcole(h,link);assert.equal(h.status.textContent,message);
    assert.equal(h.requests.filter(r=>r.type==='exact').length,before+1);
    assert.equal(h.entry.querySelector('h1').textContent,'cat');assert.equal(link.isConnected,true);
  }
  assert.equal(attempts,3);
});

bounded('legacy body ownership: reattached old nodes cannot regain a same-title article',async()=>{
  const member=await linkedEnglish(),h=harness({native:false,dictionaryInputs:[member]});
  await h.openHit('cat');const old=ecoleLink(h,'cat'),actions=h.entry.querySelector('.word-actions'),oldValue=h.legacy.at(-1);
  await h.openHit('cat');const current=ecoleLink(h,'cat');
  assert.notEqual(h.legacy.at(-1),oldValue);assert.equal(h.legacy.at(-1).title,oldValue.title);
  h.entry.append(actions,old); // Deliberately hostile DOM reattachment, not a normal app/physical-input claim.
  try{
    assert.equal(actions.isConnected,true);assert.equal(old.isConnected,true);
    const before=h.requests.length;await followEcole(h,old);
    assert.equal(h.requests.length,before,'connectedness and equal title cannot restore the old decoded owner');
    assert.equal(h.status.textContent,'');assert.equal(current.isConnected,true);
  }finally{actions.remove();old.remove();}
  await followEcole(h,current);assert.equal(h.status.textContent,missingEnglishLink);
  assert.equal(h.requests.filter(r=>r.type==='exact').length,1);
});


const removals=h=>h.panel.querySelectorAll('button').filter(b=>b.getAttribute('aria-label')==='Remove supplemental');
const twoMembers=()=>[dict,{...dict,id:'second-local-owner',name:'second-control.wikblb'}]; // Same original bytes; test-local membership IDs, not a second corpus.
function chooseFile(h,name='controlled.wikblb'){
  const picker=h.document.getElementById('file');picker.files=[new File(['abc'],name)];picker.value=name;
  picker.onchange({currentTarget:picker});return picker;
}

bounded('legacy manager admission: repeated removal and chooser activation do not submit twice',async()=>{
  const entered=latch(),release=latch();
  const h=harness({native:false,holdRemove:()=>{entered.resolve();return release.promise;}});
  await h.openDictionaries();const remove=removals(h)[0],choose=control(h.panel,'Import dictionary'),picker=h.document.getElementById('file');let clicks=0;picker.click=()=>clicks++;
  const done=remove.onclick();await entered.promise;
  try{
    await remove.onclick();await choose.onclick();
    assert.equal(h.requests.filter(r=>r.type==='remove').length,1,'unresolved removal admitted twice');
    assert.equal(clicks,0,'busy manager reopened the chooser');
    assert.equal(remove.getAttribute('aria-disabled'),'true');assert.equal(choose.getAttribute('aria-disabled'),'true');
    release.resolve();await done;assert.equal(removals(h).length,0);
    const fresh=h.document.getElementById('file');fresh.click=()=>clicks++;
    await control(h.panel,'Import dictionary').onclick();assert.equal(clicks,1);
  }finally{release.resolve();await done;}
});

bounded('legacy manager admission: sibling rows share the pending gate but fresh rows remain actionable',async()=>{
  const entered=latch(),release=latch();let count=0;
  const h=harness({native:false,dictionaryInputs:twoMembers(),holdRemove:()=>{if(++count===1){entered.resolve();return release.promise;}}});
  await h.openDictionaries();const [first,second]=removals(h),done=first.onclick();await entered.promise;
  try{
    await second.onclick();assert.deepEqual(h.requests.filter(r=>r.type==='remove').map(r=>r.args.id),[dict.id]);
    release.resolve();await done;assert.equal(removals(h).length,1);
    await removals(h)[0].onclick();assert.deepEqual(h.requests.filter(r=>r.type==='remove').map(r=>r.args.id),[dict.id,'second-local-owner']);
    assert.equal(removals(h).length,0);
  }finally{release.resolve();await done;}
});

bounded('legacy manager admission: definite pre-commit failure unlocks only an explicit retry',async()=>{
  const entered=latch(),release=latch();let attempts=0;
  const h=harness({native:false,beforeRemove:async()=>{if(++attempts===1){entered.resolve();await release.promise;throw Error('controlled pre-commit removal failure');}}});
  await h.openDictionaries();const remove=removals(h)[0],choose=control(h.panel,'Import dictionary'),done=remove.onclick();await entered.promise;
  try{
    await remove.onclick();assert.equal(attempts,1,'pending removal was retried');
    release.resolve();await done;assert.equal(h.status.textContent,'controlled pre-commit removal failure');
    assert.equal(removals(h)[0],remove);assert.notEqual(remove.getAttribute('aria-disabled'),'true');assert.notEqual(choose.getAttribute('aria-disabled'),'true');
    assert.equal(attempts,1,'failure retried itself');
    await remove.onclick();assert.equal(attempts,2);assert.equal(removals(h).length,0);
    assert.equal(h.status.textContent,'');
  }finally{release.resolve();await done;}
});

bounded('legacy manager admission: an acknowledged removal stays gated through its list refresh',async()=>{
  const entered=latch(),release=latch();let lists=0;
  const h=harness({native:false,holdList:()=>{if(++lists===2){entered.resolve();return release.promise;}}});
  await h.openDictionaries();const remove=removals(h)[0],done=remove.onclick();await entered.promise;
  try{
    await remove.onclick();assert.equal(h.requests.filter(r=>r.type==='remove').length,1,'acknowledgement released admission before list publication');
    assert.equal(remove.getAttribute('aria-disabled'),'true');assert.equal(removals(h)[0],remove);
    release.resolve();await done;assert.equal(removals(h).length,0);assert.equal(lists,2);
  }finally{release.resolve();await done;}
});

bounded('legacy manager admission: file choice is single-shot until completion then a fresh visit can import',async()=>{
  const entered=latch(),release=latch();let imports=0;
  const h=harness({native:false,holdImport:async args=>{
    assert.equal(args.file.name,'controlled.wikblb');assert.equal(await args.file.text(),'abc');
    if(++imports===1){entered.resolve();await release.promise;}return 'modeled-import-owner';
  }});
  await h.openDictionaries();const picker=chooseFile(h);await entered.promise;const done=h.importActions[0];let clicks=0;picker.click=()=>clicks++;
  try{
    chooseFile(h);await removals(h)[0].onclick();await control(h.panel,'Import dictionary').onclick();
    assert.equal(h.requests.filter(r=>r.type==='import').length,1,'same visit admitted a second import');assert.equal(h.requests.filter(r=>r.type==='remove').length,0);
    assert.equal(clicks,0);assert.equal(picker.value,'');assert.equal(h.importActions.length,1);
    release.resolve();await done;assert.notEqual(h.document.getElementById('file'),picker);
    chooseFile(h);await h.importActions[1];assert.equal(imports,2);assert.equal(h.requests.filter(r=>r.type==='import').length,2);
  }finally{release.resolve();await Promise.allSettled(h.importActions);}
});

bounded('legacy manager admission: retired completion cannot unlock another visit pending removal',async()=>{
  const enteredA=latch(),releaseA=latch(),enteredB=latch(),releaseB=latch();let calls=0;
  const h=harness({native:false,dictionaryInputs:twoMembers(),holdRemove:()=>{if(++calls===1){enteredA.resolve();return releaseA.promise;}enteredB.resolve();return releaseB.promise;}});
  await h.openDictionaries();const old=removals(h)[0],doneA=old.onclick();await enteredA.promise;let doneB;
  try{
    await h.requestSearch();await h.openDictionaries();const current=removals(h)[0];doneB=current.onclick();await enteredB.promise;
    releaseA.resolve();await doneA;assert.equal(removals(h)[0],current);assert.equal(current.getAttribute('aria-disabled'),'true');
    await old.onclick();await current.onclick();assert.equal(h.requests.filter(r=>r.type==='remove').length,2);
    releaseB.resolve();await doneB;assert.equal(removals(h).length,0);
  }finally{releaseA.resolve();releaseB.resolve();await doneA;await doneB;}
});


bounded('legacy manager recovery: rejected file import releases the same picker for an explicit retry',async()=>{
  const entered=latch(),release=latch();let imports=0;
  const h=harness({native:false,holdImport:async args=>{
    assert.equal(args.file.name,'controlled.wikblb');
    if(++imports===1){entered.resolve();await release.promise;throw Error('controlled pre-commit import failure');}
    return 'modeled-import-owner';
  }});
  await h.openDictionaries();const picker=chooseFile(h),choose=control(h.panel,'Import dictionary');await entered.promise;
  const done=h.importActions[0];
  try{
    chooseFile(h);assert.equal(h.importActions.length,1);assert.equal(picker.value,'');
    release.resolve();await assert.rejects(done,/^Error: controlled pre-commit import failure$/);
    assert.equal(h.status.textContent,'controlled pre-commit import failure');
    assert.equal(h.document.getElementById('file'),picker);assert.equal(control(h.panel,'Import dictionary'),choose);
    assert.notEqual(choose.getAttribute('aria-disabled'),'true');assert.notEqual(removals(h)[0].getAttribute('aria-disabled'),'true');
    assert.equal(imports,1,'rejected import retried itself');
    chooseFile(h);await h.importActions[1];assert.equal(imports,2);assert.equal(h.status.textContent,'');
    assert.equal(h.requests.filter(r=>r.type==='import').length,2);assert.notEqual(h.document.getElementById('file'),picker);
  }finally{release.resolve();await Promise.allSettled(h.importActions);}
});


bounded('legacy catalogue admission: repeated download is refused before the first fetch completes',async()=>{
  const entered=latch(),release=latch();let downloads=0;
  const h=harness({native:false,fetchSource:async url=>{
    if(url==='https://catalogue.example/list')return {ok:true,text:async()=>catalogueRow};
    if(++downloads===1){entered.resolve();await release.promise;}return downloaded();
  },holdImport:async()=> 'model-catalogue-owner'});
  const download=await catalogue(h),done=download.onclick();await entered.promise;
  try{
    await download.onclick();assert.equal(downloads,1,'same offer started another fetch');
    assert.equal(h.requests.filter(r=>r.type==='import').length,0);assert.equal(download.getAttribute('aria-disabled'),'true');
    release.resolve();await done;assert.equal(h.requests.filter(r=>r.type==='import').length,1);
  }finally{release.resolve();await done;}
});

const secondOffer=catalogueRow.replaceAll('controlled.wikblb','second.wikblb').replace('Controlled offer','Second offer');
bounded('legacy catalogue admission: sibling offers cannot submit while one import is unresolved',async()=>{
  const entered=latch(),release=latch();let downloads=0,imports=0;
  const h=harness({native:false,fetchSource:async url=>{
    if(url==='https://catalogue.example/list')return {ok:true,text:async()=>catalogueRow+'\n'+secondOffer};
    downloads++;return downloaded();
  },holdImport:async()=>{if(++imports===1){entered.resolve();await release.promise;throw Error('controlled catalogue import rejection');}return 'model-catalogue-owner';}});
  const first=await catalogue(h),second=control(h.panel,'Download Second offer'),done=first.onclick();await entered.promise;
  try{
    await second.onclick();assert.equal(imports,1);assert.equal(downloads,1);assert.equal(second.getAttribute('aria-disabled'),'true');
    release.resolve();await done;assert.equal(h.status.textContent,'controlled catalogue import rejection');
    assert.equal(control(h.panel,'Download Second offer'),second);assert.notEqual(first.getAttribute('aria-disabled'),'true');assert.notEqual(second.getAttribute('aria-disabled'),'true');
    assert.equal(imports,1,'rejection retried itself');await second.onclick();assert.equal(imports,2);assert.equal(downloads,2);
  }finally{release.resolve();await done;}
});

bounded('legacy catalogue admission: current download failure permits only an explicit retry',async()=>{
  let downloads=0;
  const h=harness({native:false,fetchSource:async url=>{
    if(url==='https://catalogue.example/list')return {ok:true,text:async()=>catalogueRow};
    return ++downloads===1?{ok:false,status:503}:downloaded();
  },holdImport:async()=> 'model-catalogue-owner'});
  const button=await catalogue(h);await button.onclick();
  assert.equal(downloads,1);assert.equal(h.requests.filter(r=>r.type==='import').length,0);assert.equal(h.status.textContent,'Download failed (503)');
  assert.equal(control(h.panel,'Download Controlled offer'),button);assert.notEqual(button.getAttribute('aria-disabled'),'true');
  await button.onclick();assert.equal(downloads,2);assert.equal(h.requests.filter(r=>r.type==='import').length,1);assert.equal(h.status.textContent,'');
});

bounded('legacy catalogue admission: an old fetch completion cannot unlock the new refreshed result set',async()=>{
  const enteredA=latch(),releaseA=latch(),enteredB=latch(),releaseB=latch();let downloads=0;
  const h=harness({native:false,fetchSource:async url=>{
    if(url==='https://catalogue.example/list')return {ok:true,text:async()=>catalogueRow};
    if(++downloads===1){enteredA.resolve();await releaseA.promise;}else{enteredB.resolve();await releaseB.promise;}return downloaded();
  },holdImport:async()=> 'model-catalogue-owner'});
  const old=await catalogue(h),doneA=old.onclick();await enteredA.promise;let doneB;
  try{
    await control(h.panel,'Refresh lists').onclick();const current=control(h.panel,'Download Controlled offer');assert.notEqual(current,old);
    doneB=current.onclick();await enteredB.promise;releaseA.resolve();await doneA;
    assert.equal(current.getAttribute('aria-disabled'),'true');assert.equal(h.requests.filter(r=>r.type==='import').length,0);
    await old.onclick();await current.onclick();assert.equal(downloads,2);
    releaseB.resolve();await doneB;assert.equal(h.requests.filter(r=>r.type==='import').length,1);
  }finally{releaseA.resolve();releaseB.resolve();await doneA;await doneB;}
});

bounded('legacy catalogue admission: later source rows inherit the active result-set gate',async()=>{
  const listEntered=latch(),releaseList=latch(),importEntered=latch(),releaseImport=latch();let downloads=0;
  const h=harness({native:false,fetchSource:async url=>{
    if(url==='https://catalogue.example/list')return {ok:true,text:async()=>catalogueRow};
    if(url==='https://catalogue.example/later'){listEntered.resolve();await releaseList.promise;return {ok:true,text:async()=>secondOffer};}
    downloads++;return downloaded();
  },holdImport:async()=>{importEntered.resolve();await releaseImport.promise;return 'model-catalogue-owner';}});
  await catalogue(h);control(h.panel,'Catalogue URL').value='https://catalogue.example/later';await control(h.panel,'Add list').onclick();
  const refreshed=control(h.panel,'Refresh lists').onclick();await listEntered.promise;
  const first=control(h.panel,'Download Controlled offer'),done=first.onclick();await importEntered.promise;
  try{
    releaseList.resolve();await refreshed;const second=control(h.panel,'Download Second offer');
    assert.equal(second.getAttribute('aria-disabled'),'true');await second.onclick();assert.equal(downloads,1);
    releaseImport.resolve();await done;assert.equal(h.requests.filter(r=>r.type==='import').length,1);
  }finally{releaseList.resolve();releaseImport.resolve();await refreshed;await done;}
});


const savedSourceRow=(h,label)=>{
  const rows=h.panel.querySelectorAll('.word-row').filter(row=>row.querySelector('small')?.textContent===label);
  assert.equal(rows.length,1,'one removable saved source row: '+label);return rows[0];
};
const removeSavedSource=(h,label)=>control(savedSourceRow(h,label),'Remove source');
const savedCatalogue='https://catalogue.example/list';
function recoveredCatalogue(sources,fetchSource){return harness({native:false,storedState:{sources:Object.freeze(sources.slice())},fetchSource});}

bounded('saved catalogue recovery: invalid text stays removable and does not abort the manager',async()=>{
  const bad='not a catalogue URL',h=recoveredCatalogue([bad,savedCatalogue]);await h.ready;await h.openDictionaries();
  const input=control(h.panel,'Catalogue URL');assert.equal(input.isConnected,true);assert.equal(h.status.textContent,'');
  assert.equal(savedSourceRow(h,bad).querySelectorAll('a').length,0);
  assert.equal(savedSourceRow(h,savedCatalogue).querySelectorAll('a').length,1);
  assert.equal(h.requests.filter(r=>r.type==='state').length,1);assert.equal(h.requests.filter(r=>r.type==='saveState').length,0,'render rewrote stored sources');
  await removeSavedSource(h,bad).onclick();assert.equal(h.status.textContent,'');
  control(h.panel,'Catalogue URL');assert.equal(h.panel.querySelectorAll('small').some(n=>n.textContent===bad),false);
  await h.openHit();assert.deepEqual([...h.requests.findLast(r=>r.type==='saveState').args.sources],[savedCatalogue]);
});

bounded('saved catalogue recovery: unsupported or credentialed sources have no link and are not fetched',async()=>{
  const bad=['http://catalogue.example/list','https://name:secret@catalogue.example/list','<broken catalogue>'],fetched=[];
  const h=recoveredCatalogue([...bad,savedCatalogue],async url=>{fetched.push(url);return {ok:true,text:async()=>catalogueRow};});
  await h.ready;await h.openDictionaries();
  for(const label of bad){assert.equal(savedSourceRow(h,label).querySelectorAll('a').length,0);removeSavedSource(h,label);}
  await control(h.panel,'Refresh lists').onclick();assert.deepEqual(fetched,[savedCatalogue]);
  assert.equal(h.panel.querySelectorAll('small').filter(n=>n.textContent==='Invalid saved catalogue source').length,bad.length);
  control(h.panel,'Download Controlled offer');control(h.panel,'Catalogue URL');
  assert.equal(h.requests.some(r=>r.type==='import'||r.type==='remove'||r.type==='saveState'),false);
});

bounded('saved catalogue recovery: duplicate raw labels render once without rewriting stored data',async()=>{
  const raw='HTTPS://CATALOGUE.EXAMPLE:443/folder/../list',h=recoveredCatalogue([raw,raw]);
  await h.ready;await h.openDictionaries();const row=savedSourceRow(h,raw),link=row.querySelector('a');
  assert.ok(link);assert.equal(link.href,savedCatalogue);
  const input=control(h.panel,'Catalogue URL');input.value=savedCatalogue;await control(h.panel,'Add list').onclick();
  assert.equal(control(h.panel,'Catalogue URL'),input);assert.equal(input.value,savedCatalogue);
  assert.equal(h.status.textContent,'Catalogue source is already added.');
  assert.equal(h.requests.some(r=>r.type==='saveState'),false);
  await h.openHit();assert.deepEqual([...h.requests.findLast(r=>r.type==='saveState').args.sources],[raw,raw]);
  await h.openDictionaries();await removeSavedSource(h,raw).onclick();await h.openHit();
  assert.deepEqual([...h.requests.findLast(r=>r.type==='saveState').args.sources],[]);
});

bounded('saved catalogue recovery: canonical source is fetched while its raw caption stays unchanged',async()=>{
  const raw=' HTTPS://CATALOGUE.EXAMPLE:443/folder/../list ',fetched=[];
  const h=recoveredCatalogue([raw],async url=>{fetched.push(new URL(url).href);return {ok:true,text:async()=>catalogueRow};});
  await h.ready;await h.openDictionaries();assert.equal(new URL(savedSourceRow(h,raw).querySelector('a').href).href,savedCatalogue);
  await control(h.panel,'Refresh lists').onclick();assert.deepEqual(fetched,[savedCatalogue]);
  assert.equal(savedSourceRow(h,raw).querySelector('small').textContent,raw);control(h.panel,'Download Controlled offer');
  await h.openHit();assert.deepEqual([...h.requests.findLast(r=>r.type==='saveState').args.sources],[raw]);
});


bounded('saved catalogue write admission: duplicate queues no save while a distinct addition still works',async()=>{
  const raw='HTTPS://CATALOGUE.EXAMPLE:443/list',next=savedCatalogue+'-next',h=recoveredCatalogue([raw]);
  await h.ready;await h.openDictionaries();const input=control(h.panel,'Catalogue URL');assert.equal(h.deferredTimers,0);
  input.value=savedCatalogue;await control(h.panel,'Add list').onclick();
  assert.equal(h.status.textContent,'Catalogue source is already added.');assert.equal(control(h.panel,'Catalogue URL'),input);
  assert.equal(h.deferredTimers,0,'duplicate queued a delayed save');assert.equal(h.requests.some(r=>r.type==='saveState'),false);
  input.value=next;await control(h.panel,'Add list').onclick();assert.equal(h.deferredTimers,1);
  assert.notEqual(control(h.panel,'Catalogue URL'),input);savedSourceRow(h,raw);savedSourceRow(h,next);assert.equal(h.status.textContent,'');
  await h.openHit();assert.equal(h.deferredTimers,0);
  assert.deepEqual([...h.requests.findLast(r=>r.type==='saveState').args.sources],[raw,next]);
});


function startupState(){
  const hit=search(collections(dictionaries),origin).find(hit=>hit.title===origin);assert.ok(hit);
  return {sources:[savedCatalogue],settings:{historyLimit:20,quizLength:17},saved:[hit],history:[],scores:{[key(hit)]:{right:3,wrong:4}}};
}
async function refuseUninitializedActions(h,message){
  const before=h.requests.length;
  await h.requestRoute('search');
  // If the bug admits a real Search, follow its ordinary hit. This exposes
  // an actual app save of defaults, not a fabricated saveState invocation.
  if(h.panel.querySelector('h1')?.textContent==='Find a word')await h.openHit();
  for(const route of ['settings','history','saved','learn'])await h.requestRoute(route);
  assert.equal(h.requests.filter(r=>r.type==='saveState').length,0,'uninitialized app wrote stored data');
  assert.equal(h.requests.length,before,'blocked dock action issued work');
  assert.equal(h.panel.children.length,0,'startup published an actionable view');
  assert.equal(h.status.textContent,message);
}
async function assertLoadedState(h,stored){
  await h.openHit();const saved=h.requests.findLast(r=>r.type==='saveState')?.args;assert.ok(saved);
  assert.deepEqual([...saved.sources],stored.sources);assert.equal(saved.settings.quizLength,17);
  assert.equal(saved.saved.length,1);assert.equal(key(saved.saved[0]),key(stored.saved[0]));
  assert.deepEqual(saved.scores,stored.scores);assert.equal(h.status.textContent,'');
}
for(const native of [false,true]){
  const mode=native?'native port':'legacy';
  bounded('startup admission: '+mode+' refuses actions until the saved-state receipt is adopted',async()=>{
    const entered=latch(),release=latch(),stored=startupState();
    const h=harness({native,storedState:stored,holdState:()=>{entered.resolve();return release.promise;}});await entered.promise;
    try{
      await refuseUninitializedActions(h,'Loading saved state…');
      assert.deepEqual(h.requests.map(r=>r.type),['state']);
      release.resolve();await h.ready;await assertLoadedState(h,stored);
      assert.equal(h.requests.filter(r=>r.type==='state').length,1);
    }finally{release.resolve();await h.ready;}
  });
  bounded('startup admission: '+mode+' refuses actions after a rejected saved-state read without replay',async()=>{
    const stored=startupState(),failure='controlled saved-state read failure';
    const h=harness({native,storedState:stored,holdState:()=>{throw Error(failure);}});await h.ready;
    await refuseUninitializedActions(h,'Startup failed. Reload before making changes. '+failure);
    assert.deepEqual(h.requests.map(r=>r.type),['state']);
    // Separate newly created app instance models explicit reload, not retry
    // or mutation replay on the failed connection.
    const fresh=harness({native,storedState:stored});await fresh.ready;await assertLoadedState(fresh,stored);
    assert.equal(h.requests.length,1);
  });
  bounded('startup admission: '+mode+' waits for the initial dictionary list before publishing views',async()=>{
    const entered=latch(),release=latch(),stored=startupState();let lists=0;
    const h=harness({native,storedState:stored,holdList:()=>{if(++lists===1){entered.resolve();return release.promise;}}});await entered.promise;
    try{
      await refuseUninitializedActions(h,'Loading dictionaries…');assert.deepEqual(h.requests.map(r=>r.type),['state','list']);
      release.resolve();await h.ready;await assertLoadedState(h,stored);assert.equal(lists,1);
    }finally{release.resolve();await h.ready;}
  });
  bounded('startup admission: '+mode+' preserves loaded state when the initial list fails',async()=>{
    const stored=startupState(),failure='controlled initial-list failure';
    const h=harness({native,storedState:stored,holdList:()=>{throw Error(failure);}});await h.ready;
    await refuseUninitializedActions(h,'Startup failed. Reload before making changes. '+failure);
    assert.deepEqual(h.requests.map(r=>r.type),['state','list']);
    assert.deepEqual(stored.sources,[savedCatalogue]);assert.equal(stored.settings.quizLength,17);
  });
}


const appearanceState=darkMode=>({settings:{darkMode},sources:[],saved:[],history:[],scores:{}});
const appearanceRaw=" \uFEFFappearance-query \u0301 ";
async function appearanceSearch(h,native){
  await h.requestSearch();const query=native?h.searchPort:control(h.panel,'Find a word');
  if(native)await query.onQuery(appearanceRaw);else{query.value=appearanceRaw;await query.oninput();}
  return {query,children:h.panel.children.slice(),hits:native?query.hits:undefined,
    calls:h.requests.length,timers:h.deferredTimers,status:h.status.textContent};
}
function sameAppearanceSearch(h,native,before){
  assert.equal(native?h.searchPort:control(h.panel,'Find a word'),before.query);
  if(native)assert.equal(h.searchPort.hits,before.hits);else assert.equal(before.query.value,appearanceRaw);
  assert.equal(h.panel.children.length,before.children.length);
  h.panel.children.forEach((child,i)=>assert.equal(child,before.children[i]));
  assert.equal(h.requests.length,before.calls);assert.equal(h.deferredTimers,before.timers);
  assert.equal(h.status.textContent,before.status);
}
for(const native of [false,true]){
  const mode=native?'native source port':'legacy tree';
  bounded('system appearance: '+mode+' follows live changes without replacing Search or writing preferences',async()=>{
    const h=harness({native,storedState:appearanceState('system')});await h.ready;
    assert.equal(h.document.documentElement.dataset.theme,'light');
    const before=await appearanceSearch(h,native),writes=h.themeWrites.length;
    for(const dark of [true,false,true]){
      h.systemAppearance(dark);assert.equal(h.document.documentElement.dataset.theme,dark?'dark':'light');
      sameAppearanceSearch(h,native,before);
    }
    assert.deepEqual(h.themeWrites.slice(writes),['dark','light','dark']);
    assert.equal(h.mediaListeners.length,1);assert.equal(h.mediaQueries.length,1);
    await h.openHit();assert.equal(h.requests.findLast(r=>r.type==='saveState').args.settings.darkMode,'system');
  });
  for(const choice of ['light','dark'])bounded('system appearance: '+mode+' keeps explicit '+choice+' independent of OS changes',async()=>{
    const h=harness({native,storedState:appearanceState(choice),systemDark:choice==='light'});await h.ready;
    assert.equal(h.document.documentElement.dataset.theme,choice);
    const before=await appearanceSearch(h,native),writes=h.themeWrites.length;
    for(const dark of [false,true,false]){h.systemAppearance(dark);assert.equal(h.document.documentElement.dataset.theme,choice);sameAppearanceSearch(h,native,before);}
    assert.equal(h.themeWrites.length,writes,'Explicit choice should not republish the same theme on an OS event');
    await h.openHit();assert.equal(h.requests.findLast(r=>r.type==='saveState').args.settings.darkMode,choice);
  });
}
bounded('system appearance: ordinary preference switches reuse one listener and resume the current OS choice',async()=>{
  const h=harness({native:false,storedState:appearanceState('light')});await h.ready;
  h.systemAppearance(true);assert.equal(h.document.documentElement.dataset.theme,'light');
  await h.requestSettings();await control(h.panel,'system').onclick();assert.equal(h.document.documentElement.dataset.theme,'dark');
  const before=await appearanceSearch(h,false);
  h.systemAppearance(false);assert.equal(h.document.documentElement.dataset.theme,'light');sameAppearanceSearch(h,false,before);
  await h.requestSettings();await control(h.panel,'dark').onclick();assert.equal(h.document.documentElement.dataset.theme,'dark');
  const writes=h.themeWrites.length;h.systemAppearance(true);h.systemAppearance(false);assert.equal(h.themeWrites.length,writes);
  await control(h.panel,'system').onclick();assert.equal(h.document.documentElement.dataset.theme,'light');
  const current=control(h.panel,'system'),timers=h.deferredTimers;
  h.systemAppearance(true);assert.equal(h.document.documentElement.dataset.theme,'dark');
  assert.equal(control(h.panel,'system'),current);assert.equal(current.getAttribute('aria-pressed'),'true');assert.equal(h.deferredTimers,timers);
  assert.equal(h.mediaListeners.length,1);assert.equal(h.mediaQueries.length,1);
  await h.openHit();assert.equal(h.requests.findLast(r=>r.type==='saveState').args.settings.darkMode,'system');
});


bounded('original source anchor route: typed result opens the original America record and retires its owner',async()=>{
  const root=new URL('../../testdata/sr-america/',import.meta.url),digest=value=>createHash('sha256').update(value).digest('hex');
  const oracleBytes=await readFile(new URL('oracle.json',root));
  assert.equal(digest(oracleBytes),'3e9c48824d398b177a3ba037f32a4ce4b10f20ed6e6eeae0d207bd33063c1a8a');
  const oracle=JSON.parse(oracleBytes),raw=await readFile(new URL(oracle.candidate.file,root));
  assert.equal(digest(raw),oracle.candidate.file_sha256);
  const source=new RawSource(new Blob([raw])),index=await buildIndex(source);
  const member={id:'original-america-test-owner',name:oracle.candidate.filename,source,...index};
  // Real adapter event listeners, controlled native query/result handles.
  // Event leaves below model native eligibility, not browser hit testing or focus.
  const actions=[],queries=[],results=[];
  const h=harness({dictionaryInputs:[member],searchBinder(host,callbacks){
    const wasm={mountSearchQuery(actual){
      assert.equal(actual,host);const input=host.ownerDocument.createElement('input');host.append(input);queries.push(input);
      return {valueForInput:event=>event.leaf===input&&input.parentNode===host?input.value:undefined,
        focus(){},free(){input.remove();}};
    },mountSearchResults(actual,hits,labels){
      assert.equal(actual,host);assert.equal(labels.length,hits.length);
      const rows=hits.map(()=>host.ownerDocument.createElement('button'));host.append(...rows);results.push(rows);
      return {containsFocus:()=>false,hitForClick(event){const i=rows.indexOf(event.leaf);return i<0||rows[i].parentNode!==host?undefined:hits[i];},
        free(){for(const row of rows)row.remove();}};
    }};
    return bindSearch(wasm,host,{onQuery:value=>actions.push(callbacks.onQuery(value)),onHit:hit=>actions.push(callbacks.onHit(hit))});
  }});
  const deliver=(type,leaf)=>h.panel.dispatchEvent(Object.assign(new Event(type),{leaf}));
  await h.requestSearch();const editor=h.searchPort,input=queries.at(-1);
  input.value='  america  ';deliver('input',input);assert.equal(actions.length,1);await actions[0];
  assert.equal(input.value,'  america  ');assert.equal(queries.length,1);
  assert.equal(h.searchPort,editor);
  assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['','america']);
  const expected={dictionary:member.id,context:member.id,raw_key:'America',title:'America',
    language:'Енглески',kind:'language',source_edition:'srwiktionary'};
  assert.deepEqual(editor.hits,[expected]);assert.equal(h.status.textContent,'');
  const selected=editor.hits[0],row=results.at(-1)[0];deliver('click',row);assert.equal(actions.length,2);await actions[1];
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args),[selected]);
  assert.equal(h.replies.length,1);assert.equal(h.attempts.length,1);
  const received=h.replies[0],forwarded=h.attempts[0].entry;
  assert.deepEqual(forwarded,received);
  assert.deepEqual([received.source_title,received.title,received.language,received.navigation_context],
    ['America','America','Енглески',member.id]);
  for(const [id,owner] of Object.entries(oracle.owners)){
    const block=owner.path.reduce((value,key)=>value[key],forwarded);
    assert.deepEqual([block.kind,block.anchor,block.anchor_fallback],[owner.kind,id,'']);
  }
  assert.equal(h.entry.querySelector('h1').textContent,'America');
  assert.equal(h.entry.dataset.nativeArticle,'native'); // Controlled bridge report, not a real native renderer.
  assert.deepEqual(h.legacy,[]);
  const saved=h.requests.find(r=>r.type==='saveState').args.history;
  assert.equal(saved.length,1);for(const [field,value] of Object.entries(expected))assert.equal(saved[0][field],value);
  await h.requestSearch();const next=h.searchPort,requests=h.requests.length;
  assert.notEqual(next,editor);assert.equal(h.handles[0].freed,1);
  deliver('input',input);deliver('click',row);
  assert.equal(actions.length,2,'Retired native leaves cannot pass the replacement adapter');
  assert.equal(h.requests.length,requests);assert.equal(h.searchPort,next);
  assert.notEqual(queries.at(-1),input);assert.equal(input.isConnected,false);assert.equal(row.isConnected,false);
});


for(const remove of [false,true])for(const failure of [false,true]){
  bounded('bookmark rollback: Saved reconciles '+(remove?'removal':'addition')+' '+(failure?'failure':'success')+' without another write',async()=>{
    const entered=latch(),release=latch();let hold=false,writes=0;
    const h=harness({native:false,holdSave:async()=>{
      if(!hold)return;writes++;entered.resolve();await release.promise;
      if(failure)throw Error('bookmark storage rejected');
    }});
    await h.openHit();if(remove)await control(h.entry,'Bookmark').onclick();
    hold=true;const pending=control(h.entry,'Bookmark').onclick();await entered.promise;
    try{
      await h.requestWordList('saved');
      const rows=()=>h.panel.querySelectorAll('.word-row'),before=rows(),requests=h.requests.length;
      assert.equal(before.length,remove?0:1,'Saved is mounted during the accepted write');
      release.resolve();await pending;
      assert.equal(h.panel.querySelector('h1').textContent,'Saved');
      assert.equal(h.requests.length,requests,'Settlement must not read or replay the write');
      assert.equal(writes,1);
      assert.equal(rows().length,(failure?remove:!remove)?1:0,'Saved must match the settled in-memory membership');
      if(rows().length)control(h.panel,'Open '+origin);
      else assert.match(h.panel.textContent,/Bookmark a word to keep it here\./);
      assert.equal(h.status.textContent,failure?'bookmark storage rejected':'');
      if(!failure)assert.deepEqual(rows(),before,'A successful write does not remount Saved');
      if(failure&&!remove){
        const old=before[0].querySelector('.word');await old.onclick();
        assert.equal(h.requests.length,requests,'The withdrawn optimistic row is no longer actionable');
      }
      hold=false;
      if(rows().length){await control(h.panel,'Open '+origin).onclick();assert.equal(h.entry.querySelector('h1').textContent,origin);}
    }finally{release.resolve();await pending;}
  });
}

bounded('bookmark rollback: a later explicit removal is not undone by the rejected earlier addition',async()=>{
  const entered=latch(),release=latch();let hold=false;
  const h=harness({native:false,holdSave:async()=>{if(hold){hold=false;entered.resolve();await release.promise;throw Error('earlier addition failed');}}});
  await h.openHit();hold=true;const pending=control(h.entry,'Bookmark').onclick();await entered.promise;
  try{
    await h.requestWordList('saved');await control(h.panel,'Remove '+origin).onclick();
    const heading=h.panel.querySelector('h1'),requests=h.requests.length;
    assert.equal(h.panel.querySelectorAll('.word-row').length,0);
    release.resolve();await pending;
    assert.equal(h.panel.querySelector('h1'),heading,'A later user-owned state is not rolled back or remounted');
    assert.equal(h.panel.querySelectorAll('.word-row').length,0);
    assert.equal(h.requests.length,requests);assert.equal(h.status.textContent,'earlier addition failed');
  }finally{release.resolve();await pending;}
});


bounded('bookmark rollback: reconciling Saved does not cancel an already admitted record read',async()=>{
  const saveEntered=latch(),saveRelease=latch(),readEntered=latch(),readRelease=latch();let hold=false;
  const h=harness({native:false,holdSave:async()=>{
    if(hold){saveEntered.resolve();await saveRelease.promise;throw Error('bookmark storage rejected');}
  },holdRead:async()=>{if(hold){readEntered.resolve();await readRelease.promise;}}});
  await h.openHit();hold=true;const pending=control(h.entry,'Bookmark').onclick();await saveEntered.promise;
  let opening;
  try{
    await h.requestWordList('saved');opening=control(h.panel,'Open '+origin).onclick();await readEntered.promise;
    const reads=h.requests.filter(r=>r.type==='read').length;
    saveRelease.resolve();await pending;
    assert.equal(h.panel.querySelectorAll('.word-row').length,0);
    hold=false;readRelease.resolve();await opening;
    assert.equal(h.entry.querySelector('h1').textContent,origin,'The admitted read remains current after list reconciliation');
    assert.equal(h.requests.filter(r=>r.type==='read').length,reads);
    assert.equal(control(h.entry,'Bookmark').getAttribute('aria-pressed'),'false');
  }finally{saveRelease.resolve();readRelease.resolve();await pending;await opening;}
});


function savedListPort(load=async()=>{}, controls=false){
  const mounted=[],actions=[],focusTargets=[];
  const wasm={mountWordList(host,which,hits,sources){
    assert.ok(which==='saved'||controls&&which==='history');assert.equal(sources.length,hits.length);
    const removals=[];
    const rows=hits.map(hit=>{
      const row=host.ownerDocument.createElement('button');row.textContent=hit.title;host.append(row);
      if(controls){const remove=host.ownerDocument.createElement('button');host.append(remove);removals.push(remove);}
      return row;
    });
    const value={host,which,hits,rows,removals,freed:0,actionForClick(event){
      let index=rows.indexOf(event.leaf),remove=false;
      if(index<0&&controls){index=removals.indexOf(event.leaf);remove=true;}
      const button=remove?removals[index]:rows[index];
      return index>=0&&button.parentNode===host?[hits[index],index,remove]:null;
    },free(){value.freed++;for(const row of [...rows,...removals])row.remove();},removalFocusTarget(index){
      const target=removals[Math.min(index,removals.length-1)]??null;
      if(controls)focusTargets.push({which,index,target});return target;
    }};
    mounted.push(value);return value;
  }};
  return {mounted,actions,focusTargets,api:{async loadBindings(){await load();return wasm;},bindWordList(...args){
    const callback=args.pop();return wordListAPI.bindWordList(...args,(...action)=>actions.push(callback(...action)));
  }}};
}

for(const remove of [false,true])bounded('native bookmark rollback: rejected '+(remove?'removal':'addition')+' reconciles the actual list adapter',async()=>{
  const entered=latch(),release=latch();let hold=false;
  const lists=savedListPort(),h=harness({wordLists:lists.api,holdSave:async()=>{
    if(hold){entered.resolve();await release.promise;throw Error('native bookmark storage rejected');}
  }});
  await h.openHit();if(remove)await control(h.entry,'Bookmark').onclick();
  hold=true;const pending=control(h.entry,'Bookmark').onclick();await entered.promise;
  try{
    await h.requestRoute('saved');const old=lists.mounted[0],requests=h.requests.length;
    assert.equal(old.hits.length,remove?0:1);
    release.resolve();await pending;
    assert.equal(old.freed,1);assert.equal(lists.mounted.length,2);
    assert.equal(lists.mounted[1].hits.length,remove?1:0);
    if(remove)assert.equal(lists.mounted[1].hits[0].title,origin);
    assert.equal(h.requests.length,requests);assert.equal(h.status.textContent,'native bookmark storage rejected');
    if(old.rows.length)h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:old.rows[0]}));
    assert.equal(lists.actions.length,0,'Retired list leaves do not enter the app callback');
    assert.equal(h.requests.length,requests);
    await h.requestSearch();assert.equal(lists.mounted[1].freed,1);
  }finally{release.resolve();await pending;}
});

bounded('native bookmark rollback: a delayed replacement binding cannot reclaim Search',async()=>{
  const saveEntered=latch(),saveRelease=latch(),bindEntered=latch(),bindRelease=latch();let hold=false,loads=0;
  const lists=savedListPort(async()=>{if(++loads===2){bindEntered.resolve();await bindRelease.promise;}});
  const h=harness({wordLists:lists.api,holdSave:async()=>{if(hold){saveEntered.resolve();await saveRelease.promise;throw Error('late bookmark rejection');}}});
  await h.openHit();hold=true;const pending=control(h.entry,'Bookmark').onclick();await saveEntered.promise;
  try{
    await h.requestRoute('saved');saveRelease.resolve();await bindEntered.promise;
    await h.requestSearch();const editor=h.searchPort,raw=' \uFEFFnative-recovery ';
    await editor.onQuery(raw);const hits=editor.hits,requests=h.requests.length;
    bindRelease.resolve();await pending;
    assert.equal(h.searchPort,editor);assert.equal(editor.hits,hits);assert.equal(h.requests.length,requests);
    assert.equal(lists.mounted.length,1);assert.equal(lists.mounted[0].freed,1);
    assert.equal(h.status.textContent,'late bookmark rejection','Accepted save failures remain observable after navigation');
  }finally{saveRelease.resolve();bindRelease.resolve();await pending;}
});

bounded('native bookmark rollback: secondary binding failure preserves the original save error',async()=>{
  const entered=latch(),release=latch();let hold=false,loads=0;
  const lists=savedListPort(async()=>{if(++loads===2)throw Error('replacement bindings unavailable');});
  const h=harness({wordLists:lists.api,holdSave:async()=>{if(hold){entered.resolve();await release.promise;throw Error('original bookmark rejection');}}});
  await h.openHit();hold=true;const pending=control(h.entry,'Bookmark').onclick();await entered.promise;
  try{
    await h.requestRoute('saved');const requests=h.requests.length;
    release.resolve();await pending;
    assert.equal(h.status.textContent,'original bookmark rejection');assert.equal(h.requests.length,requests);
    assert.equal(lists.mounted.length,1);assert.equal(lists.mounted[0].freed,1);
    await h.requestSearch();assert.equal(h.searchPort!==undefined,true);
  }finally{release.resolve();await pending;}
});


for(const native of [false,true])for(const failure of [false,true])bounded('settings cache trim: '+(native?'native adapter':'legacy slider')+' preserves accepted '+(failure?'storage error':'overlapping success')+' after Search',async()=>{
 const started=latch(),release=latch(),jobs=[],sizes=[],entries=new Set(['original-key']),error=Error('accepted cache trim failed');let snapshots=0,settingInput;
 const original=Object.getOwnPropertyDescriptor(globalThis,'caches');
 const cache={
  async keys(){const keys=[...entries];if(++snapshots===1){started.resolve();await release.promise;}return keys;},
  async match(key){if(failure&&snapshots===2&&!entries.size)throw error;return entries.has(key)?{async blob(){return {size:1};}}:undefined;},
  async delete(key){return entries.delete(key);},
 };
 globalThis.caches={async open(name){assert.equal(name,'wikidict-media-v1');return cache;}};
 const settings={async loadBindings(){return {mountSettings(host,state){
  const input=settingInput=host.ownerDocument.createElement('input');input.value=state.mediaCacheMb;host.append(input);
  return {requestForEvent(event){return event.type==='change'&&event.leaf===input?['mediaCacheMb',Number(input.value)]:null;},
   bind(field,value){assert.equal(field,'mediaCacheMb');input.value=value;},free(){input.remove();}};
 }};},bindSettings:settingsAPI.bindSettings};
 const h=harness({native,settings,trimCachedMedia(mb){sizes.push(mb);const job=trimMedia(mb);jobs.push(job);return job;}});
 try{
  await h.requestRoute('settings');const input=native?settingInput:control(h.panel,'Media cache');
  const choose=mb=>{input.value=native?mb:Math.log1p(mb)/Math.log1p(4096);if(native)h.panel.dispatchEvent(Object.assign(new Event('change'),{leaf:input}));else input.onchange();};
  choose(1);await started.promise;choose(0);await jobs[1];assert.deepEqual(sizes,[1,0]);assert.equal(entries.size,0);
  await h.requestSearch();const owner=native?h.searchPort:control(h.panel,'Find a word'),raw=" \uFEFFcache-query ";
  if(native)await owner.onQuery(raw);else{owner.value=raw;await owner.oninput();}
  assert.equal(h.status.textContent,'No matches.');const queries=h.requests.filter(r=>r.type==='search').length,timers=h.deferredTimers;
  release.resolve();const outcomes=await Promise.allSettled(jobs);await Promise.resolve();
  assert.equal(outcomes[0].status,failure?'rejected':'fulfilled');if(failure)assert.equal(outcomes[0].reason,error);
  assert.equal(h.status.textContent,failure?error.message:'No matches.');
  assert.equal(native?h.searchPort:control(h.panel,'Find a word'),owner);if(!native)assert.equal(owner.value,raw);
  choose(2);assert.equal(jobs.length,2,'retired setting cannot submit another trim');
  assert.equal(h.deferredTimers,timers);assert.equal(h.requests.filter(r=>r.type==='search').length,queries);
  assert.equal(h.requests.filter(r=>r.type==='search').at(-1).args.query,"\uFEFFcache-query");
  await h.requestRoute('settings');assert.equal(Number(native?settingInput.value:control(h.panel,'Media cache').value),0);
 }finally{release.resolve();await Promise.allSettled(jobs);if(original)Object.defineProperty(globalThis,'caches',original);else delete globalThis.caches;}
});


const originalAudioCases=[
 {ordinal:686,title:'ଅଂଶ',file:'Or-ଅଂଶ.oga',block:0,bytes:6233,digest:'5b3bb900f1fffc38003077b30a707ea1121657df5f39593270a1c6166b5d0e9e'},
 {ordinal:3667,title:"'କ' 'ବ' 'ଚ' କରି ପଢ଼ିବା",file:'Pronunciation of Odia word "\'କ\' \'ବ\' \'ଚ\' କରି ପଢ଼ିବା".ogg',block:2,bytes:2021,digest:'fa5327f158ffb72ba90b48b8233f693600c6351ed571726d6d425fc68b450057'},
];
async function originalAudioMember(spec){
 const raw=await readFile(new URL('../../testdata/or-audio/'+spec.ordinal+'.wikblb',import.meta.url));
 assert.equal(raw.length,spec.bytes);assert.equal(createHash('sha256').update(raw).digest('hex'),spec.digest);
 const source=new RawSource(new Blob([raw])),index=await buildIndex(source);
 return {id:'app-original-odia-'+spec.ordinal,name:'orwiktionary-20261001-1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6.wikblb',source,...index};
}
for(const spec of originalAudioCases)bounded('original audio route: Odia '+spec.ordinal+' typed selection renders disabled transport and separate Image action',async()=>{
 const member=await originalAudioMember(spec);let readSnapshot;
 const h=harness({native:false,dictionaryInputs:[member],holdRead(_args,value){readSnapshot=JSON.stringify(value);}});
 await h.requestSearch();const query=control(h.panel,'Find a word'),rawQuery=' '+spec.title+' ';
 query.value=rawQuery;await query.oninput();assert.equal(query.value,rawQuery);assert.equal(control(h.panel,'Find a word'),query);
 assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['',spec.title]);
 const selected=control(h.panel,'Open '+spec.title);await selected.onclick();
 const expected={dictionary:member.id,context:member.id,raw_key:spec.title,title:spec.title,language:'Unclassified',kind:'language',source_edition:'orwiktionary'};
 assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args),[expected]);assert.equal(h.replies.length,1);assert.equal(h.legacy.length,1);assert.equal(h.legacy[0],h.replies[0]);
 const entry=h.replies[0];assert.equal(entry.title,spec.title);assert.equal(entry.source_title,spec.title);assert.equal(entry.navigation_context,member.id);
 assert.equal(h.entry.querySelector('h1').textContent,spec.title);assert.equal(h.status.textContent,'');
 assert.equal(query.isConnected,false);assert.equal(selected.isConnected,false);
 const controls=h.entry.querySelectorAll('.inline-audio-control');assert.equal(controls.length,1);
 const transport=controls[0],audio=transport.querySelector('audio'),activate=transport.querySelector('button');
 assert.equal(audio.style.width,'175px');assert.equal(audio.getAttribute('aria-label'),spec.file);assert.equal(audio.getAttribute('aria-disabled'),'true');
 assert.equal(audio.getAttribute('aria-hidden'),'true');assert.equal(audio.tabIndex,-1);assert.equal(audio.src,undefined);
 assert.equal(activate.disabled,true);assert.equal(activate.getAttribute('aria-label'),'Play audio: '+spec.file);
 assert.equal(transport.dataset.mediaState,'disabled');assert.equal(transport.querySelector('.audio-control-status').textContent,'Enable online audio in Settings.');
 const cells=entry.sections[0].blocks[spec.block].table.rows[0].cells;
 assert.equal(cells[1].spans[0].target,'File:'+spec.file);assert.deepEqual(cells[2].spans.map(s=>[s.text,s.target]),[['(',''],['file','Image:'+spec.file],[')','']]);
 const href='#'+encodeURIComponent('Image:'+spec.file),links=h.entry.querySelectorAll('a').filter(a=>a.href===href);
 assert.equal(links.length,1);assert.equal(links[0].textContent,'file');assert.equal(transport.contains(links[0]),false);
 const requestCount=h.requests.length;activate.dispatchEvent(new Event('click'));assert.equal(h.requests.length,requestCount);assert.equal(audio.src,undefined);
 const imageClick=new Event('click',{cancelable:true});links[0].dispatchEvent(imageClick);assert.equal(imageClick.defaultPrevented,true);await h.linkActions.at(-1);
 assert.equal(h.requests.filter(r=>r.type==='exact').length,1);assert.deepEqual({...h.requests.findLast(r=>r.type==='exact').args},{title:'Image:'+spec.file,fragment:undefined,context:member.id,offerLanguages:true});
 assert.equal(h.status.textContent,'Word is not installed in this dictionary.'); // Only the original word member is supplied; no Image record invented.
 assert.equal(h.replies.length,1);assert.equal(h.entry.querySelector('.inline-audio-control'),transport);assert.deepEqual(h.opened,[]);assert.equal(JSON.stringify(entry),readSnapshot);
 const saved=h.requests.find(r=>r.type==='saveState').args.history;assert.equal(saved.length,1);for(const [name,value]of Object.entries(expected))assert.equal(saved[0][name],value);
 await h.requestSearch();const fresh=control(h.panel,'Find a word'),literal=' \uFEFFretained query ';fresh.value=literal;await fresh.oninput();const before=h.requests.length;
 links[0].dispatchEvent(new Event('click',{cancelable:true}));await h.linkActions.at(-1);assert.equal(h.requests.length,before);assert.equal(control(h.panel,'Find a word'),fresh);assert.equal(fresh.value,literal);
 assert.equal(transport.isConnected,false);assert.equal(h.status.textContent,'No matches.');
});


function searchBindingProbe(){
 const probe={actions:[],queries:[],rows:[],handles:[],focuses:0,queryFrees:0,onFocus:null,failEmpty:null};
 probe.bind=(host,callbacks)=>{
  const wasm={mountSearchQuery(actual){
   assert.equal(actual,host);const input=host.ownerDocument.createElement('input');host.append(input);probe.queries.push(input);
   return {valueForInput:event=>event.leaf===input&&input.parentNode===host?input.value:undefined,focus(){probe.focuses++;probe.onFocus?.();},free(){probe.queryFrees++;input.remove();}};
  },mountSearchResults(actual,hits,labels){
   assert.equal(actual,host);assert.equal(labels.length,hits.length);
   if(!hits.length&&probe.failEmpty){const error=probe.failEmpty;probe.failEmpty=null;throw error;}
   const buttons=hits.map(()=>host.ownerDocument.createElement('button'));host.append(...buttons);probe.rows.push(buttons);
   const handle={focused:false,freed:0,containsFocus:()=>handle.focused,
    hitForClick(event){const i=buttons.indexOf(event.leaf);return i<0||buttons[i].parentNode!==host?undefined:hits[i];},
    free(){handle.freed++;for(const button of buttons)button.remove();}};probe.handles.push(handle);return handle;
  }};
  return bindSearch(wasm,host,{onQuery:value=>probe.actions.push(callbacks.onQuery(value)),onHit:hit=>probe.actions.push(callbacks.onHit(hit))});
 };
 return probe;
}

for(const native of [false,true])for(const failure of [false,true])bounded('pending search rows: '+(native?'native adapter':'legacy')+' retires the old hit before '+(failure?'current failure':'current success'),async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),started=latch(),release=latch(),probe=searchBindingProbe(),{actions,queries,rows}=probe;
 const literal=" \uFEFFnot-present ",wire=literal.slice(1,-1);
 const h=harness({native,dictionaryInputs:[member],holdSearch:async(args)=>{
  if(args.query!==wire)return;started.resolve();await release.promise;if(failure)throw Error('current replacement query failed');
 },searchBinder:probe.bind});
 const deliver=(type,leaf)=>h.panel.dispatchEvent(Object.assign(new Event(type),{leaf}));
 await h.requestSearch();const editor=native?queries.at(-1):control(h.panel,'Find a word');
 const type=value=>{editor.value=value;if(native){deliver('input',editor);return actions.at(-1);}return editor.oninput();};
 await type(spec.title);const old=native?rows.at(-1)[0]:control(h.panel,'Open '+spec.title);
 assert.ok(old);assert.equal(old.isConnected,true);const owner=h.searchPort;
 const pending=type(literal);await started.promise;
 try{
  if(native){const before=actions.length;deliver('click',old);if(actions.length>before)await actions.at(-1);}else await old.onclick();
  assert.equal(h.requests.filter(r=>r.type==='read').length,0,'a superseded query row cannot start a dictionary read');
  assert.equal(old.isConnected,false);assert.equal(editor.isConnected,true);assert.equal(editor.value,literal);
  assert.equal(native?h.searchPort:control(h.panel,'Find a word'),native?owner:editor);
  assert.equal(h.status.textContent,'Searching…');assert.equal(h.requests.some(r=>r.type==='saveState'),false);
  release.resolve();await pending;
  assert.equal(h.status.textContent,failure?'current replacement query failed':'No matches.');assert.equal(editor.value,literal);
  assert.equal(h.requests.filter(r=>r.type==='read').length,0);assert.equal(h.entry.children.length,0);
  await type(spec.title);const fresh=native?rows.at(-1)[0]:control(h.panel,'Open '+spec.title);assert.notEqual(fresh,old);
  if(native){assert.equal(queries.length,1);assert.equal(probe.focuses,1);deliver('click',fresh);await actions.at(-1);}else await fresh.onclick();
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[spec.title]);assert.equal(h.replies[0].title,spec.title);assert.equal(h.entry.querySelector('h1').textContent,spec.title);
 }finally{release.resolve();await pending;}
});


bounded('pending search rows: a failed native clear leaves the previous row ineligible and permits retry',async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),probe=searchBindingProbe();
 const h=harness({dictionaryInputs:[member],searchBinder:probe.bind});
 const deliver=(type,leaf)=>h.panel.dispatchEvent(Object.assign(new Event(type),{leaf}));
 await h.requestSearch();const editor=probe.queries[0],old=probe.rows.at(-1)[0],oldHandle=probe.handles.at(-1),before=h.requests.length;
 probe.failEmpty=Error('Controlled empty result mount failure');editor.value='changed';deliver('input',editor);await probe.actions.at(-1);
 assert.equal(h.status.textContent,'Controlled empty result mount failure');assert.equal(oldHandle.freed,0);assert.equal(old.isConnected,true);
 deliver('click',old);await probe.actions.at(-1);assert.equal(h.requests.length,before,'retained native DOM is not a current result receipt');
 assert.equal(h.entry.children.length,0);assert.equal(editor.value,'changed');
 editor.value=spec.title;deliver('input',editor);await probe.actions.at(-1);const fresh=probe.rows.at(-1)[0];
 assert.notEqual(fresh,old);assert.equal(oldHandle.freed,1);assert.equal(old.isConnected,false);assert.equal(probe.queries.length,1);assert.equal(probe.focuses,1);
 deliver('click',fresh);await probe.actions.at(-1);assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[spec.title]);
});

bounded('pending search rows: native clear focus reentry cannot enqueue or announce from the retired query',async()=>{
 const member=await originalAudioMember(originalAudioCases[0]),probe=searchBindingProbe();
 const h=harness({dictionaryInputs:[member],searchBinder:probe.bind});let replacement;
 await h.requestSearch();const editor=probe.queries[0],old=probe.rows.at(-1)[0],oldHandle=probe.handles.at(-1);
 oldHandle.focused=true;probe.onFocus=()=>{probe.onFocus=null;replacement=h.requestSearch();};
 editor.value='retired by focus';h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:editor}));await probe.actions.at(-1);await replacement;
 assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['','']);assert.equal(h.status.textContent,'');
 assert.equal(editor.isConnected,false);assert.equal(old.isConnected,false);assert.equal(oldHandle.freed,1);assert.equal(probe.queries.length,2);assert.equal(h.entry.children.length,0);
});

bounded('pending search rows: legacy clear reentry cannot dispatch the still-attached old row',async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),h=harness({native:false,dictionaryInputs:[member]});
 await h.requestSearch();const editor=control(h.panel,'Find a word'),old=control(h.panel,'Open '+spec.title),matches=h.document.getElementById('matches');
 const replace=matches.replaceChildren.bind(matches);let nested,armed=true;
 matches.replaceChildren=(...rows)=>{if(armed&&!rows.length){armed=false;assert.equal(old.isConnected,true);nested=old.onclick();}return replace(...rows);};
 editor.value='missing';await editor.oninput();await nested;
 assert.equal(armed,false);assert.equal(h.requests.filter(r=>r.type==='read').length,0);assert.equal(h.requests.some(r=>r.type==='saveState'),false);
 assert.equal(h.status.textContent,'No matches.');assert.equal(editor.value,'missing');assert.equal(old.isConnected,false);
});


for(const native of [false,true])bounded('pending search ABA: '+(native?'native adapter':'legacy')+' equal text cannot revive an older published row',async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),probe=searchBindingProbe(),bStarted=latch(),aStarted=latch(),bRelease=latch(),aRelease=latch();let held=false;
 const rawA=' '+spec.title+' ',rawB=' \uFEFFmissing ',wireB=rawB.slice(1,-1);
 const h=harness({native,dictionaryInputs:[member],searchBinder:probe.bind,holdSearch:async args=>{
  if(!held)return;
  if(args.query===wireB){bStarted.resolve();await bRelease.promise;throw Error('superseded B failure');}
  if(args.query===spec.title){aStarted.resolve();await aRelease.promise;}
 }});
 const deliver=(type,leaf)=>h.panel.dispatchEvent(Object.assign(new Event(type),{leaf}));
 await h.requestSearch();const input=native?probe.queries[0]:control(h.panel,'Find a word');
 const type=value=>{input.value=value;if(native){deliver('input',input);return probe.actions.at(-1);}return input.oninput();};
 await type(rawA);const old=native?probe.rows.at(-1)[0]:control(h.panel,'Open '+spec.title);
 held=true;const pendingB=type(rawB);await bStarted.promise;const pendingA=type(rawA);await aStarted.promise;
 try{
  assert.equal(input.value,rawA);assert.equal(old.isConnected,false);assert.equal(h.status.textContent,'Searching…');
  bRelease.resolve();await pendingB;assert.equal(h.status.textContent,'Searching…');
  if(native){const before=probe.actions.length;deliver('click',old);assert.equal(probe.actions.length,before);assert.equal(probe.rows.at(-1).length,0);}else{await old.onclick();assert.equal(h.panel.querySelectorAll('.word').length,0);}
  assert.equal(h.requests.some(r=>r.type==='read'||r.type==='saveState'),false);
  aRelease.resolve();await pendingA;assert.equal(h.status.textContent,'');const fresh=native?probe.rows.at(-1)[0]:control(h.panel,'Open '+spec.title);
  assert.notEqual(fresh,old);assert.equal(input.value,rawA);assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['',spec.title,wireB,spec.title]);
  if(native){assert.equal(probe.queries.length,1);assert.equal(probe.focuses,1);deliver('click',fresh);await probe.actions.at(-1);}else await fresh.onclick();
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[spec.title]);assert.equal(h.entry.querySelector('h1').textContent,spec.title);
 }finally{aRelease.resolve();bRelease.resolve();await Promise.all([pendingB,pendingA]);}
});


const originalGermanFigures=[
 {page:3289,title:'kakophonisch',locale:'de',size:25824,offset:36,length:25788,
  sha:'ca4bdbbdbac2c17d96610f0a34b7d75206b38a75306364f34898a8c687b734e0',
  payload:'ea6b64fcd714b2141c3fd30e497b5bc576b5f39bec8b6bec6dff4a9ce7d008f5'},
 {page:519864,title:'vit som ett lakan',locale:'sv',size:8982,offset:43,length:8939,
  sha:'217f02b706024d06687f47cad03824ddfc474ea2a7f65688a4aac6a11fc013ec',
  payload:'e29be02d4e4f3de59b158a79e6a45024e29e7787c9fe1640c18e14bae67e3a6e'},
];
for(const spec of originalGermanFigures)bounded('original German figure route: '+spec.title+' retains the selected record, signed margin and disabled image',async t=>{
 const digest=value=>createHash('sha256').update(value).digest('hex');
 const bytes=await readFile(new URL('../../testdata/de-tiff/p'+spec.page+'.wikblb',import.meta.url));
 assert.deepEqual([bytes.length,digest(bytes)],[spec.size,spec.sha]);
 const source=new RawSource(new Blob([bytes])),index=await buildIndex(source);
 assert.equal(index.metadata.language_code,spec.locale);assert.equal(index.rows.length,1);
 assert.deepEqual(index.rows.map(({title,offset,length})=>({title,offset,length})),[{title:spec.title,offset:spec.offset,length:spec.length}]);
 assert.equal(digest(bytes.subarray(spec.offset,spec.offset+spec.length)),spec.payload);
 // Normal acquisition name, explicit local owner: not an installed UUID/export.
 const member={id:'app-original-de-'+spec.page,name:'dewiktionary-20261001-'+digest(index.metadata.language)+'.wikblb',source,...index};
 let received;
 const imageCensus=[],figureCensus=[];
 const census=value=>{if(!value||typeof value!=='object')return;if(value.image?.file)imageCensus.push(value.image);if(value.image_span)figureCensus.push(value);for(const child of Object.values(value))census(child);};
 const h=harness({native:false,figureDOM:true,dictionaryInputs:[member],holdRead(_args,value){received=JSON.stringify(value);census(value);}});
 const globals=new Map(['document','getComputedStyle','fetch','caches'].map(name=>[name,Object.getOwnPropertyDescriptor(globalThis,name)]));
 let acquisitions=0;
 try{
  Object.assign(globalThis,{document:h.document,
   // Fixed model dimensions only. No assertion treats these as layout/pixel evidence.
   getComputedStyle:()=>({marginLeft:'0px',marginRight:'0px',getPropertyValue:()=>''}),
   fetch(){acquisitions++;throw Error('Disabled original image must not fetch');},
   caches:{open(){acquisitions++;throw Error('Disabled original image must not open cache');}},
  });
  await h.requestSearch();const input=control(h.panel,'Find a word'),raw=' '+spec.title+' ';
  input.value=raw;await input.oninput();assert.equal(input.value,raw);assert.equal(control(h.panel,'Find a word'),input);
  const selected=control(h.panel,'Open '+spec.title);await selected.onclick();await Promise.resolve();
  const expected={dictionary:member.id,context:member.id,raw_key:spec.title,title:spec.title,language:member.metadata.language,kind:'language',source_edition:'dewiktionary'};
  assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['',spec.title]);
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args),[expected]);
  assert.equal(h.replies.length,1);assert.equal(h.legacy.length,1);assert.equal(h.legacy[0],h.replies[0]);
  const entry=h.replies[0];assert.equal(JSON.stringify(entry),received);
  assert.deepEqual([entry.title,entry.source_title,entry.language_code,entry.navigation_context,entry.presentation_version],
   [spec.title,spec.title,spec.locale,member.id,'DPRM']);
  assert.equal(h.status.textContent,'');assert.equal(h.entry.querySelector('h1').textContent,spec.title);
  assert.deepEqual(entry.sections[2].blocks[2].container.style.margins.bottom,{unit:'em',value:-.5});
  const signed=h.entry.querySelectorAll('.compiled-container').filter(node=>node.firstElementChild?.tagName==='STYLE'&&node.firstElementChild.textContent.includes('margin-bottom:calc(var(--wikidict-normal-body-size) * -0.5)'));
  assert.equal(signed.length,1);assert.ok(signed[0].textContent.length>signed[0].firstElementChild.textContent.length,'original container retains body text');
  assert.ok(h.inlineImages.length>0,'actual app installed original inline-image loader');
  assert.deepEqual(h.inlineImages.map(({image})=>image),imageCensus,'every original image occurrence reaches the actual loader in declaration order');
  for(const {el,image,edition} of h.inlineImages){
   assert.equal(edition,'dewiktionary');assert.equal(el.isConnected,true);assert.equal(el.src,undefined);
   assert.equal(el.hidden,true);assert.equal(el.dataset.mediaState,'disabled');
   const siblings=el.parentNode.children,status=siblings[siblings.indexOf(el)+1];
   assert.equal(status.className,'compiled-image-status');assert.equal(status.getAttribute('role'),'img');
   assert.equal(status.getAttribute('aria-label'),(image.alt?image.alt+': ':'')+'Images are disabled.');
   assert.equal(status.dataset.mediaState,'disabled');
  }
  const figures=h.entry.querySelectorAll('.compiled-figure');assert.ok(figures.length>0);assert.equal(figures.length,figureCensus.length);
  for(const figure of figures){
   const image=figure.querySelector('img'),binding=h.inlineImages.find(value=>value.el===image);assert.ok(binding);
   assert.equal(binding.image.width_px,250);assert.equal(image.style.width,'250px');assert.equal(binding.occurrence.sizing,'requested_fit');
   assert.match(binding.image.file,/\.tiff?$/i);
   const action=figure.querySelectorAll('a').find(a=>a.contains(image));assert.ok(action,'authored image action remains around disabled image');
   assert.equal(action.href,'https://de.wiktionary.org/wiki/'+encodeURIComponent('File:'+binding.image.file));
   assert.equal(action.target,'_blank');assert.equal(action.rel,'noopener noreferrer');
  }
  assert.equal(acquisitions,0);assert.equal(input.isConnected,false);assert.equal(selected.isConnected,false);
  const history=h.requests.find(r=>r.type==='saveState').args.history;assert.equal(history.length,1);
  for(const [name,value]of Object.entries(expected))assert.equal(history[0][name],value);
  await h.requestSearch();const current=control(h.panel,'Find a word');current.value=' \uFEFFretained ';await current.oninput();
  assert.equal(h.status.textContent,'No matches.');assert.equal(current.value,' \uFEFFretained ');
  assert.equal(h.inlineImages.every(({el})=>!el.isConnected),true);assert.equal(acquisitions,0);
  t.diagnostic(JSON.stringify({member_sha256:spec.sha,payload_sha256:spec.payload,hit:expected,images:imageCensus.map(image=>image.file),figures:figureCensus.length,scope:'Original raw read and app/renderer/media declaration only; modeled DOM/Worker/geometry, not browser paint, physical focus, AT delivery or whole DE edition.'}));
 }finally{
  await Promise.resolve();for(const [name,descriptor] of globals)if(descriptor)Object.defineProperty(globalThis,name,descriptor);else delete globalThis[name];
 }
});


let backFixture;
async function linkedBackFixtures(){
 return backFixture??=(async()=>{
  const ordinary=await linkedEnglish();
  const raw=await readFile(new URL('../../../tests/fixtures/alias-cases/aliases.wikblb',import.meta.url));
  assert.equal(raw.length,916);assert.equal(createHash('sha256').update(raw).digest('hex'),'6a612c395d676f87e66a3f7bfe1f71156f081cef4440607e9add1a875a9af6f6');
  const source=new RawSource(new Blob([raw])),index=await buildIndex(source);assert.equal(index.metadata.kind,'alias');assert.equal(index.rows.length,6);
  // Original generated fixtures, unchanged bytes, modeled same-edition acquisition names/local IDs.
  return [{...ordinary,id:'back-english',name:'enwiktionary-20261001-'+ordinary.name},
   {id:'back-aliases',name:'enwiktionary-20261001-aliases.wikblb',source,...index}];
 })();
}
for(const row of [0,4])bounded('native Back to a viewed alias row overrides its default incoming fragment: '+row,async()=>{
 const members=await linkedBackFixtures(),h=harness({dictionaryInputs:members});
 await h.openHit('cat');
 // The controlled native action supplies an explicit empty component. Read and
 // redirect resolution use the original alias and ordinary member bytes.
 const follow=async(title,fragment)=>{
  const arrived=h.reported('native');
  assert.ok(click(h.handles.at(-1).host,'internal',title,fragment));await arrived;
 };
 await follow('History of cat','');
 const alias=h.replies.at(-1);
 assert.deepEqual([alias.title,alias.redirect.source_title,alias.redirect.fragment,alias.redirect.target_title],
  ['cat','History of cat','Etymology','cat']);
 if(row)control(h.entry,'Next page').onclick();
 assert.equal(h.handles.at(-1).firstRow,row);
 await follow(alias.redirect.target_title,'');
 assert.equal(h.entry.querySelector('h1').textContent,'cat');
 const saves=h.requests.filter(r=>r.type==='saveState').length;
 await control(h.entry,'Back').onclick();
 assert.equal(h.entry.dataset.nativeArticle,'native');
 const restored=h.attempts.at(-1);
 assert.deepEqual([restored.entry.title,restored.entry.redirect.source_title,restored.row],['cat','History of cat',row]);
 assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.raw_key),['cat','1\tHistory of cat','cat','1\tHistory of cat']);
 assert.equal(h.requests.filter(r=>r.type==='saveState').length,saves);
 // A new search visit has no saved row. It must not silently ignore Etymology.
 assert.doesNotMatch(h.entry.textContent,/requested section could not be opened/i);
 await h.openHit('History of cat');assert.equal(h.entry.dataset.nativeArticle,'native');
 assert.match(h.entry.textContent,/requested section could not be opened/i);
 assert.equal(h.handles.at(-1).firstRow,0);
});
function backCatLink(h){
 const links=h.entry.querySelectorAll('a').filter(link=>link.href==='#cat');assert.equal(links.length,1);
 assert.equal(links[0].textContent,'cat');return links[0];
}
function followBackCat(h,link){
 const before=h.linkActions.length,event=new Event('click',{cancelable:true});link.dispatchEvent(event);
 assert.equal(event.defaultPrevented,true);assert.equal(h.linkActions.length,before+1);return h.linkActions.at(-1);
}
for(const focusTarget of ['link','entry'])for(const destination of ['stay','search','cat','same'])bounded('Back focus owner: '+focusTarget+' restoration '+destination,async()=>{
 const members=await linkedBackFixtures(),frameReady=latch(),scrolls=[],focuses=[];
 let armed=false,turns=0,replacement;
 const h=harness({native:false,dictionaryInputs:members,onFrame:()=>frameReady.resolve(),
  scrollPort(x,y){scrolls.push([x,y]);const win=h.document.defaultView;win.scrollX=x;win.scrollY=y;},
  focusPort(el,options){
   h.document.activeElement=el;focuses.push({el,options});
   if(!armed)return;armed=false;turns++;
   assert.equal(el,focusTarget==='link'?backCatLink(h):h.entry);
   if(destination==='search')replacement=h.requestSearch();
   if(destination==='cat')replacement=followBackCat(h,backCatLink(h));
   if(destination==='same')replacement=h.openHit('Loop A');
  },
 });
 await h.openHit('Loop A');assert.equal(h.entry.querySelector('h1').textContent,'Loop B');
 const first=h.replies[0];assert.deepEqual([first.redirect.source_title,first.redirect.target_title,first.redirect.followed],['Loop A','Loop B',true]);
 const selected=h.requests.findLast(r=>r.type==='read').args;assert.deepEqual([selected.dictionary,selected.context,selected.raw_key,selected.title],['back-aliases','back-english','1\tLoop A','Loop A']);
 const link=backCatLink(h);(focusTarget==='link'?link:h.entry).focus();
 h.document.defaultView.scrollX=4;h.document.defaultView.scrollY=237;
 await followBackCat(h,link);assert.equal(h.entry.querySelector('h1').textContent,'cat');
 const writes=h.requests.filter(r=>r.type==='saveState').length;
 const pending=control(h.entry,'Back').onclick();await frameReady.promise;
 try{
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.raw_key),['1\tLoop A','cat','1\tLoop A']);
  assert.equal(h.requests.filter(r=>r.type==='saveState').length,writes,'Back does not insert History');
  assert.equal(h.entry.querySelector('h1').textContent,'Loop B');
  assert.equal(h.status.textContent,'');assert.equal(link.isConnected,false);
  const restored=h.legacy.at(-1);
  scrolls.length=0;focuses.length=0;armed=true;h.paint();await pending;await replacement;
  assert.equal(turns,1);assert.equal(focuses[0].options.preventScroll,true);
  if(destination==='stay'){
   assert.deepEqual(scrolls,[[4,237]]);assert.equal(h.entry.querySelector('h1').textContent,'Loop B');
   assert.equal(h.document.activeElement,focusTarget==='link'?backCatLink(h):h.entry);
  }else{
   assert.deepEqual(scrolls,destination==='same'?[[0,0],[0,0]]:[[0,0]],'A retired restoration cannot scroll the replacement view');
   if(destination==='search'){const input=control(h.panel,'Find a word');assert.equal(h.document.activeElement,input);assert.equal(h.entry.children.length,0);}
   else if(destination==='cat')assert.equal(h.entry.querySelector('h1').textContent,'cat');
   else{
    assert.equal(h.entry.querySelector('h1').textContent,'Loop B');assert.notEqual(h.legacy.at(-1),restored);
    assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.raw_key),['1\tLoop A','cat','1\tLoop A','1\tLoop A']);
   }
  }
  assert.equal(h.status.textContent,'');
 }finally{armed=false;h.paint();await pending;await replacement;}
});


for(const destination of ['stay','search','saved'])for(const failure of [false,true])bounded('Search initial focus owner: '+destination+' '+(failure?'failure':'success'),async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),probe=searchBindingProbe(),lists=savedListPort(),writes=[];
 const h=harness({dictionaryInputs:[member],searchBinder:probe.bind,wordLists:lists.api});
 const text=Object.getOwnPropertyDescriptor(Element.prototype,'textContent');
 Object.defineProperty(h.status,'textContent',{get(){return text.get.call(this);},set(value){writes.push(value);text.set.call(this,value);}});
 let replacement,first=true;
 probe.onFocus=()=>{
  if(!first)return;first=false;
  if(destination!=='stay')replacement=h.requestRoute(destination);
  if(failure)throw Error('controlled initial focus failure');
 };
 await h.requestSearch();await replacement;
 const searches=()=>h.requests.filter(r=>r.type==='search');
 if(destination==='stay'&&failure){
  assert.equal(h.status.textContent,'controlled initial focus failure');assert.equal(searches().length,0);
  assert.equal(probe.queryFrees,1);assert.equal(probe.queries[0].isConnected,false);
  await h.requestSearch(); // Explicit retry, never replay a failed initialization.
 }else if(destination==='saved'){
  assert.equal(h.panel.querySelector('h1').textContent,'Saved');
  assert.equal(searches().length,0,'The retired uncommitted Search must not send its bootstrap query');
  assert.equal(probe.queryFrees,1);assert.equal(probe.queries[0].isConnected,false);
  assert.equal(writes.includes('controlled initial focus failure'),false,'An abandoned setup error cannot announce over Saved');
  await h.requestSearch();assert.equal(lists.mounted[0].freed,1);
 }else if(destination==='search'){
  assert.equal(probe.queries.length,2,'The new Search still mounts its editor');
  assert.equal(probe.queryFrees,1,'The abandoned initial binding is freed exactly once');
  assert.equal(writes.includes('controlled initial focus failure'),false,'An abandoned setup error cannot announce over new Search');
 }
 assert.deepEqual(searches().map(r=>r.args.query),['']);assert.equal(h.status.textContent,'');
 const input=probe.queries.at(-1),queryCount=probe.queries.length,raw=' '+spec.title+' ';
 assert.equal(input.isConnected,true);assert.equal(h.panel.contains(input),true);
 if(queryCount>1){
  const before=probe.actions.length;h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:probe.queries[0]}));
  assert.equal(probe.actions.length,before,'Detached initial editor has no action on the current binding');
 }
 const deliver=(type,leaf)=>h.panel.dispatchEvent(Object.assign(new Event(type),{leaf}));
 input.value=raw;deliver('input',input);await probe.actions.at(-1);
 assert.equal(input.value,raw);assert.equal(input.isConnected,true);assert.equal(probe.queries.length,queryCount);
 assert.deepEqual(searches().map(r=>r.args.query),['',spec.title]);assert.equal(probe.rows.at(-1).length,1);
 deliver('click',probe.rows.at(-1)[0]);await probe.actions.at(-1);
 assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[spec.title]);
 assert.equal(h.entry.querySelector('h1').textContent,spec.title);assert.equal(h.status.textContent,'');
 assert.equal(probe.queryFrees,queryCount);assert.equal(probe.queries.every(input=>!input.isConnected),true);
});


for(const kind of ['literal','ABA','blank'])bounded('Search initial edit: '+kind+' is admitted only after its binding is claimed',async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),probe=searchBindingProbe(),lists=savedListPort();
 const inputs=kind==='literal'?[' '+spec.title+' ']:kind==='ABA'?[' \uFEFFfirst ',' \uFEFFsecond ',' \uFEFFfirst ']:[' \uFEFFfirst ',' '];
 const actualInputs=inputs;
 const h=harness({dictionaryInputs:[member],searchBinder:probe.bind,wordLists:lists.api});
 probe.onFocus=()=>{
  assert.equal(probe.queries.length,1);const input=probe.queries[0];
  for(const raw of actualInputs){
   input.value=raw;h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));
   assert.equal(h.requests.length,0,'No initial edit is a Worker request before the mount has returned');
   assert.equal(probe.rows.length,0,'No result is published through an unclaimed binding');
  }
 };
 await h.requestSearch();const input=probe.queries[0],expected=kind==='literal'?spec.title:kind==='blank'?'':'\uFEFFfirst';
 assert.equal(input.value,actualInputs.at(-1));assert.equal(input.isConnected,true);assert.equal(probe.queries.length,1);assert.equal(probe.focuses,1);
 assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),[expected]);
 assert.equal(probe.actions.length,actualInputs.length);assert.equal(probe.rows.length,2);assert.equal(probe.rows[0].length,0);
 assert.equal(probe.rows[1].length,kind==='ABA'?0:1);assert.equal(h.status.textContent,kind==='ABA'?'No matches.':'');
 if(kind==='literal'){
  h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:probe.rows[1][0]}));await probe.actions.at(-1);
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[spec.title]);assert.equal(h.entry.querySelector('h1').textContent,spec.title);
 }else await h.requestRoute('saved');
 assert.equal(probe.queryFrees,1);assert.equal(input.isConnected,false);
});

bounded('Search initial edit: a captured draft cannot survive an initial focus route replacement',async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),probe=searchBindingProbe();let first=true,replacement;
 const h=harness({dictionaryInputs:[member],searchBinder:probe.bind});
 probe.onFocus=()=>{
  if(!first)return;first=false;const input=probe.queries[0];input.value=' \uFEFFretired draft ';
  h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));
  assert.equal(h.requests.length,0);replacement=h.requestSearch();
 };
 await h.requestSearch();await replacement;
 assert.equal(probe.queries.length,2);assert.equal(probe.queryFrees,1);assert.equal(probe.queries[0].isConnected,false);
 const input=probe.queries[1];assert.equal(input.value,'');assert.equal(input.isConnected,true);
 assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['']);assert.equal(h.status.textContent,'');
 input.value=' '+spec.title+' ';h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);
 h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:probe.rows.at(-1)[0]}));await probe.actions.at(-1);
 assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['',spec.title]);
 assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[spec.title]);assert.equal(probe.queryFrees,2);
});


for(const destination of ['stay','search','saved'])for(const failure of [false,true])bounded('Legacy Search initial focus owner: '+destination+' '+(failure?'failure':'success'),async()=>{
 const spec=originalAudioCases[0],member=await originalAudioMember(spec),inputs=[],writes=[];
 let first=true,replacement;
 const h=harness({native:false,dictionaryInputs:[member],focusPort(el){
  h.document.activeElement=el;
  if(el.id!=='query')return;inputs.push(el);
  if(!first)return;first=false;
  if(destination!=='stay')replacement=h.requestRoute(destination);
  if(failure)throw Error('controlled legacy initial focus failure');
 }});
 const text=Object.getOwnPropertyDescriptor(Element.prototype,'textContent');
 Object.defineProperty(h.status,'textContent',{get(){return text.get.call(this);},set(value){writes.push(value);text.set.call(this,value);}});
 await h.requestSearch();await replacement;
 const searches=()=>h.requests.filter(r=>r.type==='search');
 if(destination==='stay'&&failure){
  assert.equal(h.status.textContent,'controlled legacy initial focus failure');assert.equal(searches().length,0);
  await h.requestSearch(); // Only explicit navigation retries a failed initialization.
 }else if(destination==='saved'){
  assert.equal(h.panel.querySelector('h1').textContent,'Saved');assert.equal(searches().length,0);
  assert.equal(inputs[0].isConnected,false);
  assert.equal(writes.includes('controlled legacy initial focus failure'),false,'Retired Search setup cannot report an error over Saved');
  await h.requestSearch();
 }else if(destination==='search'){
  assert.equal(inputs.length,2);assert.equal(inputs[0].isConnected,false);
  assert.equal(writes.includes('controlled legacy initial focus failure'),false,'Retired Search setup cannot report an error over the replacement Search');
 }
 const input=control(h.panel,'Find a word'),count=inputs.length;
 assert.equal(input,inputs.at(-1));assert.equal(input.isConnected,true);assert.equal(h.document.activeElement,input);
 assert.deepEqual(searches().map(r=>r.args.query),['']);assert.equal(h.status.textContent,'');
 if(count>1){
  inputs[0].value='retired';await inputs[0].oninput?.();assert.equal(searches().length,1,'Detached editor cannot dispatch a new request');
 }
 input.value=' \uFEFFliteral ';await input.oninput();
 assert.equal(input.value,' \uFEFFliteral ');assert.equal(h.status.textContent,'No matches.');assert.equal(h.panel.querySelectorAll('.word').length,0);
 input.value=' '+spec.title+' ';await input.oninput();assert.equal(input.value,' '+spec.title+' ');
 assert.equal(inputs.length,count);assert.equal(input.isConnected,true);assert.equal(h.document.activeElement,input);
 assert.deepEqual(searches().map(r=>r.args.query),['','\uFEFFliteral',spec.title]);assert.equal(h.panel.querySelectorAll('.word').length,1);
 await control(h.panel,'Open '+spec.title).onclick();
 assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>r.args.title),[spec.title]);
 assert.equal(h.entry.querySelector('h1').textContent,spec.title);assert.equal(h.status.textContent,'');assert.equal(inputs.every(input=>!input.isConnected),true);
});


// Source prerequisite for the existing packaged Saved/History acceptance.
// The original supplemental bytes are shared under modeled en/fr acquisition
// names (quizTwins); no installed UUID, extra dictionary or native UI is claimed.
const listIdentity=hit=>[hit.dictionary,hit.context,hit.raw_key,hit.title,hit.language,hit.kind,hit.source_edition];
const listExpected=(edition,title)=>['quiz-'+edition,'quiz-'+edition,title,title,null,'supplemental',edition+'wiktionary'];
for(const native of [false,true])for(const which of ['saved','history'])for(const failure of [false,true])bounded('word-list identity retirement: '+(native?'native adapter':'legacy')+' '+which+' late '+(failure?'failure':'success'),async()=>{
 const lists=savedListPort(undefined,true),probe=searchBindingProbe(),entered=latch(),release=latch();let hold=false;
 const h=harness({native,dictionaryInputs:quizTwins(),wordLists:lists.api,searchBinder:probe.bind,
  focusPort(el){h.document.activeElement=el;},holdRead:async()=>{
   if(!hold)return;hold=false;entered.resolve();await release.promise;if(failure)throw Error('retired same-title read failed');
  }});
 const expected=[listExpected('en',target),listExpected('fr',origin),listExpected('en',origin)];
 const searches=()=>h.requests.filter(r=>r.type==='search'),reads=()=>h.requests.filter(r=>r.type==='read'),saves=()=>h.requests.filter(r=>r.type==='saveState');
 const deliver=leaf=>h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf}));
 async function searchOpen(title,edition){
  if(!native)return h.openHit(title,edition);
  await h.requestSearch();const input=probe.queries.at(-1);input.value=' '+title+' ';
  h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);
  assert.equal(input.value,' '+title+' ');assert.deepEqual(h.searchPort.hits.map(listIdentity),[listExpected('en',title),listExpected('fr',title)]);
  const index=edition==='en'?0:1;deliver(probe.rows.at(-1)[index]);await probe.actions.at(-1);
 }
 const show=route=>native?h.requestRoute(route):h.requestWordList(route);
 function inspect(route,identities){
  assert.equal(h.panel.querySelector('h1').textContent,route==='saved'?'Saved':'History');
  if(native){const view=lists.mounted.at(-1);assert.equal(view.which,route);assert.deepEqual(Array.from(view.hits,listIdentity),identities);assert.equal(view.rows.length,identities.length);return;}
  const rows=h.panel.querySelectorAll('.word-row');assert.equal(rows.length,identities.length);
  for(let i=0;i<rows.length;i++){
   const [,,,title,,,edition]=identities[i],open=control(rows[i],'Open '+title);
   assert.ok(open.textContent.includes(edition.slice(0,-10)+'.wiktionary.org'));control(rows[i],'Remove '+title);
  }
 }
 function action(title,edition,remove=false){
  if(native){const view=lists.mounted.at(-1),i=view.hits.findIndex(hit=>hit.title===title&&hit.source_edition===edition+'wiktionary');assert.ok(i>=0);return (remove?view.removals:view.rows)[i];}
  const rows=h.panel.querySelectorAll('.word-row').filter(row=>row.textContent.includes(edition+'.wiktionary.org')&&row.querySelector('.word')?.getAttribute('aria-label')==='Open '+title);
  assert.equal(rows.length,1);return control(rows[0],(remove?'Remove ':'Open ')+title);
 }
 function activate(button){
  if(!native)return button.onclick();
  const before=lists.actions.length;deliver(button);return lists.actions.length>before?lists.actions.at(-1):Promise.resolve();
 }
 for(const [title,edition]of [[origin,'en'],[origin,'fr'],[target,'en']]){
  await searchOpen(title,edition);assert.deepEqual(listIdentity(reads().at(-1).args),listExpected(edition,title));
  assert.equal(h.replies.at(-1).source_edition,edition+'wiktionary');assert.equal(h.entry.querySelector('h1').textContent,title);
  await control(h.entry,'Bookmark').onclick();
 }
 assert.deepEqual(Array.from(saves().at(-1).args.saved,listIdentity),expected);assert.deepEqual(Array.from(saves().at(-1).args.history,listIdentity),expected);
 await show(which);inspect(which,expected);const oldOpen=action(origin,'fr'),oldRemove=action(origin,'fr',true),beforeReads=reads().length,beforeSaves=saves().length;
 hold=true;const pending=activate(oldOpen);await entered.promise;
 try{
  assert.equal(reads().length,beforeReads+1);assert.deepEqual(listIdentity(reads().at(-1).args),listExpected('fr',origin));assert.equal(h.status.textContent,'Opening…');
  oldRemove.focus();await activate(oldRemove);const kept=[expected[0],expected[2]];inspect(which,kept);
  assert.equal(saves().length,beforeSaves+1,'One explicit removal commits exactly once');assert.deepEqual(Array.from(saves().at(-1).args[which],listIdentity),kept);assert.equal(h.status.textContent,'');
  if(native){const focus=lists.focusTargets.at(-1);assert.equal(focus.which,which);assert.equal(focus.index,1);assert.equal(focus.target,lists.mounted.at(-1).removals[1]);assert.equal(h.document.activeElement,focus.target);}
  const currentHeading=h.panel.querySelector('h1'),requests=h.requests.length,queued=h.deferredTimers;
  await activate(oldOpen);await activate(oldRemove);
  assert.equal(h.requests.length,requests);assert.equal(h.deferredTimers,queued);assert.equal(h.panel.querySelector('h1'),currentHeading);
  release.resolve();await pending;
  assert.equal(h.requests.length,requests,'Retired read settlement cannot dispatch follow-up work');
  assert.equal(h.status.textContent,'');assert.equal(h.entry.children.length,0);assert.equal(saves().length,beforeSaves+1,'Only the selected removal may flush state');inspect(which,kept);
  const other=which==='saved'?'history':'saved';await show(other);inspect(other,expected);await show(which);inspect(which,kept);
  // The equal-caption English occurrence is still live, and flushing its real
  // read must preserve only the selected list's exact French removal.
  await activate(action(origin,'en'));assert.deepEqual(listIdentity(reads().at(-1).args),expected[2]);assert.equal(h.replies.at(-1).source_edition,'enwiktionary');
  assert.equal(h.entry.querySelector('h1').textContent,origin);assert.equal(reads().length,beforeReads+2);assert.equal(saves().length,beforeSaves+2);
  const stored=saves().at(-1).args;
  assert.deepEqual(Array.from(stored.saved,listIdentity),which==='saved'?kept:expected);
  assert.deepEqual(Array.from(stored.history,listIdentity),which==='history'?[expected[2],expected[0]]:[expected[2],expected[0],expected[1]]);
  assert.equal(h.deferredTimers,0);assert.equal(h.status.textContent,'');
  await h.requestSearch();const input=native?probe.queries.at(-1):control(h.panel,'Find a word'),raw=' \uFEFFstill-editable ';
  input.value=raw;
  if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);}else await input.oninput();
  assert.equal(input.value,raw);assert.equal(searches().at(-1).args.query,'\uFEFFstill-editable');assert.equal(h.status.textContent,'No matches.');
  if(native){assert.equal(lists.mounted.every(view=>view.freed===1),true);assert.equal(probe.queryFrees,probe.queries.length-1,'Only the current Search binding remains live');}
 }finally{release.resolve();await pending;}
});


const originalGreekCases=[
 {code:'nl',language:'Ολλανδικά',stem:'2f060365486489c84ad015bb93fa55f98971f746400ae85a6dbbdd54385b7e28',bytes:3371,sha:'919e1c01698ceadf0e74eb930c22c0d997dfb568ed39dc73c89b42707e390736',offset:44,length:3327},
 {code:'en',language:'Αγγλικά',stem:'3b81a88bf526758f0074132bdedb756657b23301a626b0dfdf6258a154913ee8',bytes:3041,sha:'def554892d541c98b58f51e6c64de548a0da00ff49b70649d7849311e708f266',offset:40,length:3001},
];
async function originalGreekMember(spec){
 const bytes=await readFile(new URL('../../../../android/app/src/test/resources/el-p855/'+spec.stem+'.wikblb',import.meta.url));
 assert.equal(bytes.length,spec.bytes);assert.equal(createHash('sha256').update(bytes).digest('hex'),spec.sha);
 const source=new RawSource(new Blob([bytes])),index=await buildIndex(source),ranges=[];
 assert.deepEqual([index.metadata.kind,index.metadata.language_code,index.metadata.language],['language',spec.code,spec.language]);
 assert.equal(index.rows.length,1);assert.deepEqual([index.rows[0].title,index.rows[0].offset,index.rows[0].length],['Wiktionary',spec.offset,spec.length]);
 return {id:'app-original-greek-p855-'+spec.code,name:'elwiktionary-20261001-'+spec.stem+'.wikblb',...index,ranges,
  source:{async read(offset,length){
   const bytes=await source.read(offset,length);ranges.push({offset,length,sha256:createHash('sha256').update(bytes).digest('hex')});return bytes;
  }}};
}
for(const native of [false,true])bounded('original Greek p855 route: '+(native?'native adapter':'legacy')+' ordered language identities open their real records',async t=>{
 // Explicit Web view order; no inference from Android keys or database order.
 const members=await Promise.all(originalGreekCases.map(originalGreekMember)),probe=searchBindingProbe(),snapshots=[];
 const h=harness({native,dictionaryInputs:members,searchBinder:probe.bind,holdRead(_hit,entry){snapshots.push(JSON.stringify(entry));}});
 const globals=new Map(['document','fetch','caches'].map(name=>[name,Object.getOwnPropertyDescriptor(globalThis,name)]));let acquisitions=0;
 try{
  // Disabled inline images publish status in a microtask, after renderEntry returns.
  Object.assign(globalThis,{document:h.document,fetch(){acquisitions++;throw Error('Disabled Greek media must not fetch');},caches:{open(){acquisitions++;throw Error('Disabled Greek media must not open cache');}}});
 const expected=originalGreekCases.map(spec=>['app-original-greek-p855-'+spec.code,'app-original-greek-p855-'+spec.code,'Wiktionary','Wiktionary',spec.language,'language','elwiktionary']);
 const searches=()=>h.requests.filter(r=>r.type==='search'),reads=()=>h.requests.filter(r=>r.type==='read');
 for(let selected=0;selected<members.length;selected++){
  await h.requestSearch();const input=native?probe.queries.at(-1):control(h.panel,'Find a word'),raw='  WIKTI  ';
  const type=async text=>{
   input.value=text;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);}else await input.oninput();
   assert.equal(input.value,text);assert.equal(input.isConnected,true);assert.equal(native?probe.queries.at(-1):control(h.panel,'Find a word'),input);
  };
  await type('wiktj');assert.equal(h.status.textContent,'No matches.');assert.equal(native?probe.rows.at(-1).length:h.panel.querySelectorAll('.word').length,0);
  await type(raw);assert.equal(searches().at(-1).args.query,'WIKTI');assert.equal(h.status.textContent,'');
  let rows;
  if(native){assert.deepEqual(h.searchPort.hits.map(listIdentity),expected);rows=probe.rows.at(-1);}
  else{
   rows=h.panel.querySelectorAll('.word');assert.equal(rows.length,2);
   for(let i=0;i<rows.length;i++){
    assert.equal(rows[i].getAttribute('aria-label'),'Open Wiktionary');
    assert.equal(rows[i].querySelector('small').textContent,originalGreekCases[i].language+' · el.wiktionary.org');
   }
  }
  assert.equal(rows.length,2);const chosen=rows[selected];
  if(native){h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:chosen}));await probe.actions.at(-1);}else await chosen.onclick();
  const spec=originalGreekCases[selected],entry=h.replies.at(-1);
  assert.equal(reads().length,selected+1);assert.deepEqual(listIdentity(reads().at(-1).args),expected[selected]);
  assert.deepEqual([entry.title,entry.source_title,entry.language_code,entry.language,entry.source_edition,entry.navigation_context],['Wiktionary','Wiktionary',spec.code,spec.language,'elwiktionary',members[selected].id]);
  assert.equal(JSON.stringify(entry),snapshots[selected],'App rendering must not mutate the returned record');
  assert.equal(h.entry.querySelector('h1').textContent,'Wiktionary');assert.equal(h.status.textContent,'');assert.equal(chosen.isConnected,false);assert.equal(input.isConnected,false);
  if(native)assert.deepEqual(h.attempts.at(-1).entry,entry);else assert.equal(h.legacy.at(-1),entry);
  if(spec.code==='nl'){
   const owners=entry.sections.flatMap(section=>section.blocks).flatMap(block=>block.spans??[]).filter(span=>span.inline_box_group?.atomic);
   assert.equal(owners.length,1);const group=owners[0].inline_box_group,[play,credit]=group.spans;
   assert.equal(group.atomic.nowrap,true);assert.equal(group.atomic.shadow.blur_px,6);assert.equal(group.spans.length,2);
   assert.equal(play.audio_control.icon_only,true);assert.equal(play.target,'File:Nl-Wiktionary.ogg');assert.equal(credit.text,'ⓘ');assert.equal(credit.superscript,true);
   assert.equal(credit.target,'https://el.wiktionary.org/wiki/%CE%91%CF%81%CF%87%CE%B5%CE%AF%CE%BF:Nl-Wiktionary.ogg');
   if(!native){
    const controls=h.entry.querySelectorAll('.phonos-inline-action');assert.equal(controls.length,1);const control=controls[0];
    assert.equal(control.getAttribute('role'),'button');assert.equal(control.getAttribute('aria-label'),'Play audio');assert.equal(control.getAttribute('aria-disabled'),'true');assert.equal(control.parentNode.dataset.mediaState,'disabled');
    const links=h.entry.querySelectorAll('a').filter(a=>a.href===credit.target);assert.equal(links.length,1);assert.equal(links[0].textContent,'ⓘ');assert.equal(links[0].target,'_blank');assert.equal(links[0].rel,'noopener noreferrer');assert.equal(control.contains(links[0]),false);
    const before=h.requests.length;control.dispatchEvent(new Event('click'));assert.equal(h.requests.length,before);assert.equal(control.parentNode.dataset.mediaState,'disabled');
   }
  }
  const history=h.requests.findLast(r=>r.type==='saveState').args.history;
  assert.deepEqual(Array.from(history,listIdentity),expected.slice(0,selected+1).reverse());
 }
 assert.deepEqual(searches().map(request=>request.args.query),['','wiktj','WIKTI','','wiktj','WIKTI']);
 for(let i=0;i<members.length;i++){
  assert.equal(members[i].ranges.length,1,'One normal record-range read per selected physical member');assert.deepEqual([members[i].ranges[0].offset,members[i].ranges[0].length],[originalGreekCases[i].offset,originalGreekCases[i].length]);
 }
 assert.equal(h.opened.length,0);assert.equal(acquisitions,0);if(native)assert.equal(probe.queryFrees,probe.queries.length);
 t.diagnostic(JSON.stringify({members:members.map((member,i)=>({sha256:originalGreekCases[i].sha,hit:expected[i],range:member.ranges[0]})),scope:'Original two raw records through app/read, modeled native/DOM/Worker ports. Explicit Web view order, not Android rank, installed IDs, physical focus/AT or whole Greek edition.'}));
 }finally{
  await Promise.resolve();for(const [name,descriptor]of globals)if(descriptor)Object.defineProperty(globalThis,name,descriptor);else delete globalThis[name];
 }
});


const originalGreekGerman={code:'de',language:'Γερμανικά',stem:'52f8216fe10899751d449506a7789ca765511b2758e293ca699106844a6b786e',bytes:2616,sha:'9fb88cc9a50ab5e9ef3de92e861222a8e8cecf24d0108ae5df05e816811e4bb2',offset:44,length:2572};
for(const native of [false,true])bounded('original Greek p855 German route: '+(native?'native adapter':'legacy')+' preserves the authored dashed-link owner',async t=>{
 const member=await originalGreekMember(originalGreekGerman),probe=searchBindingProbe();let snapshot;
 const h=harness({native,dictionaryInputs:[member],searchBinder:probe.bind,holdRead(_hit,entry){snapshot=JSON.stringify(entry);}});
 const globals=new Map(['document','fetch','caches'].map(name=>[name,Object.getOwnPropertyDescriptor(globalThis,name)]));let acquisitions=0;
 try{
  Object.assign(globalThis,{document:h.document,fetch(){acquisitions++;throw Error('Disabled original media must not fetch');},caches:{open(){acquisitions++;throw Error('Disabled original media must not open cache');}}});
  await h.requestSearch();const input=native?probe.queries.at(-1):control(h.panel,'Find a word'),raw=' WIKTIONARY ';
  input.value=raw;
  if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);}else await input.oninput();
  assert.equal(input.value,raw);assert.equal(h.status.textContent,'');
  const expected=[member.id,member.id,'Wiktionary','Wiktionary','Γερμανικά','language','elwiktionary'];
  let selected;
  if(native){assert.deepEqual(h.searchPort.hits.map(listIdentity),[expected]);assert.equal(probe.rows.at(-1).length,1);selected=probe.rows.at(-1)[0];h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:selected}));await probe.actions.at(-1);}
  else{selected=control(h.panel,'Open Wiktionary');assert.equal(selected.querySelector('small').textContent,'Γερμανικά · el.wiktionary.org');await selected.onclick();}
  const entry=h.replies[0];assert.equal(h.replies.length,1);assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>listIdentity(r.args)),[expected]);
  assert.deepEqual([entry.title,entry.source_title,entry.language_code,entry.language,entry.navigation_context,entry.source_edition],['Wiktionary','Wiktionary','de','Γερμανικά',member.id,'elwiktionary']);
  assert.equal(JSON.stringify(entry),snapshot);assert.equal(h.entry.querySelector('h1').textContent,'Wiktionary');assert.equal(h.status.textContent,'');assert.equal(input.isConnected,false);assert.equal(selected.isConnected,false);
  const owners=entry.sections.flatMap(section=>section.blocks).flatMap(block=>block.spans??[]).filter(span=>span.inline_box_group?.border.bottom.kind==='dashed');
  assert.equal(owners.length,1);const owner=owners[0],box=owner.inline_box_group;
  assert.deepEqual([owner.kind,owner.target],['link','αγγλικά']);assert.deepEqual(box.border.bottom,{kind:'dashed',width:{unit:'px',value:1},color:{kind:'rgb',value:'#dadde3'}});
  assert.equal(box.spans.length,1);assert.deepEqual([box.spans[0].text,box.spans[0].target],['αγγλική','']);
  let old;
  if(native){assert.deepEqual(h.attempts[0].entry,entry);assert.equal(probe.queryFrees,1);}
  else{
   const links=h.entry.querySelectorAll('a').filter(a=>a.href==='#'+encodeURIComponent('αγγλικά')&&a.textContent==='αγγλική');assert.equal(links.length,1);old=links[0];
   const boxes=old.querySelectorAll('.compiled-inline-box');assert.equal(boxes.length,1);assert.equal(boxes[0].style.getPropertyValue('border-bottom'),'1px dashed #dadde3');assert.equal(boxes[0].textContent,'αγγλική');assert.equal(old.querySelectorAll('a').length,0);
   const event=new Event('click',{cancelable:true}),actions=h.linkActions.length;old.dispatchEvent(event);assert.equal(event.defaultPrevented,true);assert.equal(h.linkActions.length,actions+1);await h.linkActions.at(-1);
   const exact=h.requests.filter(r=>r.type==='exact');assert.equal(exact.length,1);assert.deepEqual([exact[0].args.title,exact[0].args.context],['αγγλικά',member.id]);
   assert.equal(h.status.textContent,'Word is not installed in this dictionary.');assert.equal(h.entry.querySelector('h1').textContent,'Wiktionary');assert.equal(h.requests.filter(r=>r.type==='read').length,1);
  }
  assert.deepEqual(Array.from(h.requests.findLast(r=>r.type==='saveState').args.history,listIdentity),[expected]);
  await h.requestSearch();const current=native?probe.queries.at(-1):control(h.panel,'Find a word'),draft=' \uFEFFretained ';
  current.value=draft;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:current}));await probe.actions.at(-1);}else await current.oninput();
  const requests=h.requests.length;
  if(old){old.dispatchEvent(new Event('click',{cancelable:true}));await h.linkActions.at(-1);assert.equal(h.requests.length,requests,'Detached original owner cannot enqueue another exact lookup');}
  assert.equal(current.value,draft);assert.equal(h.status.textContent,'No matches.');assert.equal(h.entry.children.length,0);assert.equal(JSON.stringify(entry),snapshot);assert.equal(acquisitions,0);assert.equal(h.opened.length,0);
  assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['','WIKTIONARY','','\uFEFFretained']);
  assert.equal(member.ranges.length,1);assert.deepEqual([member.ranges[0].offset,member.ranges[0].length],[44,2572]);
  t.diagnostic(JSON.stringify({member_sha256:originalGreekGerman.sha,hit:expected,range:member.ranges[0],owner:{target:owner.target,text:box.spans[0].text,border:box.border.bottom},scope:'Original raw record/app/legacy declaration and event, or native JS forwarding ports. No physical dashed paint, native/WASM, AT, real Worker/IDB or whole edition.'}));
 }finally{await Promise.resolve();for(const [name,descriptor]of globals)if(descriptor)Object.defineProperty(globalThis,name,descriptor);else delete globalThis[name];}
});


// Original Greek p866 source oracle: GreekLexiActivityTest pins the raw member,
// λέξη payload, three-column owner and all 25 link targets in authored order.
// This observes JS declarations/dispatch, not physical column layout or AT.
const originalGreekLexi={stem:'25d77ab928cd7341e3cc64455f93db51c365aeffb6b6558975b28dfac2010667',sha:'0eb5dfd7d1f615bf1ff542402d913eb9a463616e999718fae64a24deda3433d9',payload:'32b090271786774068a293d8607589bfa87a41465aee7be7f84a24364cc897a4',
 targets:['ακυριολεξία','ακυρολεξία','αλεξία','αλεξικός','απλολεξία','αρκτικόλεξο','αυτολεξεί','διάλεξη','δυσλεξία','δυσλεξικός','ενδολεξικός','καταλέξη','κοινολεξία','κυβόλεξο','κυριολεξία','λέξημα','λεξίδιο','λεξικό','λεξούλα','παλιλλεξία','πυκνολεξία','σταυρόλεξο','συνδιάλεξη','υπερλεξικός','υπολεξικός']};
for(const native of [false,true])bounded('original Greek p866 route: '+(native?'native adapter':'legacy')+' preserves column source order and link ownership',async t=>{
 const spec=originalGreekLexi,bytes=await readFile(new URL('../../../../android/app/src/test/resources/el-p866/'+spec.stem+'.wikblb',import.meta.url));
 const digest=value=>createHash('sha256').update(value).digest('hex');assert.deepEqual([bytes.length,digest(bytes)],[136161,spec.sha]);
 const source=new RawSource(new Blob([bytes])),index=await buildIndex(source);
 assert.deepEqual([index.metadata.language_code,index.metadata.language,index.rows.length],['el','Ελληνικά',3]);
 assert.deepEqual(index.rows.map(({title,offset,length})=>[title,offset,length]),[['γένος',43,48925],['λέξη',48980,50192],['συντομογραφία',99202,36959]]);
 const ranges=[],member={id:'app-original-greek-p866-el',name:'elwiktionary-20261001-'+spec.stem+'.wikblb',...index,source:{async read(offset,length){
  const value=await source.read(offset,length);ranges.push({offset,length,sha256:digest(value)});return value;
 }}};
 const probe=searchBindingProbe();let snapshot;
 const h=harness({native,dictionaryInputs:[member],searchBinder:probe.bind,holdRead(_hit,entry){snapshot=JSON.stringify(entry);}});
 const countProbe=h.document.createElement('div'),child=h.document.createElement('span');
 assert.equal(countProbe.childElementCount,0);countProbe.append('text');assert.equal(countProbe.childElementCount,0);countProbe.append(child);assert.equal(countProbe.childElementCount,1);child.remove();assert.equal(countProbe.childElementCount,0);
 const globals=new Map(['document','fetch','caches'].map(name=>[name,Object.getOwnPropertyDescriptor(globalThis,name)]));let acquisitions=0;
 try{
  Object.assign(globalThis,{document:h.document,fetch(){acquisitions++;throw Error('Disabled original media must not fetch');},caches:{open(){acquisitions++;throw Error('Disabled original media must not open cache');}}});
  const expected=title=>[member.id,member.id,title,title,'Ελληνικά','language','elwiktionary'];
  await h.requestSearch();const input=native?probe.queries.at(-1):control(h.panel,'Find a word');
  if(native)assert.deepEqual(h.searchPort.hits.map(listIdentity),['γένος','λέξη','συντομογραφία'].map(expected));
  else assert.deepEqual(h.panel.querySelectorAll('.word').map(row=>row.getAttribute('aria-label')),['Open γένος','Open λέξη','Open συντομογραφία']);
  async function type(raw){
   input.value=raw;
   if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);}else await input.oninput();
   assert.equal(input.value,raw);assert.equal(native?probe.queries.at(-1):control(h.panel,'Find a word'),input);
  }
  await type(' \uFEFFλέξη ');assert.equal(h.status.textContent,'No matches.');
  if(native)assert.deepEqual(h.searchPort.hits,[]);else assert.equal(h.panel.querySelectorAll('.word').length,0);
  await type(' ΛΈΞΗ ');assert.equal(h.status.textContent,'');
  let selected;
  if(native){assert.deepEqual(h.searchPort.hits.map(listIdentity),[expected('λέξη')]);selected=probe.rows.at(-1)[0];assert.equal(probe.rows.at(-1).length,1);h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:selected}));await probe.actions.at(-1);}
  else{selected=control(h.panel,'Open λέξη');assert.equal(selected.querySelector('small').textContent,'Ελληνικά · el.wiktionary.org');await selected.onclick();}
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>listIdentity(r.args)),[expected('λέξη')]);assert.equal(h.replies.length,1);
  const entry=h.replies[0];assert.deepEqual([entry.title,entry.source_title,entry.language_code,entry.language,entry.navigation_context,entry.source_edition],['λέξη','λέξη','el','Ελληνικά',member.id,'elwiktionary']);
  assert.equal(JSON.stringify(entry),snapshot);assert.equal(h.entry.querySelector('h1').textContent,'λέξη');assert.equal(h.status.textContent,'');assert.equal(input.isConnected,false);assert.equal(selected.isConnected,false);
  const containers=[];function visit(block){if(block.container){containers.push(block.container);block.container.blocks.forEach(visit);}}
  entry.sections.flatMap(section=>section.blocks).forEach(visit);
  const owners=containers.filter(value=>value.style.columns);assert.equal(owners.length,1);const owner=owners[0];
  assert.equal(owner.style.columns.count,3);assert.deepEqual(owner.style.width,{length:{unit:'percent',value:80}});assert.deepEqual(owner.style.background,{rgb:'#fbfbff'});
  assert.deepEqual(owner.blocks.map(block=>block.spans[0].target),spec.targets);
  let links=[];
  if(native){assert.deepEqual(h.attempts[0].entry,entry);assert.equal(probe.queryFrees,1);}
  else{
   const columns=h.entry.querySelectorAll('.compiled-container').filter(node=>node.firstElementChild?.tagName==='STYLE'&&node.firstElementChild.textContent.includes('column-count:3'));
   assert.equal(columns.length,1);const css=columns[0].firstElementChild.textContent;
   for(const declaration of ['column-count:3','width:80%','background-color:#fbfbff','column-fill:balance'])assert.ok(css.includes(declaration),declaration);
   links=columns[0].querySelectorAll('a');assert.equal(links.length,25);
   assert.deepEqual(links.map(link=>link.textContent),spec.targets);assert.deepEqual(links.map(link=>link.href),spec.targets.map(target=>'#'+encodeURIComponent(target)));
   for(let i=0;i<links.length;i++){
    const before=h.requests.filter(r=>r.type==='exact').length,actions=h.linkActions.length,event=new Event('click',{cancelable:true});
    links[i].dispatchEvent(event);assert.equal(event.defaultPrevented,true);assert.equal(h.linkActions.length,actions+1);await h.linkActions.at(-1);
    const exact=h.requests.filter(r=>r.type==='exact');assert.equal(exact.length,before+1);assert.deepEqual([exact.at(-1).args.title,exact.at(-1).args.context],[spec.targets[i],member.id]);
    assert.equal(h.status.textContent,'Word is not installed in this dictionary.');assert.equal(h.entry.querySelector('h1').textContent,'λέξη');assert.equal(h.requests.filter(r=>r.type==='read').length,1);
   }
  }
  assert.deepEqual(Array.from(h.requests.findLast(r=>r.type==='saveState').args.history,listIdentity),[expected('λέξη')]);
  await h.requestSearch();const current=native?probe.queries.at(-1):control(h.panel,'Find a word'),raw=' \uFEFFretained ';
  current.value=raw;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:current}));await probe.actions.at(-1);}else await current.oninput();
  const requests=h.requests.length,actions=h.linkActions.length;
  for(const link of links){assert.equal(link.isConnected,false);link.dispatchEvent(new Event('click',{cancelable:true}));}
  await Promise.all(h.linkActions.slice(actions));assert.equal(h.requests.length,requests,'Retired source links cannot address the new Search owner');
  assert.equal(current.value,raw);assert.equal(h.status.textContent,'No matches.');assert.equal(h.entry.children.length,0);assert.equal(JSON.stringify(entry),snapshot);assert.equal(acquisitions,0);assert.equal(h.opened.length,0);
  assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['','\uFEFFλέξη','ΛΈΞΗ','','\uFEFFretained']);
  assert.deepEqual(ranges,[{offset:48980,length:50192,sha256:spec.payload}]);
  t.diagnostic(JSON.stringify({member_sha256:spec.sha,hit:expected('λέξη'),range:ranges[0],columns:owner.style.columns.count,targets:spec.targets,legacy_exact_requests:native?null:h.requests.filter(r=>r.type==='exact').length,scope:'Original raw record through app/reader and JS declaration/event or native JS forwarding. No physical columns, native/WASM paint, accessibility, installed ID, real Worker/IDB or whole edition.'}));
 }finally{await Promise.resolve();for(const [name,descriptor]of globals)if(descriptor)Object.defineProperty(globalThis,name,descriptor);else delete globalThis[name];}
});


for(const native of [false,true])bounded('original Chinese tabiji route: '+(native?'native adapter':'legacy')+' preserves typed ruby and independent actions',async t=>{
 const digest=value=>createHash('sha256').update(value).digest('hex'),bytes=await readFile(new URL('../../../../android/app/src/test/resources/zh-tabiji-typed-ruby.wikblb',import.meta.url));
 const sha='5a674511ec65701532d90c002e9285d76dcbe806c050a488c463b79a24bfcce4';assert.deepEqual([bytes.length,digest(bytes)],[1852,sha]);
 const source=new RawSource(new Blob([bytes])),index=await buildIndex(source),ranges=[];
 assert.deepEqual([index.metadata.kind,index.metadata.language_code,index.metadata.language,index.rows.length],['language','ja','日語',1]);
 assert.deepEqual(index.rows.map(({title,offset,length})=>[title,offset,length]),[['たびぢ',31,1821]]);
 const member={id:'app-original-zh-tabiji-ja',name:'zhwiktionary-20261001-'+digest('日語')+'.wikblb',...index,source:{async read(offset,length){
  const value=await source.read(offset,length);ranges.push({offset,length,sha256:digest(value)});return value;
 }}};
 const probe=searchBindingProbe();let snapshot;
 const h=harness({native,dictionaryInputs:[member],searchBinder:probe.bind,holdRead(_hit,entry){snapshot=JSON.stringify(entry);}});
 const globals=new Map(['document','fetch','caches'].map(name=>[name,Object.getOwnPropertyDescriptor(globalThis,name)]));let acquisitions=0;
 try{
  Object.assign(globalThis,{document:h.document,fetch(){acquisitions++;throw Error('Disabled original media must not fetch');},caches:{open(){acquisitions++;throw Error('Disabled original media must not open cache');}}});
  const expected=[member.id,member.id,'たびぢ','たびぢ','日語','language','zhwiktionary'];
  await h.requestSearch();const input=native?probe.queries.at(-1):control(h.panel,'Find a word'),raw=' たびぢ ';
  input.value=raw;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);}else await input.oninput();
  assert.equal(input.value,raw);assert.equal(h.status.textContent,'');let selected;
  if(native){assert.deepEqual(h.searchPort.hits.map(listIdentity),[expected]);assert.equal(probe.rows.at(-1).length,1);selected=probe.rows.at(-1)[0];h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:selected}));await probe.actions.at(-1);}
  else{selected=control(h.panel,'Open たびぢ');assert.equal(selected.querySelector('small').textContent,'日語 · zh.wiktionary.org');await selected.onclick();}
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>listIdentity(r.args)),[expected]);assert.equal(h.replies.length,1);
  const entry=h.replies[0];assert.deepEqual([entry.title,entry.source_title,entry.language_code,entry.language,entry.navigation_context,entry.source_edition,entry.presentation_version],['たびぢ','たびぢ','ja','日語',member.id,'zhwiktionary','DPRS']);
  assert.equal(h.entry.querySelector('h1').textContent,'たびぢ');assert.equal(h.status.textContent,'');assert.equal(JSON.stringify(entry),snapshot);assert.equal(input.isConnected,false);assert.equal(selected.isConnected,false);
  // Independently literal expectations from the original complete Kotlin oracle.
  assert.equal(entry.sections.length,1);const section=entry.sections[0];assert.deepEqual([section.title,section.anchor,section.anchor_fallback],['日语','日语','.E6.97.A5.E8.AF.AD']);
  assert.equal(section.blocks.length,1);const outer=section.blocks[0].table;assert.equal(outer.rows.length,3);assert.equal(Object.hasOwn(outer,'style'),false,'JS omits the unresolved outer style; Kotlin models that absence as null');
  const text=spans=>spans.map(span=>(span.text||'')+(span.trail||'')).join('');
  assert.equal(text(outer.rows[0].cells[0].spans),'對於 たびぢ 的發音和釋義，請參見下方詞條。');
  assert.equal(text(outer.rows[2].cells[0].spans),'(本詞條「たびぢ (tabidi)」是上方詞條的歷史假名表記。)');
  const inner=outer.rows[1].cells[0].blocks[0].table;assert.equal(inner.rows.length,1);assert.equal(inner.rows[0].cells.length,2);assert.deepEqual(inner.style.width,{unit:'percent',value:100});
  const cell=inner.rows[0].cells[0];assert.deepEqual(cell.style.width,{unit:'percent',value:15});assert.equal(cell.style.vertical_align,'top');assert.equal(cell.spans.length,3);assert.equal(text(cell.spans),'【】');
  const ruby=cell.spans[1].ruby;assert.equal(ruby.segments.length,1);const segment=ruby.segments[0];assert.equal(segment.bases.length,1);assert.equal(segment.annotations.length,1);
  const base=segment.bases[0],annotation=segment.annotations[0];assert.deepEqual([annotation.base_start,annotation.base_count,annotation.level,annotation.explicit_fallback],[0,1,0,false]);
  assert.equal(base.spans.length,1);assert.equal(annotation.spans.length,1);
  for(const [owner,child,scale,label]of [[base.owner,base.spans[0],1.5,'旅路'],[annotation.owner,annotation.spans[0],.75,'たびじ']]){
   assert.deepEqual([owner.font.font_scale,owner.font.font_scale_basis,child.font_scale,child.font_scale_basis,child.kind,child.text,child.target],[scale,'normal_body',scale,'normal_body','link',label,'旅路#日語']);
  }
  assert.equal(annotation.owner.inline_style.line_height.font_relative.factor,1);assert.equal(annotation.owner.inline_style.line_height.font_relative.font.font_scale,.75);
  const meanings=inner.rows[0].cells[1].spans;assert.equal(text(meanings),'[名词] (詩歌) 旅途，旅程');assert.deepEqual(meanings.filter(span=>span.kind==='link').map(span=>span.target),['詩歌','旅途','旅程']);
  const targets=['旅路#日語','旅路#日語','詩歌','旅途','旅程'];let links=[];
  if(native){assert.deepEqual(h.attempts[0].entry,entry);assert.equal(probe.queryFrees,1);}
  else{
   const tables=h.entry.querySelectorAll('table');assert.equal(tables.length,2);assert.equal(tables[0].style.backgroundColor,undefined);assert.equal(tables[1].style.width,'100%');
   const rubies=h.entry.querySelectorAll('ruby');assert.equal(rubies.length,1);assert.equal(rubies[0].style.rubyPosition,'over');
   assert.equal(rubies[0].querySelector('.compiled-ruby-base').textContent,'旅路');assert.equal(rubies[0].querySelector('rt').textContent,'たびじ');
   links=tables[0].querySelectorAll('a');assert.deepEqual(links.map(link=>link.textContent),['旅路','たびじ','詩歌','旅途','旅程']);assert.deepEqual(links.map(link=>link.href),targets.map(target=>'#'+encodeURIComponent(target)));
   for(let i=0;i<links.length;i++){
    const before=h.requests.filter(r=>r.type==='exact').length,actions=h.linkActions.length,event=new Event('click',{cancelable:true});links[i].dispatchEvent(event);
    assert.equal(event.defaultPrevented,true);assert.equal(h.linkActions.length,actions+1);await h.linkActions.at(-1);
    const exact=h.requests.filter(r=>r.type==='exact');assert.equal(exact.length,before+1);assert.deepEqual([exact.at(-1).args.title,exact.at(-1).args.fragment,exact.at(-1).args.context],[i<2?'旅路':targets[i],i<2?'日語':undefined,member.id]);
    assert.equal(h.status.textContent,'Word is not installed in this dictionary.');assert.equal(h.requests.filter(r=>r.type==='read').length,1);
   }
  }
  assert.deepEqual(Array.from(h.requests.findLast(r=>r.type==='saveState').args.history,listIdentity),[expected]);
  await h.requestSearch();const current=native?probe.queries.at(-1):control(h.panel,'Find a word'),draft=' \uFEFFたびぢ ';
  current.value=draft;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:current}));await probe.actions.at(-1);}else await current.oninput();
  const requests=h.requests.length,actions=h.linkActions.length;for(const link of links){assert.equal(link.isConnected,false);link.dispatchEvent(new Event('click',{cancelable:true}));}await Promise.all(h.linkActions.slice(actions));
  assert.equal(h.requests.length,requests);assert.equal(current.value,draft);assert.equal(h.status.textContent,'No matches.');assert.equal(h.entry.children.length,0);assert.equal(JSON.stringify(entry),snapshot);assert.equal(acquisitions,0);assert.equal(h.opened.length,0);
  assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['','たびぢ','','\uFEFFたびぢ']);
  assert.deepEqual(ranges,[{offset:31,length:1821,sha256:'0b15d25188f867387938a721aefe93b3ddb7bc4170ede3c3705f0977dedb2959'}]);
  t.diagnostic(JSON.stringify({member_sha256:sha,hit:expected,range:ranges[0],targets,outer_style_present:Object.hasOwn(outer,'style'),scope:'Original raw DPRS app/read with actual legacy ruby declarations/events or native JS forwarding ports. No physical ruby/font/AT, native WASM, installed UUID, actual Worker/IDB or whole Chinese edition.'}));
 }finally{await Promise.resolve();for(const [name,descriptor]of globals)if(descriptor)Object.defineProperty(globalThis,name,descriptor);else delete globalThis[name];}
});


for(const native of [false,true])bounded('original Chinese Korean route: '+(native?'native adapter':'legacy')+' keeps the box actionless and the child actionable',async t=>{
 const digest=value=>createHash('sha256').update(value).digest('hex'),bytes=await readFile(new URL('../../../../android/app/src/test/resources/zh-geoyigsimjo-c06.wikblb',import.meta.url));
 const sha='d52e17c8ce2d72029d3eedd6f77ac0d09f665f4906bcd8a2405ecdb6d85f5291';assert.deepEqual([bytes.length,digest(bytes)],[935,sha]);
 const source=new RawSource(new Blob([bytes])),index=await buildIndex(source),ranges=[];
 assert.deepEqual([index.metadata.kind,index.metadata.language_code,index.metadata.language,index.rows.length],['language','ko','朝鮮語',1]);
 assert.deepEqual(index.rows.map(({title,offset,length})=>[title,offset,length]),[['거익심조',37,898]]);
 const member={id:'app-original-zh-geoyigsimjo-ko',name:'zhwiktionary-20261001-'+digest('朝鮮語')+'.wikblb',...index,source:{async read(offset,length){
  const value=await source.read(offset,length);ranges.push({offset,length,sha256:digest(value)});return value;
 }}};
 const probe=searchBindingProbe();let snapshot;
 const h=harness({native,dictionaryInputs:[member],searchBinder:probe.bind,holdRead(_hit,entry){snapshot=JSON.stringify(entry);}});
 const globals=new Map(['document','fetch','caches'].map(name=>[name,Object.getOwnPropertyDescriptor(globalThis,name)]));let acquisitions=0;
 try{
  Object.assign(globalThis,{document:h.document,fetch(){acquisitions++;throw Error('Original media-free entry must not fetch');},caches:{open(){acquisitions++;throw Error('Original media-free entry must not open cache');}}});
  const expected=[member.id,member.id,'거익심조','거익심조','朝鮮語','language','zhwiktionary'];
  await h.requestSearch();const input=native?probe.queries.at(-1):control(h.panel,'Find a word'),raw=' 거익심조 ';
  input.value=raw;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);}else await input.oninput();
  assert.equal(input.value,raw);assert.equal(h.status.textContent,'');let selected;
  if(native){assert.deepEqual(h.searchPort.hits.map(listIdentity),[expected]);assert.equal(probe.rows.at(-1).length,1);selected=probe.rows.at(-1)[0];h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:selected}));await probe.actions.at(-1);}
  else{selected=control(h.panel,'Open 거익심조');assert.equal(selected.querySelector('small').textContent,'朝鮮語 · zh.wiktionary.org');await selected.onclick();}
  assert.deepEqual(h.requests.filter(r=>r.type==='read').map(r=>listIdentity(r.args)),[expected]);assert.equal(h.replies.length,1);
  const entry=h.replies[0];assert.deepEqual([entry.title,entry.source_title,entry.language_code,entry.language,entry.navigation_context,entry.source_edition,entry.presentation_version],['거익심조','거익심조','ko','朝鮮語',member.id,'zhwiktionary','DPRY']);
  assert.equal(JSON.stringify(entry),snapshot);assert.equal(h.entry.querySelector('h1').textContent,'거익심조');assert.equal(h.status.textContent,'');assert.equal(input.isConnected,false);assert.equal(selected.isConnected,false);
  // Literal independent graph from GenuineKoreanInlineBoxTest, not native IDs/ranges.
  assert.deepEqual(entry.sections.map(section=>[section.level,section.title,section.anchor,section.anchor_fallback,section.blocks.length]),[[2,'朝鮮語','朝鮮語','.E6.9C.9D.E9.AE.AE.E8.AA.9E',0],[3,'汉字词','汉字词','.E6.B1.89.E5.AD.97.E8.AF.8D',1]]);
  const block=entry.sections[1].blocks[0];assert.equal(block.kind,'paragraph');assert.equal(block.spans.length,10);
  assert.deepEqual(block.spans.map(span=>span.text),['汉字或谚汉混合表记：','거','익','심','조','〈','','〉',' ',' ']);
  const owner=block.spans[6],box=owner.inline_box_group;assert.deepEqual([owner.kind,owner.target,owner.tooltip,owner.background,owner.font_scale,owner.font_scale_basis],['text','','对应汉字','#f5faff',Math.fround(1.1),'normal_body']);
  assert.equal(box.spans.length,1);const child=box.spans[0];assert.deepEqual([child.kind,child.text,child.target,child.language,child.tooltip,child.background,child.font_scale,child.font_scale_basis],['link','去益深造','去益深造','ko','对应汉字','#f5faff',Math.fround(1.1),'normal_body']);
  for(const side of ['top','right','bottom','left']){
   assert.deepEqual(box.padding[side],{unit:'px',value:0});assert.deepEqual(box.border[side],{kind:'solid',width:{unit:'px',value:1},color:{kind:'rgb',value:'#cedff2'}});
  }
  const targets=['거','익','심','조','去益深造'];assert.deepEqual([...block.spans.filter(span=>span.kind==='link').map(span=>span.target),child.target],targets);
  const visible='汉字或谚汉混合表记：거익심조〈去益深造〉  ';assert.equal(visible.length,22);assert.equal(block.spans.map(span=>span.text+(span.inline_box_group?.spans.map(child=>child.text).join('')??'')+span.trail).join(''),visible);
  assert.equal(entry.references.length,0);assert.equal(entry.media.length,0);
  let links=[],outer;
  if(native){assert.deepEqual(h.attempts[0].entry,entry);assert.equal(probe.queryFrees,1);}
  else{
   const paragraphs=h.entry.querySelectorAll('.paragraph');assert.equal(paragraphs.length,1);assert.equal(paragraphs[0].textContent,'汉字或谚汉混合表记：거익심조〈去益深造〉','Ordinary paragraph compacts only the terminal separator spans; source remains unchanged');
   const boxes=paragraphs[0].querySelectorAll('.compiled-inline-box');assert.equal(boxes.length,1);outer=boxes[0];assert.equal(outer.tagName,'SPAN');assert.equal(outer.title,'对应汉字');assert.equal(outer.href,undefined);assert.equal(outer.getAttribute('role'),undefined);
   const nested=outer.querySelectorAll('a');assert.equal(nested.length,1);assert.equal(nested[0].textContent,'去益深造');assert.equal(nested[0].title,'对应汉字');assert.equal(nested[0].querySelectorAll('a').length,0);
   const size=`min(10000px, calc(var(--wikidict-normal-body-size) * ${Math.fround(1.1)}))`;
   assert.equal(outer.parentNode.style.fontSize,size);assert.equal(nested[0].parentNode.style.fontSize,size);assert.equal(outer.style.backgroundColor,'#f5faff');assert.equal(nested[0].firstElementChild.style.backgroundColor,'#f5faff');
   for(const side of ['top','right','bottom','left'])assert.equal(outer.style.getPropertyValue('border-'+side),'1px solid #cedff2');
   const before=h.requests.length,actions=h.linkActions.length,event=new Event('click',{cancelable:true});outer.dispatchEvent(event);
   assert.equal(event.defaultPrevented,false);assert.equal(h.linkActions.length,actions);assert.equal(h.requests.length,before,'Actionless owner cannot dispatch the equal-range child action');
   links=paragraphs[0].querySelectorAll('a');assert.deepEqual(links.map(link=>link.textContent),targets);assert.deepEqual(links.map(link=>link.href),targets.map(target=>'#'+encodeURIComponent(target)));
   for(let i=0;i<links.length;i++){
    const before=h.requests.filter(r=>r.type==='exact').length,actions=h.linkActions.length,event=new Event('click',{cancelable:true});links[i].dispatchEvent(event);
    assert.equal(event.defaultPrevented,true);assert.equal(h.linkActions.length,actions+1);await h.linkActions.at(-1);
    const exact=h.requests.filter(r=>r.type==='exact');assert.equal(exact.length,before+1);assert.deepEqual([exact.at(-1).args.title,exact.at(-1).args.fragment,exact.at(-1).args.context],[targets[i],undefined,member.id]);
    assert.equal(h.status.textContent,'Word is not installed in this dictionary.');assert.equal(h.requests.filter(r=>r.type==='read').length,1);
   }
  }
  assert.deepEqual(Array.from(h.requests.findLast(r=>r.type==='saveState').args.history,listIdentity),[expected]);
  await h.requestSearch();const current=native?probe.queries.at(-1):control(h.panel,'Find a word'),draft=' \uFEFF거익심조 ';
  current.value=draft;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:current}));await probe.actions.at(-1);}else await current.oninput();
  const requests=h.requests.length,actions=h.linkActions.length;for(const link of links){assert.equal(link.isConnected,false);link.dispatchEvent(new Event('click',{cancelable:true}));}outer?.dispatchEvent(new Event('click',{cancelable:true}));await Promise.all(h.linkActions.slice(actions));
  assert.equal(h.requests.length,requests);assert.equal(current.value,draft);assert.equal(h.status.textContent,'No matches.');assert.equal(h.entry.children.length,0);assert.equal(JSON.stringify(entry),snapshot);assert.equal(acquisitions,0);assert.equal(h.opened.length,0);
  assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>r.args.query),['','거익심조','','\uFEFF거익심조']);
  assert.deepEqual(ranges,[{offset:37,length:898,sha256:'4e34d500a29b24594c05807825d1b5414af8126087ce1f3dc8b16f99d60f2266'}]);
  t.diagnostic(JSON.stringify({member_sha256:sha,hit:expected,range:ranges[0],owner_action:false,targets,source_text:visible,scope:'Original raw/app/legacy declaration and callback or native JS forwarding. Controlled DOM ports, not physical box/font/caret/hit bubbling, nativeWASM, AT, installedUUID, Worker/IDB or whole edition.'}));
 }finally{await Promise.resolve();for(const [name,descriptor]of globals)if(descriptor)Object.defineProperty(globalThis,name,descriptor);else delete globalThis[name];}
});

// The supplied native port refuses the table; this checks the adapter, not native layout.
for(const native of [false,true])bounded('table minimum route: '+(native?'native unsupported boundary':'legacy declarations and links'),async()=>{
 const digest=value=>createHash('sha256').update(value).digest('hex');
 const bytes=await readFile(new URL('../../../../android/app/src/test/resources/zh-cheng-khi-minimum229.wikblb',import.meta.url));
 assert.deepEqual([bytes.length,digest(bytes)],[880,'8ace2c6c99c42a29e1fd49e78616873a9f107c58bd3782a58c2adea42dcea8e6']);
 const source=new RawSource(new Blob([bytes])),index=await buildIndex(source),ranges=[];
 const member={id:'test-local-minimum-route',name:'zhwiktionary-20261001-'+digest('泉漳話')+'.wikblb',...index,source:{async read(offset,length){const value=await source.read(offset,length);ranges.push({offset,length,sha256:digest(value)});return value;}}};
 const probe=searchBindingProbe(),h=harness({native,dictionaryInputs:[member],searchBinder:probe.bind,
  ...(native?{mountError:Object.assign(Error('Controlled ordinary table limitation'),{name:'UnsupportedEntry'})}:{})});
 const globals=new Map(['document','fetch','caches'].map(name=>[name,Object.getOwnPropertyDescriptor(globalThis,name)]));let acquisitions=0;
 try{
  Object.assign(globalThis,{document:h.document,fetch(){acquisitions++;throw Error('No media acquisition');},caches:{open(){acquisitions++;throw Error('No media cache');}}});
  await h.requestSearch();const input=native?probe.queries.at(-1):control(h.panel,'Find a word'),raw=' chèng-khì ';
  input.value=raw;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:input}));await probe.actions.at(-1);}else await input.oninput();
  assert.equal(input.value,raw);assert.equal(h.status.textContent,'');
  if(native){assert.equal(h.searchPort.hits.length,1);assert.equal(h.searchPort.hits[0].raw_key,'chèng-khì');h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:probe.rows.at(-1)[0]}));await probe.actions.at(-1);}
  else await control(h.panel,'Open chèng-khì').onclick();
  assert.equal(h.replies.length,1);assert.equal(h.requests.filter(r=>r.type==='read').length,1);const entry=h.replies[0],snapshot=JSON.stringify(entry),table=entry.sections[0].blocks[0].table;
  assert.deepEqual(table.style.min_width,{unit:'percent',value:70});assert.equal(Object.hasOwn(table.style,'width'),false);let links=[];
  if(native){
   assert.equal(h.attempts.length,1);assert.deepEqual(h.attempts[0].entry,entry);assert.equal(h.entry.dataset.nativeArticle,'unsupported');assert.match(h.entry.textContent,/Controlled ordinary table limitation/);assert.equal(h.legacy.length,0);assert.equal(h.handles.length,0);
  }else{
   assert.equal(h.legacy[0],entry);assert.equal(h.status.textContent,'');const tables=h.entry.querySelectorAll('table');assert.equal(tables.length,1);const rendered=tables[0],wrap=rendered.parentNode;
   assert.equal(wrap.className,'table-scroll');assert.equal(wrap.style.width,undefined);assert.equal(wrap.style.maxWidth,undefined);assert.equal(wrap.getAttribute('aria-label'),'Scrollable table');assert.equal(wrap.tabIndex,0);
   assert.equal(rendered.style.minWidth,'70%');assert.equal(rendered.style.width,undefined);assert.equal(rendered.style.border,'1px solid #797979');assert.equal(rendered.style.marginLeft,'1px');
   const cell=rendered.querySelector('td');assert.equal(cell.style.paddingLeft,'calc(var(--wikidict-normal-body-size) * 0.5)');assert.equal(cell.style.backgroundColor,undefined);assert.equal(rendered.style.backgroundColor,undefined);
   assert.equal(cell.textContent,'關於「chèng-khì」的發音和釋義，請見「正氣」。（此詞是「正氣」的白話字。）');assert.equal(cell.querySelectorAll('br').length,1);
   const ordered=node=>node.tagName==='BR'?'\n':node.text+node.children.map(ordered).join('');assert.equal(ordered(cell),'關於「chèng-khì」的發音和釋義，請見「正氣」。\n（此詞是「正氣」的白話字。）');
   links=cell.querySelectorAll('a');assert.deepEqual(links.map(link=>link.textContent),['正氣','正氣','白話字']);
   for(let i=0;i<links.length;i++){
    const before=h.requests.filter(r=>r.type==='exact').length,event=new Event('click',{cancelable:true});links[i].dispatchEvent(event);assert.equal(event.defaultPrevented,true);await h.linkActions.at(-1);
    const requests=h.requests.filter(r=>r.type==='exact');assert.equal(requests.length,before+1);assert.deepEqual([requests.at(-1).args.title,requests.at(-1).args.fragment,requests.at(-1).args.context],[i<2?'正氣':'白話字',i<2?'漢語':undefined,member.id]);
    assert.equal(h.status.textContent,'Word is not installed in this dictionary.');
   }
  }
  await h.requestSearch();const current=native?probe.queries.at(-1):control(h.panel,'Find a word'),draft=' \uFEFFchèng-khì ';
  current.value=draft;if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:current}));await probe.actions.at(-1);}else await current.oninput();
  const before=h.requests.length,start=h.linkActions.length;for(const link of links){assert.equal(link.isConnected,false);link.dispatchEvent(new Event('click',{cancelable:true}));}await Promise.all(h.linkActions.slice(start));
  assert.equal(h.requests.length,before);assert.equal(current.value,draft);assert.equal(h.status.textContent,'No matches.');assert.equal(h.entry.children.length,0);assert.equal(JSON.stringify(entry),snapshot);assert.equal(acquisitions,0);
  assert.deepEqual(ranges,[{offset:41,length:839,sha256:'51afcf8efa708281fb4fe388cd8385e980626c5e99b6b17fe3f04d0d66610fb1'}]);
 }finally{await Promise.resolve();for(const [name,descriptor]of globals)if(descriptor)Object.defineProperty(globalThis,name,descriptor);else delete globalThis[name];}
});

const minimumEntry=(style,geometry)=>({title:'Synthetic minimum style',sections:[{title:'Body',blocks:[{kind:'table',table:{...(geometry?{geometry}:{}),style,rows:[{cells:[{spans:[{kind:'text',text:'cell'}]}]}]}}]}]});
function declaration(entry){
 const h=harness({native:false}),old=Object.getOwnPropertyDescriptor(globalThis,'document');
 try{globalThis.document=h.document;const root=renderEntry(entry,()=>{throw Error('No automatic action');},{collapseOtherSections:false});const table=root.querySelector('table');assert.ok(table);return {root,table,wrap:table.parentNode};}
 finally{if(old)Object.defineProperty(globalThis,'document',old);else delete globalThis.document;}
}
bounded('table minimum declarations: independent dimensions and percentage containing block',()=>{
 for(const [unit,value,css]of [['px',0,'0px'],['px',12.5,'12.5px'],['em',.5,'calc(var(--wikidict-normal-body-size) * 0.5)'],['percent',0,'0%'],['percent',70,'70%'],['percent',101,'101%']]){
  const entry=minimumEntry({min_width:{unit,value}}),before=JSON.stringify(entry),{table,wrap}=declaration(entry);
  assert.equal(table.style.minWidth,css);assert.equal(table.style.width,undefined);assert.equal(wrap.style.width,unit==='percent'?undefined:'fit-content');assert.equal(JSON.stringify(entry),before);
 }
 const both=declaration(minimumEntry({width:{unit:'px',value:10},min_width:{unit:'percent',value:70}}));assert.equal(both.table.style.width,'10px');assert.equal(both.table.style.minWidth,'70%');assert.equal(both.wrap.style.width,undefined);
 const geometry=declaration(minimumEntry({min_width:{unit:'percent',value:70}},{width:{unit:'percent',value:80}}));assert.equal(geometry.table.style.width,'80%');assert.equal(geometry.table.style.minWidth,'70%');assert.equal(geometry.wrap.style.width,undefined);
 const precedence=declaration(minimumEntry({width:{unit:'px',value:10},min_width:{unit:'percent',value:70}},{width:{unit:'percent',value:80}}));assert.equal(precedence.table.style.width,'10px');assert.equal(precedence.table.style.minWidth,'70%');
 const ordinary=declaration(minimumEntry({border:{none:{}}}));assert.equal(ordinary.wrap.style.width,'fit-content');assert.equal(ordinary.table.style.minWidth,undefined);
});
bounded('table minimum declarations: reject malformed field without widening cell schema',()=>{
 for(const value of [{unit:'vw',value:10},{unit:'percent',value:-1},{unit:'em',value:NaN},{unit:'px',value:Infinity},{unit:'px',value:1e39},{unit:'px',value:'1'},{unit:'px'},{value:1},{unit:'px',value:1,extra:0},[],true,null,Object.assign(Object.create({value:1}),{unit:'px'}),Object.assign(Object.create({value:1}),{unit:'px',extra:0})])assert.throws(()=>declaration(minimumEntry({width:{unit:'px',value:10},min_width:value})),/Invalid compiled rich content/);
 const cell=minimumEntry({border:{none:{}}});cell.sections[0].blocks[0].table.rows[0].cells[0].style={min_width:{unit:'percent',value:70}};assert.throws(()=>declaration(cell),/Invalid compiled container/);
 const unknown=minimumEntry({min_width:{unit:'px',value:1},minimum_width:{unit:'px',value:1}});assert.throws(()=>declaration(unknown),/Invalid table style field/);
});

bounded('Italian crepans table preserves case rows and number groups in the reading view', async () => {
  const bytes = await readFile(new URL('../../testdata/it-float-body/crepans.dpr', import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'),
    '73e12e7e2e0717ab9dc1079a1c5659d37899d6d25baf43e1a858d7d4dbdb01f2');
  const entry = decode(bytes, {kind: 'language', title: 'crepans', language: 'latino', language_code: 'la'});
  const {root, table, wrap} = declaration(entry);
  assert.equal(root.querySelectorAll('table').length, 1);
  assert.equal(wrap.style.cssFloat, 'right');

  checkCrepansRows(declensionRows(table));
});


bounded('delayed native Saved remount restores lost focus but leaves newly claimed navigation focus alone',async()=>{
 for(const claimed of [false,true]){
  const entered=latch(),release=latch();let hold=false;
  const lists=savedListPort(async()=>{if(hold){entered.resolve();await release.promise;}},true);
  const h=harness({wordLists:lists.api,focusPort(el){h.document.activeElement=el;}});
  await h.openHit();await control(h.entry,'Bookmark').onclick();await h.requestRoute('saved');
  const old=lists.mounted.at(-1),[remove]=old.removals;assert.equal(old.hits.length,1);
  remove.focus();hold=true;
  h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:remove}));
  const pending=lists.actions.at(-1);
  try{
   await entered.promise;
   const nav=h.document.createElement('button');h.document.getElementById('dock').append(nav);
   // Model focus dropping to body after removal, or an intervening Tab on the same route.
   (claimed?nav:h.document.body).focus();
   release.resolve();await pending;
   assert.equal(lists.mounted.at(-1).hits.length,0);assert.equal(old.freed,1);
   assert.ok(h.document.activeElement===(claimed?nav:h.panel.querySelector('h1')));
  }finally{release.resolve();}
 }
});

bounded('leaving while a native page is replacing its widgets releases the old article after the turn', async () => {
  const order=[];
  let leaving;
  const h=harness({beforeTurn() {
    order.push('turn entered');
    leaving=h.requestSearch();
    order.push('route left');
  }});
  await h.openHit();
  const handle=h.handles[0], free=handle.free.bind(handle);
  handle.free=()=>{order.push('free');free();};
  pagingControls(h).next.onclick();
  await leaving;
  assert.deepEqual(order,['turn entered','route left','free']);
  assert.equal(handle.freed,1);
  assert.equal(handle.host.firstChild,null);
  assert.equal(h.entry.dataset.nativeArticle,undefined);
});

bounded('a second pager event inside a native page borrow does not report a failed turn', async () => {
  const events=[];
  const h=harness({beforeTurn(row) {
    events.push(row);
    if(events.length===1)pagingControls(h).next.onclick();
  }});
  await h.openHit();
  const {next,feedback}=pagingControls(h);
  next.onclick();
  assert.deepEqual(events,[4]);
  assert.equal(h.entry.dataset.nativeArticle,'native');
  assert.equal(feedback.textContent,'Rows 5–8 of 10.');
});

bounded('native word-list adapter removes only the contradictory German selection, not its valid raw key',async()=>{
 const spec=originalGermanFigures.find(s=>s.page===519864),bytes=await readFile(new URL('../../testdata/de-tiff/p519864.wikblb',import.meta.url));
 assert.equal(createHash('sha256').update(bytes).digest('hex'),spec.sha);
 const raw=new RawSource(new Blob([bytes])),index=await buildIndex(raw),loads=[];
 const member={id:'retained-de',name:'dewiktionary-20261001-'+createHash('sha256').update(index.metadata.language).digest('hex')+'.wikblb',
  ...index,source:{read(offset,n){loads.push([offset,n]);return raw.read(offset,n);}}};
 const hit=exact(collections([member]),{context:member.id,title:spec.title});
 // Valid lookup key, inconsistent source labels; no mutation of either blob or user store.
 const bad={...hit,source_edition:'svwiktionary'}, entries=[bad,hit];
 const lists=savedListPort(undefined,true),h=harness({wordLists:lists.api,dictionaryInputs:[member],
  storedState:{saved:entries,history:[],settings:{},sources:[],scores:{}}});
 await h.ready;await h.requestRoute('saved');
 const act=async leaf=>{h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf}));await lists.actions.at(-1);};
 const first=lists.mounted.at(-1);
 await act(first.rows[0]);assert.match(h.status.textContent,/Selected word differs/);assert.deepEqual(loads,[]);
 await act(first.removals[0]);
 const next=lists.mounted.at(-1);assert.notEqual(next,first);
 assert.deepEqual(Array.from(next.hits,v=>[v.title,v.source_edition]),[[spec.title,'dewiktionary']]);
 await act(next.rows[0]);
 assert.deepEqual(loads,[[spec.offset,spec.length]]);assert.equal(h.replies.at(-1).title,spec.title);
 const saved=h.requests.filter(r=>r.type==='saveState').at(-1).args;
 assert.deepEqual(Array.from(saved.saved,v=>v.source_edition),['dewiktionary']);
 assert.deepEqual(Array.from(saved.history,v=>v.title),[spec.title]);
});

bounded('native History restores a legacy language from the selected Greek member, not from its same-title neighbor',async()=>{
 const members=await Promise.all(originalGreekCases.map(originalGreekMember)),views=collections(members);
 const make=m=>exact(views,{context:m.id,title:'Wiktionary'});
 const valid=make(members[0]),wrong={...valid,language:make(members[1]).language};
 const {kind,language,...legacy}=valid;
 const lists=savedListPort(undefined,true),h=harness({wordLists:lists.api,dictionaryInputs:members,
  storedState:{history:[wrong,legacy],saved:[{...wrong,clue:'Other language'},{...valid,clue:'Old clue'}],settings:{},sources:[],scores:{}}});
 await h.ready;await h.requestRoute('history');
 const rows=lists.mounted.at(-1).rows,act=async leaf=>{
  h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf}));await lists.actions.at(-1);
 };
 await act(rows[0]);assert.match(h.status.textContent,/Selected word differs/);
 assert.deepEqual(members.map(m=>m.ranges.length),[0,0]);
 await act(rows[1]);assert.deepEqual(members.map(m=>m.ranges.length),[1,0]);
 const written=h.requests.filter(r=>r.type==='saveState').at(-1).args;
 assert.deepEqual(Array.from(written.history,h=>[h.language,h.kind]),[[valid.language,valid.kind],[wrong.language,wrong.kind]]);
 assert.equal(written.saved[0].clue,'Other language');assert.notEqual(written.saved[1].clue,'Old clue');
});

bounded('native Saved opens a legacy neutral Cherokee alias without relabelling another stored role',async()=>{
 const raw=await readFile(new URL('../../testdata/chr-redirect/aliases.wikblb.xz',import.meta.url));
 assert.equal(createHash('sha256').update(raw).digest('hex'),'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3');
 const source=await openSource(new Blob([raw])),index=await buildIndex(source),loads=[];
 const m={id:'old-alias-file',name:'chrwiktionary-20261001-aliases.wikblb.xz',...index,
  rows:index.rows.map(({source_kind,...row})=>row),source:{read(pos,len){loads.push([pos,len]);return source.read(pos,len);}}};
 const selected=exact(collections([m]),{context:m.id,title:'Abandon'}),legacy={...selected,kind:'alias'},wrong={...legacy,kind:'rhymes'};
 const lists=savedListPort(undefined,true),h=harness({wordLists:lists.api,dictionaryInputs:[m],
  storedState:{saved:[{...legacy,clue:'old'},{...wrong,clue:'keep'}],history:[legacy,wrong],scores:{},sources:[],settings:{}}});
 await h.ready;await h.requestRoute('saved');
 const rows=lists.mounted.at(-1).rows;
 const act=async leaf=>{h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf}));await lists.actions.at(-1);};
 await act(rows[1]);assert.match(h.status.textContent,/Selected word differs/);assert.deepEqual(loads,[]);
 await act(rows[0]);
 const row=index.rows.find(r=>r.raw_key==='1\tAbandon');
 assert.deepEqual(loads,[[row.offset,row.length]]);
 const reply=h.replies.at(-1);
 assert.equal(reply.redirect.followed,false);assert.equal(reply.redirect.target_title,'abandon');
 const saved=h.requests.filter(r=>r.type==='saveState').at(-1).args;
 for(const name of ['saved','history']) assert.deepEqual(Array.from(saved[name],v=>[v.title,v.kind,v.context]),
  [['Abandon','language',m.id],['Abandon','rhymes',m.id]]);
 assert.equal(saved.saved[1].clue,'keep');
});

for(const native of [false,true])bounded('Load more preserves the live query and rejects an obsolete page: '+(native?'native adapter':'stock'),async()=>{
 const member=await originalAudioMember(originalAudioCases[0]),probe=searchBindingProbe(),started=latch(),release=latch();
 const candidates=Array.from({length:175},(_,i)=>({title:'choice '+i,raw_key:'choice '+i,dictionary:'choices',context:'choices',kind:'language'}));
 let delay=false,fail=true;
 const h=harness({native,dictionaryInputs:[member],searchBinder:probe.bind,holdSearch:async(args,reply)=>{
  if(args.query!=='')return;
  const offset=args.cursor?.offset??0,end=Math.min(offset+80,candidates.length);
  reply.hits=candidates.slice(offset,end);reply.total=candidates.length;
  if(end<candidates.length)reply.next={offset:end,revision:0,query:''};
  if(offset===80&&fail){fail=false;throw Error('Page unavailable');}
  if(delay&&offset===160){started.resolve();await release.promise;throw Error('Late search page');}
 }});
 const size=()=>native?probe.rows.at(-1).length:h.panel.querySelectorAll('.word').length;
 await h.requestSearch();
 const editor=native?probe.queries[0]:control(h.panel,'Find a word'),more=control(h.panel,'Load more search results');
 assert.equal(size(),80);await more.onclick();assert.equal(h.status.textContent,'Page unavailable');assert.equal(size(),80);
 await more.onclick();assert.equal(h.status.textContent,'160 of 175 suggestions');assert.equal(size(),160);
 delay=true;const late=more.onclick();await started.promise;
 try{
  await more.onclick(); // A second activation cannot start a duplicate continuation.
  editor.value=originalAudioCases[0].title;
  if(native){h.panel.dispatchEvent(Object.assign(new Event('input'),{leaf:editor}));await probe.actions.at(-1);}
  else await editor.oninput();
  assert.ok(editor.isConnected);assert.equal(more.isConnected,false);assert.equal(size(),1);
  release.resolve();await late;
  assert.equal(size(),1);assert.equal(h.status.textContent,'');
  assert.deepEqual(h.requests.filter(r=>r.type==='search').map(r=>[r.args.query,r.args.cursor?.offset??0]),[
   ['',0],['',80],['',80],['',160],[editor.value,0]]);
  assert.ok(!h.requests.some(r=>r.type==='read'||r.type==='saveState'));
  if(native){assert.deepEqual(probe.queries,[editor]);assert.equal(probe.focuses,1);}
 }finally{release.resolve();await late;}
});

bounded('native word-list actions retain two language targets of the identical Cherokee redirect selection',async()=>{
  const {retainedCherokeeMembers}=await import('../../cherokee-fixtures.mjs');
  const members=await retainedCherokeeMembers(true),owners=members.filter(m=>m.metadata.kind==='language');
  const views=collections(members),title='Abstinence',target='abstinence';
  const hits=owners.map(m=>({...exact(views,{context:m.id,title}),clue:'old: '+m.metadata.language}));
  const lists=savedListPort(undefined,true),h=harness({wordLists:lists.api,dictionaryInputs:members,
    storedState:{saved:hits,history:[],sources:[],scores:{},settings:{historyLimit:10}}});
  await h.ready;
  const act=async(which,id,remove=false)=>{
    await h.requestRoute(which);
    const mount=lists.mounted.at(-1),i=mount.hits.findIndex(hit=>hit.context===id);assert.ok(i>=0);
    const leaf=(remove?mount.removals:mount.rows)[i];
    h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf}));await lists.actions.at(-1);
  };
  for(const m of owners){
    await act('saved',m.id);
    const value=h.replies.at(-1);
    assert.deepEqual([value.title,value.language,value.redirect?.followed,value.redirect?.source_title,value.navigation_context],
      [target,m.metadata.language,true,title,m.id]);
    assert.equal(JSON.stringify(value.sections).includes('ᎠᏑᎳᎪᎢᏍᏗ'),m.id==='english');
    assert.equal(control(h.entry,'Bookmark').getAttribute('aria-pressed'),'true');
  }
  const state=()=>h.requests.filter(r=>r.type==='saveState').at(-1).args;
  assert.deepEqual(Array.from(state().history,x=>x.context),['unclassified','english']);
  assert.deepEqual(Array.from(state().saved,x=>x.context),['english','unclassified']);
  assert.notEqual(state().saved[0].clue,state().saved[1].clue);
  await act('saved','english',true);
  assert.deepEqual(Array.from(state().saved,x=>x.context),['unclassified']);
  assert.equal(lists.focusTargets.at(-1).target,lists.mounted.at(-1).removals[0]);
  await act('history','english');
  assert.equal(h.replies.at(-1).language,owners[0].metadata.language);
  assert.equal(control(h.entry,'Bookmark').getAttribute('aria-pressed'),'false');
});

bounded('native list removals settle in order and a failed save restores a revisited list',async()=>{
  const {retainedCherokeeMembers}=await import('../../cherokee-fixtures.mjs');
  const members=await retainedCherokeeMembers(true),views=collections(members);
  const hits=members.filter(m=>m.metadata.kind==='language').map(m=>exact(views,{context:m.id,title:'Abstinence'}));
  const gates=[latch(),latch()],entered=[latch(),latch()],writes=[];
  const lists=savedListPort(undefined,true),h=harness({wordLists:lists.api,dictionaryInputs:members,
    storedState:{saved:hits,history:hits,settings:{historyLimit:10}},
    holdSave:async snapshot=>{
      const i=writes.length;writes.push(snapshot.saved.map(row=>row.context));
      if(i<2){entered[i].resolve();await gates[i].promise;throw Error('Rejected save '+i);}
    }});
  await h.ready;await h.requestRoute('saved');
  const mount=lists.mounted.at(-1),remove=(m,i)=>{
    h.panel.dispatchEvent(Object.assign(new Event('click'),{leaf:m.removals[i]}));return lists.actions.at(-1);
  };
  const a=remove(mount,0);await entered[0].promise;
  const b=remove(mount,1);
  // Repeated activation while either write is admitted is not a retry after failure.
  const duplicateA=remove(mount,0),duplicateB=remove(mount,1);
  try{
    assert.equal(writes.length,1);assert.equal(mount.freed,0,'No committed removal yet');
    await h.requestRoute('history');await h.requestRoute('saved');
    assert.deepEqual(Array.from(lists.mounted.at(-1).hits,r=>r.context),['unclassified']);
    gates[0].resolve();await a;await entered[1].promise;
    assert.deepEqual(Array.from(lists.mounted.at(-1).hits,r=>r.context),['english','unclassified']);
    await h.requestRoute('history');const current=lists.mounted.at(-1);
    gates[1].resolve();await b;
    assert.equal(lists.mounted.at(-1),current);assert.equal(current.freed,0);assert.equal(h.status.textContent,'Rejected save 1');
    // Each failed request removed only its own row, and neither was replayed.
    assert.deepEqual(writes.map(rows=>Array.from(rows)),[['unclassified'],['english']]);
    await h.requestRoute('saved');assert.deepEqual(Array.from(lists.mounted.at(-1).hits,r=>r.context),['english','unclassified']);
    await remove(lists.mounted.at(-1),0);
    assert.deepEqual(Array.from(lists.mounted.at(-1).hits,r=>r.context),['unclassified']);
    assert.equal(writes.length,3);
  }finally{gates.forEach(g=>g.resolve());await Promise.all([a,b,duplicateA,duplicateB]);}
});
