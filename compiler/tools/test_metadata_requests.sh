#!/usr/bin/env bash
set -euo pipefail
command -v rtk >/dev/null || rtk() { "$@"; }
tool=${1:?pass the compiled metadata-requests binary}
dir=$(rtk mktemp -d "$PWD/.tmp/metadata-requests.XXXXXXXX")
trap 'rtk rm -rf -- "$dir"' EXIT
rtk "$tool" idwiktionary 20261001 "$dir/requests" <<'LOG'
pid=1 warning: file metadata missing: title=Berkas:Air panas.ogg
pid=2 warning: file metadata snapshot unavailable: title=Berkas:Air panas.ogg
pid=2 warning: Commons data snapshot missing: title=Data:City.tab
pid=4 warning: Commons data snapshot missing: title=Unicode_data/emoji_images/000.tab
pid=5 warning: Commons data snapshot missing: title=Unicode data/emoji images/000.tab
pid=3 Wikibase sitelink snapshot missing entity=Q11 site=idwiki
pid=4 Wikibase entity snapshot missing entity=Q11
pid=4 Wikibase entity-term snapshot missing entity=L12-F3
pid=4 warning: interface message snapshot unavailable: language=id key=phonos-player-aria-description
pid=4 warning: language name snapshot missing: language=es display=ca scope=single
pid=4 warning: language name snapshot missing: language=سُدّ display=ca scope=single
pid=4 warning: language direction snapshot unavailable: language=roa-oca
page expansion failed title=pid=5 warning: file metadata missing: title=bogus
LOG
rtk diff -u <(rtk echo 'Berkas:Air panas.ogg') "$dir/requests/files.txt"
rtk diff -u <(rtk printf "%s\n" "City.tab" "Unicode data/emoji images/000.tab") "$dir/requests/commons.txt"
rtk grep -Fq '"wiki":"idwiktionary","date":"20261001","ids":["L12-F3","Q11"]' "$dir/requests/entities.json"
rtk grep -Fxq 'phonos-player-aria-description' "$dir/requests/messages.txt"
rtk grep -Fxq 'id' "$dir/requests/message-languages.txt"
rtk grep -Fxq 'es display=ca scope=single' "$dir/requests/names.txt"
rtk grep -Fxq 'سُدّ display=ca scope=single' "$dir/requests/unresolved-names.txt"
rtk grep -Fxq 'roa-oca' "$dir/requests/directions.txt"
if rtk "$tool" idwiktionary 20261001 "$dir/requests" </dev/null; then exit 1; fi
if rtk "$tool" idwiktionary 20261001 "$dir/bad" <<< 'pid=2 Wikibase entity snapshot missing entity=Q1"'; then exit 1; fi
if rtk printf 'pid=1 Wikibase entity snapshot missing entity=Q1' | rtk "$tool" idwiktionary 20261001 "$dir/partial"; then exit 1; fi
[[ ! -e $dir/bad && ! -e $dir/partial ]]
