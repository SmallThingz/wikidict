# WikiDict

Offline Wiktionary for Android and Linux. **0.1.0 alpha**

## First lookup

1. Open **Library**. On desktop, run `wikidict --gui` and press **Ctrl+O**.
2. Download a language pair from the [Kaikki catalog](https://github.com/SmallThingz/wikidict/releases/tag/wiktionaries-kaikki-20261030). For example, choose Hindi to English for Hindi words with English definitions.
3. Search once across all installed dictionaries. Definitions work offline. Online images are optional.

On Android, select a word in another app and choose WikiDict from the text selection menu.

## Quick lookup

Press **Super+D** in [MyWM](https://github.com/ItsMeSamey/mywm) or run `wikidict --quick`. The dialog stays above tiled windows in MyWM.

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

Link both devices to the same [MySync](https://github.com/ItsMeSamey/mysync) account. Allow WikiDict to access MySync on Android. Open WikiDict on both devices. **Settings > MySync** shows the current status.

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
