# Plan a local dictionary build

Prefer the current connected Cloud checkout for compilation, translation and
qualification. Compilation, translation, staging and new source preparation
remain Cloud-only; insufficient capacity is not permission to move the work
to RD/DC. Speed takes priority over smaller intermediate files when the working
set fits. The 26 November direction removes the arbitrary 25 GB cap but retains
cleanup of unnecessary data and these Cloud-only execution requirements.

Work through one edition at a time from the repository root. Reconcile any
existing attempt for that edition before starting another. Reuse its pinned
manifest, original archives, metadata, and compatible stage or cache in place.
Keep inputs, outputs, and scratch inside the checkout and check the resolved
paths before starting. The checkout-local Zig cache can serve later editions.

## Check capacity before staging

```sh
mkdir -p .tmp
df -B1 . .tmp
awk '/^MemAvailable:/ { print }' /proc/meminfo
cat /proc/self/cgroup
# In this container the current cgroup is mounted at the root.
cat /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory.current /sys/fs/cgroup/cpu.max
if test -r /proc/pressure/memory; then cat /proc/pressure/memory; fi
```

Check each actual destination filesystem if the downloads, outputs, or caches
are on separate mounts. Count only additional bytes from the current free
space. Add the compressed downloads still needed and the largest concurrent
build footprint. Include any repack or index, snapshots, native tool and cache
growth, spool, shards, and output that overlap at that stage. The archive size
alone is just a lower bound. Keep the builder's 512 MiB disk reserve on each
filesystem. Use measurements from a comparable completed build, including its
cache state and archive mode, to estimate the peak. The watchdog report records
the lowest sampled free space and peak process-tree PSS. A disk delta also
needs a baseline and comparable filesystem activity. PSS misses unmapped file
cache and can miss brief peaks, so allow headroom above a sampled peak.

Focused checks use the same accounting for each new, unstarted stage. Retain
at least the documented 512 MiB reserve and add a measured incremental-growth
budget with headroom. Some historical focused runners selected a 1 GiB floor;
their guards and refusals remain unchanged, but that selection is not a global
minimum for new jobs. A later runtime-only check against an authenticated ELF
needs its own output budget, rather than another reservation for the completed
compilation. Include independent metadata/browser writes that can overlap the
native lock. Record the new profile before admission and leave admitted jobs'
limits untouched.

Check the selected allocation plus host reserve against `MemAvailable` and
the remaining headroom under applicable cgroup limits (`memory.max` minus
`memory.current` for a finite limit). If PSI is unavailable, record it as
unavailable. A build is a local candidate only when both disk and memory
estimates fit. If either estimate is missing, record the fit as unknown and
gather comparable evidence. If the edition exceeds local capacity, first reuse
compatible local inputs and tools, reduce overlapping derived data, and
coordinate cleanup with its owner. Leave the edition unstarted if its bounded
working set still does not fit; do not stage a storage fallback elsewhere.

## Use the existing tools

For a **new** snapshot, use a fresh downloads directory. `--plan` writes the
manifest and registry without downloading dump files, and reports the selected
archive bytes. Set `edition` to the site ID, such as `simplewiktionary`.

```sh
export TMPDIR="$(realpath .tmp)"
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global"
downloads="data/inputs/local-$edition"
python3.14 -B compiler/tools/download_wiktionaries.py --out "$downloads" --wikis "$edition" --plan
```

Review the capacity estimate before resuming the download. Record the fresh
manifest digest for the build:

```sh
manifest="$downloads/manifest.json"
manifest_sha256=$(sha256sum "$manifest" | cut -d ' ' -f 1)
python3.14 -B compiler/tools/download_wiktionaries.py --out "$downloads" --wikis "$edition" --resume
```

For the original 198-edition run, select the edition and size from
`compiler/docs/wiktionary-builds.tsv`. Add `--date 20261001` to discovery.
Add `--mirror-fallback` to the resume command to retry missing XML at the
Your.org mirror. The original manifest, expected size and SHA-1 still apply.

