# Recovering a failed edition

For a fresh edition with frequent failures, add these arguments to its resource-supervised build.

```
--original-archives --compress-shards --shard-pages 10000
```

Restart with the same command, output directory, compiler and snapshots. The builder verifies completed shards before reuse. A stop inside a shard can cost up to 10,000 rows of page work. Keep an existing workspace's original interval. Changed inputs or compiler code can invalidate earlier shards. Never transplant a shard across different fingerprints.

For discovery, add these options to a fresh sharded run.

```
--presentation-audit-pages 10000 --continue-failed-shards
```

A qualifying rejection starts a bounded diagnostic replay. Successful shards remain available. A failed shard prevents publication. The replay is extra work, so use this mode while finding defects. To inspect a retained failure separately, use its native blob executable, original dump argument, expander, source directory, time and provider arguments. Replace the shard output with a fresh diagnostic directory, drop the shard protocol options and select a range with these options.

```
--audit-presentation-errors --start-page 5000 --limit-pages 3000 --audit-expanded-bytes 262144
```

Pin the matching inputs and run inside the same resource controls. Check audit-summary.json for coverage, failure counts and index completeness. A complete diagnostic range can exit with PresentationAuditFailures. Keep failures.jsonl for source identities. Audit rows never qualify as compiled shards.

## Batch metadata requests

Build the offline collector once inside the checkout. Feed it the complete native worker stderr for one edition and dump date. Keep the stream separate from other editions. The collector also accepts a pipe.

```sh
rtk c++ -std=c++20 -O2 compiler/tools/metadata_requests.cpp -o .tmp/metadata-requests
rtk bash compiler/tools/test_metadata_requests.sh .tmp/metadata-requests
rtk .tmp/metadata-requests idwiktionary 20261001 .tmp/id-requests < .tmp/id-worker.log
```

Each output directory must be new. Check the exit status before using any output. The collector sorts and deduplicates keys in memory and caps input lines at 64 KiB, retained text at 16 MiB and unique keys at 100,000. It does no network work. Raw diagnostics can contain page text, so treat requests as untrusted hints. Keep the original logs for unmatched diagnostics.

| Output | Capture input |
| --- | --- |
| files.txt | prepare_figure_metadata.py capture-files --titles with the authenticated SQL parent via --reuse |
| entities.json | prepare_wikibase_entities.py --seeds with the matching namespace capture |
| message-languages.txt and messages.txt | prepare_language_messages_v2.py --languages and --messages with previously required keys retained |
| commons.txt | prepare_commons_data.py with one --title per line |
| names.txt, directions.txt and page-links.txt | Review display-language profiles, directions and page links against their source contracts |
| unresolved-names.txt | Inspect unexpected language arguments before capture |

Keep capture limits and validation in force. For example, a WMF9 supplemental file request supports at most 50 additional titles. Treat missing API results as negative evidence only after the provider has authenticated them. Keep per-page errors that have no trusted key visible in the audit.

## Reuse captured parser aliases

A missing parser alias can produce an expression error inside an otherwise
successful expansion. For example, Hungarian headings use `PAGESIZE` with
the raw suffix `R`. When behavior switches have already been captured, derive
the full alias profile offline before building the expander.

```sh
rtk bash compiler/tools/derive_magic_aliases.sh huwiktionary 20261001 .tmp/hu-options .tmp/hu-aliases
```

Pass `--magic-words-snapshot .tmp/hu-aliases/magic-words.tsv` to the edition
build. The helper uses the existing metadata validators, checks edition and
date, and keeps only the final authenticated chain. Use a fresh output path
and a behavior capture on the checkout filesystem so the original response
can be hardlinked without copying it.
