# Wikimedia differential verification

Run the native expander against deterministic reservoir samples, targeted multilingual pages and synthetic parser edge cases, then compare with the read-only English Wiktionary Action API:

```sh
python -B tools/verify_wikimedia.py \
  --dump data/wiktionary-latest/enwiktionary-20260901-pages-meta-current.xml \
  --root data/wiktionary-20260901-complete/.bundle-expander \
  --worker data/wiktionary-20260901-complete/.bundle-expander/dict-bundle-expander \
  --report data/wikimedia-check --samples 32 --seed 20260922
```

For another edition, pass its Action API URL with `--endpoint` and select `--corpus-only`. The API uses the endpoint’s default interface language unless you select one with `--uselang`, for example `--uselang fy`. This mode compares the edition’s sampled pages and any `--title` entries. A title selected both ways is compared once. The verifier reads the export’s siteinfo database name and checks it against the endpoint’s `query.general.wikiid` before sending any page text. A different or unknown endpoint database, missing requested titles, and empty selections leave the run unverified. The interface language is not an edition identifier.

Use a new report directory for each run. `--cache PATH` reuses recorded API responses, including their timestamps. A cached response must identify the requested endpoint and exact parameters; a conflicting record is reported, not overwritten or silently refetched. The checker honors `Retry-After` across all cases in a run, including HTTP 200 responses with a `maxlag` error. When more than 30 seconds remain, it records uncached comparisons as deferred and continues with local and cached evidence. The report preserves the failure for each affected case. Exit zero means every selected case passed. Run `python -B tools/verify_wikimedia_test.py` for offline protocol, sampling, normalization and classification tests.

For a raw MediaWiki 0.11 export, the verifier streams the original XML and compares every nonempty main-text range with the page index, including unsampled and nonlexical pages. The fingerprint binds the page ID, revision ID, byte offset and encoded byte length; it does not depend on index order. The direct XML page title, namespace and redirect target are also compared by page ID; matching extent offsets or totals alone cannot establish a correct lookup name or destination. Every indexed revision, including an unsampled one, must also have the direct XML timestamp and main-slot content model for that page/revision pair. A side slot cannot supply the parser choice. Rows without payload bytes are compared separately by page and revision ID. They have no materialized range. The check separately binds unavailable sources to their page and revision: an absent, suppressed or externally stored main slot, or a stub claiming positive bytes, cannot stand in for a stored empty page. Legacy inputs do not receive this proof. For a pre-encode run with a known complete raw 0.11 XML dump, pass `--whole-raw-export` to `validate_corpus.py` to require the same check before starting the Writer. Do not use this option for a prepared slice or multistream index.

The verifier checks every optional raw-index revision byte count, including unsampled pages, against the indexed bytes before either engine runs. An escaped extent is decoded once in bounded chunks, preserving literal CR and LF. A 12-field row makes no size claim; stream-relative compressed coordinates cannot be checked as raw offsets. This checks the byte count, not the finished article.

Before either comparison engine runs, each stored Module-namespace Scribunto row must match its manifest identity. For rows with the extractor’s byte count and SHA-256, the verifier also checks the module’s source at its indexed raw XML extent, decoding XML references once. The report distinguishes identity matches from digest matches; an older identity-only row supplies no byte proof. Neither check attests to the contents of the worker executable.

Exact expanded text is checked first. Differences are compared as rendered DOM tokens, including whitespace, attributes and categories. The presentation oracle parses the original page source: reparsing the output of `expandtemplates` can introduce fragment-context tracking categories. Unresolved local template syntax cannot receive a rendered-equivalence pass because the remote parser might repair it.

The live API's `revid` parameter supplies revision context; it does not freeze template/module revisions to the dump date. Dependency revision differences are recorded and mismatches remain unresolved. Matching errors are not successes except in intentional error probes. A sample pass also does not prove successful blob encoding or reader fidelity; run the separate corpus builder/verifier and reader tests.