After download, run metadata preparation under an admitted resource envelope.
It reads a bounded XML header, checks the dated namespace inventory against
the current API, and prepares category, interwiki and image records. API
observations are current at retrieval. The default source bundle covers the
reviewed MediaWiki wmf.9 deployment. An unknown deployment, changed registry
or incompatible handler must be reviewed before retrying.

```sh
python3.14 -B compiler/tools/prepare_edition_inputs.py \
  "$downloads" "$edition" "$manifest_sha256" > "$TMPDIR/$edition.metadata.log"
```

The final line is a JSON array of arguments for the offline builder. Use it in
place of the two manifest options in the following command. In Bash, preserve
paths as separate arguments with
`mapfile -t inputs < <(tail -1 "$TMPDIR/$edition.metadata.log" | jq -r '.[]')`
and pass `"${inputs[@]}"`. Keep the metadata log only after successful preparation.
The verified capture is reusable under `data/metadata/<edition>/<date>`.

A private delegated cgroup can also use `--cpu-admission affinity` with a fixed
set of one to four allowed CPUs and one edition job. The worker count remains
bounded by the cgroup quota and memory limit. This option leaves swap disabled
in the build cgroup. Default CPU admission still checks system load.

For historical work, use the saved downloads root and the recorded manifest
digest. Supply that edition's pinned metadata options if required. Set `zig`
to the selected Zig 0.17.0 executable. With normal cgroup delegation, run the
builder with a single edition and one edition job:

```sh
python3.14 -B compiler/tools/build_wiktionaries.py \
  --in "$downloads" --out data/dictionaries --wikis "$edition" --jobs 1 \
  --zig "$zig" --input-manifest "$manifest" --input-manifest-sha256 "$manifest_sha256"
```

Compatible new builds index the compressed original archives in place by default.
For a new archive-capable recipe, `--original-archives` makes that selection
explicit: it creates a block directory and input marker, without materializing
plain XML or a second Zstd dump. Full Wikibase-provider preparations that require
the legacy sealed-generation contract may still require repacking; an explicit
selection must not bypass that incompatibility. Existing staged coordinates and
historical tool selections remain unchanged. When
reusing a verified stage, pass `--staged-input-root` and, for repacked input,
its matching `--extraction-cache-root` if available. Keep standard shard
compression and the verified pipeline defaults unless comparable measurements
justify a change. A sharded build admits the merge using its verified shards and
publishes only after verification.

The fresh original-archive path hashes the block directory incrementally and
releases the producer's parsed directory before authenticated readback. This
avoids a second complete JSON string/byte buffer and overlapping parsed trees;
it does not change the block-directory format or archive verification. The first
Italian archive index measured 27,117 bytes; no matched peak-memory
comparison was performed, so the incremental JSON change still earns no
measured capacity credit.

Snapshot pinning retains `shutil.copyfile`, allowing Python's platform kernel
fast-copy path, followed by the existing SHA-256 validation. It does not hardlink
inputs. An unchanged snapshot keeps its destination inode on resume. Budget a
full physical copy on this Cloud filesystem; no copy-on-write saving is credited.

If cgroup delegation is unavailable and sampled watchdog mode is approved,
append `--resource-mode watchdog --cpu-admission affinity --threads 2
--watchdog-memory-limit-mib "$watchdog_mib"` on this two-CPU-quota container.
Choose `watchdog_mib` from the admitted allocation and lower the worker count
if that allocation supports only one. Keep the disk floor and deadline. Save
`.tmp/build-watchdog-report.json` with the attempt before the next launch.
Preserve the source data, verified work and failure receipts when resuming or
handing off an edition. For an existing qualified and armed corpus
configuration, `corpus_controller.py --config "$config" --phase all
--max-editions 1` uses its durable queue and closes at most one edition per run.

## Measured Cloud stages, 26 November 2026

The exact Italian 20261001 archive was recovered from the officially listed
Your.org mirror after the primary dated URL returned 404. Its 77,749,469 bytes
match SHA-1 `21a188ba7f6f900978195ee3b1e296b647e39981`. The ordinary original-archive
indexer completed with 798,596 pages, 958 blocks and 871,355,086 decoded XML
bytes. Its block directory is 27,117 bytes, SHA-256
`16293f3fd4033d043acea8ed404765801da22b85b4da4b1ad30891205e47b373`.
No plain XML or second Zstd archive was created. The guarded job took 189.72
seconds and peaked at 83,528,704 bytes of process-tree PSS under a 512 MiB
allocation. This is indexing evidence, not a complete Italian build footprint.
The receipt is
`data/inputs/itwiktionary-20261001-original/metadata-20261126-01/original-index-result03.json`.

