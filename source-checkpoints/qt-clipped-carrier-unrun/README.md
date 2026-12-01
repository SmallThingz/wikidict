# Clipped carrier-only paragraph source correction

Qt's ordinary whitespace predicate examines the empty outer text of a clipped_absolute carrier and drops its paragraph, even when the carrier owns nonempty child text. Both blockHtml and blockContentsHtml use this predicate. The typed format requires this empty carrier, and the existing clipped renderer retains its child as logical and accessibility text.

The product change excludes present clipped_absolute owners from whitespace suppression. Its original validator still accepts or rejects the payload. Ordinary layout whitespace and absent/null clipped owners retain their prior handling.

The control uses the supported semantic shape from the retained Hungarian tooltip fixture, placed alone in a paragraph inside an ordered table cell. It covers both paragraph entry points, exact child text once, intact neighbours, every clipped character's rectangle/accessibility mapping, selection, immutability and unsupported-width refusal. This constructed client case is not a newly observed edition publication failure. The earlier flat-cell action control remains separate.

Noether accepted the product correction and requested stronger interval and neighbour checks; those checks are included. Ohm independently verified the final patch hash and accepted the revised controls at source level. Parent verified exact whole-file forward/inverse equality and Git patch applicability. In-memory composition with the separate aligned-heading patch gives identical bytes in both orders; it does not compose or requalify the older Bridge14 candidate.

SOURCE ONLY / UNRUN. Canonical product sources are unchanged. No Qt, compiler, native, mock, fit or queue execution occurred. Runtime qualification and the 198-edition goal remain incomplete.
