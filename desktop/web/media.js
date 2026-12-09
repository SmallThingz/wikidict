import {consumeVideoTableMount} from './video-table-view.js';
import {safeURL,linkTargetParts} from './validate.js';
import {validateVideoContent} from './video-content.js';
const CACHE='wikidict-media-v1';
let activeMedia=0;
const mediaWaiters=[];
const inlineResources=new Map();
function checkMediaActive(signal){if(signal.aborted)throw new DOMException('Media loading stopped','AbortError');}
const releaseMedia=()=>{const next=mediaWaiters.shift();if(next)next();else activeMedia--;};
export async function trimMedia(mb){const cache=await caches.open(CACHE),keys=await cache.keys();let total=0;for(let i=keys.length-1;i>=0;i--){const r=await cache.match(keys[i]);if(r===undefined)continue;total+=(await r.blob()).size;if(total>mb*1024*1024)await cache.delete(keys[i]);}}
export async function clearMedia(){await caches.delete(CACHE);}
export function mediaView(media,settings,sourceEdition,canonicalIdentity=false){
 const root=document.createElement('details'),summary=document.createElement('summary');
 const label=document.createElement('span');
 label.className='heading-label';
 const name=media.caption?.trim()?media.caption:media.file;
 label.textContent=name;
 summary.append(label);
 root.append(summary);
 const allowed=media.kind==='image'?settings.allowImages:settings.allowAudio;
 if(!allowed){const note=document.createElement('small');note.textContent='Enable online '+(media.kind==='image'?'images':'audio')+' in Settings.';root.append(note);return root;}
 let loaded=false,removed=false,note;
 root.addEventListener('toggle',async()=>{if(!root.open||loaded||removed||!root.isConnected)return;loaded=true;note??=document.createElement('small');note.textContent='Loading…';root.append(note);
  let shared=null,object=null,el=null,request=null;
  const needed=()=>!removed&&root.isConnected;
  const release=()=>{request?.abort();request=null;if(shared)shared.release();else if(object)URL.revokeObjectURL(object);object=null;if(el?.pause)el.pause();el=null;};
  // Watch before acquisition: removal may happen while waiting for a slot or bytes.
  const observer=new MutationObserver(()=>{if(!root.isConnected){removed=true;release();observer.disconnect();}});
  observer.observe(document.body,{childList:true,subtree:true});
  try{
   shared=canonicalIdentity&&media.kind==='image'?acquireInlineResource({file:media.file},settings,sourceEdition):null;
   if(!shared)request=new AbortController();
   const result=shared?await shared.promise:await mediaResource(media,settings,sourceEdition,canonicalIdentity,request.signal,needed);
   if(!needed()||!result){release();observer.disconnect();return;}
   const {info,title,sourceHost}=result;object=shared?result.object:URL.createObjectURL(result.blob);el=document.createElement(media.kind==='image'?'img':'audio');el.src=object;
   if(media.kind==='image'){el.alt=name;el.loading='lazy';}else el.controls=true;
   if(shared)el.addEventListener('error',()=>shared.release(),{once:true});
   root.addEventListener('toggle',()=>{if(!root.open&&el?.pause)el.pause();});
   root.append(el);const credit=document.createElement('a');credit.textContent='Source & licence';credit.href=safeURL(info.descriptionurl)||'https://'+sourceHost+'/wiki/File:'+encodeURIComponent(title);credit.target='_blank';credit.rel='noopener';root.append(credit);note.remove();
  }catch(error){release();observer.disconnect();if(needed()){note.textContent=error.message;loaded=false;}}
 });return root;
}