The normal Writer also compiled successfully in Cloud with a 4 GiB allocation
and 1 GiB reserve. It took 519.75 seconds, peaked at 4,014,874,624 bytes PSS,
and retained at least 1,562,087,424 bytes of free disk during the run. Its
61,783,560-byte executable has SHA-256
`a50fbf5cf7c071320b69b863e457fd83c702c00a0a716a6858728e516644b138`.
The result and exact source/cache provenance are under
`.tmp/s1-el-writer-cloud01/`. Reuse that executable only with its recorded
source scope and compatible runtime inputs; compilation alone does not
qualify an edition. Neither measurement changes an already admitted job.

## Retained largest-edition evidence, 26 November 2026

The local nine-edition capacity comparison identifies English as its largest
public-input and sealed-Worker row. It does **not** establish the largest working
set across all 198 editions. The all-198 payload manifests named in the handoff
are absent locally; assignment coverage and the historical aggregate
13,235,967,656 compressed bytes do not supply the missing per-edition ranking.

The October English continuation has these exact historical component sizes:

| Component | Bytes |
|---|---:|
| 18 public compressed inputs | 3,741,258,947 |
| XML subset, 9 parts (already included above) | 1,993,298,477 |
| Repacked XML plus its compressed offset index | 2,606,776,477 |
| Sealed Worker assets, including generated indexes and ELF | 4,112,377,401 |
| Retained bitcode plus ordered link objects | 821,927,100 |
| Selected captured metadata, stored representation | 822,906,419 |

These are not additive peak measurements: Worker assets already contain some
selected metadata and indexes, and the live intervals are not established.
The cleanup inventory also measured these English components:

| Component | Bytes | Measurement |
|---|---:|---|
| page-index.tsv | 1,584,772,730 | logical |
| page-title-index.bin | 536,870,976 | logical |
| Lua-program.meta | 344,084,565 | logical |
| template-source.bin | 78,825,684 | logical |
| Extracted Lua directory | 599,883,776 | allocated |

These are retained component measurements, not a simultaneous peak. Complete cache totals and a completed
full-edition peak remain unknown. The old attempt's 2,911,855,616-byte sampled PSS
is not a completed-edition memory bound.
Exact local evidence and the distinct September benchmark are recorded in
`.tmp/cloud-corpus-working-set/S5-largest-edition.json`; the underlying capacity
rows are `.tmp/completion-council/A2-integration/cloud-whole-size-plan.json`.
The September category-tree snapshot alone measured 560,093,014 bytes, so treating
all auxiliary pinning as tiny configuration copies is unsafe.

The Cloud filesystem did not support the tested copy-on-write clone. Snapshot
pinning retains Python's existing kernel-assisted copy path; budget a full copy.
The observed free space was 2,037,321,728 bytes, below the complete English public
input set. Remeasure capacity before each edition; this is neither a reservation
nor an all-edition fit result.

After selecting an existing local, authenticated manifest and offline snapshot
set, the bounded new-build command shape is:

```sh
python3.14 -B compiler/tools/build_wiktionaries.py \
  --in "$downloads" --out "$output" --wikis "$edition" \
  --input-manifest "$manifest" --input-manifest-sha256 "$manifest_sha256" \
  --metadata-network offline --snapshot-selection "$selection" \
  --original-archives --compress-shards --jobs 1 --threads 1 --llvm-workers 1 \
  --zig "$zig" --resource-mode watchdog --cpu-admission affinity \
  --watchdog-memory-limit-mib "$watchdog_mib"
```

This is a future command, not a launch performed for the storage investigation.
The variables must name the selected edition's actual local inputs and current
allocation. An incompatible sealed-provider recipe must use its existing
repack route, not bypass validation. Reuse the shared checkout/toolchain/cache;
keep one edition's active source, verified shards and needed expander until its
consumers finish. Coordinate obsolete-copy removal with the cleanup owner.

