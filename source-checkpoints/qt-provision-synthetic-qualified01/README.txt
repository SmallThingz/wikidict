Qt three-fix provisioning component — PREPARED_UNRUN

This is callable source for a future separately admitted Qt successor. It does
not change Bridge14, canonical product files, or any frozen profile. Parent is
the sole admission/Git owner. No module, control, decoder, extracted target,
CMake configuration, compiler, or native test was executed to prepare it.

Files
  qt_provision.py          bounded extractor and revalidating consumer
  cmake-libraries.json     exact 47-file static CMake library closure
  qt_provision_controls.py synthetic actual-function controls; UNRUN

Integration
  The authenticated outer runner starts Python with -I -S -B, optimization off.
  It supplies an already-open repository floor FD, one exclusive mode-0700
  parent on its own <=512MiB tmpfs, an absent leaf name, the three already-
  acquired archive paths, and the exact cmake-libraries.json bytes.
  With the authenticated module bound as api:

    with api.prepare(parent, leaf, paths, floor_fd, work_deadline,
                     closure_bytes) as provision:
        selected = provision.consume()
        # Parent's separately bound lifecycle consumes these verified paths.

  paths has exactly cmake, cmake-data, and ffi. No downloader is included.
  work_deadline is absolute monotonic time, at most 1800 seconds away, inside
  the outer finite lifecycle; preserve the outer closing allowance. The
  component does not install signal handlers, spawn processes, or release
  shared locks. The borrowed floor FD is never closed by the component.
  Prepared.close(primary) independently attempts every owned FD and returns
  the first error. The context manager propagates it; callers must not ignore
  a manually returned close error.

Authentication and parsing
  Whole regular input files are size/type checked before bounded pread hashing.
  Stable opened and named identities are checked again. Package source pins,
  recovered CMake pin, FFI/library/header pins and library-roster pin are fixed.
  The ar reader accepts the ordinary three-member Debian layout and data.tar,
  data.tar.xz or data.tar.gz. Unsupported codecs fail explicitly.
  Tar handling is streaming and bounded: checksums, names, member lengths,
  duplicate paths, zero padding, two end records, and decoder completion.
  Bounded local PAX and GNU long-name/link headers are supported; global PAX,
  sparse formats and special files are refused. Selected links are refused.
  Ignored links are checked for archive-root escape; no links are materialized.
  Extracted files are created exclusively, then mode-set, fsynced, read back
  and hashed. All selected CMake-data files receive archive-derived pins.
  The static ELF64 x86-64 reader verifies CMake's actual needed names and the
  pinned libraries' exact dependency lists before returning the component.
  Extracted code is never imported, loaded or executed by this module.

Limits
  Whole provisioning charge: 96MiB.
  Archive charge: 16MiB, with both exact transport lengths and actual st_blocks
  required to remain within it; exact archive lengths total 16,529,144 bytes.
  Selected CMake logical bytes: <=64MiB.
  Selected FFI logical bytes: <=8MiB.
  Support-library logical bytes: <=1MiB.
  Actual tree allocation plus the 16MiB archive charge: <=96MiB, checked during
  writes and by full readback before consumption. This is a sub-budget of the
  proposed 512MiB tmpfs, not extra capacity or an allocation proof.
  Per compressed package decoded stream: <=96MiB; FFI stream: <=16MiB.
  XZ decoder memory: <=32MiB. Read/output chunks: <=64KiB.
  Per tar: <=16,384 records, <=4MiB bounded inventory/extended metadata,
  <=64KiB per extended header, <=1024-byte paths, <=32 path components.
  Recursive verification retains at most the directory depth in directory FDs.
  The selected maintained disk floor/peer/retention requirement is 557842432
  bytes and is checked before output allocation and again before consumption.
  Private concurrent mutations are forbidden. A race-free executable handle
  and kernel-I/O latency bound are not claimed; the external supervisor is
  still necessary.

Consumer and failures
  consume() rehashes every extracted file, verifies exact tree membership,
  modes/custody, actual allocation, archive allocation, held input named
  identities, interpreter identity, floor and final deadline.
  Its returned paths are not admission or qualification. Keep Prepared open
  and the stage exclusively owned while Parent's finite runner uses them.
  Use the selected support directory for CMake's librhash/libuv; do not put the
  entire old SDK library directory ahead of Qt6.12. The outer runner must bind
  a clean environment, exact command/working directories and runtime maps.
  A partial failure leaves an unsealed, nonconsumable private leaf. Parent's
  existing lifecycle accounts for and cleans only that owned leaf. This
  module never deletes another owner's paths or retries a failed leaf.

Validation limits
  The controls invoke real module functions using memory/archive fixtures and
  mocked descriptors. They cover decoder/trailing/bounds, tar framing and path
  refusal, ar layout/codec refusal, selected outputs, borrowed-read prechecks,
  actual write-plus-close faults, quota refusal, consumer final deadline and
  static ELF tables. They have not been parsed or run.
  Exact real package compatibility remains untested because no package fetch
  or materialization is authorized here. Unsupported archive features or a
  dependency outside the pinned closure must refuse, not trigger fallback.
  Configure/compile/link/test/runtime mapping and actual physical fit remain
  the separate new successor's unfinished qualification.