async function mediaResource(media,settings,sourceEdition,canonicalIdentity,signal,stillNeeded=()=>true){
 await acquireMedia(signal);
 try{checkMediaActive(signal);if(!stillNeeded())throw Error('Media occurrence removed');return await fetchMediaResource(media,settings,sourceEdition,canonicalIdentity,signal);}
 finally{releaseMedia();}
}
async function fetchMediaResource(media,settings,sourceEdition,canonicalIdentity,signal){
   const title=canonicalIdentity?media.file:media.file.replace(/^(File|Image):/i,'');
   const canonicalImage=canonicalIdentity&&media.kind==='image';
   const edition=canonicalImage?canonicalImageEdition(sourceEdition):/^[a-z0-9_-]+wiktionary$/.test(sourceEdition||'')?sourceEdition.slice(0,-10).replaceAll('_','-'):null;
   const hosts=['commons.wikimedia.org'];if(edition)hosts.push(edition+'.wiktionary.org');
   let info,sourceHost,canonicalFile;
   const sourceWikiImage=canonicalImage;
   if(sourceWikiImage){
    sourceHost=edition+'.wiktionary.org';
    const url=`https://${sourceHost}/w/api.php?action=query&format=json&formatversion=2&origin=*&prop=imageinfo&iiprop=url%7Csize%7Cmime%7Cextmetadata%7Ccanonicaltitle&iiurlwidth=960&titles=${encodeURIComponent('File:'+title)}`;
    const response=await fetch(url,{redirect:'error',signal});if(!response.ok)throw Error('Media server unavailable');
    const selected=canonicalImageInfo(await response.json(),title,edition);info=selected.info;canonicalFile=selected.canonical_file;
   }else for(const host of hosts){
    const url=`https://${host}/w/api.php?action=query&format=json&formatversion=2&origin=*&prop=imageinfo&iiprop=url%7Csize%7Cmime%7Cextmetadata&iiurlwidth=960&titles=${encodeURIComponent('File:'+title)}`;
    const response=await fetch(url,{signal});if(!response.ok)throw Error('Media server unavailable');const data=await response.json();checkMediaActive(signal);info=data.query?.pages?.[0]?.imageinfo?.[0];if(info){sourceHost=host;break;}
   }
   checkMediaActive(signal);if(!info)throw Error('Media unavailable');const url=media.kind==='audio'?info.url:sourceWikiImage?canonicalImageURL(info,canonicalFile):info.thumburl||info.url;
   if(new URL(url).protocol!=='https:')throw Error('Invalid media URL');
   const cacheKey='https://'+sourceHost+'/.wikidict-media-cache?url='+encodeURIComponent(url);
   const cache=await caches.open(CACHE);checkMediaActive(signal);let response=await cache.match(cacheKey);checkMediaActive(signal);
   if(!response){response=await fetch(url,sourceWikiImage?{redirect:'error',signal}:{signal});if(!response.ok)throw Error('Media download failed');const declared=Number(response.headers.get('content-length'));if(declared>50*1024*1024)throw Error('Media too large');const reader=response.body.getReader(),parts=[];let size=0;try{while(true){checkMediaActive(signal);const {value,done}=await reader.read();if(done)break;size+=value.length;if(size>50*1024*1024)throw Error('Media too large');parts.push(value);}}finally{await reader.cancel();}checkMediaActive(signal);response=new Response(new Blob(parts),{headers:{'Content-Type':response.headers.get('content-type')||'application/octet-stream'}});if(settings.mediaCacheMb&&size<=settings.mediaCacheMb*1024*1024){await cache.put(cacheKey,response.clone());checkMediaActive(signal);await trimMedia(settings.mediaCacheMb);}}
   const blob=await response.blob();checkMediaActive(signal);return {blob,info,title,sourceHost};
}
export function inlineImageActionURL(target,sourceEdition,targetFragment){
 if(typeof target!=='string'||!target.startsWith('File:')||target.length===5)return null;
 const edition=/^[a-z0-9_-]+wiktionary$/.test(sourceEdition||'')?sourceEdition.slice(0,-10).replaceAll('_','-'):null;
 const {title:page,fragment:part}=linkTargetParts(target,targetFragment),fragment=part===undefined||(targetFragment!=null&&part==='')?'':'#'+encodeURIComponent(part);
 return edition?'https://'+edition+'.wiktionary.org/wiki/'+encodeURIComponent(page)+fragment:null;
}
function acquireInlineResource(image,settings,sourceEdition){
 const key=JSON.stringify([image.file,sourceEdition??null,settings.mediaCacheMb??null]);let resource=inlineResources.get(key);
 if(!resource){
  resource={refs:0,object:null,promise:null,controller:new AbortController()};inlineResources.set(key,resource);
  resource.promise=mediaResource({file:image.file,kind:'image'},settings,sourceEdition,true,resource.controller.signal,()=>resource.refs>0).then(({blob,info,title,sourceHost})=>{
   if(!resource.refs)return null;resource.object=URL.createObjectURL(blob);return {object:resource.object,info,title,sourceHost};
  });
 }
 resource.refs++;let released=false;
 return {promise:resource.promise,release(){if(released)return;released=true;if(--resource.refs===0){if(inlineResources.get(key)===resource)inlineResources.delete(key);resource.controller.abort();if(resource.object)URL.revokeObjectURL(resource.object);}}};
}
// Figure policies are producer decisions. Use exact integer fitting against
// source-original metadata, independently of downloaded thumbnail pixels/MIME.
export function figureImageSize(image,policy,original){
 const axis=n=>Number.isInteger(n)&&n>0&&n<=4294967295;
 if(!axis(original.width)||!axis(original.height))throw Error('Image size is unavailable.');
 const ow=BigInt(original.width),oh=BigInt(original.height);let width=ow,height=oh;
 const round=(n,d)=>n/d+(n%d>=(d+1n)/2n?1n:0n);
 if(policy!=='intrinsic'){
  if(policy==='original_width_with_height_bound'){if(!axis(image.height_px))throw Error('Invalid compiled figure sizing');}
  else {if(!['requested_fit','requested_fit_cap_original_width'].includes(policy)||!axis(image.width_px))throw Error('Invalid compiled figure sizing');width=BigInt(image.width_px);if(policy==='requested_fit_cap_original_width'&&width>ow)width=ow;}
  const limit=image.height_px==null?null:BigInt(image.height_px);
  if(limit!=null&&width*oh>limit*ow){const numerator=limit*ow,floor=numerator/oh,ceil=floor+(numerator%oh?1n:0n);width=round(ceil*oh,ow)>limit?floor:ceil;if(width===0n)width=1n;height=limit;}
  else height=round(width*oh,ow);
 }
 const exact=n=>{const number=Number(n);if(!Number.isFinite(number)||BigInt(number)!==n)throw Error('Image layout is unavailable.');return number;};
 return {width:exact(width),height:exact(height)};
}
export function loadInlineImage(el,image,settings,sourceEdition,occurrence={}){
 const readyDisplay=el.style.display;let status=null;
 const reserve=occurrence.intrinsic_size||(image.width_px!=null&&image.height_px!=null);
 const showStatus=(state,message)=>{
  el.dataset.mediaState=state;el.hidden=true;el.style.display='none';if(!el.isConnected)return;
  if(!status){
   status=document.createElement('span');status.className='compiled-image-status';status.setAttribute('role','img');status.style.display='inline-block';status.style.boxSizing='border-box';status.style.verticalAlign='middle';status.dir='auto';
   if(image.alt){status.textContent=image.alt;status.style.fontSize='var(--wikidict-normal-body-size, 1rem)';}
   else {
    const icon=reserve?document.createElement('span'):status;
    icon.style.cssText+=';display:inline-block;box-sizing:border-box;width:15px;height:15px;border:1px dotted currentColor';
    if(icon!==status){icon.setAttribute('aria-hidden','true');status.append(icon);}
   }
   if(reserve){
    status.style.width=el.style.width;
    status.style.height=el.style.height;
    status.style.overflow='hidden';
   }
   el.insertAdjacentElement('afterend',status);
  }
  status.dataset.mediaState=state;status.setAttribute('aria-label',(image.alt?image.alt+': ':'')+message);status.title=image.tooltip??message;
 };
 el.hidden=true;el.style.display='none';
 if(!settings.allowImages){el.dataset.mediaState='disabled';queueMicrotask(()=>showStatus('disabled','Images are disabled.'));return;}
 let resource=null,released=false,sourceSize=null,sourceMime=null;
 const observer=new MutationObserver(()=>{if(!el.isConnected){status?.remove();release();}});observer.observe(document.body,{childList:true,subtree:true});
 const release=()=>{if(released)return;released=true;resource?.release();resource=null;observer.disconnect();};
 const current=()=>{if(released)return false;if(el.isConnected)return true;status?.remove();release();return false;};
 el.addEventListener('error',()=>{if(!current())return;showStatus('error','Image could not be loaded.');release();},{once:true});
 el.addEventListener('load',()=>{
  if(!current())return;
  if(sourceSize===null){showStatus('intrinsic-unresolved','Image size is unavailable.');return;}
  const {width,height}=sourceSize;
  const axes=occurrence.intrinsic_size;
  if(axes&&(width!==axes.width_px||height!==axes.height_px)){
   showStatus('geometry-unresolved','Image dimensions differ from the dictionary.');return;
  }
  if(!(width>0&&height>0)){showStatus('intrinsic-unresolved','Image size is unavailable.');return;}
  // A height-only vector starts with source-site SVGMaxSize, not intrinsic width.
  // Classify the ORIGINAL file: a downloaded PNG may itself be an SVG thumbnail.
  const rasterMime=['image/png','image/jpeg','image/gif','image/webp','image/bmp','image/avif','image/tiff'].includes(sourceMime);
  if(occurrence.sizing==null&&image.width_px==null&&image.height_px!=null&&!rasterMime){showStatus('geometry-unresolved','Image layout is unavailable.');return;}
  let fittedWidth,fittedHeight;
  if(occurrence.sizing!=null){
   try{const fit=figureImageSize(image,occurrence.sizing,sourceSize);fittedWidth=fit.width;fittedHeight=fit.height;}
   catch{showStatus('geometry-unresolved','Image layout is unavailable.');return;}
  }else if(image.height_px!=null){
   const requestedWidth=image.width_px??width;
   if(requestedWidth*height>image.height_px*width){
    const ideal=width*image.height_px/height,up=Math.ceil(ideal);
    fittedWidth=Math.max(1,Math.round(up*height/width)>image.height_px?Math.floor(ideal):up);fittedHeight=image.height_px;
   }else {fittedWidth=requestedWidth;fittedHeight=Math.max(1,Math.round(height*fittedWidth/width));}
  }else if(image.width_px!=null){fittedWidth=image.width_px;fittedHeight=Math.max(1,Math.round(height*fittedWidth/width));}
  else {fittedWidth=width;fittedHeight=height;}
  const renderScale=Math.min(1,10000/fittedWidth,10000/fittedHeight);
  el.style.width=fittedWidth*renderScale+'px';el.style.height=fittedHeight*renderScale+'px';status?.remove();status=null;el.hidden=false;el.style.display=readyDisplay;el.dataset.mediaState='loaded';
  el.dispatchEvent(new CustomEvent('wikidict-image-geometry',{detail:{original:{width,height},layout:{width:fittedWidth,height:fittedHeight}}}));
 },{once:true});
 // Rendering attaches the image synchronously; discarded declarations must not acquire.
 queueMicrotask(async()=>{
  if(!current())return;showStatus('loading','Image is loading.');
  try{
   resource=acquireInlineResource(image,settings,sourceEdition);const result=await resource.promise;
   if(!current()||!result){release();return;}const {object,info}=result;
   sourceMime=typeof info.mime==='string'?info.mime.toLowerCase():null;
   if(Number.isSafeInteger(info.width)&&info.width>0&&Number.isSafeInteger(info.height)&&info.height>0)sourceSize={width:info.width,height:info.height};
   el.src=object;
  }catch{if(current())showStatus('error','Image could not be loaded.');release();}
 });
}