## Connected workspace on 24 November 2026

The Cloud checkout is `/workspace/wikidict`, cloned from `origin/main` at
`20cc24979bbf9a793a8f8ccb2c69ad3ac9df7a02`. Its initial capacity was 8 GiB of
cgroup memory, a two-CPU quota and approximately 7.4 GiB of available disk.
Recheck capacity after builds; installed tools and caches consume that disk.

The local environment uses Zig 0.17.0, Python 3.14.10 and LLVM/Clang 23.1.6.
Zig and Python are user-managed tools. The checkout-local dependency prefix
is `.tmp/toolchain/usr`; it contains the LLVM/Clang packages and the bzip2/XZ
development headers. Package downloads were verified against their published
SHA-256 records and removed after extraction. RD's LLVM minor version is
23.1.4, so local native results have their own toolchain provenance.

Activate the current setup before building:

```sh
cd /workspace/wikidict
. .tmp/local-build/env.sh
zig build cli --search-prefix "$WIKIDICT_SEARCH_PREFIX" --cache-dir .zig-cache
```

The environment file selects Python 3.14 for subprocesses, the local Clang and
LLVM library, checkout-local scratch and cache, and the Reader's `pyte`
environment. It also sets `C_INCLUDE_PATH` for the user-installed XZ headers;
`--search-prefix` alone does not reach the existing translate-C step. No
producer source change was needed for that header lookup.

The compiler's title mapper also loads `libunistring.so.5` and
`libutf8proc.so.3` at runtime. The Cloud base image lacked the latter. The
matching dc-box libraries (libunistring 1.4.2 and libutf8proc 2.12.0) were
copied into the same dependency prefix, verified by byte count and SHA-256,
and loaded successfully on the local glibc. Their origins, hashes and local
paths are recorded in `.tmp/toolchain-packages/rd-unicode.json`. Keep these
runtime identities with Writer and namespace qualification receipts. A
successful native compilation alone does not exercise this dynamic load.

Local setup validation passed all six CLI build steps, all 20 compiler-tool
build steps, and 104 disk/memory-control tests. The CLI searched and exported
all three records of the retained Abkhaz output. The cold Writer compilation
took about six minutes with a reported 3 GiB maximum RSS; that measures tool
preparation, not the peak requirement or duration of a complete edition.

The pushed source rejects the newer private R08 Babua record with
`InvalidPresentation`; the matching R09 Reader reproduces the retained export
byte for byte. R09 was reconstructed locally from 1.06 MB of authenticated
diffs and fixtures. Its ten selected Encoder tests passed. The codec command
needed an explicit `blob encoder root imports data-only presentation codecs`
filter to discover its tests. All three codec tests passed after an independently
reviewed test-only correction: include the existing trailing extension byte
and corrupt the marker-weight and layout bytes independently. Production
encoding and decoding were unchanged. The original failures remain recorded.

R09 source, manifests and Encoder receipts are under `.tmp/r09-local/`.
The codec repair patch, compressed postimage and passing receipts are under
`.tmp/r09-codec-repair/`; its redundant source copy was retired after cleanup.
The combined local validation summary is `.tmp/local-build/qualification.json`.
These are selected checks, not full R09 or corpus acceptance. No new edition
was counted as complete, and the remaining Tools/Writer and application
qualification still need their original inputs and separate verification.

Keep this setup and its active cache while local consumers remain. Detailed
environment metadata and validation receipts are in `.tmp/local-environment.json`
and `.tmp/local-build/`. The reconciled RD job records and selected original
inputs are in `.tmp/rd-reconciliation.md` and `.tmp/rd-originals/`. These local
files are intentionally excluded from Git; the original RD corpus is retained.

### Continuing original-source qualification

The completion target remains all 198 original editions and faithful rendering
on the supported clients. The current generated inventory is still 185/198;
scoped Writer or UI passes do not close a whole edition. The nine-seat RD/DC
review council remains active with whole-task completion open. Its current
receipts and owners are recorded in `.tmp/completion-council/parent-live.json`.

