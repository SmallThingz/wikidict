#!/usr/bin/env bash
# Reuse the original siteinfo response retained by the behavior-switch collector.
set -euo pipefail
command -v rtk >/dev/null || rtk() { "$@"; }
[[ $# == 4 && $1 =~ ^[a-z0-9_]+wiktionary$ && $2 =~ ^[0-9]{8}$ ]] || {
    echo 'usage: derive_magic_aliases.sh WIKI YYYYMMDD BEHAVIOR_DIRECTORY NEW_DIRECTORY' >&2
    exit 2
}
wiki=$1 date=$2 source=$3 dest=$4
[[ -d "$source" && ! -L "$source" && ! -e "$dest" && ! -L "$dest" ]]
export TMPDIR="$PWD/.tmp"
[[ -d "$TMPDIR" && ! -L "$TMPDIR" ]]
work=$(rtk mktemp -d "$TMPDIR/aliases.XXXXXXXX")
trap 'rtk rm -rf -- "$work"' EXIT
src="$work/original"
rtk mkdir "$src"
for file in "$source"/behavior-source-*; do
    [[ -f "$file" && ! -L "$file" ]]
    # Hard links change ctime on inputs a parallel build may be verifying.
    rtk cp -- "$file" "$src/${file##*/behavior-source-}"
done
# Every producer validates its predecessor and retains the chain in its output.
for profile in int language lst statistics category file_page raw; do
    args=(derive)
    if [[ $profile == file_page ]]; then args=(); fi
    rtk python3 -B "compiler/tools/prepare_magic_words_$profile.py" "${args[@]}" \
        "$src" "$work/$profile" --wiki "$wiki" --date "$date" >/dev/null
    src="$work/$profile"
done
rtk mv -Tn -- "$src" "$dest"
[[ ! -e "$src" ]]
