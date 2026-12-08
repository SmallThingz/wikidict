// Audit the compiler's optional fallback JSONL in place; no decoded file on disk.
import assert from 'node:assert/strict';
import {isUtf8} from 'node:buffer';
import {createHash} from 'node:crypto';
import {constants} from 'node:fs';
import {lstat, open} from 'node:fs/promises';
import path from 'node:path';
import {pipeline} from 'node:stream/promises';
import {createGunzip} from 'node:zlib';
import {verifyFallbackSources} from './check-edition-record-owners.mjs';

// At later audit boundaries a previously parsed report may be reused only in
// the same invocation, for the same authenticated generation and unchanged file.
const verified = new WeakMap();
const sameFile = (a,b) => ['dev','ino','size','mtimeNs','ctimeNs'].every(k=>a[k]===b[k]);

const raw = 'fallback-pages.jsonl', gzip = raw + '.gz';
const rowLimit = 8 * 1024 * 1024; // Same record bound as the corpus content review.
const descriptor = d => d && Number.isSafeInteger(d.size) && d.size >= 0 &&
  typeof d.sha256 === 'string' && /^[0-9a-f]{64}$/.test(d.sha256);

// Match the compiler intake's operational failure policy. Ordinary content
// diagnostics stay reportable; a failed worker or missing snapshot does not.
const unusableErrors = new Set(['FileMetadataSnapshotMissing','FileMetadataMediaTypeMissing','FileMetadataCanonicalTitleMissing',
  'InterfaceMessageSnapshotMissing','LanguageNameSnapshotMissing','CommonsDataSnapshotMissing',
  // Keep the expand-stage names in sync with bundle_expander.operationalFailure.
  'BundleRootChanged','BundleDumpChanged','BundleTimeChanged','InvalidPageIndex','InvalidPageTitleIndex',
  'NamespaceTitleCollision','NamespaceTitleMismatch','InvalidNamespace','UnsupportedStoredInterwikiNamespace',
  'UnsupportedStoredLocalInterwiki','InvalidStoredRedirectTarget','PageIndexChanged','InvalidProgramMetadata',
  'InvalidPoemMetadata','MissingPoemMetadata','OrphanPoemMarker','FrameTooLarge']);
function checkExpansion(reason, title) {
  if (!reason.startsWith('expansion_error:')) return;
  const parts = reason.split(':');
  if (parts.length !== 2 && parts.length !== 3) return;
  const error = parts.at(-1);
  assert.ok(error !== 'Timeout' && error !== 'OutOfMemory' && (parts.length !== 3 || parts[1] === 'expand') &&
    !unusableErrors.has(error), 'Unusable expansion fallback for '+JSON.stringify(title)+': '+reason);
}

// These reason families cannot be waived by corpus_controller._review_fallbacks.
// A missing heading or a rendered Lua diagnostic has its own source-disposition
// path. Don't classify those as unconditional errors here.
const unconditionalErrors = new Set(['expansion_error','missing_template','render_limit','template_presentation','rendered_extension_error']);

function compilerErrors(reasons) {
  const counts = {};
  for (const [reason,n] of reasons) {
    const end = reason.indexOf(':'), family = end < 0 ? reason : reason.slice(0,end);
    if (unconditionalErrors.has(family)) counts[family] = (counts[family] ?? 0) + n;
  }
  // Occurrence counts, not mutually exclusive page totals.
  return Object.keys(counts).length ? Object.freeze(counts) : undefined;
}

async function* checked(chunks, expected, label) {
  const hash = createHash('sha256');
  let size = 0;
  for await (const block of chunks) {
    size += block.length;
    assert.ok(size <= expected.size, label + ' exceeds its sealed size');
    hash.update(block);
    yield block;
  }
  assert.ok(size === expected.size && hash.digest('hex') === expected.sha256, label + ' differs from publication');
}

async function* records(chunks) {
  let parts = [], length = 0;
  function parse(last) {
    const bytes = length ? Buffer.concat([...parts,last],length+last.length) : last;
    assert.ok(bytes.length && isUtf8(bytes), 'Invalid fallback JSONL row');
    parts = []; length = 0;
    return JSON.parse(bytes.toString('utf8'));
  }
  for await (const block of chunks) {
    for (let i=0; i<block.length;) {
      const lf = block.indexOf(10,i), end = lf < 0 ? block.length : lf;
      const bytes = block.subarray(i,end);
      assert.ok(length + bytes.length + (lf >= 0 ? 1 : 0) <= rowLimit,'Fallback row exceeds metadata limit');
      if (lf < 0) { parts.push(bytes); length += bytes.length; break; }
      yield parse(bytes);
      i = end + 1;
    }
  }
  if (length) yield parse(Buffer.alloc(0));
}

