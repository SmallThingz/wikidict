# Cherokee redirect regression

These three XZ files are unchanged published members of `chrwiktionary/20261001`.
They retain the original member bytes, including the compiled DAL1 alias and
the English and Unclassified language records; no source is expanded in a reader.

The original completion seal is SHA-256
`ad556ee9eb41eae1fbb5029ace0d7c99061b1714f132d5820ce516d2d3050e47`.
The dated XML archive is SHA-256
`8a449b5dad679cd63cabee7406cafa0aeb9aacf8f27500331f5a925a537a55a8`.
The full source/record join is retained in
`.tmp/finite-next-small-source01/record-source-join.json.gz`; exact source
identities and archive custody are in
`.tmp/finite-next-small-source01/ts-chr/chrwiktionary-receipt.json`.

`Abandon` is source page2288/revision4843, authored as `#REDIRECT [[abandon]]`.
Its source SHA-256 is
`5f8c2f877ad3f7ac7c7874e97f07c9897daade1e56143996db39a7e3ac2e1345`.
The DAL1 payload is130bytes at offset21, SHA-256
`f9b71dad26ca2bbd208e5c2cc68ade65d396199281090f907bbde1fa1b7b57b5`.
The destination is source page2034/revision778786, `abandon`, with source SHA-256
`510692d9d84cefeb9f36e76fe196e2e935379a447f67d05bcaecc0c60d787731`.
Its1430-byte payload at offset5786 has SHA-256
`55f3fabedd5abe31c2520b76a39485c5aed518951b43a95b298fcc97d2e610b7`.

The test pins all three complete compressed members. It checks the library
lookup path for the exact lowercase compiled link from an Unclassified selection
into the English sibling, preserving publication isolation and absence when the
target is not installed. Actual UI activation is a separate browser check. This
test does not qualify all Cherokee content or other clients.

The dictionary text in these members and the decoded JSON test fixtures in
`renderer/native-ui/tests/fixtures/{chr-alias,chr-direct}/` is from Cherokee
Wiktionary contributors: [Abandon (page 2288, revision 4843)](https://chr.wiktionary.org/w/index.php?title=Abandon&oldid=4843)
and [abandon (page 2034, revision 778786)](https://chr.wiktionary.org/w/index.php?title=abandon&oldid=778786).
The text is redistributed under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
WikiDict compiled the source into the records above; its reader decoded them
to JSON. Dictionary and context IDs in the accompanying hits are opaque test
selection IDs, not source-page identifiers.