R17's original Hungarian Writer, reference comparison and codec passed and
exported a fresh member with SHA-256
`83a15b666db909aa3a95d5f443e6bef72c1fe61b9dc7be233833c2d677f1a33d`.
The local browser imported that member and verified one accessible `Tmax`
action, its subscript and clipped explanation, horizontal pan and one Enter
lookup in each combination of light/dark and 340/1100-pixel widths. The old
two-action member remains a negative control. Full Hungarian table fidelity
and whole-edition qualification remain separate. The original Chinese action
repair also passed a fresh Writer/readback and browser action comparison.

R18's complete Kurdish table method reached its 4 GiB sampled PSS limit after
520.739 seconds, with child cleanup confirmed. Its source and runtime pins
remained unchanged. A separate finite probe of the same executable measured
eight completed calls to each of two functions at the first table-cell loop.
Nested-font queries retained 516,096–520,192 bytes per sampled call, while text
resolution retained 16,384–20,480 bytes. These are resident PSS deltas, not
allocation totals or transient peaks. The probe deliberately stopped its own
child after the sample budget and is not a passing full-method result.

The earlier focus-scratch repair has an independent sensitivity check. The
same corrected helper passes on the repaired source, while the old production
function returns typed `OutOfMemory` on its initial query inside the exact
2 MiB scratch bound. The old-function control used a smaller selected test
executable, so its process timing and PSS are not a matched performance ratio.
Keep the closed receipts under `.tmp/r14-ku-old-control/` and the finite probe
under `.tmp/completion-council/KU-performance/r18-owned-query-probe/`.

The independently joined native scan checkpoint covers 103 of the 185 generated
seals, with 400,101 attempted layouts and 306 refusals on the original runtime.
Private repair results have their own runtime identities and must not be mixed
into those seal receipts. Repeated browser checks also exposed intermittent
history loss after a cold reopen; earlier intermittent passes do not close it.
The latest six-case Android device run passed one case, retained five failures,
verified the protected dictionary/preferences bytes and restored the prior
foreground application. These findings keep application acceptance open.

The local candidate R19 combines reviewed Malagasy/Thai source-custody
repairs, a responsive-layout format extension and the Babua mutation-test
correction. Its 3,194-file manifest is
`915c8c39ca3b9f73d5b95d1934409749ed7562389f240621217e865dfcd1ef44`.
Its six Encoder and six codec checks passed. The separately compiled Tools
methods passed the full indexed Babua case, its adjacent-sibling control and
the original Hungarian Writer. Hungarian output remained byte-identical to
R17. Three other methods failed with clean process closure: Malagasy reached
an inline-box refusal in the deliberately withdrawn table-capability arm,
before the authentic arm ran; Thai reached a later geometry predicate on its
original nowrap element; Kurdish custody retained the ancestor-margin failure.
Keep these distinct from whole-edition results. The next Malagasy test runs
the authentic arm first while preserving both arms' assertions.

The ordinary R17 Babua pipeline also completed on RD: one authentic indexed
page, raw and compressed verification, and Buginese CLI readback. Its 1,244-byte
compressed member has SHA-256
`e9526f59d879ef4a5eb3268ca21f99b5ff7b70ff9706f6aa9ca8f0d91e8639e8`.
The source and all 34 original input roles remained unchanged. This does not
close rendering. The same original inputs are now staged locally for an R19
ordinary Writer/Verify/Reader run after the current native job closes.

The R20b cell-font scratch candidate compiled successfully. Its original
allocator control returned typed `OutOfMemory` at the first positive phase
under the 2 MiB fixture bound. The candidate completed 64 initial queries using
1,154,698 backing bytes, then failed the next retained-owner comparison. The
existing comparison uses pointer identity for non-byte slices, including
independently cloned named-font lists. The complete Kurdish method subsequently
reached its own 4 GiB PSS limit after 752.998 seconds, with cleanup confirmed.
That full-case memory failure remains open under `.tmp/r20b-local/`.

