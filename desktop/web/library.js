import {aliasIndexSourceKind,aliasTargetIndexKey,decode,decodeAlias} from './blob.js';
import {legacyFragmentRank, ownsNoteFragment, visitBlocks} from './heading-addresses.js';
import {sha256} from '@noble/hashes/sha2.js';

// Edition provenance is external to DAL1. Unnamed imports remain independent.
const publicationName=/^([a-z0-9_-]+wiktionary)-(\d{8})-([0-9a-f]{64}|aliases|supplemental|thesaurus|citations|reconstruction|rhymes|sign-gloss)\.wikblb(?:\.xz)?$/;
export function validPublicationDate(date) {
  if (typeof date !== 'string' || !/^\d{8}$/.test(date) || date.startsWith('0000')) return false;
  const iso = date.slice(0,4) + '-' + date.slice(4,6) + '-' + date.slice(6);
  const parsed = new Date(iso + 'T00:00:00Z');
  return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0,10) === iso;
}
export function publicationGroup(name='') {
  const match = publicationName.exec(name);
  return match && validPublicationDate(match[2]) ? match[1] + '/' + match[2] : null;
}
export function publicationMemberStem(metadata) {
  if (metadata.kind === 'language')
    return Array.from(sha256(new TextEncoder().encode(metadata.language)), b => b.toString(16).padStart(2,'0')).join('');
  return metadata.kind === 'alias' ? 'aliases' : metadata.kind.replaceAll('_','-');
}
export function validatePublicationName(name,metadata) {
  const edition=publicationGroup(name);if(!edition)return;
  if(publicationName.exec(name)[3]!==publicationMemberStem(metadata))throw Error('Dictionary filename does not match its compiled header');
}
const rawKey=row=>row.raw_key??row.title;
// Older persisted alias indexes omit the decoded kind hint. The DAL1 key
// identifies the source kind even when no ordinary language is installed.
const aliasKind=row=>row.source_kind??aliasIndexSourceKind(rawKey(row));
// Lowercasing can produce final sigma at the end of the user's prefix but
// medial sigma at the same position in the full title. Fold both for search
// only; raw record keys, rendered spelling and case-exact ranking stay literal.
// Normalize only this comparison key, never the editor value, raw key or link
// address. Keep diacritics: an unaccented word is not a canonical spelling.
const searchKey=value=>value.toLowerCase().replaceAll('ς','σ').normalize('NFC');
// buildIndex verifies bytewise UTF-8 order before persisting the rows. JavaScript
// strings use UTF-16, whose default order differs for supplementary characters.
function compareRecordKeys(left, right) {
  const limit = Math.min(left.length, right.length);
  for (let i = 0; i < limit; i++) {
    const a = left.codePointAt(i);
    const b = right.codePointAt(i);
    if (a !== b) return a - b;
    if (a > 0xffff) i++;
  }
  return left.length - right.length;
}

