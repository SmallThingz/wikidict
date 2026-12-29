import assert from 'node:assert/strict';
import test from 'node:test';
import vm from 'node:vm';
import {readFile} from 'node:fs/promises';
import {entryClue,hitKey,refreshSavedClue,sameListedWord} from './preview.js';

const bounded=(name,fn)=>test(name,{timeout:1000},fn);
const source=await readFile(new URL('app.js',import.meta.url),'utf8');
const openStart=source.indexOf('async function open('),openEnd=source.indexOf('async function openLink(',openStart);
assert.ok(openStart>=0&&openEnd>openStart,'Execute the actual application open flow');
const openSource=source.slice(openStart,openEnd);
const backStart=source.indexOf('async function back()'),backEnd=source.indexOf('let saveTimer;',backStart);
assert.ok(backStart>=0&&backEnd>backStart,'Execute the actual application Back flow');
const backSource=source.slice(backStart,backEnd);
const renderer=await readFile(new URL('renderer.js',import.meta.url),'utf8');
const validate=await readFile(new URL('validate.js',import.meta.url),'utf8');
const cut=(s,a,b)=>{const i=s.indexOf(a),j=s.indexOf(b,i);assert.ok(i>=0&&j>i);return s.slice(i,j).replaceAll('export ','');};
const localSource=cut(validate,'export function linkTargetParts','\nconst sourceSpecialPages')+'\n'+cut(renderer,'function fragmentResolver','\nfunction destination(')+'\n'+cut(source,'const status=','\n// Invoke the action')+'\n'+cut(source,'async function performAction','\n// Only obsolete')+'\n'+cut(source,'async function openLink','\nfunction speak');
const hit=title=>({dictionary:'controlled',context:'controlled',title});
const entry=title=>({title,sections:[]});

function fixture({historyLimit=0}={}){
 const calls=[],reads=[],frames=[],frameEntered=Promise.withResolvers();
 const originHit=hit('origin'),origin=entry('origin');
 const position={hit:{...originHit},details:[true,false],scroll:[0,237],link:{index:1,href:'#target'}};
 const context={page:'reading',renderVersion:10,current:origin,currentHit:originHit,readingTrail:[],
  state:{history:[],saved:[],settings:{historyLimit}},clue:entryClue,key:hitKey,refreshSavedClue,sameListedWord,
  status:(...args)=>calls.push(['status',...args]),
  readingPosition:()=>position,
  restoreReadingPosition:previous=>calls.push(['restore',previous]),
  readForView:(type,args,isCurrent)=>{const deferred=Promise.withResolvers();reads.push({type,args,isCurrent,...deferred});return deferred.promise;},
  flushSave:async()=>{calls.push(['save']);},
  navigate:route=>{context.page=route;context.renderVersion++;calls.push(['navigate',route]);},
  revealFragment:()=>true,entryView:{firstElementChild:null},
  requestAnimationFrame:callback=>{frames.push(callback);frameEntered.resolve();}};
 vm.createContext(context);vm.runInContext(openSource+'\n'+backSource,context);
 return {context,calls,reads,frames,frameEntered,position,origin,originHit};
}
async function beginBack(run){
 run.context.readingTrail.push(run.position);
 run.context.current=entry('target');run.context.currentHit=hit('target');
 const pending=run.context.back();
 assert.equal(run.reads.length,1);assert.deepEqual(run.reads[0].args,run.position.hit);
 run.reads[0].resolve(run.origin);await run.frameEntered.promise;
 return pending;
}
function restoreCalls(run){return run.calls.filter(c=>c[0]==='restore');}

