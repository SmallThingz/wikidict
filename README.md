# WikiDict

Offline Wiktionary for Android and Linux. **0.1.0 alpha**

## First lookup

1. Open **Library**. On desktop, run `wikidict --gui` and press **Ctrl+O**.
2. Choose a language pair from the [Kaikki catalog](https://github.com/SmallThingz/wikidict/releases/tag/wiktionaries-kaikki-20261030). For example, choose Hindi to English for Hindi words with English definitions.
3. Keep **All sections** or select just the extras you want. Definitions are always included. Check the download size and press the download icon.
4. Search once across all installed dictionaries. Definitions work offline. Online images are optional.

To change sections, open **Library** and tap the gear beside an installed dictionary. On desktop, double-click the installed dictionary. Removal works offline. Additions reuse local definitions. The first edit may fetch a position map, which the app caches. **Other** downloads independently.

On Android, select a word in another app and choose WikiDict from the text selection menu.

## Quick lookup

Run `wikidict --quick` to open a floating definition window. Bind **Super+D** to this command in your desktop shortcut settings.

| Key | While searching | After Enter |
| --- | --- | --- |
| Up / Down | Select a match | Scroll the definition |
| Enter | Hide matches and expand the definition | Keep reading |
| Type | Filter matches | Start another search |
| Esc | Close | Close |

## Terminal

| Command | Output |
| --- | --- |
| `wikidict help` | Full definition for an exact match, otherwise nearby words |
| `wikidict --search help` | Matching words, including exact matches |
| `wikidict --answer "ice cream"` | Exact definition only |
| `wikidict --json --answer help` | Structured entries in JSON |
| `wikidict --json --search help` | Matching titles and languages in JSON |
| `wikidict --root /path/to/dictionaries help` | Lookup in a specific library |
| `wikidict --help` | Command help |
| `wikidict -- --help` | Look up the literal string `--help` |

After `--`, supply exactly one argument. Quote multiword queries. A lookup exits with code 0 for a match, 1 for no match and 2 for a lookup error.

## Sync

Link both devices to the same sync account. On Android, grant WikiDict access when prompted. Open WikiDict on both devices and check **Settings > Sync** for the connection status.

History, bookmarks, quiz scores and reading preferences sync automatically. The default history limit is 100,000 words. Dictionary downloads stay local, so install the language pairs you need on each device. Quick lookup and terminal searches leave history unchanged.

## Build on Arch Linux

Install `base-devel` and Git. From a directory with room for two sibling checkouts, run

```sh
git clone https://github.com/SmallThingz/wikidict.git
git clone https://github.com/SmallThingz/ui.git
cd wikidict
git -C ../ui checkout --detach "$(awk -F"'" '/^def revision = / {print $2}' android/settings.gradle)"
makepkg -si
```

The [shared UI](https://github.com/SmallThingz/ui) supplies the Qt and Android screens. Both apps use the same Rust code for rendering and merging learning data.

Dictionary data comes from [Wiktionary](https://www.wiktionary.org/) contributors via [Kaikki](https://kaikki.org/). See [Wiktionary licensing](https://en.wiktionary.org/wiki/Wiktionary:Copyrights) for attribution and reuse terms.

## Publishing dictionary updates

Run `python tools/release_catalog.py BUILD_DIR` to join the pair and update indexes by SHA-256. Publish only `dictionaries.list`, the matching `.wdb` and `.sections` files, `updates.bin`, and source metadata. Keep intermediate lists and ZIPs out of the release.

The catalog starts with `WikiDict\n` followed by zlib-compressed UTF-8 rows. Each row stores the eight update fields followed by archive name, offset, size, label, section offset and section hash, separated by tabs.

For a new version with changed definitions or titles, create a patch between two indexed files for the same pair and selection. The tool verifies the reconstructed file before upload. It requires Python 3.11 and the GitHub CLI. Omit `--publish` for a local build.

```sh
python tools/delta.py make old.wikblb new.wikblb en-en.wdpatch --publish RELEASE_TAG
python tools/delta.py apply old.wikblb en-en.wdpatch updated.wikblb
```

The patch contains inserts, replacements and deletions. Applying it requires the exact base SHA-256 and a new output path. The app section picker handles same-version updates. Use the command above for cross-version patches and import the result.