R21 narrowly compares the three retained font-family lists by value and keeps
the existing comparison for all other fields. Its focused equality controls
and the unchanged 2 MiB scratch fixture both passed; the latter finished both
widths, reset/overwrite, changed-source and restored-source checks with
2,069,194 backing bytes. These are scoped checks, not a complete Kurdish pass.
The independent comparison repair and its controls were also extracted onto
Cloud main, peer-reviewed and passed a fresh canonical native test. That guard
closed in 26.202 seconds at 663,140,352 bytes peak PSS, with all 4,359 tracked
source files unchanged. Receipts are in `.tmp/font-owner-main-integration/`.
The scratch allocator change remains private.

Closed source snapshots share identical files only when path, content, size
and mode agree. Their before/after manifests remain unchanged, and unique
failures and artifacts remain available. Any later edit must replace the inode
before writing or changing permissions. Clean-cache advice on closed files
resolved local compile admission pressure without changing limits or deleting
artifacts; admission-only refusals remain recorded separately from executed
compiles.

The broader compiler and client candidates remain private. The new
responsive capability uses DPRa global bit 24. The earlier bit-21 proposal was
withdrawn because Android already uses bits 21 and 22 for bottom alignment.
Reserved bit 23 remains rejected. Preserve the allocation and legacy-format
controls when combining the client candidates. No release is published.

The standalone Web history repair now awaits the worker's completed IndexedDB
transaction before displaying a newly opened entry. During that wait, the
current entry and bookmark target remain the visible entry. Superseded opens
cannot replace the current view; history-only write failures still report an
error and allow reading, while saved-clue refresh failures retain their existing
failure behavior. Independent review approved patch `53d1f3ed…` against the
canonical Web source.

Ten browser controls and cold reopens for all 21 empty-source editions passed
on that exact candidate. Run 26 stopped at its disk floor after completing the
controls and six cold cases; only those individually completed checks count.
Run 27 completed the other 15 cold cases with clean process closure. Earlier
failures remain preserved. The fresh canonical Web build reproduced both
qualified bundle hashes exactly. Its Node run passed 108 tests, including six
new history regressions, with three unrelated optional corpus tests skipped.
The guard closed in 4.423 seconds at 127,547,392 bytes peak PSS. Receipts are in
`.tmp/web-history-main-integration/` and
`.tmp/completion-council/S4-web/receipts/history-standalone-final.json`.

The latest independently joined native scan checkpoint covers 108 generated
editions and 486,631 attempted layouts, retaining the 306 baseline refusals.
A separately identified Qt candidate passes 301 of those exact failures;
four Pa'O cases and Gaelic `attá` still require qualification. These scoped
repairs do not close all editions or the complete application acceptance gate.

The ordinary R19 Babua pipeline subsequently passed in Cloud. The first attempt
built the native tools, then failed before page compilation because the portable
Worker projection omitted the Lua module source files used by the language
registry. Its 34-file receipt described the copied top-level roles only. A
streaming pass over the already authenticated local dump recovered all 636
manifest modules (9,301,014 bytes), verifying page/revision identity, title,
model, format, length and SHA-256 for every file. It scanned 342,004 pages in
8.572 seconds with 49,321,984 bytes peak PSS. The initial failure and bindings
remain preserved; the supplemental module binding is `58c1b6f8…`.

With those inputs, a fresh ordinary attempt reused the compiled tools and
completed Writer, raw verification, compression, compressed verification and
case-sensitive Buginese CLI readback. Its guard closed in 4.138 seconds at
206,176,256 bytes peak PSS; the preceding cold tool build and early failure
took 392.214 seconds at 4,255,065,088 bytes. Source and all 670 input files
remained unchanged during the successful attempt. The 1,252-byte member is
`b04077322097ea8bcdee4e3ca45f037f376617ff56b64170358f79e6aa775fe5`.
Independent readback confirms the original Nomina owner's inclusive 720px
flow transition, base flex row and 12×12 icon. Its DPRa bits are `0x01002120`;
the retained R17 member uses legacy DPRZ `0x2120` without the new capability.
Actual client rendering remains separately gated. Receipts are under
`.tmp/completion-council/s5-packed/babua-r19-ordinary-02/`.

R22 compiled the two original Malagasy and Thai Writer checks in Cloud in
362.910 seconds at 4,192,188,416 bytes peak PSS. Both methods subsequently
exited with errors and clean closure; neither is an overall pass. Source,
runtime inputs, executable and method configurations remained unchanged.