export async function verifyFallbackReport(root, manifest, names, namespaces, generation, run, sourceReview, excludedTitles) {
  const name = manifest.fallback_report;
  if (!Object.hasOwn(manifest,'fallback_report') && !Object.hasOwn(manifest,'fallback_report_decoded') &&
      !Object.hasOwn(manifest,'fallback_reason_counts')) return; // Legacy inventories make no such declaration.
  const packed = name === gzip, stored = manifest.publication_files[name], decoded = manifest.fallback_report_decoded;
  assert.ok((packed || name === raw) && descriptor(stored) && Number.isSafeInteger(manifest.fallback_pages) &&
    manifest.fallback_pages >= 0, 'Invalid fallback report declaration');
  assert.ok(packed ? descriptor(decoded) && decoded.size > 0 && Object.keys(decoded).length === 2 :
    !Object.hasOwn(manifest,'fallback_report_decoded'), 'Invalid decoded fallback report declaration');
  const other = packed ? raw : gzip;
  assert.ok(!Object.hasOwn(manifest.publication_files,other) && !names.includes(other), 'Ambiguous fallback report');
  const filename = path.join(root,name);
  const prior = run && verified.get(run);
  if (prior && prior.generation === generation && prior.filename === filename) {
    assert.ok(sameFile(prior.info,await lstat(filename,{bigint:true})),'Fallback report changed during verification');
    if (prior.source === sourceReview?.page_index_sha256) return prior.result;
  }
  const file = await open(filename,constants.O_RDONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
  const seen = new Map(), reasons = new Map();
  let count = 0, info;
  try {
    info = await file.stat({bigint:true});
    assert.ok(info.isFile() && info.size === BigInt(stored.size),'Stored fallback report size differs');
    const stages = [file.createReadStream(), chunks=>checked(chunks,stored,'Stored fallback report')];
    if (packed) stages.push(createGunzip(), chunks=>checked(chunks,decoded,'Decoded fallback report'));
    await pipeline(...stages, async chunks=>{
      for await (const {namespace,title,reasons:items} of records(chunks)) {
        assert.ok(Number.isSafeInteger(namespace) && namespace >= 0 && typeof title === 'string','Invalid fallback page');
        assert.ok(Array.isArray(items) && items.length && items.every(r=>typeof r === 'string' && r) &&
          new Set(items).size === items.length, 'Invalid fallback reasons');
        const titles = seen.get(namespace) ?? new Set();
        assert.ok(!titles.has(title),'Duplicate fallback page');
        titles.add(title); seen.set(namespace,titles);
        assert.ok(++count <= manifest.fallback_pages,'Fallback page count exceeds publication');
        for (const reason of items) {
          const previous = reasons.get(reason) ?? 0;
          if (!previous) checkExpansion(reason,title);
          reasons.set(reason,previous+1);
        }
      }
    });
    const after = await lstat(filename,{bigint:true});
    assert.ok(sameFile(info,after),'Fallback report changed during verification');
  } finally { await file.close(); }
  assert.equal(count,manifest.fallback_pages,'Fallback page count differs from publication');
  if (namespaces) {
    let accounted = 0;
    for (const row of namespaces) {
      const n = seen.get(row.id)?.size ?? 0;
      assert.equal(n,row.fallback_pages,'Namespace fallback count differs: '+row.id);
      accounted += n;
    }
    assert.equal(accounted,count,'Fallback namespace absent from coverage');
  }
  if (Object.hasOwn(manifest,'fallback_reason_counts'))
    assert.deepEqual(Object.fromEntries(reasons),manifest.fallback_reason_counts,'Fallback reason counts differ from publication');
  const main = seen.get(0);
  if (main && excludedTitles) for (const title of excludedTitles)
    assert.ok(!main.has(title), 'Reviewed exclusion also appears in fallback report: '+title);
  await verifyFallbackSources(sourceReview,seen);
  const result = Object.freeze({name, compilerErrors:compilerErrors(reasons)});
  if (run) verified.set(run,{generation,filename,info,source:sourceReview?.page_index_sha256,result});
  return result;
}