export function audioControlView(span,label,settings,edition,inlinePhonos=false) {
  inlinePhonos=inlinePhonos||span.audio_control.icon_only===true;
  const root=document.createElement('span'),audio=document.createElement('audio');
  const compact=span.audio_control.presentation==='phonos_button',enabled=!!settings.allowAudio;
  const control=compact?document.createElement(inlinePhonos?'span':'button'):audio;
  const activation=compact?null:document.createElement('button');
  const status=document.createElement('span');
  status.className='audio-control-status';
  status.setAttribute('role','status');
  root.className=compact?'phonos-control':'inline-audio-control';
  audio.preload='none';
  if(compact){
    if(inlinePhonos){
      control.className='phonos-inline-action';
      control.setAttribute('role','button');
      control.setAttribute('aria-disabled',String(!enabled));
      if(enabled)control.tabIndex=0;
    }else{
      control.type='button';
      control.disabled=!enabled;
    }
    if(span.audio_control.icon_only===true)control.style.cssText=label.style.cssText;
    control.title=span.tooltip;
    control.setAttribute('aria-label',span.tooltip);
    if(span.language)control.lang=span.language;
    const icon=document.createElement('img');
    icon.src='assets/phonos/volumeUp.svg';
    icon.alt='';
    icon.setAttribute('aria-hidden','true');
    control.append(icon);
    if(span.text!==''){
      label.classList.add('phonos-label');
      control.append(label);
    }
  }else{
    audio.controls=true;
    audio.setAttribute('aria-label',span.tooltip||span.text||span.target.slice(5));
    audio.setAttribute('aria-disabled',String(!enabled));
    activation.type='button';
    activation.className='inline-audio-activate';
    for(const axis of ['width','height']){
      const size=span.audio_control[axis];
      if(size)audio.style[axis]=size.unit==='em'?'calc(var(--wikidict-normal-body-size) * '+size.value+')':size.value+(size.unit==='percent'?'%':'px');
    }
  }
  const focus=span.audio_control.focus;
  if(focus){
    for(const target of activation?[control,activation]:[control]){
      target.dataset.focus=focus.mode;
      if(focus.color)target.style.setProperty('--audio-outline',focus.color.kind==='rgb'?focus.color.value:'transparent');
    }
  }
  root.append(control);
  if(activation)root.append(activation);
  root.append(status);
  let object=null,loading=false,observer=null,removed=false,request=null,playPaused=false;
  function syncActivation(){
    if(!activation)return;
    const focused=root.isConnected?document.activeElement:null;
    activation.hidden=!!object;
    activation.disabled=!enabled;
    // Keep focus while loading; activate() already refuses duplicate gestures.
    activation.setAttribute('aria-disabled',String(!enabled||loading));
    activation.setAttribute('aria-busy',String(loading));
    const name=root.dataset.mediaState==='error'?'Retry audio':'Play audio';
    activation.textContent=loading?'Loading audio…':name;
    activation.setAttribute('aria-label',name+': '+audio.getAttribute('aria-label'));
    if(object){audio.removeAttribute('aria-hidden');audio.removeAttribute('tabindex');}
    else{audio.setAttribute('aria-hidden','true');audio.tabIndex=-1;}
    if(object&&focused===activation)audio.focus({preventScroll:true});
    else if(!object&&focused===audio&&enabled)activation.focus({preventScroll:true});
  }
  function state(name,message=''){
    root.dataset.mediaState=name;
    status.textContent=message;
    if(compact){
      control.setAttribute('aria-pressed',String(name==='playing'));
      control.setAttribute('aria-busy',String(name==='loading'));
    }
    syncActivation();
  }
  function release(){
    request?.abort();request=null;
    if(!object)return;
    const url=object;
    object=null;
    audio.pause();
    audio.removeAttribute('src');
    audio.load();
    URL.revokeObjectURL(url);
  }
  function failed(){
    release();
    if(!removed)state('error','Audio unavailable. Activate to retry.');
  }
  async function activate(){
    if(!enabled||loading||removed||!root.isConnected)return;
    if(compact&&root.dataset.mediaState==='playing'){audio.pause();return;}
    if(!observer){
      observer=new MutationObserver(()=>{
        if(!root.isConnected){removed=true;observer.disconnect();release();}
      });
      observer.observe(document.body,{childList:true,subtree:true});
    }
    loading=true;playPaused=false;
    try{
      if(!object){
        state('loading','Loading audio.');
        const stillNeeded=()=>!removed&&root.isConnected;
        request=new AbortController();
        const {blob}=await mediaResource({file:span.target.slice(5),kind:'audio'},settings,edition,true,request.signal,stillNeeded);
        if(!stillNeeded())return;
        object=URL.createObjectURL(blob);
        audio.src=object;
        syncActivation();
      }
      await audio.play();
    }catch(error){
      // Pausing rejects a pending play promise without invalidating its resource.
      if(error?.name!=='AbortError'||!playPaused)failed();
    }finally{loading=false;syncActivation();}
  }
  audio.addEventListener('playing',()=>{if(object)state('playing');});
  audio.addEventListener('pause',()=>{if(object){if(loading)playPaused=true;state('paused');}});
  audio.addEventListener('ended',()=>{if(object)state('ready');});
  audio.addEventListener('error',()=>{if(object)failed();});
  if(compact){
    control.addEventListener('click',activate);
    if(inlinePhonos&&enabled){
      let spacePressed=false;
      control.addEventListener('keydown',event=>{
        if(event.key==='Enter'){
          event.preventDefault();
          if(!event.repeat)activate();
        }else if(event.key===' '){
          event.preventDefault();
          spacePressed=true;
        }
      });
      control.addEventListener('keyup',event=>{
        if(event.key!==' ')return;
        event.preventDefault();
        if(spacePressed)activate();
        spacePressed=false;
      });
      control.addEventListener('blur',()=>{spacePressed=false;});
    }
  }
  else{
    activation.addEventListener('click',activate);
    // The browser owns transport after the first user-initiated acquisition.
    control.addEventListener('click',()=>{if(!object)activate();});
    control.addEventListener('keydown',event=>{
      if(!object&&(event.key==='Enter'||event.key===' ')){event.preventDefault();activate();}
    });
  }
  state(enabled?'ready':'disabled',enabled?'':'Enable online audio in Settings.');
  return root;
}