The authentic Malagasy arm completed its ordinary Writer, four language
records, four Stored decodes and exact re-encodes, including its captured
styled table. The following arm deliberately withdrew the table capability
and failed with `UncompiledPresentation` in a 265-byte cell. The cross-arm
complete-body comparison and independent table-overlay oracle were not
reached. Review of the negative control must preserve those independent
positive requirements; a successful authentic arm does not make the combined
test pass.

The Thai full-page Writer still refuses the original 115-byte nowrap wrapper
at source offset 5450. Instrumentation identifies an uncertain `position:
absolute !important` declaration from
`.cdx-button.cdx-button--icon-only span + span`. The declaration is joined to
the retained stylesheet and exact original occurrence. This narrows the
selector-custody repair; it does not establish a compiled record. Both logs,
guards and source manifests remain under `.tmp/r22-mg-th/`, with the joined
source and runtime account in
`.tmp/completion-council/MG-TH/r19-followup/r22-runtime-evidence.json`.

The subsequent Kurdish allocation diagnostic preserves the original test and
adds separate counters for allocation requests and arena backing storage.
R23b stopped at a Zig 0.17 reflection API mismatch before executing a method.
The corrected helper passed both isolated accounting controls. R23c then
compiled its exact three-method Tools artifact in 245.944 seconds at
2,856,285,184 bytes peak PSS; both accounting methods passed independently on
that artifact with unchanged inputs and clean closure. The complete original
Kurdish case remains a separate 4 GiB admission. These controls are diagnostic
qualification, not a completed dictionary or rendering result.

To sustain local work, two closed R10 native cache buckets were losslessly
archived and independently verified in Cloud and on RD before retiring their
uncompressed Cloud copies. Each archive preserves the exact executable and
object bytes, paths within the bucket, modes and member roster. Historical
source and failure receipts remain in place. Cloud retains the compressed
copies and the rehydration mapping under
`.tmp/completion-council/s5-packed/closed-native-cache/v1/`. Later source and
hot cache artifacts remain outside this retirement.

Android C19r3 passed all 11 host checks with stable source and clean guards.
Independent package inspection verified the signed validation APK pair,
declared native ABIs, required executable test methods and the exact R19
Babua payload. The package receipt is `c0e75378280a7a052941d36615b2d07120a9315b99172a4b852f28cfe403eadc`
at RD `.tmp/completion-council-c19r3/titlemedia19r3-packages.json`.
Physical rendering, interaction and user-state restoration remain separate
requirements. No release or whole-project completion is asserted.

The standalone Hungarian WMF5 provider change passed fresh Cloud qualification
from source manifest
`e6066bd99dbc3389c589712e57136d5c6831479d946268de01ad41cef58ce0af`.
All four selected Provider methods and the separate page-language Tools method
executed with zero exits, stable source/runtime/configuration/executable inputs
and complete guardian cleanup. The Provider compilation took 41.164 seconds
at 732,805,120 bytes peak PSS; the Tools compilation took 27.402 seconds at
626,834,432 bytes. Their executables are respectively
`e3e11a4cc7d8a498875d91caa9a9fc95c2f8bf2948f13cce2c24feacdb40f483`
and `c525f8a76d19b6bf57a22faea2f71ed99b4ede1838c968109f60d94823a6f1f0`.
The twelve Python producer controls also passed with the pinned Unicode
libraries. An earlier unsourced-library attempt and a method preflight with a
duplicate PATH setup are retained; neither dispatched a qualifying native
method. Receipts and exact selectors are under `.tmp/r25-main-en-hu/`.

This change binds derived Hungarian integer formatting to the authenticated
WMF5 facts and exact effective host epoch. The original Európa host permits
formatting the observed víz page size; víz itself is absent from that host
packet and continues to refuse that derived call. Crossed epochs and changed
host fields also refuse. The previous format profile and explicitly observed
values retain their existing behavior. The whole víz Writer, action grouping
and client rendering remain independent requirements. The common source seal
also contains the still-unqualified English candidate; its failed initial
Tools compile is preserved separately and is not credited by these HU tests.
