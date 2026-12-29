import {articleDefaults} from './article-defaults.js';
import {readingLinkParts,sourceSpecialPageURL,isSourceSpecialPageTitle,safeURL} from './validate.js';
import {renderEntry,revealFragment,revealReadingAncestors,readingDisclosureState,restoreReadingDisclosures,validateInlineDestinationLayout} from './renderer.js';
import {entryClue as clue,hitKey as key,sameListedWord,refreshSavedClue} from './preview.js';
import {mediaView,trimMedia,clearMedia,loadInlineImage,inlineImageActionURL} from './media.js';
const $=id=>document.getElementById(id),panel=$('panel'),entryView=$('entry');
const pending=new Map();let sequence=0,worker,workerError;
try{worker=new Worker('./import-worker.js',{type:'module'});}catch(error){workerError=error;}
if(worker){
 worker.onmessage=({data})=>{const p=pending.get(data.id);if(p){pending.delete(data.id);data.error?p.reject(Error(data.error)):p.resolve(data.value);}};
 worker.onerror=worker.onmessageerror=()=>{
  if(workerError)return;
  // No request id is available: retire this connection without replaying writes.
  // The worker may still finish accepted changes; do not terminate it here.
  workerError=Error('Reader connection failed. Pending changes may have completed; reload before trying again.');
  for(const p of pending.values())p.reject(workerError);
  pending.clear();
 };
}
const call=(type,args={})=>new Promise((resolve,reject)=>{
 if(workerError){reject(workerError);return;}
 const id=++sequence;pending.set(id,{resolve,reject});
 try{worker.postMessage({id,type,args});}catch(error){pending.delete(id);reject(error);}
});
const defaults={darkMode:'system',historyLimit:100,mediaCacheMb:100,quizLength:10,...articleDefaults,randomPool:'all'};
let state={history:[],saved:[],scores:{},settings:{...defaults},sources:[]},page='search',current=null,currentHit=null,libraries=[],searchVersion=0,renderVersion=0,startupBlocked=false;
const node=(tag,text,cls)=>{const n=document.createElement(tag);if(text!==undefined)n.textContent=text;if(cls)n.className=cls;return n;};
const button=(text,label,action,cls)=>{const b=node('button',text,cls);b.type='button';b.setAttribute('aria-label',label||text);b.onclick=()=>performAction(action);return b;};
const status=(text,error=false)=>{$('status').textContent=text;$('status').classList.toggle('error',error);};
// Invoke the action before awaiting so Import keeps direct user-gesture timing.
async function performAction(action){try{return await action();}catch(error){status(error.message,true);}}
// Only obsolete read failures belong to an abandoned view; mutation/save errors still surface.
async function readForView(type,args,isCurrent){try{return await call(type,args);}catch(error){if(isCurrent())throw error;}}
let readingTrail=[],pronunciation;
// A multiline dictionary link may have several disjoint boxes. A bounding
// box or DOM focus alone cannot tell whether a visible box hits this link.
function exposedReadingLink(link){
 for(const r of link.getClientRects()){
  const left=Math.max(0,r.left),right=Math.min(window.innerWidth,r.right);
  const top=Math.max(0,r.top),bottom=Math.min(window.innerHeight,r.bottom);
  if(right>left&&bottom>top&&link.contains(document.elementFromPoint((left+right)/2,(top+bottom)/2)))return true;
 }
 return false;
}
function readingPosition(activatedAnchor){
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__){
  if(__WIKIDICT_NATIVE_ARTICLE__.hasDirectDocument())
   return {...documentReadingPosition(undefined,activatedAnchor),directDocument:true};
  return {hit:{...currentHit},nativeRow:__WIKIDICT_NATIVE_ARTICLE__.snapshot(),scroll:[window.scrollX,window.scrollY]};
 }else{
  // A pointer need not have focused the ordinary article link it activated.
  const origin=current?.kind==='language'&&!current.redirect&&!current.alias?activatedAnchor:undefined;
  return documentReadingPosition(readingDisclosureState(entryView),origin);
 }
}
const articleTablePorts='.table-scroll,table.compiled-caption-scroll';
function tablePortOwner(port){
 const section=port.closest('details[id]'),table=port.matches('table')?port:port.querySelector(':scope > table');
 if(!section?.id||!table?.rows.length)return null;
 return [section.id,port.localName,table.rows.length,table.rows[0].cells.length,table.rows[table.rows.length-1].cells.length];
}
function scrolledReadingTables(link){
 const all=entryView.querySelectorAll(articleTablePorts),saved=[];
 for(let index=0;index<all.length;++index){
  const port=all[index],x=port.scrollLeft,y=port.scrollTop;
  if(!(x||y)||(link&&port.contains(link)))continue;
  const owner=tablePortOwner(port);
  if(owner)saved.push({index,owner,x,y});
 }
 return saved;
}
function restoreScrolledTables(saved){
 if(!saved?.length)return;
 const all=entryView.querySelectorAll(articleTablePorts);
 for(const {index,owner,x,y} of saved){
  const port=all[index],now=port&&tablePortOwner(port);
  if(now&&now.every((field,i)=>field===owner[i]))port.scrollTo({left:x,top:y,behavior:'instant'});
 }
}
function documentReadingPosition(disclosures,activatedAnchor){
 const links=[...entryView.querySelectorAll('a')],activated=activatedAnchor?links.indexOf(activatedAnchor):-1;
 const index=activated>=0?activated:links.indexOf(document.activeElement);
 const link=index<0?null:links[index],ports=[];
 // A page may be scrolled inside an inflection table, independently of the
 // window. A focused link also owns reflow adjustment along its path.
 for(let el=link?.parentElement,depth=0;el&&el!==entryView;el=el.parentElement,++depth){
  const width=el.classList.contains('table-scroll')?el.clientWidth:undefined;
  if(width!==undefined||el.scrollLeft||el.scrollTop)
   ports.push({depth,tag:el.localName,cls:el.getAttribute('class'),x:el.scrollLeft,y:el.scrollTop,width});
 }
 return {hit:{...currentHit},tables:scrolledReadingTables(link),disclosures,details:[...entryView.querySelectorAll('details')].map(el=>el.open),
  scroll:[window.scrollX,window.scrollY],link:link&&{index,href:link.getAttribute('href'),ports,
   viewport:exposedReadingLink(link)?[window.innerWidth,window.innerHeight]:null}};
}
function restoreReadingPosition(previous,restoreFocus=true){
 const version=renderVersion;
 const details=[...entryView.querySelectorAll('details')];
 if(details.length===previous.details.length)details.forEach((el,i)=>{
  // Closing leaves this section's own summary visible, but must not
  // hide a control the reader has just focused inside its body.
  if(restoreFocus||previous.details[i]||!el.contains(document.activeElement)||
     el.querySelector(':scope > summary')?.contains(document.activeElement))el.open=previous.details[i];
 });
 if(typeof __WIKIDICT_NATIVE_MODE__==='undefined'||!__WIKIDICT_NATIVE_MODE__)
  restoreReadingDisclosures(entryView,previous.disclosures);
 if(!restoreFocus)return; // The reader moved focus while this direct document mounted.
 restoreScrolledTables(previous.tables);
 const link=previous.link&&entryView.querySelectorAll('a')[previous.link.index];
 if(link&&link.getAttribute('href')===previous.link.href){
  if(typeof __WIKIDICT_NATIVE_MODE__==='undefined'||!__WIKIDICT_NATIVE_MODE__)
   revealReadingAncestors(entryView,link);
  const ports=previous.link.ports||[];
  for(let el=link.parentElement,depth=0,i=0;el&&el!==entryView&&i<ports.length;el=el.parentElement,++depth){
   if(depth!==ports[i].depth)continue;
   const {tag,cls,x,y,width}=ports[i++];
   if(el.localName!==tag||el.getAttribute('class')!==cls)continue;
   el.scrollTo({left:x,top:y,behavior:'instant'});
   // A saved offset can be valid but no longer expose the same cell after
   // reflow. Adjust this table only, from the innermost scrollport out.
   if(width!==undefined&&el.clientWidth!==width&&el.scrollWidth>el.clientWidth){
    const left=el.getBoundingClientRect().left+el.clientLeft,right=left+el.clientWidth;
    const r=link.getBoundingClientRect();
    const dx=r.left<left&&r.right<right?Math.max(r.left-left,r.right-right):
             r.right>right&&r.left>left?Math.min(r.left-left,r.right-right):0;
    if(dx)el.scrollBy({left:dx,behavior:'instant'});
   }
  }
  link.focus({preventScroll:true});
 }
 else entryView.focus({preventScroll:true});
 // Restoring focus can synchronously navigate or start another read.
 if(page!=='reading'||renderVersion!==version)return;
 window.scrollTo(previous.scroll[0],previous.scroll[1]);
 const size=previous.link?.viewport;
 // An absolute document offset may now point above or below the old link.
 // Don't undo intentional scrolling away, steal focus, or reset local tables.
 if(size&&link===document.activeElement&&(size[0]!==window.innerWidth||size[1]!==window.innerHeight)&&!exposedReadingLink(link)){
  const r=[...link.getClientRects()].find(r=>r.height&&r.width&&r.right>0&&r.left<window.innerWidth);
  if(r)window.scrollBy({top:(r.top+r.bottom-window.innerHeight)/2,behavior:'instant'});
 }
}
async function back(){const previous=readingTrail.at(-1);if(previous)await open(previous.hit,undefined,{restore:previous});}
let saveTimer;function flushSave(){clearTimeout(saveTimer);saveTimer=null;return call('saveState',state);}
function save(){clearTimeout(saveTimer);saveTimer=setTimeout(()=>flushSave().catch(e=>status(e.message,true)),80);}
const systemTheme=matchMedia('(prefers-color-scheme:dark)');
function theme(){document.documentElement.dataset.theme=state.settings.darkMode==='system'?(systemTheme.matches?'dark':'light'):state.settings.darkMode;}
systemTheme.addEventListener('change',()=>{if(state.settings.darkMode==='system')theme();});
function title(text){panel.append(node('h1',text));}
let searchMount,wordListMount,settingsMount,cardsMount,challengeMount,dictionariesMount;
function navigate(next){return performAction(()=>{
 if(startupBlocked)return;
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__){searchVersion++;searchMount?.dispose();searchMount=undefined;}
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__){
  wordListMount?.dispose();wordListMount=undefined;
  settingsMount?.dispose();settingsMount=undefined;
  cardsMount?.dispose();cardsMount=undefined;
  challengeMount?.dispose();challengeMount=undefined;
  dictionariesMount?.dispose();dictionariesMount=undefined;
  __WIKIDICT_NATIVE_ARTICLE__.dispose();
 }
 page=next;renderVersion++;panel.replaceChildren();entryView.replaceChildren();status('');$('dock').classList.remove('away');if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)nativeDock.select(page);else document.querySelectorAll('[data-page]').forEach(b=>{const active=b.dataset.page===next||(next==='reading'&&b.dataset.page==='search')||(next==='dictionaries'&&b.dataset.page==='settings');b.setAttribute('aria-current',active?'page':'false');});window.scrollTo(0,0);pronunciation=undefined;globalThis.speechSynthesis?.cancel();
 if(next==='search')return search();else if(next==='history'||next==='saved')return wordList(next);else if(next==='learn')return learn();else if(next==='settings')return settings();else if(next==='dictionaries')return dictionaries();else if(next==='reading'){
  if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)return renderWord(arguments[1]);
  return renderWord();
 }
});}
async function open(hit,fragment,{fromLink=false,restore=null,originPosition=null}={}){if(!hit)return;const previous=fromLink&&page==='reading'&&currentHit?(originPosition??readingPosition()):null;const version=++renderVersion;status('Opening…');const reply=await readForView('read',hit,()=>version===renderVersion);if(version!==renderVersion)return;
 let value=reply,migrated=false;
 if(reply.selection_hit){
  const {selection_hit,...entry}=reply;
  if(hit.kind==='alias' && selection_hit.kind!=='alias'){
   // The Reader decoded the old neutral alias key. Update only this exact
   // stored selection, preserving other roles, contexts, scores and visits.
   for(const list of ['saved','history']){
    let changed=false;
    const updated=state[list].map(row=>{
     if(row.kind!=='alias'||!sameListedWord(row,hit))return row;
     changed=true;return {...row,...selection_hit};
    });
    if(changed){state[list]=updated;migrated=true;}
   }
  }
  hit=selection_hit.kind==='language' && entry.kind==='language' && !entry.redirect && !entry.alias
   ? selection_hit : {...hit,...selection_hit};
  value=entry;
 }
 const preview=clue(value),saved=refreshSavedClue(state.saved,hit,preview),savedChanged=saved!==state.saved;state.saved=saved;
 const remember=!restore&&state.settings.historyLimit>0;
 if(remember){const item={...hit,clue:preview,at:Date.now()};state.history=[item,...state.history.filter(x=>!sameListedWord(x,hit))].slice(0,state.settings.historyLimit);}
 let historyError;
 if(savedChanged||migrated)await flushSave();
 else if(remember){
  try{await flushSave();}
  catch(error){historyError=error.message;}
 }
 if(version!==renderVersion){
  if(historyError)status(historyError,true);
  return;
 }
 if(restore){if(readingTrail.at(-1)!==restore)return;readingTrail.pop();}
 else if(previous)readingTrail.push(previous);
 else readingTrail=[];
 current=value;currentHit=hit;
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__){
  // Back restores an actual presented row (including zero), not the alias's
  // default destination. A fresh visit still honors that stored fragment.
  const row=restore?.nativeRow,defaultFragment=row===undefined&&value.redirect?.followed?value.redirect.fragment:'';
  const anchor=fragment===undefined?defaultFragment:fragment;
  const opening=navigate('reading',{fragment:anchor,restore:row});
  const owner=renderVersion;
  if(historyError)status(historyError,true);
  entryView.focus({preventScroll:true});
  await opening;
  if(restore&&page==='reading'&&currentHit===hit&&renderVersion===owner){
   // Only the same installed direct-document route owns these disclosures
   // and anchor occurrences. Paged/unsupported articles keep their row path.
   if(restore.directDocument&&__WIKIDICT_NATIVE_ARTICLE__.hasDirectDocument()){
    restoreReadingPosition(restore,document.activeElement===entryView);
   }else window.scrollTo(...restore.scroll);
  }else if(!restore&&anchor&&page==='reading'&&currentHit===hit&&renderVersion===owner&&
           __WIKIDICT_NATIVE_ARTICLE__.hasDirectDocument()){
   // Bindings load asynchronously. A section request must not reclaim focus
   // from an action or dock control the user reached while it was loading.
   if(!__WIKIDICT_NATIVE_ARTICLE__.revealFragment(anchor,document.activeElement===entryView)&&
      !historyError&&!$('status').classList.contains('error'))status('Section could not be opened in this entry.');
  }
 }else{
  navigate('reading');
  if(historyError)status(historyError,true);
  if(restore){const restorationVersion=renderVersion;await new Promise(requestAnimationFrame);if(page!=='reading'||renderVersion!==restorationVersion||currentHit!==hit)return;restoreReadingPosition(restore);return;}
  const anchor=fragment===undefined?(value.redirect?.followed?value.redirect.fragment:''):fragment;
  if(!revealFragment(entryView,anchor)&&entryView.firstElementChild){
   // The entry itself opened. Don't imply that its requested section did,
   // or replace a more specific rendering/history error with this notice.
   if(anchor&&!historyError&&!$('status').classList.contains('error'))status('Section could not be opened in this entry.');
   entryView.focus({preventScroll:true});
  }
 }
}
async function openLink(target,targetFragment,activatedAnchor){
 const {title:name,fragment:anchor,lookupTitle}=readingLinkParts(target,targetFragment);
 if(isSourceSpecialPageTitle(name)){
  const url=sourceSpecialPageURL(target,current?.source_edition,targetFragment);
  if(url)window.open(url,'_blank','noopener,noreferrer');else status('Source edition is unavailable for this link.');
  return;
 }
 if(name){
  // Preserve the activated link and its view before an asynchronous lookup
  // or chooser gives the user time to move focus elsewhere.
  const originPosition=readingPosition(activatedAnchor);
  const version=++renderVersion,isCurrent=()=>page==='reading'&&version===renderVersion;
  const result=await readForView('exact',{title:lookupTitle,
   fragment:anchor,context:current?.navigation_context||currentHit?.context||currentHit?.dictionary,offerLanguages:true},isCurrent);
  if(!isCurrent())return;
  if(!result){status('Word is not installed in this dictionary.');return;}
  if(result.choices)chooseLinkLanguage(name,result.choices,isCurrent,originPosition);
  else await open(result,anchor,{fromLink:true,originPosition});
 }else if(anchor){++renderVersion;
  const message='Section could not be opened in this entry.';
  let found;
  if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__){
   if(!__WIKIDICT_NATIVE_ARTICLE__.hasDirectDocument()){status('Section navigation is unsupported in the native article view.');return;}
   found=__WIKIDICT_NATIVE_ARTICLE__.revealFragment(anchor);
  }else found=revealFragment(entryView,anchor);
  if(!found)status(message);
  else if($('status').textContent===message&&!$('status').classList.contains('error'))status('');
 }
}
function chooseLinkLanguage(title,choices,isCurrent,originPosition){
 const dialog=node('dialog',undefined,'link-languages');
 const heading=node('h2',`Choose a language for ${title}`);
 heading.id='link-language-title';
 dialog.setAttribute('aria-labelledby',heading.id);
 const list=node('div',undefined,'word-list');
 for(const hit of choices){
  list.append(button(hit.language,hit.language,()=>{
   dialog.close();
   if(isCurrent())return open(hit,undefined,{fromLink:true,originPosition});
  }));
 }
 status('');
 dialog.append(heading,list,button('Cancel','Cancel',()=>dialog.close()));
 dialog.addEventListener('close',()=>dialog.remove(),{once:true});
 panel.append(dialog);
 dialog.showModal();
}
function speechLocale(tag){
 if(typeof tag!=='string')return null;
 try{return new Intl.Locale(tag.trim().replaceAll('_','-'));}catch{return null;}
}
function offlineVoice(voices,requested,device){
 // As on Android, honor a matching local default first. For an unqualified
 // dictionary language, prefer the device dialect, not the first engine row.
 const preferred=requested.region||requested.script||device?.language!==requested.language?requested:device;
 let best=null,score=-1;
 for(const voice of voices){
  if(!voice.localService)continue;
  const locale=speechLocale(voice.lang);
  if(locale?.language!==requested.language)continue;
  if(voice.default)return voice;
  const rank=locale.baseName===preferred.baseName?3:
   preferred.region&&locale.region===preferred.region&&(!preferred.script||locale.script===preferred.script)?2:
   locale.baseName===requested.language?1:0;
  if(rank>score){best=voice;score=rank;}
 }
 return best;
}
function speak(){
 if(!current)return;
 pronunciation=undefined;
 const lang=speechLocale(current.language_code);
 if(!lang?.language||lang.language==='und'){status('No language is identified for offline pronunciation.');return;}
 const synth=globalThis.speechSynthesis;
 if(!synth||typeof SpeechSynthesisUtterance!=='function'){status('Offline pronunciation is unavailable in this browser.');return;}
 const voice=offlineVoice(synth.getVoices(),lang,speechLocale(navigator.language));
 const unavailable='No offline voice for this language is installed.';
 if(!voice){status(unavailable);return;}
 const failure='Offline pronunciation failed. You can try again.';
 const speech=new SpeechSynthesisUtterance(current.title);
 speech.voice=voice;speech.lang=voice.lang;
 // cancel() may deliver an old error synchronously or after navigation.
 pronunciation=speech;
 speech.onend=()=>{if(pronunciation===speech)pronunciation=undefined;};
 speech.onerror=()=>{
  if(pronunciation!==speech)return;
  pronunciation=undefined;
  // Don't erase an unrelated storage/Reader error with delayed voice feedback.
  if(!$('status').classList.contains('error'))status(failure,true);
 };
 if([unavailable,failure].includes($('status').textContent))status('');
 try{synth.cancel();synth.speak(speech);}
 catch(error){if(pronunciation===speech)pronunciation=undefined;throw error;}
}
function setBookmarkState(button,saved){
 button.textContent=saved?'◆':'◇';button.setAttribute('aria-pressed',String(saved));
}
function renderWord(){
 if(!current){navigate('search');return;}
 const actions=node('div',undefined,'word-actions'),saved=state.saved.some(x=>sameListedWord(x,currentHit));
 const bookmark=button(saved?'◆':'◇','Bookmark',async()=>{
  if(bookmark.getAttribute('aria-disabled')==='true')return;
  const previous=state.saved,exists=state.saved.some(x=>sameListedWord(x,currentHit));
  const updated=exists?state.saved.filter(x=>!sameListedWord(x,currentHit)):[{...currentHit,clue:clue(current)},...state.saved];
  state.saved=updated;
  bookmark.setAttribute('aria-disabled','true');
  try{await flushSave();setBookmarkState(bookmark,!exists);}
  catch(error){
   if(state.saved===updated){
    state.saved=previous;
    // The user may have reopened this exact selection while storage was
    // settling. Update its live control without replacing the article or focus.
    if(page==='reading' && currentHit && sameListedWord(hit,currentHit)){
     const live=entryView.querySelector('.article-bookmark');
     if(live)setBookmarkState(live,previous.some(item=>sameListedWord(item,currentHit)));
    }
    if(page==='saved'){
     // Reconcile this list without navigating: an admitted read still owns its reply.
     try{await refreshWordList('saved',updated);}
     catch(refreshError){throw new AggregateError([error,refreshError],error.message);}
    }
   }
   throw error;
  }
  finally{bookmark.removeAttribute('aria-disabled');}
 },'article-bookmark');
 bookmark.setAttribute('aria-pressed',String(saved));
 if(readingTrail.length)actions.append(button('←','Back',back));
 actions.append(button('◖','Pronounce word offline',speak),bookmark);
 const entry=current,hit=currentHit;
 const owns=()=>page==='reading'&&current===entry&&currentHit===hit&&entryView.contains(actions);
 for(const b of actions.children){
  const click=b.onclick;
  b.onclick=event=>{if(owns())return click.call(b,event);};
 }
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__){
  return __WIKIDICT_NATIVE_ARTICLE__.mount({
   entryView,entry,hit,actions,settings:state.settings,fragment:arguments[0]?.fragment,restore:arguments[0]?.restore,
   onFindWord:readingTrail.length?undefined:()=>owns()&&navigate('search'),
   onInternal:(target,fragment,anchor)=>owns()&&performAction(()=>openLink(target,fragment,anchor)),
   onExternal:target=>owns()&&performAction(()=>{
    const url=safeURL(target,entry.source_edition);
    if(url)window.open(url,'_blank','noopener,noreferrer');else status('Unsupported external link in the native article.');
   }),
  });
 }else{
  const generation=renderVersion;
  try{
   const content=renderEntry(current,function(target,fragment){
    return owns()&&performAction(()=>openLink(target,fragment,this));
   },state.settings,(m,canonicalIdentity)=>mediaView(m,state.settings,current.source_edition,canonicalIdentity),(el,image,occurrence)=>loadInlineImage(el,image,state.settings,current.source_edition,occurrence),(target,targetFragment)=>inlineImageActionURL(target,current.source_edition,targetFragment));
   // Keep the actions beside the heading without narrowing the whole flow root.
   const actionParent=content.querySelector('.compiled-table-flow')??content;
   actionParent.prepend(actions);
   entryView.append(content);
   validateInlineDestinationLayout(entryView);
  }catch(error){
   if(page!=='reading'||renderVersion!==generation||current!==entry||currentHit!==hit)return;
   // A refused layout is not a readable article. Drop even a partially
   // mounted body, but keep the exact lookup identity and a way to leave it.
   const prior=readingTrail.length>0;
   const leave=button(prior?'←':'Find a word',prior?'Back':'Find a word',()=>{
    if(page==='reading'&&current===entry&&currentHit===hit&&entryView.contains(leave))
     return prior?back():navigate('search');
   });
   // The live status can also owe the user a storage error. Keep the
   // rendering reason with this entry, without creating a second live region.
   const reason=node('p','This entry could not be displayed. '+error.message);
   // Use the lookup identity, not the failed rich title or the UI language.
   const title=node('h1',entry.title);title.lang=entry.language_code||'';title.dir='auto';
   entryView.replaceChildren(node('p',entry.language||entry.kind,'entry-language'),title,reason,leave);
   throw error;
  }
 }
}
// A compiled title may contain literal U+FEFF. Trim other ECMAScript padding only at the edges.
function trimSearchQuery(value){
 const padding=c=>c!=='\uFEFF'&&/\s/u.test(c);
 let start=0,end=value.length;
 while(start<end&&padding(value[start]))start++;
 while(end>start&&padding(value[end-1]))end--;
 return value.slice(start,end);
}
function searchFeedback(reply){
 if(!Array.isArray(reply?.hits)||typeof reply.hasDictionaries!=='boolean'||(!reply.hasDictionaries&&reply.hits.length))
  throw Error('Invalid search response');
 return reply.hits.length?'':reply.hasDictionaries?'No matches.':'Add a dictionary in Settings.';
}
// Keep the editor and its composition alive while extending the current query.
function searchPager(query,current,publish){
 let more,next,shown=0,total,busy=false;
 function dispose(){more?.remove();more=null;}
 function accept(reply,append=false){
  const feedback=searchFeedback(reply),reset=append&&reply.reset===true;
  const first=reset?0:shown,end=first+reply.hits.length;
  if((append&&!reset&&(!reply.hits.length||reply.total!==total))||
     (reply.total!==undefined&&(!Number.isSafeInteger(reply.total)||reply.total<end||
       (end<reply.total)!==!!reply.next))||
     (reply.next&&(reply.total===undefined||reply.next.query!==query||reply.next.offset!==end||!Number.isSafeInteger(reply.next.revision))))
   throw Error('Invalid search continuation');
  const focused=append ? document.activeElement : null,returnToNew=append&&focused===more;
  const replacedRow=reset&&focused?.closest('#matches .word');
  publish(reply.hits,append&&!reset);
  if(!current())return;
  shown=end;total=reply.total;next=reply.next;
  if(next){
   if(!more)more=button('Load more','Load more search results',extend);
   if(panel.lastElementChild!==more)panel.append(more);
  }else dispose();
  const progress=total!==undefined?shown+' of '+total+' suggestions':feedback;
  status(reset?('Dictionary collection changed. '+progress).trimEnd():progress);
  if(returnToNew&&current())(panel.querySelectorAll('#matches .word')[first]??document.getElementById('query'))?.focus();
  // A reset is a different collection snapshot, not another page of the old
  // one. If its focused row vanished, don't select a replacement by ordinal.
  else if(replacedRow&&!replacedRow.isConnected&&current()&&document.activeElement===document.body)
   document.getElementById('query')?.focus({preventScroll:true});
 }
 async function extend(){
  if(!current()||busy||!next)return;
  busy=true;more.setAttribute('aria-disabled','true');renderVersion++;
  try{
   const reply=await readForView('search',{query,includeCollectionState:true,cursor:next},current);
   if(current())accept(reply,true);
  }finally{busy=false;if(current()&&more)more.removeAttribute('aria-disabled');}
 }
 return {accept,dispose};
}
async function nativeSearch(){
 const start=searchVersion, current=v=>page==='search'&&searchVersion===v;
 let published=-1,mount,initial,pager;
 let wasm;
 try{wasm=await __WIKIDICT_SEARCH_API__.loadBindings(location.origin);}catch(error){if(current(start))throw error;return;}
 if(!current(start))return;
 const update=async(value,edited=false)=>{
  const v=++searchVersion;
  pager?.dispose();if(!current(v))return;
  if(edited){mount.replace([],[]);if(!current(v))return;status('Searching…');}
  const query=trimSearchQuery(value);
  const reply=await readForView('search',{query,includeCollectionState:true},()=>current(v));
  if(!current(v))return;
  let hits=[];
  pager=searchPager(query,()=>current(v),(batch,append)=>{
   // Existing native handles accept a complete ordered selection. Preserve a
   // result focused during delivery as well as the original search editor.
   const active=append&&document.activeElement?.closest('#matches .word');
   const index=active?Array.prototype.indexOf.call(panel.querySelectorAll('#matches .word'),active):-1;
   const next=append?hits.concat(batch):batch;mount.replace(next,next.map(sourceLabel));
   hits=next;
   if(!current(v))return;
   published=v;
   if(index>=0&&document.activeElement===document.getElementById('query'))panel.querySelectorAll('#matches .word')[index]?.focus();
  });
  pager.accept(reply);
 };
 try{
  mount=__WIKIDICT_SEARCH_API__.bindSearch(wasm,panel,{onQuery:value=>{
   // Focus may deliver input before the binding returns; admit only after claim.
   if(!mount){if(current(start))initial=value;return;}
   if(searchMount!==mount||page!=='search')return;
   renderVersion++;return performAction(()=>update(value,true));
  },onHit:hit=>performAction(()=>searchMount===mount&&current(published)&&open(hit))});
 }catch(error){if(current(start))throw error;return;}
 if(!current(start)){mount.dispose();return;}
 searchMount=mount;
 const draft=initial;initial=undefined;
 if(draft!==undefined)renderVersion++;
 return update(draft??'',draft!==undefined);
}
function search(){if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)return nativeSearch();else return legacySearch();}
function legacySearch(){title('Find a word');const input=node('input');input.id='query';input.type='search';input.dir='auto';input.placeholder='Search your dictionaries';input.setAttribute('aria-label','Find a word');const matches=node('div',undefined,'word-list');matches.id='matches';panel.append(input,matches);
 const owns=()=>page==='search'&&input.parentNode===panel&&matches.parentNode===panel;
 try{input.focus();}catch(error){if(owns())throw error;return;}
 let pager;
 const update=async(edited=false)=>{
  if(!owns())return;
  const version=++searchVersion,current=()=>owns()&&version===searchVersion;
  pager?.dispose();if(!current())return;
  if(edited){matches.replaceChildren();if(!current())return;status('Searching…');}
  const query=trimSearchQuery(input.value);
  const reply=await readForView('search',{query,includeCollectionState:true},current);
  if(!current())return;
  pager=searchPager(query,current,(hits,append)=>{
   const rows=hits.map(h=>{const row=wordButton(h,()=>current()&&row.parentNode===matches);return row;});
   if(append)matches.append(...rows);else matches.replaceChildren(...rows);
  });
  pager.accept(reply);
 };
 input.oninput=()=>{if(!owns())return;renderVersion++;return performAction(()=>update(true));};return update();
}
function sourceLabel(item){const edition=item.source_edition||libraries.find(d=>d.id===(item.context||item.dictionary))?.source_edition;return edition?' · '+edition.slice(0,-10).replaceAll('_','-')+'.wiktionary.org':'';}
function wordDetail(hit){return (hit.language||hit.kind)+sourceLabel(hit);}
function wordButton(hit,owns,detail=wordDetail(hit),openHit=open){
 const b=button(undefined,'Open '+hit.title,()=>{if(!owns||owns())return openHit(hit);},'word');
 b.setAttribute('aria-description',hit.clue?detail+'. '+hit.clue:detail);
 b.append(node('bdi',hit.title),node('small',detail));if(hit.clue)b.append(node('p',hit.clue));return b;
}
const removingRows={saved:new Set(),history:new Set()};
let pendingListRemoval=Promise.resolve(),openingListRow;
function listedWordAction(which,hit,remove){
 const locate=rows=>{
  const index=rows.indexOf(hit);
  if(index>=0)return index;
  const identity=key(hit);return rows.findIndex(item=>sameListedWord(item,hit,identity));
 };
 const rows=state[which],selected=rows[locate(rows)];
 if(!selected)return;
 if(!remove){
  const opening=open(selected),owner={which,selected,version:renderVersion};
  openingListRow=owner;
  return opening.finally(()=>{if(openingListRow===owner)openingListRow=undefined;});
 }
 const queued=removingRows[which];
 if(queued.has(hit)||queued.has(selected))return;
 queued.add(selected);
 // Retire only the in-flight read of this exact list selection. A different
 // row (including the same spelling in another language) still owns its reply.
 if(openingListRow?.which===which && openingListRow.version===renderVersion &&
    sameListedWord(openingListRow.selected,selected))++renderVersion;
 // Serialize admitted removals. A second failed write must not restore a
 // snapshot which already incorporates another uncommitted deletion.
 const edit=pendingListRemoval.then(async()=>{
  const live=state[which],i=locate(live);
  if(i<0)return;
  const heading=page===which?panel.firstElementChild:null;
  if(heading)status('');
  const next=live.slice();next.splice(i,1);state[which]=next;
  try{await flushSave();}
  catch(error){
   if(state[which]===next){
    state[which]=live;
    // A newly entered list may already show the optimistic snapshot. The
    // original mount still has its row and its focus; leave it undisturbed.
    if(page===which && panel.firstElementChild!==heading){
     try{await refreshWordList(which,next);}
     catch(refreshError){throw new AggregateError([error,refreshError],error.message);}
    }
   }
   throw error;
  }
  if(heading && heading.parentNode===panel && page===which)
   await refreshWordList(which,live,i);
 }).finally(()=>queued.delete(selected));
 pendingListRemoval=edit.catch(()=>{});return edit;
}
async function nativeWordList(which,heading){
 const owns=()=>page===which&&heading.parentElement===panel;
 let wasm;
 try{wasm=await __WIKIDICT_WORD_LIST_API__.loadBindings(location.origin);}catch(error){if(owns())throw error;return;}
 if(!owns())return;
 const hits=state[which];
 wordListMount=__WIKIDICT_WORD_LIST_API__.bindWordList(wasm,panel,heading,which,hits,hits.map(sourceLabel),
  (hit,index,remove)=>performAction(()=>{
   if(!owns())return;
   return listedWordAction(which,hit,remove);
  }));
 return wordListMount;
}
async function refreshWordList(which,shownRows,removedIndex){
 // Replace only this list, not the route: an admitted read still owns its
 // reply. Preserve a different surviving row if focus moved during the write.
 const active=document.activeElement,sourceRow=active?.closest?.('.word-row');
 const headingFocused=active===panel.firstElementChild;
 const row=sourceRow && panel.contains(sourceRow)?Array.from(panel.querySelectorAll('.word-row')).indexOf(sourceRow):-1;
 const col=row<0?-1:Array.from(sourceRow.querySelectorAll('button')).indexOf(active);
 const old=wordListMount;wordListMount=undefined;old?.dispose();panel.replaceChildren();
 const mounting=wordList(which),heading=panel.firstElementChild,mount=await mounting;
 if(!mount || page!==which || heading?.parentNode!==panel ||
    (document.activeElement?.isConnected && document.activeElement!==document.body))return;
 if(col>=0){
  // Writes keep surviving hit objects, including homographs with different
  // dictionary owners. Restore the same action, not merely the same slot.
  const survivor=state[which].indexOf(shownRows[row]);
  const target=survivor<0?null:panel.querySelectorAll('.word-row')[survivor]?.querySelectorAll('button')[col];
  if(target)target.focus();else mount.focusAfterRemoval(row);
 }else if(headingFocused){heading.tabIndex=-1;heading.focus();}
 else if(removedIndex!==undefined)mount.focusAfterRemoval(removedIndex);
}
function wordList(which){title(which==='history'?'History':'Saved');
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)return nativeWordList(which,panel.lastElementChild);
 else{
  const heading=panel.lastElementChild,list=node('div',undefined,'word-list'),removals=[];
  for(const hit of state[which]){
   const row=node('div',undefined,'word-row'),owns=()=>page===which&&list.parentNode===panel&&row.parentNode===list;
   const detail=wordDetail(hit),remove=button('×','Remove '+hit.title,()=>{
    if(!owns())return;
    return listedWordAction(which,hit,true);
   });
   remove.setAttribute('aria-description',detail);removals.push(remove);
   row.append(wordButton(hit,owns,detail,item=>listedWordAction(which,item,false)),remove);list.append(row);
  }
  panel.append(list);if(!state[which].length)panel.append(node('p',which==='history'?'Words you open will appear here.':'Bookmark a word to keep it here.'));
  return {focusAfterRemoval(index){
   if(page!==which||list.parentNode!==panel||heading.parentNode!==panel)return;
   const target=removals[Math.min(index,removals.length-1)];
   if(target){if(list.contains(target))target.focus();}else{heading.tabIndex=-1;heading.focus();}
  }};
 }
}
function toggle(label,field,owns){const row=node('label',undefined,'preference'),input=node('input');input.type='checkbox';input.checked=state.settings[field];input.setAttribute('role','switch');input.onchange=()=>{if(owns())setPreference(field,input.checked);};row.append(node('span',label),input);panel.append(row);}
function slider(label,field,max,log,owns,min=0){const row=node('label',undefined,'slider'),head=node('span'),value=node('output'),input=node('input');input.type='range';input.min=log?0:min;input.max=log?1:max;input.step=log?'any':1;input.value=log?Math.log1p(state.settings[field])/Math.log1p(max):state.settings[field];input.setAttribute('aria-label',label);
 const number=()=>log?Math.round(Math.expm1(Number(input.value)*Math.log1p(max))):Number(input.value);
 const show=()=>{const n=number();value.textContent=n===0?'Off':field==='mediaCacheMb'?(n>=1024?(n/1024).toFixed(1)+' GB':n+' MB'):n.toLocaleString();};input.oninput=()=>{if(owns())show();};input.onchange=()=>{if(owns())setPreference(field,number());};show();head.append(node('span',label),value);row.append(head,input);panel.append(row);}