// Canonical image authority is the compiled source wiki. A negative response
// never authorizes a second Commons lookup or a JavaScript case guess.
export function canonicalImageEdition(sourceEdition){
 if(typeof sourceEdition!=='string'||!/^[a-z0-9_-]+wiktionary$/.test(sourceEdition))throw Error('Canonical source edition unavailable');
 return sourceEdition.slice(0,-10).replaceAll('_','-');
}
export function canonicalImageInfo(data,file,edition){
 const fail=()=>{throw Error('Canonical source image unavailable');};
 if(!data||data.error||!Array.isArray(data.query?.pages)||data.query.pages.length!==1)fail();
 const requested='File:'+file,query=data.query,mappings=new Map();
 for(const name of ['normalized','redirects']){
  const rows=query[name]??[];if(!Array.isArray(rows)||rows.length>8)fail();
  for(const row of rows){
   if(!row||typeof row.from!=='string'||!row.from||typeof row.to!=='string'||!row.to||
      row.from===row.to||row.tofragment||mappings.has(row.from))fail();
   mappings.set(row.from,row.to);
  }
 }
 let resolved=requested;const seen=new Set();
 while(mappings.has(resolved)){
  if(seen.has(resolved)||seen.size>=16)fail();seen.add(resolved);resolved=mappings.get(resolved);
 }
 const page=query.pages[0];
 if(!page||page.invalid||page.ns!==6||page.title!==resolved||
    !['local','shared'].includes(page.imagerepository)||(page.missing&&page.imagerepository!=='shared')||
    !Array.isArray(page.imageinfo)||page.imageinfo.length!==1||mappings.size!==seen.size)fail();
 const info=page.imageinfo[0];
 const filename=title=>typeof title==='string'&&title.includes(':')?title.slice(title.indexOf(':')+1):null;
 if(!info||typeof info!=='object'||Array.isArray(info))fail();
 const selected=filename(page.title);
 const canonical=Object.hasOwn(info,'canonicaltitle')?filename(info.canonicaltitle):selected;
 if(!canonical||canonical!==selected||!Number.isInteger(info.width)||info.width<=0||
    !Number.isInteger(info.height)||info.height<=0||typeof info.mime!=='string')fail();
 let original;try{original=new URL(info.url);}catch{fail();}
 if(original.protocol!=='https:'||original.hostname!=='upload.wikimedia.org'||original.username||original.password||original.hash)fail();
 const parts=original.pathname.split('/');
 const local=parts[1]==='wiktionary'&&parts[2]?.replaceAll('_','-')===edition;
 const shared=parts[1]==='wikipedia'&&parts[2]==='commons';
 if(!(page.imagerepository==='local'?local:shared))fail();
 let uploaded;try{uploaded=decodeURIComponent(parts.at(-1)).replaceAll('_',' ');}catch{fail();}
 if(uploaded!==canonical.replaceAll('_',' '))fail();
 // A missing local description page can still resolve a shared file.
 return {info,canonical_file:canonical,repository:page.imagerepository,requested_title:requested,resolved_title:resolved};
}
export function canonicalImageURL(info,canonicalFile){
 const fail=()=>{throw Error('Unbound canonical image rendition');};
 const fallback=info.thumburl||info.url;
 let source,selected;try{source=new URL(info.url);selected=new URL(fallback);}catch{fail();}
 if(source.origin!=='https://upload.wikimedia.org'||source.username||source.password||source.hash||
    selected.username||selected.password||selected.hash)fail();
 const sameOrigin=selected.origin===source.origin;
 // The retained API response binds this one HTTPS thumbnail service. It is
 // not a general cross-host permission or an HTTP redirect allowance.
 const thumbnailOrigin=selected.origin==='https://thumb.wikimedia.org';
 if(!sameOrigin&&!thumbnailOrigin)fail();
 const sameStaticResource=sameOrigin&&selected.pathname===source.pathname;
 if(!sameStaticResource){
  // Both allowed rendition hosts must carry the complete original repository
  // and upload path, followed by exactly one opaque rendition component.
  const parts=source.pathname.split('/');
  const owner=parts.slice(0,3).join('/')+'/thumb/'+parts.slice(3).join('/')+'/';
  if(!selected.pathname.startsWith(owner)||!selected.pathname.slice(owner.length)||
     selected.pathname.slice(owner.length).includes('/'))fail();
 }

 // Bounded native JPEG case: choose the supplied original only when both URLs
 // identify the identical static upload resource. No thumbwidth/MIME-only or
 // SVG/TIFF/transcoded rendition inference, and no arbitrary query stripping.
 if(info.mime!=='image/jpeg'||!/^.+\.(?:jpg|jpeg)$/i.test(canonicalFile)||!info.thumburl)return fallback;
 let original,thumbnail;try{original=new URL(info.url);thumbnail=new URL(info.thumburl);}catch{return fallback;}
 if(original.protocol!=='https:'||thumbnail.protocol!=='https:'||original.hostname!=='upload.wikimedia.org'||
    original.origin!==thumbnail.origin||original.pathname!==thumbnail.pathname||
    original.pathname.includes('/thumb/')||original.username||thumbnail.username||original.hash||thumbnail.hash)return fallback;
 for(const u of [original,thumbnail]){
  for(const name of ['utm_source','utm_campaign','utm_content'])u.searchParams.delete(name);
  u.searchParams.sort();
 }
 return original.href===thumbnail.href?info.url:fallback;
}

