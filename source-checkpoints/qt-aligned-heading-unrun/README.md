# Aligned first heading stays in the body

Qt's rich-companion path consumes a matching linked or styled first heading and later skips that body block. When the block has explicit text_align, the compact section label does not preserve it. The web renderer already retains such a heading in the body.

The product patch refuses companion selection for any present text_align. The existing block renderer then preserves left, center or right alignment and rejects malformed values. Missing and null alignment retain the previous companion path. The earlier heading_style branch already refuses explicit block alignment.

Ohm prepared the one-line correction and an actual MainWindow::entryHtml/QTextDocument control covering all three alignments, separate section/body actions, folding, absent/null alignment, malformed values and input immutability. Noether independently accepted the source. Parent verified the supplied patch hash, whole-file unique forward/inverse equality and Git patch applicability against the exact base recorded in source-bindings.json.

SOURCE ONLY / UNRUN. The patch is not applied to canonical product source. No Qt, compiler, native, mock, fit or queue execution occurred. Existing Bridge14 and owner-whitespace candidates remain unchanged. Runtime qualification and the 198-edition goal remain incomplete.