function segments(values,selected,action){const row=node('div',undefined,'segments');for(const value of values){const b=button(value,value,()=>action(value));b.setAttribute('aria-pressed',value===selected);row.append(b);}return row;}
function setPreference(field,value){
 state.settings[field]=value;
 if(field==='darkMode')theme();
 if(field==='historyLimit'&&value>0)state.history=state.history.slice(0,value);
 if(field==='mediaCacheMb')trimMedia(value).catch(e=>status(e.message,true));
 save();
}
function settingsCommand(action){
 switch(action){
  case 'dictionaries':return navigate('dictionaries');
  case 'clearMedia':return clearMedia();
  case 'clearHistory':state.history=[];save();status('History cleared.');break;
  case 'resetScores':state.scores={};save();status('Scores reset.');break;
 }
}
async function nativeSettings(){
 const version=renderVersion,owns=()=>page==='settings'&&version===renderVersion;
 let wasm;
 try{wasm=await __WIKIDICT_SETTINGS_API__.loadBindings(location.origin);}catch(error){if(owns())throw error;return;}
 if(!owns())return;
 const view=__WIKIDICT_SETTINGS_API__.bindSettings(wasm,panel,state.settings,readRequest=>performAction(()=>{
  if(!owns())return;
  let request;
  try{request=readRequest();}catch(error){if(owns())throw error;return;}
  if(!owns()||!request)return; // native focus may have synchronously turned the route
  const [field,value]=request;
  if(request.length===1)return settingsCommand(field);
  setPreference(field,value);
  if(field==='darkMode'||field==='randomPool')status('');
  view.bind(field,value);
 }));
 settingsMount=view;
}
function settings(){
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)return nativeSettings();
 else return stockSettings();
}
function stockSettings(){
 const version=renderVersion,owns=()=>page==='settings'&&version===renderVersion;
 const command=action=>{if(owns())return settingsCommand(action);};
 const choose=(field,value)=>{if(!owns())return;setPreference(field,value);return navigate('settings');};
 title('Settings');panel.append(button('Dictionaries →','Dictionaries',()=>command('dictionaries'),'wide-link'));panel.append(node('h2','Atmosphere'),segments(['system','light','dark'],state.settings.darkMode,value=>choose('darkMode',value)));
 panel.append(node('h2','Start folded'));for(const [label,field] of [['Pronunciation','collapsePronunciation'],['Etymology','collapseEtymology'],['Other sections','collapseOtherSections']])toggle(label,field,owns);
 panel.append(node('h2','Images & sound'));toggle('Load images online','allowImages',owns);toggle('Play online audio','allowAudio',owns);toggle('Play online video','allowVideo',owns);slider('Media cache','mediaCacheMb',4096,true,owns);panel.append(button('Clear cached media','Clear cached media',()=>command('clearMedia')));
 panel.append(node('h2','Your trail'));slider('Remember words','historyLimit',100000,true,owns);panel.append(button('Clear history','Clear history',()=>command('clearHistory')));
 panel.append(node('h2','A little practice'));slider('Questions per round','quizLength',50,false,owns,3);panel.append(segments(['all','history','saved'],state.settings.randomPool,value=>choose('randomPool',value)),button('Reset scores','Reset scores',()=>command('resetScores')));
}
let libraryReads=0,lastLibraryRead=0;
async function refresh(){
 const read=++libraryReads,listed=await call('list');
 if(read>lastLibraryRead){libraries=listed;lastLibraryRead=read;}
}
async function importFile(file){
 if(!file)return;
 const version=renderVersion;
 status('Indexing dictionary…');await call('import',{file});
 // The accepted write still updates shared data, not a later route's UI.
 await refresh();
 if(page==='dictionaries'&&version===renderVersion)navigate('dictionaries');
}
function allowedCatalogueURL(url){return url.protocol==='https:'&&!url.username&&!url.password;}
function parseList(text){if(text.length>2*1024*1024)throw Error('Catalogue too large');return text.split(/\r?\n/).map(s=>s.trim()).filter(s=>s&&!s.startsWith('#')).map(line=>{const [url,label,bytes,sha256,...extra]=line.split('\t'),u=new URL(url);if(!allowedCatalogueURL(u)||extra.length||sha256&&!/^[a-f0-9]{64}$/i.test(sha256)||bytes&&(!Number.isSafeInteger(+bytes)||+bytes<=0))throw Error('Invalid catalogue row');return {url:u.href,label:label||u.pathname.split('/').pop(),bytes:bytes?+bytes:null,sha256};});}
function browserLink(label,url){const a=node('a',label);a.href=url;a.target='_blank';a.rel='noopener noreferrer';return a;}
function catalogueDownloads(url){const u=new URL(url),match=u.hostname==='github.com'&&/^\/([^/]+)\/([^/]+)\/releases\/(?:latest\/download\/[^/]+|download\/([^/]+)\/[^/]+)$/.exec(u.pathname);return match?u.origin+'/'+match[1]+'/'+match[2]+'/releases/'+(match[3]?'tag/'+match[3]:'latest'):url;}
let catalogueVersion=0;
function libraryDetails(d){return `${d.language||d.kind} · ${d.count.toLocaleString()} words · ${(d.bytes/1024/1024).toFixed(1)} MB${sourceLabel(d)}`;}
async function nativeDictionaries(){
 const version=renderVersion,owns=()=>page==='dictionaries'&&version===renderVersion;
 const report=error=>{if(owns())status(error.message,true);};
 const api=__WIKIDICT_DICTIONARIES_API__;
 let view,catalogue,activeIds=new Map(),busy=false,published=false,pickerFocus=false,installedPending=false;
 let wasm;
 try{wasm=await api.loadBindings(location.origin);}catch(error){report(error);return;}
 if(!owns())return;
 // Keep one connected platform input. A completion addressed to an older
 // chooser must never become a choice for the new Dictionaries visit.
 const oldPicker=$('file'),picker=oldPicker.cloneNode(false);
 picker.value='';oldPicker.replaceWith(picker);
 view=api.bindDictionaries(wasm,panel,readAction=>activate(readAction).catch(report));
 if(!owns()){view.dispose();return;}
 dictionariesMount={dispose(){
  picker.onchange=null;picker.oncancel=null;
  panel.removeEventListener('focusout',onFocusOut);
  try{catalogue?.dispose();}finally{view.dispose();}
 }};
 picker.oncancel=()=>{pickerFocus=false;};
 picker.onchange=event=>{
  if(!owns()||event.currentTarget!==picker)return;
  const file=picker.files[0];
  picker.value='';
  const restore=pickerFocus||view.containsFocus();
  pickerFocus=false;
  if(file)mutate('import',{file},-1,restore).catch(report);
 };
 catalogue=nativeCatalogue(wasm,owns,installedChanged);
 try{
  // An initial list can seed disabled rows during a mutation. A failed
  // import must not hide those rows or have its error cleared by this read.
  await refresh();
  if(owns()&&!published)publish();
 }catch(error){if(!busy&&!published)report(error);}

 function installedChanged(){
  if(!owns())return;
  if(!installedPending)panel.addEventListener('focusout',onFocusOut);
  installedPending=true;
  drainInstalled();
 }
 function onFocusOut(){queueMicrotask(drainInstalled);}
 function drainInstalled(){
  if(!owns()||!installedPending||busy||view.containsFocus())return;
  publish();
 }
 function publish(){
  const rows=libraries.map(d=>({id:d.id,title:d.language||d.kind,name:d.name,detail:libraryDetails(d)}));
  view.replaceInstalled(rows);
  if(owns()){
   activeIds=new Map(rows.map((row,index)=>[row.id,index]));published=true;
   installedPending=false;panel.removeEventListener('focusout',onFocusOut);
  }
 }
 async function activate(readAction){
  if(!owns()||busy)return;
  const request=readAction();
  if(!owns()||!request)return;
  const [action,id]=request;
  if(action==='import'){
   pickerFocus=view.containsFocus();
   // Stay in the original trusted activation; do not await before click.
   if(owns())picker.click();
  }else if(action==='remove'&&activeIds.has(id)&&libraries.some(d=>d.id===id)){
   await mutate('remove',{id},activeIds.get(id),view.containsFocus());
  }
 }
 async function mutate(action,args,position,restore){
  if(!owns()||busy)return;
  busy=true;
  try{
   view.setBusy(true);
   if(!owns())return;
   if(action==='import')status('Indexing dictionary…');
   await call(action,args);
   // Refresh global search/source data even if this accepted write outlives
   // the route; only the current request owner can paint/focus its view.
   await refresh();
   if(!owns())return;
   publish();
   if(owns())status('');
  }catch(error){report(error);}
  if(!owns())return;
  busy=false;view.setBusy(false);
  if(owns()&&restore&&(document.activeElement===document.body||view.containsFocus()))view.focus(position);
  drainInstalled();
 }
}
function dictionaries(){
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)return nativeDictionaries();
 else return stockDictionaries();
}
function stockDictionaries(){
 const version=renderVersion,owns=()=>page==='dictionaries'&&version===renderVersion;
 let busy=false;const commands=[];
 async function mutate(action){
  if(!owns()||busy)return;
  busy=true;for(const command of commands)command.setAttribute('aria-disabled','true');
  try{return await action();}
  finally{busy=false;if(owns())for(const command of commands)command.removeAttribute('aria-disabled');}
 }
 // As in the native manager, a chooser belongs to one Dictionaries visit.
 const oldPicker=$('file'),picker=oldPicker.cloneNode(false);
 picker.value='';oldPicker.onchange=null;oldPicker.replaceWith(picker);
 picker.onchange=event=>{
  if(!owns()||event.currentTarget!==picker)return;
  const file=picker.files[0];picker.value='';
  if(file)mutate(()=>importFile(file)).catch(error=>status(error.message,true));
 };
 const choose=button('↥ Import dictionary','Import dictionary',()=>{if(owns()&&!busy)picker.click();});commands.push(choose);
 title('Dictionaries');panel.append(choose);
 for(const d of libraries){const row=node('div',undefined,'word-row'),remove=button('×','Remove '+(d.language||d.kind),()=>mutate(async()=>{
  await call('remove',{id:d.id});await refresh();
  if(owns())return navigate('dictionaries');
 }));commands.push(remove);row.append(node('p',libraryDetails(d)),remove);panel.append(row);}
 panel.append(node('p','Download the individual .wikblb or .wikblb.xz dictionary files in your browser, keep their filenames, then import them here.'));
 catalogueControls();
}
// Shared fetch and verification policy. The mode-specific owners decide
// whether a permission to paint or accept a file is still current.
async function readCatalogue(url,{signal,current=()=>true}={}){
 const response=await fetch(url,signal?{signal}:undefined);
 if(!current())return;
 if(!response.ok)throw Error('Catalogue unavailable ('+response.status+')');
 const text=await response.text();
 if(current())return parseList(text);
}
async function fetchCatalogueFile(item,{signal,current=()=>true,fallback}){
 let response;
 try{response=await fetch(item.url,signal?{signal}:undefined);}
 catch{if(current())fallback();return;}
 if(!current())return;
 if(!response.ok)throw Error('Download failed ('+response.status+')');
 const declared=Number(response.headers.get('content-length'));
 if(item.bytes&&declared&&declared!==item.bytes)throw Error('Size mismatch');
 const bytes=await response.blob();
 if(!current())return;
 if(item.bytes&&bytes.size!==item.bytes)throw Error('Size mismatch');
 const name=decodeURIComponent(new URL(item.url).pathname.split('/').pop());
 return new File([bytes],name||item.label,{type:bytes.type});
}
const catalogueFallback='Download unavailable here. Use the browser download, then import the file.';
async function importCatalogueFile(item,file){
 await call('import',{file,sha256:item.sha256});
 // Worker has accepted this write. Refresh shared library state even if the
 // accepting surface has since left; the caller owns any UI effects.
 await refresh();
}
function sourceURL(value){
 const url=new URL(value);
 if(!allowedCatalogueURL(url))throw Error('Use an HTTPS URL');
 return url;
}
function nativeCatalogue(wasm,owns,installedChanged){
 let view,live=true,serial=0,sources=new Map(),turn=null;
 const active=()=>live&&owns();
 const current=epoch=>active()&&turn===epoch;
 const report=error=>{if(active())view.setStatus(error.message,true);};
 view=__WIKIDICT_CATALOGUE_API__.bindCatalogue(wasm,panel,action=>activate(action).catch(report));
 try{replaceSources();}
 catch(error){dispose();throw error;}
 return {dispose};

 function dispose(){
  if(!live)return;
  live=false;
  turn?.abort.abort();
  view.dispose();
 }
 function replaceSources(){
  const next=new Map(),rows=[],seen=new Set();
  for(const label of state.sources){
   if(typeof label!=='string'||seen.has(label))continue;
   seen.add(label);
   let url=null;
   try{url=sourceURL(label).href;}catch{/* Invalid stored values stay removable but have no link. */}
   const key=String(++serial);
   next.set(key,{label,url,position:rows.length});
   rows.push({key,label,href:url?catalogueDownloads(url):null});
  }
  view.replaceSources(rows);
  if(active())sources=next;
 }
 function begin(){
  const old=turn;
  const epoch={abort:new AbortController(),items:new Map(),refreshing:false,downloading:false};
  turn=epoch;
  old?.abort.abort();
  view.replaceResults([]);
  return epoch;
 }
 function changeSources(next,removed){
  if(!active())return;
  const restore=removed!==undefined&&view.containsSourceFocus(),previous=document.activeElement;
  state.sources=next;save();
  const epoch=begin();
  if(!current(epoch))return;
  replaceSources();
  if(!current(epoch))return;
  view.setStatus('');
  if(removed===undefined){view.clearInput();return;}
  if(restore&&!previous?.isConnected&&document.activeElement===document.body)view.focus('source',removed);
 }
 async function activate([action,value]){
  if(!active())return;
  if(action==='add'){
   let url;
   try{url=sourceURL(value).href;}
   catch{view.setInputError('Use an HTTPS URL');if(active())view.focus('input');return;}
   if(state.sources.some(source=>{try{return sourceURL(source).href===url;}catch{return false;}})){
    view.setInputError('Catalogue source is already added.');
    if(active())view.focus('input');
    return;
   }
   changeSources([...state.sources,url]);
  }else if(action==='remove'){
   const source=sources.get(value);
   if(source&&state.sources.includes(source.label))
    changeSources(state.sources.filter(item=>item!==source.label),source.position);
  }else if(action==='refresh'){
   if(turn?.refreshing)return;
   await refreshLists();
  }else if(action==='download'){
   const epoch=turn,record=epoch?.items.get(value);
   if(record&&!epoch.downloading)await downloadItem(epoch,value,record);
  }
 }
 async function refreshLists(){
  const epoch=begin(),rows=[],notices=[];
  if(!current(epoch))return;
  epoch.refreshing=true;
  view.setStatus('');
  for(const source of sources.values()){
   if(!current(epoch))return;
   try{
    if(!source.url)throw Error('Invalid saved catalogue source');
    const items=await readCatalogue(source.url,{signal:epoch.abort.signal,current:()=>current(epoch)});
    if(!current(epoch))return;
    for(const item of items){
     const key=String(++serial);
     epoch.items.set(key,item);
     rows.push({key,label:item.label,detail:source.label+' · '+item.url});
    }
   }catch(error){
    if(!current(epoch))return;
    notices.push(source.label+': '+error.message);
   }
  }
  if(!current(epoch))return;
  view.replaceResults(rows);
  for(const notice of notices){
   if(!current(epoch))return;
   view.appendError(notice);
  }
  if(current(epoch))epoch.refreshing=false;
 }
 async function downloadItem(epoch,key,item){
  const valid=()=>current(epoch)&&epoch.items.get(key)===item;
  epoch.downloading=true;
  try{
   view.setStatus('Downloading '+item.label+'…');
   if(!valid())return;
   const file=await fetchCatalogueFile(item,{signal:epoch.abort.signal,current:valid,fallback(){
    if(!valid())return;
    view.setFallback(key,'Download '+item.label+' in browser',item.url);
    if(valid())view.setStatus(catalogueFallback);
   }});
   if(!file||!valid())return;
   view.setStatus('Verifying and indexing…');
   if(!valid())return;
   await importCatalogueFile(item,file);
   // Parent owns installed focus independently; a retired visit can never
   // republish the new visit's list (its own FIFO read sees the commit).
   if(active())installedChanged();
   if(!valid())return;
   const restore=view.containsFocus(),previous=document.activeElement;
   const next=begin();
   if(!current(next))return;
   view.setStatus('');
   if(restore&&!previous?.isConnected&&document.activeElement===document.body)view.focus('input');
  }catch(error){if(valid())report(error);}
  finally{epoch.downloading=false;}
 }
}
function catalogueControls(){
 const owner=renderVersion,owns=()=>page==='dictionaries'&&owner===renderVersion,sources=new Map();
 panel.append(node('h2','Catalogue sources'));
 for(const source of state.sources){
  if(typeof source!=='string'||sources.has(source))continue;
  let url=null;try{url=sourceURL(source).href;}catch{/* Invalid saved strings stay removable, without navigation authority. */}
  sources.set(source,url);
  const row=node('div',undefined,'word-row'),info=node('div');
  info.append(node('small',source));
  if(url)info.append(node('br'),browserLink('Open downloads in browser',catalogueDownloads(url)));
  row.append(info,button('×','Remove source',()=>{
   if(!owns())return;
   state.sources=state.sources.filter(x=>x!==source);save();navigate('dictionaries');
  }));panel.append(row);
 }
 const input=node('input');input.type='url';input.placeholder='https://…/dictionaries.list';input.setAttribute('aria-label','Catalogue URL');
 panel.append(input,button('+ Add list','Add list',()=>{
  if(!owns())return;
  const u=sourceURL(input.value);
  for(const url of sources.values())if(url===u.href){status('Catalogue source is already added.',true);return;}
  state.sources=[...state.sources,u.href];save();navigate('dictionaries');
 }));
 const available=node('div');
 panel.append(button('↻ Refresh lists','Refresh lists',async()=>{
  if(!owns())return;
  const version=++catalogueVersion,current=()=>owns()&&version===catalogueVersion,offers=[];
  let downloading=false;
  async function activate(item){
   if(!current()||downloading)return;
   downloading=true;for(const offer of offers)offer.setAttribute('aria-disabled','true');
   try{return await download(item,current);}
   finally{downloading=false;if(current())for(const offer of offers)offer.removeAttribute('aria-disabled');}
  }
  available.replaceChildren();
  for(const url of sources.values()){
   try{
    if(!url)throw Error('Invalid saved catalogue source');
    const items=await readCatalogue(url,{current});
    if(!current())return;
    for(const item of items){
     const offer=button('↓ '+item.label,'Download '+item.label,()=>activate(item),'wide-link');
     if(downloading)offer.setAttribute('aria-disabled','true');
     offers.push(offer);available.append(offer);
    }
   }catch(error){if(!current())return;available.append(node('small',error.message));}
  }
 }),available);
}
async function download(item,current){
 if(!current())return;
 status('Downloading '+item.label+'…');
 let file;
 try{
  file=await fetchCatalogueFile(item,{current,fallback(){
   if(!current())return;
   status(catalogueFallback);
   panel.append(browserLink('Download '+item.label+' in browser',item.url));
  }});
 }catch(error){if(current())throw error;return;}
 if(!file||!current())return;
 status('Verifying and indexing…');
 // Once submitted, keep the accepted write and shared refresh, even if retired.
 await importCatalogueFile(item,file);
 if(current())navigate('dictionaries');
}
let game='Cards';
const practiceModes=['Quiz','Cards','Scramble'];
function choosePracticeMode(mode){game=mode;return navigate('learn');}
async function practicePool(owns){
 let pool=state.settings.randomPool==='history'?state.history:state.settings.randomPool==='saved'?state.saved:[...state.history,...state.saved];
 if(state.settings.randomPool==='all'){
  for(let i=0;i<16;i++){
   const hit=await readForView('random',{},owns);
   if(!owns())return;
   if(hit)pool.push(hit);
  }
 }
 return [...new Map(pool.map(hit=>[key(hit),hit])).values()];
}
function choosePracticeHit(pool,last){
 const others=pool.filter(hit=>key(hit)!==last),choices=others.length?others:pool;
 return choices[Math.floor(Math.random()*choices.length)];
}
function rememberPracticeAnswer(hit,ok){
 const identity=key(hit),score=state.scores[identity]||{right:0,wrong:0};
 score[ok?'right':'wrong']++;
 state.scores[identity]=score;
 save();
}
async function nativeCards(initialVersion){
 let ownerVersion=initialVersion,requestEpoch=0,pool,view,current,last=null,phase='idle',reading=false;
 const owns=()=>page==='learn'&&game==='Cards'&&renderVersion===ownerVersion;
 let wasm;
 try{wasm=await __WIKIDICT_CARDS_API__.loadBindings(location.origin);}catch(error){if(owns())throw error;return;}
 if(!owns())return;
 view=__WIKIDICT_CARDS_API__.bindCards(wasm,panel,readRequest=>
  activate(readRequest).catch(error=>{if(owns())status(error.message,true);}));
 if(!owns()){view.dispose();return;}
 cardsMount=view;
 pool=await practicePool(owns);
 if(!owns())return;
 if(!pool.length){view.showEmpty();return;}
 await next(false);

 async function activate(readRequest){
  if(!owns())return;
  const request=readRequest();
  if(!owns()||!request)return;
  const mode=practiceModes.find(mode=>mode.toLowerCase()===request);
  if(mode)return choosePracticeMode(mode);
  if(reading)return;
  if(request==='flip'&&current&&phase!=='busy'){
   current.shown=!current.shown;
   view.setCardState(current.shown,phase);
  }else if(request==='read'&&current?.shown){
   await readCurrent();
  }else if(request==='retry'&&phase==='retry'&&(!current||current.shown)){
   await next(true);
  }else if((request==='again'||request==='got-it')&&phase==='idle'&&current?.shown){
   // This is the only scoring edge. Neither the read completion nor retry
   // can score, even if this route receives a late worker reply.
   rememberPracticeAnswer(current.hit,request==='got-it');
   await next(true);
  }
 }

 async function next(moveFocus){
  if(!owns())return;
  const epoch=++requestEpoch,live=()=>owns()&&requestEpoch===epoch;
  phase='busy';
  try{
   view.setCardState(current?.shown??false,phase);
   if(!live())return;
   if(moveFocus)status('Loading next card…');
   const hit=choosePracticeHit(pool,last),word=await readForView('read',hit,live);
   if(!live())return;
   view.replaceCard(word.title,clue(word));
   if(!live())return;
   last=key(hit);current={hit,shown:false};phase='idle';
   status('');
   if(moveFocus)view.focus('flip');
  }catch(error){
   if(!live())return;
   phase='retry';
   if(current)view.setCardState(current.shown,phase);else view.showInitialRetry();
   if(!live())return;
   status(error.message,true);
   view.focus('retry');
  }
 }

 async function readCurrent(){
  // Read remains available during a scored advance and always addresses the
  // displayed hit. Retire that advance before sending the article read.
  const card=current,resume=phase==='busy'?'retry':phase;
  ++requestEpoch;reading=true;
  try{
   view.setCardState(card.shown,'busy');
   if(!owns())return;
   const openingVersion=ownerVersion+1,opening=open(card.hit);
   // open increments renderVersion before yielding. Adopt only that exact
   // increment so a failed open can leave this same Cards mount useful.
   if(renderVersion===openingVersion)ownerVersion=openingVersion;
   await opening;
  }catch(error){
   if(!owns())return;
   phase=resume;reading=false;
   view.setCardState(card.shown,phase);
   if(!owns())return;
   status(error.message,true);
   view.focus(phase==='retry'?'retry':'read');
  }
 }
}
function scrambledTitle(title){
 return Array.from(new Intl.Segmenter(undefined,{granularity:'grapheme'}).segment(title),part=>part.segment).reverse().join('');
}
function matchesScramble(answer,title){
 // Ignore incidental padding only when the compiled spelling has none of its own.
 if(title.trim()===title)answer=answer.trim();
 return answer.normalize('NFC').toLocaleLowerCase()===title.normalize('NFC').toLocaleLowerCase();
}
function quizOptions(pool,hit){
 const visibleText=text=>text.normalize('NFC').replace(/\s+/gu,' ').trim();
 const option=hit=>{
  const detail=(hit.language||hit.kind||'')+sourceLabel(hit);
  return {hit,detail,titleKey:visibleText(hit.title),detailKey:visibleText(detail)};
 };
 const correct=option(hit),options=[correct],identity=key(hit);
 let hasCorrectTwin=false;
 for(const other of pool.filter(other=>key(other)!==identity).sort(()=>Math.random()-.5)){
  const choice=option(other);
  // Same-title options need genuine, distinct visible origins. Do not keep
  // ambiguities that only differ by an internal dictionary or raw key.
  if(options.some(existing=>existing.titleKey===choice.titleKey
    &&(!existing.detailKey||!choice.detailKey||existing.detailKey===choice.detailKey)))continue;
  options.push(choice);
  if(choice.titleKey===correct.titleKey)hasCorrectTwin=true;
  if(options.length===4)break;
 }
 return {options:options.sort(()=>Math.random()-.5),questionDetail:hasCorrectTwin?correct.detail:undefined};
}
async function nativeChallenges(version,mode){
 const owns=()=>page==='learn'&&version===renderVersion&&game===mode,quiz=mode==='Quiz';
 let view,pool,last=null,current=null,busy=false,complete=false,round=0,right=0;
 let wasm;
 try{wasm=await __WIKIDICT_CHALLENGES_API__.loadBindings(location.origin);}catch(error){if(owns())throw error;return;}
 if(!owns())return;
 view=__WIKIDICT_CHALLENGES_API__.bindChallenges(wasm,panel,mode.toLowerCase(),readRequest=>
  activate(readRequest).catch(error=>{if(owns())status(error.message,true);}));
 if(!owns()){view.dispose();return;}
 challengeMount=view;
 pool=await practicePool(owns);
 if(!owns())return;
 if(!pool.length){view.showEmpty();return;}
 await next(false);

 async function activate(readRequest){
  if(!owns())return;
  const request=readRequest();
  if(!owns()||!request)return;
  const [action,value]=request;
  const newMode=practiceModes.find(mode=>mode.toLowerCase()===action);
  if(newMode)return choosePracticeMode(newMode);
  if(busy)return;
  if(action==='round'&&quiz&&complete)return next(true,true);
  const question=current;
  if(!question)return;
  if(action==='next'&&question.answered)return next(true);
  if(question.answered)return;
  let correct;
  if(quiz&&action==='answer'&&question.options.includes(value))correct=key(value)===key(question.hit);
  else if(!quiz&&action==='check'&&typeof value==='string')correct=matchesScramble(value,question.title);
  else return;
  question.answered=true; // Once gate before persistence, DOM writes or focus.
  rememberPracticeAnswer(question.hit,correct);
  round++;if(correct)right++;
  // A title by itself would repeat the wrong twin's visible title.
  const context=quiz&&question.detail?' ('+question.detail+')':'';
  view.setFeedback(correct?'Correct.':'Answer: '+question.hit.title+context);
  if(owns()&&current===question)view.focus('next');
 }

 async function next(moveFocus,restart=false){
  if(!owns()||busy)return;
  busy=true;
  const nextRound=restart?0:round,nextRight=restart?0:right;
  try{
   view.setBusy(true);
   if(!owns())return;
   const hit=choosePracticeHit(pool,last),word=await readForView('read',hit,owns);
   if(!owns())return;
   let question=null;
   const summary=quiz&&nextRound>=state.settings.quizLength;
   if(summary)view.showSummary(`${nextRight} / ${nextRound}`);
   else if(quiz){
    const {options,questionDetail}=quizOptions(pool,hit);
    const hits=Object.freeze(options.map(option=>option.hit));
    question={hit,options:hits,detail:questionDetail,answered:false};
    view.showQuiz(`${nextRight} correct · ${nextRound} of ${state.settings.quizLength}`,clue(word),hits,options.map(option=>option.detail),questionDetail);
   }else if(typeof Intl.Segmenter!=='function')view.showUnavailable();
   else{
    question={hit,title:word.title,answered:false};
    view.showScramble(scrambledTitle(word.title),clue(word));
   }
   if(!owns())return;
   last=key(hit);round=nextRound;right=nextRight;current=question;complete=summary;busy=false;
   status('');
   if(moveFocus)view.focus(summary?'advance':'primary');
  }catch(error){
   if(!owns())return;
   busy=false;view.setBusy(false);
   if(!owns())return;
   status(error.message,true);
   if(moveFocus)view.focus('advance');
  }
 }
}
function learn(){
 const version=renderVersion;
 if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)
  return game==='Cards'?nativeCards(version):nativeChallenges(version,game);
 else return stockLearn(version);
}
async function stockLearn(version){
 const owns=()=>page==='learn'&&version===renderVersion;
 title('Learn');panel.append(segments(practiceModes,game,mode=>{if(owns())return choosePracticeMode(mode);}));
 const area=node('div',undefined,'practice');panel.append(area);
 const choice=(text,label,action,cls)=>{const b=button(text,label,()=>{if(owns()&&area.contains(b))return action();},cls);return b;};
 const pool=await practicePool(owns);if(!owns())return;
 if(!pool.length){area.append(node('p','Add a dictionary or open some words first.'));return;}
 let round=0,right=0,last=null,loading=false;
 const next=async()=>{if(!owns()||loading)return;loading=true;try{const hit=choosePracticeHit(pool,last);const word=await readForView('read',hit,owns);if(!owns())return;last=key(hit);area.replaceChildren();status('');if(game==='Quiz'&&round>=state.settings.quizLength){area.append(node('h2',`${right} / ${round}`),choice('Another round','Another round',()=>{round=0;right=0;return next();}));return;}
  const answer=ok=>{rememberPracticeAnswer(hit,ok);round++;if(ok)right++;};
  if((typeof __WIKIDICT_NATIVE_MODE__==='undefined'||!__WIKIDICT_NATIVE_MODE__)&&game==='Cards'){
   let shown=false;const card=choice('',word.title,()=>{shown=!shown;updateCard();},'flashcard'),actions=node('div',undefined,'segments');
   const updateCard=()=>{const action=shown?'Hide meaning':'Reveal meaning';card.replaceChildren(node('h2',word.title),node('p',shown?clue(word):'Recall the meaning, then tap to reveal.'));card.setAttribute('aria-label',`${word.title}. ${shown?clue(word)+'. ':''}${action}`);card.setAttribute('aria-expanded',String(shown));actions.hidden=!shown;};
   let answered=false,advancing=false;
   const advance=async ok=>{if(advancing)return;if(!answered){answered=true;answer(ok);}advancing=true;card.disabled=again.disabled=gotIt.disabled=retry.disabled=true;status('Loading next card…');try{await next();if(page==='learn'&&version===renderVersion){status('');area.querySelector('.flashcard')?.focus();}}catch(error){card.disabled=false;retry.hidden=false;retry.disabled=false;retry.focus();throw error;}finally{advancing=false;}};
   const again=choice('Again','Again',()=>advance(false)),gotIt=choice('Got it','Got it',()=>advance(true)),retry=choice('Retry','Retry next card',()=>advance());retry.hidden=true;
   updateCard();actions.append(again,gotIt,retry,choice('Read','Read',()=>open(hit)));area.append(card,actions);
  }
  else if(game==='Quiz'){
   const {options,questionDetail}=quizOptions(pool,hit);
   area.append(node('p',`${right} correct · ${round} of ${state.settings.quizLength}`),node('h2',clue(word)));
   if(questionDetail){const context=node('small',questionDetail,'challenge-question-detail');context.setAttribute('dir','auto');area.append(context);}
   let answered=false;
   for(const {hit:option,detail} of options){
    const b=choice(option.title,option.title,()=>{
     if(answered)return;answered=true;const ok=key(option)===key(hit);answer(ok);
     const context=questionDetail?' ('+questionDetail+')':'';
     area.append(node('p',ok?'Correct.':'Answer: '+hit.title+context),choice('Next','Next',next));
    });
    b.setAttribute('dir','auto');
    if(detail){const context=node('small',detail,'challenge-option-detail');context.setAttribute('dir','auto');context.setAttribute('aria-hidden','true');b.setAttribute('aria-description',detail);b.append(context);}
    area.append(b);
   }
  }
   else{if(typeof Intl.Segmenter!=='function'){area.append(node('p','Scramble is unavailable in this browser. Choose Quiz or Cards.'));return;}area.append(node('h2',scrambledTitle(word.title)),node('p',clue(word)));const input=node('input');input.setAttribute('aria-label','Your answer');let answered=false;area.append(input,choice('Check','Check',()=>{if(answered)return;answered=true;const ok=matchesScramble(input.value,word.title);answer(ok);area.append(node('p',ok?'Correct.':'Answer: '+word.title),choice('Next','Next',next));}));}
 }finally{loading=false;}};await next();}
let nativeDock;
if(typeof __WIKIDICT_NATIVE_MODE__!=='undefined'&&__WIKIDICT_NATIVE_MODE__)nativeDock=__WIKIDICT_START_DOCK__($('dock'),()=>page,navigate);
else for(const b of document.querySelectorAll('[data-page]'))b.onclick=()=>navigate(b.dataset.page);
let lastY=0,travel=0;window.addEventListener('scroll',()=>{const y=window.scrollY,delta=y-lastY;lastY=y;if(page!=='reading')return;if(delta*travel<0)travel=0;travel+=delta;if(y===0)$('dock').classList.remove('away');else if(Math.abs(travel)>20){$('dock').classList.toggle('away',travel>0);travel=0;}},{passive:true});
async function initialize(){
 startupBlocked=true;status('Loading saved state…');
 try{
  const stored=await call('state');state={...state,...stored,settings:{...defaults,...stored.settings}};theme();
  status('Loading dictionaries…');await refresh();
  startupBlocked=false;navigate(libraries.length?'search':'dictionaries');
 }catch(error){status('Startup failed. Reload before making changes. '+error.message,true);}
}
await initialize();
