# Ruby caption browser qualification

The web renderer now retains a paragraph whose visible content is owned by a Ruby span, including figure and table rich captions. Its empty outer text no longer causes the paragraph to disappear before Ruby rendering.

The guarded Chromium check used the existing Playwright/esbuild reference test. With the old renderer, the new control failed at line 130: actual empty text, expected `漢（かん）`. With the one-line renderer fix, all original reference controls and all new caption controls passed. These cover rich and flat captions, exactly one Ruby owner/base/annotation, explicit fallback text, both child link actions, malformed input refusal, ordinary whitespace suppression, and input immutability.

The final test fixture explicitly gives child links the same absolute font basis as their Ruby owners (base 1, annotation 0.5). The earlier malformed-fixture run and earlier preparation failure remain retained; neither earns product qualification.

`qualification.json` records the original controller exit, both complete child results, resource/cleanup reports, source pins and independent source reviews. Both runs closed with verified empty owned process trees and an empty private temporary mount. The historical `web-ruby-caption-unrun` checkpoint remains unchanged.

This is a focused compiled-data browser result. It does not establish genuine-page paint equivalence, supported-client coverage or whole-edition publication. The exact runner is retained as run evidence; its known terminal-write-failure clearance path must be corrected before any future reuse. No such write failure occurred in this run.
