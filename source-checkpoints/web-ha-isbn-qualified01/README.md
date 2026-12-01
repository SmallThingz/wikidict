# Hausa ISBN source routing

The frozen Hausa `Babi` record (p4341/r35635) carries `Special:BookSources/9789781601157`. The web helper previously recognized only `Special:Booksources/`, leaving that authored target on the offline lookup route. The correction accepts both exact evidenced spellings and retains the existing Prefixindex route, source-edition validation, title encoding and separate-fragment semantics. Other casing and empty suffixes remain rejected.

The added assertions fail twice against the original helper; all 17 validator tests pass with the correction. The current compiled renderer also passes the focused browser suite. A clearly derived Babi route fixture preserves its input, exposes the exact named Hausa link, and activates it by keyboard and pointer through intercepted requests with zero offline dispatches. This is current route coverage, not a replay of the full original article.

The original source/Writer/browser receipt, baseline failure, corrected results and initial missing-esbuild failure are retained. The exact esbuild 0.28.2 platform binary was recovered into private scratch storage; the existing dependency tree was unchanged. Noether independently accepted the source diff. Other clients and whole-edition publication remain separate.