bounded('named-link origin is added only after the current read commits',async()=>{
 const run=fixture(),targetHit=hit('target'),pending=run.context.open(targetHit,undefined,{fromLink:true});
 assert.equal(run.context.readingTrail.length,0);assert.equal(run.context.current,run.origin);
 run.reads[0].resolve(entry('target'));await pending;
 assert.equal(run.context.readingTrail.length,1);assert.equal(run.context.readingTrail[0],run.position);
 assert.equal(run.context.currentHit,targetHit);
});
bounded('a successful named lookup distinguishes a missing section from an ordinary entry opening',async()=>{
 const message='Section could not be opened in this entry.';
 for(const [fragment,redirect,found,saveError,want,renderError] of [
  ['es-flex-pronom-dém-1',null,false,null,message], [undefined,'pln-pronom-dém-1',false,null,message],
  ['','es-flex-pronom-dém-1',false,null,null], ['Forme_de_pronom_démonstratif',null,true,null,null],
  ['absent',null,false,'History was not saved','History was not saved'],
  ['absent',null,false,null,null,true]
 ]){
  const run=fixture({historyLimit:saveError?10:0}), target=hit('eso');
  const field={classList:{contains:name=>name==='error'&&!!renderError}};
  Object.assign(run.context,{$:()=>field,entryView:{firstElementChild:{},focus:()=>run.calls.push(['focus'])},
   revealFragment:(_,id)=>{run.calls.push(['reveal',id]);return found;}});
  if(saveError)run.context.flushSave=async()=>{throw Error(saveError)};
  const pending=run.context.open(target,fragment,{fromLink:true});
  run.reads[0].resolve({...entry('eso'),redirect:redirect?{followed:true,fragment:redirect}:null});await pending;
  assert.equal(run.context.currentHit,target);assert.equal(run.context.readingTrail[0],run.position);
  assert.deepEqual(run.calls.filter(c=>c[0]==='reveal'),[['reveal',fragment??redirect]]);
  assert.deepEqual(run.calls.filter(c=>c[0]==='focus'),found?[]:[['focus']]);
  assert.deepEqual(run.calls.filter(c=>c[0]==='status'&&c[1]!=='Opening…').map(c=>c[1]),want?[want]:[]);
 }
});
bounded('failed named-link read keeps the visible origin and trail',async()=>{
 const run=fixture(),pending=run.context.open(hit('target'),undefined,{fromLink:true});
 const rejected=assert.rejects(pending,/controlled read failure/);
 run.reads[0].reject(Error('controlled read failure'));await rejected;
 assert.equal(run.context.current,run.origin);assert.equal(run.context.readingTrail.length,0);
 assert.equal(run.calls.some(c=>c[0]==='navigate'),false);
});
bounded('superseded named-link read does not add a Back destination',async()=>{
 const run=fixture(),pending=run.context.open(hit('target'),undefined,{fromLink:true});
 run.context.page='settings';run.context.renderVersion++;
 run.reads[0].resolve(entry('target'));await pending;
 assert.equal(run.context.current,run.origin);assert.equal(run.context.readingTrail.length,0);
 assert.equal(run.calls.some(c=>c[0]==='navigate'),false);
});
bounded('Back uses the exact hit, skips History insertion and restores once',async()=>{
 const run=fixture({historyLimit:100});
 const pending=beginBack(run);await run.frameEntered.promise;
 assert.equal(run.context.readingTrail.length,0);assert.equal(run.context.currentHit,run.position.hit);
 assert.equal(run.context.state.history.length,0);assert.equal(run.calls.some(c=>c[0]==='save'),false);
 run.frames.shift()(0);await pending;
 assert.deepEqual(restoreCalls(run),[['restore',run.position]]);
});
bounded('Back cannot restore focus or scroll after navigation during its frame wait',async()=>{
 const run=fixture(),pending=beginBack(run);await run.frameEntered.promise;
 run.context.page='settings';run.context.renderVersion++;
 run.frames.shift()(0);await pending;
 assert.equal(run.context.page,'settings');assert.deepEqual(restoreCalls(run),[]);
});
bounded('real local-fragment intent owns focus during pending Back restoration',async()=>{
 const notice='Section could not be opened in this entry.',results=[];
 async function scenario(kind){
  const run=fixture(),classes=new Set(),labels=[],owners=new WeakMap();
  const statusNode={textContent:'',classList:{toggle(n,v){if(v)classes.add(n);else classes.delete(n);},contains:n=>classes.has(n)}};
  const root={firstElementChild:null,querySelectorAll:s=>s==='[id]'?nodes:s==='.heading-label'?labels:[]};
  const target={nodeType:1,id:'New_target',tagName:'DIV',parentElement:root,hasAttribute:()=>false,matches:()=>false,closest:()=>null,
   scrollIntoView:()=>run.calls.push(['local-scroll']),focus:()=>run.calls.push(['local-focus'])},nodes=[target];
  Object.assign(run.context,{entryView:root,$:id=>{assert.equal(id,'status');return statusNode;},
   inlineDestinationOwners:owners,fallbackOwners:new WeakMap(),revealReadingPart:new WeakMap(),exteriorBoxes:new WeakMap(),
   getComputedStyle:()=>({direction:'rtl'}),isSourceSpecialPageTitle:()=>false});
  let actual=localSource;
  if(kind==='predecessor'){const branch='else if(anchor){++renderVersion;';assert.equal(actual.split(branch).length,2);actual=actual.replace(branch,'else if(anchor){');}
  vm.runInContext(actual+'\nthis.setStatus=status;',run.context);
  const pending=beginBack(run);await run.frameEntered.promise;
  const version=run.context.renderVersion,click=t=>run.context.performAction(()=>run.context.openLink(t));
  if(kind==='empty'){run.context.setStatus(notice);await click('#');assert.equal(statusNode.textContent,notice);assert.equal(run.context.renderVersion,version);}
  else if(kind==='ambiguous'){nodes.push({...target});await click('#New_target');assert.equal(statusNode.textContent,notice);assert(!classes.has('error'));assert(!run.calls.some(c=>c[0]==='local-focus'));}
  else{
   if(kind==='failed-success'){await click('#missing');assert.equal(statusNode.textContent,notice);assert(!classes.has('error'));}
   if(kind==='specific'){
    const label={isConnected:true,parentElement:null,contains:()=>true},text={nodeType:3,length:1,parentElement:label};
    labels.push(label);owners.set(label,new Map([['inline',text]]));
    await click('#inline');assert.equal(statusNode.textContent,'Unsupported inline destination layout');assert(classes.has('error'));
   }
   if(kind==='unrelated-error')run.context.setStatus('Specific unrelated error',true);
   if(kind==='identical-error')run.context.setStatus(notice,true);
   if(kind==='unrelated-info')run.context.setStatus('Unrelated information');
   await click('#New target');assert.deepEqual(run.calls.slice(-2).map(c=>c[0]),['local-scroll','local-focus']);
   if(kind==='failed-success'){assert.equal(statusNode.textContent,'');assert(!classes.has('error'));}
   if(kind==='specific'){assert.equal(statusNode.textContent,'Unsupported inline destination layout');assert(classes.has('error'));}
   if(kind==='unrelated-error'){assert.equal(statusNode.textContent,'Specific unrelated error');assert(classes.has('error'));}
   if(kind==='identical-error'){assert.equal(statusNode.textContent,notice);assert(classes.has('error'));}
   if(kind==='unrelated-info'){assert.equal(statusNode.textContent,'Unrelated information');assert(!classes.has('error'));}
  }
  const obsolete=!['predecessor','empty'].includes(kind);
  assert.equal(run.context.renderVersion,version+(obsolete?(kind==='failed-success'||kind==='specific'?2:1):0));
  run.frames.shift()(0);await pending;
  assert.equal(run.reads.length,1);assert.equal(run.context.current,run.origin);assert.equal(run.context.currentHit,run.position.hit);
  assert.deepEqual(restoreCalls(run),obsolete?[]:[['restore',run.position]]);
  if(kind==='success')assert.equal(run.calls.at(-1)[0],'local-focus');
  if(kind==='predecessor')assert.equal(run.calls.at(-1)[0],'restore');
  results.push({kind,passed:true,restored:!obsolete});
 }
 for(const kind of ['predecessor','success','failed-success','ambiguous','specific','empty','unrelated-error','identical-error','unrelated-info'])await scenario(kind);
 console.log(JSON.stringify({scope:'actual maintained parser/openLink/reveal functions; controlled DOM/RAF, not browser geometry',local_fragment_checks:results}));
});
bounded('overlapping Back reads consume one trail item and only latest restores',async()=>{
 const run=fixture();run.context.readingTrail.push(run.position);
 run.context.current=entry('target');run.context.currentHit=hit('target');
 const first=run.context.back(),second=run.context.back();assert.equal(run.reads.length,2);
 run.reads[0].resolve(run.origin);await first;assert.equal(run.context.readingTrail.length,1);
 run.reads[1].resolve(run.origin);await run.frameEntered.promise;assert.equal(run.context.readingTrail.length,0);
 run.frames.shift()(0);await second;
 assert.deepEqual(restoreCalls(run),[['restore',run.position]]);
});
