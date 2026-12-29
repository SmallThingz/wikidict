#!/usr/bin/env bash
set -euo pipefail
if (( $# != 4 )); then echo 'Usage: tools/import.sh INPUT.jsonl[.gz] DIRECTORY CODE LANGUAGE' >&2; exit 2; fi
src=$1 out=$2 code=$3 name=$4
[[ ! -e $out && -n $code && -n $name && $name$code != *[$'\r\n\t']* ]] || { echo 'Choose a new directory and valid language metadata' >&2; exit 2; }
tmp=$(mktemp -d -- "$out.tmp.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/languages"
hash=$(printf %s "$name" | sha256sum | cut -d' ' -f1)
if [[ $src == *.gz ]]; then gzip -dc -- "$src"; else cat -- "$src"; fi |
    "$(dirname "$0")/../build/kaikki" "$code" "$name" >"$tmp/languages/$hash.wikblb"
printf 'heading\n%s\n' "$name" >"$tmp/languages.tsv"
mv -T -- "$tmp" "$out"