// Video uses its own explicit policy and the source-bound URI list. It never
// enters the legacy image/audio catalogue resolver or a current metadata API.
export function videoControlView(content,settings,edition,mount=null){
  validateVideoContent(content);
  if(Object.hasOwn(content,'layout'))consumeVideoTableMount(mount,content);
  else if(mount)throw Error('Unexpected table projection for plain video');
  const control=content.control,enabled=settings.allowVideo===true;
  const sourcePage=inlineImageActionURL(content.action.target,edition,null);
  if(!sourcePage)throw Error('Video source edition is unavailable.');
  const root=mount?.figure??document.createElement('div'),video=document.createElement('video');
  const activate=document.createElement('button'),status=document.createElement('span');
  const file=document.createElement('a');
  if(!mount){
    root.className='compiled-video-control';
    root.style.cssText='display:block;line-height:normal;';
    root.style.width=control.width_px+'px';
  }
  video.width=control.width_px;video.height=control.height_px;
  if(!mount){
    video.style.cssText='display:block;max-width:none;object-fit:contain;';
    video.style.width=control.width_px+'px';video.style.height=control.height_px+'px';
  }
  video.controls=true;video.preload='none';video.autoplay=false;video.loop=false;
  video.playsInline=true;video.tabIndex=-1;
  video.setAttribute('aria-label',content.action.text);
  video.setAttribute('aria-disabled','true');
  activate.type='button';activate.textContent='Load video';activate.disabled=!enabled;
  status.setAttribute('role','status');status.className='video-control-status';
  file.textContent=content.action.text;file.href=sourcePage;
  file.target='_blank';file.rel='noopener noreferrer';file.className='compiled-video-file-action';
  file.style.display='block';
  if(mount){
    // Reader actions are fixed out of table flow. They do not become a media
    // wrapper, a table cell, or an intrinsic-width contribution to the Figure.
    const actions=document.createElement('div');actions.className='compiled-video-reader-actions';
    actions.setAttribute('role','group');actions.setAttribute('aria-label','Video actions');
    actions.style.cssText='position:fixed;inset:auto auto 1rem 1rem;z-index:20;max-width:calc(100vw - 2rem);box-sizing:border-box;padding:.5rem;background:var(--surface);color:var(--fg);border:1px solid var(--muted);font:normal 1rem/1.4 sans-serif;text-align:start;white-space:normal;';
    actions.hidden=true;actions.append(activate,status,file);mount.holder.append(video);root.append(actions);
    const show=()=>{actions.hidden=false;},hide=()=>{if(!root.contains(document.activeElement))actions.hidden=true;};
    root.addEventListener('pointerenter',show);root.addEventListener('pointerleave',hide);
    root.addEventListener('focusin',show);root.addEventListener('focusout',()=>queueMicrotask(hide));
    video.addEventListener('click',()=>{show();if(!ready)load();});
    video.addEventListener('keydown',event=>{
      if(!ready&&(event.key==='Enter'||event.key===' ')){event.preventDefault();show();load();}
    });
    mount.video=video;
  }else root.append(video,activate,status,file);
  const start=control.observed.start_ms/1000,end=control.observed.end_ms/1000;
  let abort=null,timeout=null,observer=null,objects=[],selected=null,ready=false,removed=false,loading=false,frame=null;
  const visible=()=>root.isConnected&&root.getClientRects().length>0;
  function state(name,message=''){
    root.dataset.mediaState=name;status.textContent=message;
    activate.hidden=ready;activate.disabled=!enabled||name==='loading';
    activate.textContent=name==='error'?'Retry video':name==='loading'?'Loading video…':'Load video';
    video.setAttribute('aria-disabled',String(!ready));video.tabIndex=ready||mount?0:-1;
  }
  function cancelFrame(){
    if(frame!==null){video.cancelVideoFrameCallback?.(frame);frame=null;}
  }
  function release(){
    abort?.abort();abort=null;clearTimeout(timeout);timeout=null;
    loading=false;ready=false;selected=null;cancelFrame();video.pause();
    video.removeAttribute('src');video.removeAttribute('poster');video.load();
    for(const object of objects)URL.revokeObjectURL(object);objects=[];
  }
  function failed(message='Video unavailable. Activate to retry.'){
    release();if(!removed)state('error',message);
  }
  function boundary(){
    if(!ready||!visible()){video.pause();return;}
    if(video.currentTime<start){video.currentTime=start;return;}
    if(video.currentTime>=end){video.pause();if(video.currentTime!==end)video.currentTime=end;state('ended','Clip ended.');}
  }
  function watchFrame(){
    cancelFrame();
    if(ready&&!video.paused&&!video.ended&&typeof video.requestVideoFrameCallback==='function'){
      frame=video.requestVideoFrameCallback(()=>{frame=null;boundary();if(!video.paused)watchFrame();});
    }
  }
  async function load(){
    if(!enabled||loading||abort||ready||removed||!visible())return;
    if(!observer){
      observer=new MutationObserver(()=>{
        if(!root.isConnected){removed=true;observer.disconnect();release();}
        else if(!visible()&&(loading||abort||ready||objects.length)){release();state('ready');}
      });
      observer.observe(document.body,{childList:true,subtree:true,attributes:true,attributeFilter:['hidden','open','style','class']});
    }
    const request=new AbortController();abort=request;loading=true;
    timeout=setTimeout(()=>failed('Video loading timed out. Activate to retry.'),120000);state('loading');
    try{
      const result=await videoResources(control,video,request.signal);
      if(request.signal.aborted||abort!==request||!visible())return;
      selected=result.source;
      const object=URL.createObjectURL(result.video),poster=URL.createObjectURL(result.poster);
      objects.push(object,poster);
      // The native media fragment and event guards enforce the retained interval.
      // observed is not claimed to be the duration of the downloaded resource.
      video.src=object+'#t='+start+','+end;video.poster=poster;
      video.load();
    }catch(error){
      if(abort===request&&!removed)failed(error?.name==='AbortError'?'Video loading stopped. Activate to retry.':undefined);
    }finally{
      if(abort===request)abort=null;
    }
  }
  video.addEventListener('loadedmetadata',()=>{
    if(!selected||removed)return;
    if(!Number.isFinite(video.duration)||video.duration<end||video.videoWidth!==selected.width_px||video.videoHeight!==selected.height_px){
      failed('Video metadata differs from the dictionary.');return;
    }
    clearTimeout(timeout);timeout=null;loading=false;ready=true;video.currentTime=start;state('ready');
    if(document.activeElement===activate)video.focus({preventScroll:true});
  });
  video.addEventListener('play',()=>{
    if(!ready||!visible()){video.pause();return;}
    if(video.currentTime<start||video.currentTime>=end)video.currentTime=start;
    state('playing');watchFrame();
  });
  video.addEventListener('playing',()=>{boundary();watchFrame();});
  video.addEventListener('timeupdate',boundary);
  video.addEventListener('seeking',boundary);
  video.addEventListener('pause',()=>{cancelFrame();if(ready)state(video.currentTime>=end?'ended':'paused');});
  video.addEventListener('ended',()=>{cancelFrame();if(ready)state('ended','Clip ended.');});
  video.addEventListener('error',()=>{if(selected)failed();});
  activate.addEventListener('click',load);
  state(enabled?'ready':'disabled',enabled?'':'Enable online video in Settings.');
  return root;
}
function acquireMedia(signal){
  if(signal.aborted)return Promise.reject(new DOMException('Media loading stopped','AbortError'));
  if(activeMedia<4){activeMedia++;return Promise.resolve();}
  return new Promise((resolve,reject)=>{
    const queued=()=>{signal.removeEventListener('abort',cancel);resolve();};
    const cancel=()=>{
      const index=mediaWaiters.indexOf(queued);
      if(index>=0){mediaWaiters.splice(index,1);reject(new DOMException('Media loading stopped','AbortError'));}
    };
    mediaWaiters.push(queued);signal.addEventListener('abort',cancel,{once:true});
  });
}
async function videoResources(control,video,signal){
  await acquireMedia(signal);
  // One user request has an aggregate 50MiB limit, including its JPEG poster
  // and any failed candidate. Nothing enters the persistent image/audio cache.
  let remaining=50*1024*1024;
  async function read(url,mime,maximum=remaining){
    if(signal.aborted)throw new DOMException('Video loading stopped','AbortError');
    const response=await fetch(url,{signal,redirect:'error',credentials:'omit',referrerPolicy:'no-referrer'});
    const type=(response.headers.get('content-type')||'').split(';',1)[0].trim().toLowerCase();
    const declared=Number(response.headers.get('content-length'));
    if(!response.ok||type!==mime||!response.body||declared>Math.min(remaining,maximum)){
      await response.body?.cancel();throw Error('Video resource unavailable');
    }
    const reader=response.body.getReader(),parts=[];let bytes=0;
    try{
      while(true){
        if(signal.aborted)throw new DOMException('Video loading stopped','AbortError');
        const item=await reader.read();if(item.done)break;
        bytes+=item.value.byteLength;remaining-=item.value.byteLength;
        if(bytes>maximum||remaining<0)throw Error('Video resource too large');
        parts.push(item.value);
      }
    }finally{await reader.cancel();}
    if(bytes===0)throw Error('Empty video resource');
    return new Blob(parts,{type:mime});
  }
  try{
    if(signal.aborted)throw new DOMException('Video loading stopped','AbortError');
    let source=null,body=null;
    for(const candidate of control.sources){
      if(!video.canPlayType(candidate.mime))continue;
      try{body=await read(candidate.url,candidate.mime.split(';',1)[0]);source=candidate;break;}
      catch(error){if(signal.aborted||remaining<=0)throw error;}
    }
    if(!source)throw Error('No supported video resource');
    const poster=await read(control.poster_url,'image/jpeg',4*1024*1024);
    return {source,video:body,poster};
  }finally{releaseMedia();}
}
