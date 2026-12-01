# Ruby-only rich captions source correction

The web renderer's visibleBlock predicate ignores Ruby owners. A valid Ruby carrier has empty outer text and trail, so a paragraph containing only that carrier disappears before its base and annotation reach spans(). Figure and table rich captions both use this filter.

The product patch treats a non-null ruby value as content. Missing/null Ruby and inert whitespace keep their existing handling. Existing validation still rejects malformed owners and simultaneous nonempty flat and rich captions.

Noether prepared the patch and controls; Ohm independently accepted their source and verified the aggregate pin. The controls enter through renderEntry in the existing browser test, covering figure/table rich captions, absent/null flat-caption compatibility, exact base/annotation/fallback text, single owners and child actions, ordinary/empty content, malformed refusal and input immutability. These are constructed compiled-data cases, not captured Worker results or rendered-page qualification.

Parent joined both complete base files, computed exact postimage pins, verified the supplied forward/inverse patches and confirmed Git patch applicability. These checks treat source as data and do not execute the renderer or controls.

SOURCE ONLY / UNRUN. Canonical sources remain unchanged. Browser, tests, compiler, native, fit and queue work remain held. The 198-edition goal remains incomplete.