export function findRecord(rows, key) {
  if (typeof key !== 'string') return undefined;
  let lo = 0, hi = rows.length;
  while (lo < hi) {
    const mid = lo + ((hi - lo) >>> 1);
    const row = rows[mid];
    const order = compareRecordKeys(rawKey(row), key);
    if (order === 0) return row;
    if (order < 0) lo = mid + 1;
    else hi = mid;
  }
}
const group=d=>publicationGroup(d.name);
function makeHit(owner,row,context,sourceEdition=group(context)?.split('/')[0]||null) {
  return {dictionary:owner.id,context:context.id,raw_key:rawKey(row),title:row.title,
    language:context.metadata.language,kind:owner.metadata.kind==='alias'?aliasKind(row):owner.metadata.kind,source_edition:sourceEdition};
}
export function collections(dictionaries) {
  for(const d of dictionaries)validatePublicationName(d.name,d.metadata);
  const aliases=dictionaries.filter(d=>d.metadata.kind==='alias'),ordinary=dictionaries.filter(d=>d.metadata.kind!=='alias');
  const seen=new Set(),aliasesByEdition=new Map(),kindsByEdition=new Map();
  for(const owner of aliases){
    const edition=group(owner);
    if(!edition)continue;
    if(!aliasesByEdition.has(edition))aliasesByEdition.set(edition,[]);
    aliasesByEdition.get(edition).push(owner);
    for(const row of owner.rows){
      const key=edition+'\0'+rawKey(row);
      if(seen.has(key))throw Error('Duplicate compiled alias in this edition');
      seen.add(key);
    }
  }
  const views=ordinary.map(context=>{
    const edition=group(context),entries=context.rows.map(row=>({owner:context,row}));
    if(!edition)return {context,entries};
    if(!kindsByEdition.has(edition))kindsByEdition.set(edition,new Set());
    kindsByEdition.get(edition).add(context.metadata.kind);
    const overlays=aliasesByEdition.get(edition);
    if(!overlays)return {context,entries};
    const keys=new Set(context.rows.map(row=>row.title));
    for(const owner of overlays)for(const row of owner.rows)if(aliasKind(row)===context.metadata.kind){
      if(keys.has(row.title))throw Error('Compiled alias collides with a definition');
      keys.add(row.title);entries.push({owner,row});
    }
    return {context,entries};
  });
  for(const owner of aliases){
    const kinds=kindsByEdition.get(group(owner));
    const entries=owner.rows.filter(row=>!kinds?.has(aliasKind(row))).map(row=>({owner,row}));
    if(entries.length)views.push({context:owner,entries});
  }
  for(const view of views){
    const sourceEdition=group(view.context)?.split('/')[0]||null;
    view.hits=view.entries.map(({owner,row})=>{
      const hit=makeHit(owner,row,view.context,sourceEdition);
      hit.normalized=searchKey(row.title);
      return hit;
    });
    view.hits.sort((a,b)=>a.normalized<b.normalized?-1:a.normalized>b.normalized?1:0);
  }
  return views;
}
// Work on sorted index ranges; never materialize all matching prefixes to count
// or skip them. Exact spellings from every view precede folded peers and prefixes.
export function searchPage(views,query,offset=0,limit=80) {
  const q=searchKey(query), ranges=[], hits=[];
  let total=0;
  for(const {hits:rows} of views){
    let lo=0,hi=rows.length;
    while(lo<hi){const mid=lo+Math.floor((hi-lo)/2);
      if(rows[mid].normalized<q)lo=mid+1;else hi=mid;}
    const start=lo; let literal=0;
    while(lo<rows.length&&rows[lo].normalized===q){if(rows[lo].title===query)literal++;lo++;}
    const prefix=lo;
    if(q){hi=rows.length;
      while(lo<hi){const mid=lo+Math.floor((hi-lo)/2);
        if(rows[mid].normalized.startsWith(q))lo=mid+1;else hi=mid;}
    }else lo=rows.length;
    if(lo>start){ranges.push({rows,start,prefix,end:lo,literal});total+=lo-start;}
  }
  for(let tier=0;tier<3&&hits.length<limit;tier++)for(const {rows,start,prefix,end,literal} of ranges){
    const count=tier===0?literal:tier===1?prefix-start-literal:end-prefix;
    if(offset>=count){offset-=count;continue;}
    let i=tier===2?prefix+offset:start;
    if(tier===2)offset=0;
    const stop=tier===2?end:prefix;
    for(;i<stop&&hits.length<limit;i++){
      const row=rows[i];
      if(tier!==2&&(row.title===query)!==(tier===0))continue;
      if(offset){offset--;continue;}
      const {normalized,...hit}=row;hits.push(hit);
    }
    if(hits.length>=limit)break;
  }
  return {hits,total};
}
export function search(views,query,limit=80){return searchPage(views,query,0,limit).hits;}
function exactInView(view, title) {
  let firstAlias = 0;
  if (view.context.metadata.kind !== 'alias') {
    const row = findRecord(view.context.rows, title);
    if (row) return makeHit(view.context, row, view.context);
    firstAlias = view.context.rows.length;
  }
  // Alias spellings may include an authored namespace absent from their key.
  for (let i = firstAlias; i < view.entries.length; i++) {
    const {owner, row} = view.entries[i];
    if (row.title === title || row.source_title === title) return makeHit(owner, row, view.context);
  }
  return null;
}
function* exactMatches(views, args) {
  let origin, edition;
  if (args.context) {
    origin = views.find(view => view.context.id === args.context);
    if (!origin) return;
    const local = exactInView(origin, args.title);
    if (local) yield local;
    edition = group(origin.context);
    if (!edition) return;
  }
  for (const view of views) {
    if (origin && (view === origin || group(view.context) !== edition)) continue;
    const hit = exactInView(view, args.title);
    if (hit) yield hit;
  }
}
export function exact(views, args) {
  return exactMatches(views, args).next().value ?? null;
}
export async function exactWithFragment(views, args, read) {
  const matches = exactMatches(views, args);
  const first = matches.next().value ?? null;
  if (!first || !args.fragment || !args.context) return first;
  const second = matches.next().value;
  if (!second) return first;

  // Several language records can share a title in one dated publication.
  // Local ownership wins. Among siblings preserve the section-heading
  // preference, then use the first stored body or inline destination.
  const normalized = args.fragment.replaceAll(' ', '_');
  const matchesId = id => id === args.fragment || id === normalized;
  const ownsHeading = value =>
    [value.anchor, value.anchor_fallback, value.heading_content_destination].some(matchesId);
  function ownsBody(entry) {
    const sourceAnchors = entry.presentation_version === 'DPRa' ||
      (entry.presentation_version === 'DPRb' && (entry.presentation_features & 0x08000000));
    const inBlocks = owner => {
      let found = false;
      visitBlocks(owner.blocks, block => {
        if (block.kind === 'heading') {
          found ||= matchesId(block.anchor) || matchesId(block.anchor_fallback) ||
            !!block.inline_destinations?.some(dest => dest.id === args.fragment);
        } else if (sourceAnchors && (block.kind === 'definition' || block.kind === 'paragraph')) {
          // Older bodies can store these fields without mounting any destination.
          found ||= matchesId(block.anchor) || matchesId(block.anchor_fallback);
        }
      });
      return found;
    };
    return entry.sections.some(inBlocks) || !!entry.references?.some(inBlocks);
  }
  const rank = (entry, needBody) => {
    if (entry.sections.some(ownsHeading)) return 2;
    return legacyFragmentRank(entry,matchesId) || Number(needBody && (ownsNoteFragment(entry,args.fragment) || ownsBody(entry)));
  };
  const firstRank = rank(await read(first), true);
  // Without a hit in the originating member, first is just a sibling.
  // Only the actual local context may prefer a body to a sibling heading.
  if (firstRank === 2 || (firstRank && first.context === args.context)) return first;
  let bodyOwner = firstRank ? first : null;
  for (let hit = second; hit; hit = matches.next().value) {
    const priority = rank(await read(hit), !bodyOwner);
    if (priority === 2) return hit;
    if (!bodyOwner && priority) bodyOwner = hit;
  }
  return bodyOwner ?? first;
}
// Preserve local and fragment navigation. Without either signal a title can
// belong to several ordinary language members of this dated edition.
export async function readingLink(views, args, read) {
  if (args.fragment || !args.context) return exactWithFragment(views, args, read);
  const matches = [...exactMatches(views, args)];
  const first = matches[0] ?? null;
  if (matches.length < 2 || first.context === args.context) return first;
  const origin = views.find(view => view.context.id === args.context);
  if (origin?.context.metadata.kind !== 'language' ||
      !matches.every(hit => hit.kind === 'language' && hit.context === hit.dictionary)) return first;
  const owners = new Map();
  for (const hit of matches) {
    if (!owners.has(hit.language)) owners.set(hit.language, hit);
  }
  if (owners.size === 1) return first;
  return {choices: [...owners.values()].sort((a, b) => compareRecordKeys(a.language, b.language))};
}
export function random(views) {
  const total=views.reduce((n,v)=>n+v.entries.length,0);if(!total)return null;
  let pick=Math.floor(Math.random()*total);
  for(const view of views){if(pick<view.entries.length){const {owner,row}=view.entries[pick];return makeHit(owner,row,view.context);}pick-=view.entries.length;}
  return null;
}
export async function readEntry(dictionaries,hit,load,{restoreSelection=false}={}) {
  const owner=dictionaries.find(d=>d.id===hit.dictionary);
  if(!owner)throw Error('Dictionary was removed');
  const context=dictionaries.find(d=>d.id===(hit.context||hit.dictionary));
  if(!context)throw Error('Selected dictionary was removed');
  // Only an alias overlay can use another member as its selection context.
  // Check saved/history hits before reading a body or following its links.
  if(owner!==context && owner.metadata.kind!=='alias')throw Error('Selected result belongs to a different dictionary');
  const row=findRecord(owner.rows,hit.raw_key??hit.title);
  if(!row)throw Error('Word not found');
  const overlay=owner!==context, edition=group(owner);
  if(overlay&&(!edition||group(context)!==edition||
      aliasKind(row)!==context.metadata.kind))
    throw Error('Alias selection belongs to a different dictionary');
  // The packed key selects the bytes. Retained labels must describe the
  // selection, not another same-title word or the destination of an alias.
  // Compare only fields actually present on older saved/history rows.
  const selection=makeHit(owner,row,context,edition?.split('/')[0]||null);
  // Such indexes originally offered a neutral, alias-member hit labelled
  // "alias". Upgrade only that exact old key; it was never an overlay role.
  const legacyAliasKind=!overlay && owner.metadata.kind==='alias' && row.source_kind==null &&
    hit.kind==='alias' && hit.raw_key===row.raw_key && hit.title===row.title;
  if ((hit.raw_key!=null && hit.title!=null && hit.title!==selection.title) ||
      (hit.source_edition!=null && hit.source_edition!==selection.source_edition) ||
      (hit.language!=null && hit.language!==selection.language) ||
      (hit.kind!=null && hit.kind!==selection.kind && !legacyAliasKind))
    throw Error('Selected word differs from its dictionary index');
  const restoreLabels=restoreSelection && (legacyAliasKind || hit.raw_key==null || hit.title==null || hit.kind==null ||
    (hit.language==null && selection.language!=null) || (hit.source_edition==null && selection.source_edition!=null));
  const read=async(d,r)=>{
    const bytes=await load(d,r);
    const value=d.metadata.kind==='alias'?decodeAlias(bytes,rawKey(r)): {entry:decode(bytes,{...d.metadata,title:r.title})};
    if(value.alias && (value.alias.source_key!==r.title || (r.source_title!=null && r.source_title!==value.alias.source_title) ||
        (r.source_kind!=null && r.source_kind!==value.alias.source_kind)))
      throw Error('Selected alias differs from its dictionary index');
    // A legacy selection refreshes only after decoding succeeds. If an alias
    // is followed the selection still belongs to the original row/context.
    if(restoreLabels)value.entry.selection_hit=selection;
    value.entry.source_edition=(d===owner?edition:group(d))?.split('/')[0]||null;
    value.entry.source_title=value.alias?value.alias.source_title:['language','supplemental'].includes(d.metadata.kind)?r.title:null;
    return value;
  };
  const source=await read(owner,row);
  source.entry.navigation_context=context.id;
  if(!source.alias){
    // Saved and History rows carry list metadata. Return the index selection,
    // not that decorated row, to the direct article receiver.
    if(restoreSelection && owner.metadata.kind==='language' && (Object.hasOwn(hit,'clue') || Object.hasOwn(hit,'at')))
      source.entry.selection_hit=selection;
    return source.entry;
  }
  const alias=source.alias;
  // The payload, not the cached index kind, decides the final routing.
  if(overlay&&context.metadata.kind!==alias.source_kind)throw Error('Alias selection belongs to a different dictionary');
  if(!alias.target_kind)return source.entry;
  const followed=(entry,navigation=context.id)=>({...entry,source_title:entry.kind==='alias'?entry.source_title:alias.target_title,navigation_context:navigation,redirect:{source_title:alias.source_title,target_title:alias.target_title,fragment:alias.fragment,followed:true}});
  const targetKey = aliasTargetIndexKey(alias);
  // Read the direct alias target as a compiled page; never recurse through it.
  for(const d of dictionaries)if(d.metadata.kind==='alias'&&(d.id===owner.id||(edition&&group(d)===edition))){
    const target = findRecord(d.rows, targetKey);
    if(target){
      const value=await read(d,target),next=value.alias;
      if(next.source_namespace!==alias.target_namespace||next.source_kind!==alias.target_kind||next.source_title!==alias.target_title||next.source_key!==alias.target_key)throw Error('Invalid compiled alias target identity');
      const selection=next.source_kind===context.metadata.kind?context:edition&&dictionaries.find(x=>group(x)===edition&&x.metadata.kind===next.source_kind&&x.metadata.kind!=='language');
      return followed(value.entry,selection?.id||d.id);
    }
  }
  if(!edition)return source.entry;
  let target;
  if(context.metadata.kind===alias.target_kind)target=context;
  else if(alias.target_kind==='language')return source.entry;
  else {
    const candidates=dictionaries.filter(d=>group(d)===edition&&d.metadata.kind===alias.target_kind);
    if(candidates.length>1)throw Error('Ambiguous target dictionary');
    target=candidates[0];
  }
  if(!target)return source.entry;
  const targetRow=findRecord(target.rows,alias.target_key);
  return targetRow?followed((await read(target,targetRow)).entry,target.id):source.entry;
}
