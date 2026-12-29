#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../renderer"
dest=$1
mkdir -p "$dest/host"
build() {
    local abi=$1 target=$2 cc=$3
    shift 3
    local dir="$dest/jni/$abi"
    if [[ $abi = host ]]; then dir="$dest/host"; fi
    mkdir -p "$dir"
    rustc --edition 2021 --crate-type staticlib --target "$target" -C opt-level=s -C panic=abort -C codegen-units=1 article.rs -o "$dest/$abi.a"
    "$cc" -fPIC -shared -Os -Wl,--gc-sections,--exclude-libs,ALL,-z,max-page-size=16384 -s jni.c "$dest/$abi.a" "$@" -ldl -lm -lz -o "$dir/libwdarticle.so"
}
if [[ ${2:-} == host ]]; then
    build host "$(rustc -vV | sed -n 's/^host: //p')" cc "-I$JAVA_HOME/include" "-I$JAVA_HOME/include/linux" -lpthread
    exit
fi
ndk=${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/27.2.12479018}
bin="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"
build arm64-v8a aarch64-linux-android "$bin/aarch64-linux-android31-clang" -llog
if [[ ${3:-all} == arm64-v8a ]]; then exit; fi
build x86_64 x86_64-linux-android "$bin/x86_64-linux-android31-clang" -llog
build armeabi-v7a armv7-linux-androideabi "$bin/armv7a-linux-androideabi31-clang" -llog
build x86 i686-linux-android "$bin/i686-linux-android31-clang" -llog
