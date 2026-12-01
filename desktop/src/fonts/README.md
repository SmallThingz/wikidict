NewGardinerOmni2d4 version 3.09 is bundled unchanged for Egyptian spans.

Source: https://github.com/nederhof/newgardiner/tree/124426fc41f39c9335145531839dc39ebe25b8dc
Font SHA-256: 360528e3c216b9d75d73b531e5423370c5c28bf1c847eeb79f54ed0bb015dbf7

Copyright and redistribution terms are in NewGardiner-OFL.txt. The internal
family name is NewGardinerOmni. The font supports layout through depth four;
it does not claim support for arbitrary MdC notation.

Noto Serif Hentaigana Regular version 1.000 is bundled unchanged for missing
Hiragana/Katakana glyphs, including U+1B000 and U+1B001. It is registered with
Qt's script fallback API before the UI is created; ordinary reader/UI fonts
remain primary. This requires Qt 6.8 or newer (the maintained private Qt build
has additional renderer requirements documented in ../../qt/README.md).

Font source (pinned upstream binary):
https://github.com/notofonts/notofonts.github.io/blob/983116fbb1e1c231cf33f1f4ec0f9456055fe1e1/fonts/NotoSerifHentaigana/hinted/ttf/NotoSerifHentaigana-Regular.ttf
Font SHA-256: 2231394c949fa1cea871d943cf7ff7c0552308fca9067d70b88a533351d6bb5c

Copyright 2023 The Noto Project Authors. The font-specific SIL Open Font
License 1.1 is retained in NotoSerifHentaigana-OFL.txt and installed with the
application; the font is neither renamed nor modified. License source:
https://github.com/notofonts/hentaigana/blob/3aa4d30ee04254d3d0a69c500de7fda494e3b302/OFL.txt

The desktop reader registers its Thaana fallback as Wikidict Thaana. This avoids
a collision with system versions of Noto Sans Thaana that have different mark
positioning. The source is the shared Noto Sans Thaana Regular 3.001 in
`renderer/fonts`. The private copy changes only the family, unique, full and
PostScript names and the resulting font checksum. All glyph, character-map and
positioning tables are byte-identical to the shared font. The original Noto
copyright and SIL Open Font License accompany the desktop resource.
