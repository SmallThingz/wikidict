These are exact retained Chinese (`zhwiktionary`, 20261001) metadata bytes.
No category payload or XML corpus is included.

- `capture.complete.json`: 5850 bytes, SHA-256
  `731e1e2f6b15598687538aa035bb05378f1dc959dbefa1e45852ecef128990f1`.
- `dump-siteinfo.xml`: 3077 bytes, SHA-256
  `c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07`.
  Its original siteinfo slice `[255:3063]` has SHA-256
  `2eccfd7124b8637f04b99e93d969d36d069a87c4f96381856b90841459c4b7aa`.
- `category-tree.manifest.json`: 2816 bytes, SHA-256
  `e815f42383c45c2982392f66f5d127c251935e99dfe254b130ca2cffd80d6a43`.

The first two files come from `behavior-capture31/published/namespace`; the
category manifest comes from `category-header42/exchange`, under the retained
`official-custody21/page-sql-virtual24` Chinese source preparation.
The dated archive URL, size and SHA-1 are preserved in both source tuples.
Collector paths and physical observations in the receipt are historical evidence,
not paths that the tests open.

The unit tests substitute a small category output and its size/hash solely to
exercise the normal header-provenance entry point. They do not qualify SQL
derivation, the retained 240277636-byte category payload, or an entire edition.
