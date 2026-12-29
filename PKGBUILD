pkgname=smallthingz.wikidict
pkgver=0.1.0
pkgrel=18
pkgdesc='Offline Wiktionary reader for WikiBlob dictionaries'
arch=(x86_64)
url=https://github.com/SmallThingz/wikidict
license=(LicenseRef-Unknown)
depends=('qt6-base>=6.8' qt6-svg hicolor-icon-theme zlib xz glibc libgcc libstdc++
         smallthingz.mysync-client 'mysync-client-abi=1' 'libmysync.so=1-64'
         'mysync-ore1-resource=1')
makedepends=(cmake nlohmann-json rust pkgconf)
checkdepends=(python)
optdepends=("speech-dispatcher: read words aloud" "espeak-ng: alternate speech engine")
options=(!debug !lto)

build() {
  cmake -S "$startdir/desktop" -B "$srcdir/gui" -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_TESTING=ON -DCMAKE_INSTALL_PREFIX=/usr -DSMALLTHINGZ_UI="${SMALLTHINGZ_UI:-$startdir/../ui}"
  cmake --build "$srcdir/gui"
}

check() {
  readelf -d "$srcdir/gui/src/wikidict" | grep -F 'Shared library: [libmysync.so.1]'
  cmake --build "$srcdir/gui" --target wikidict-mysync-adapter-test
  ctest --test-dir "$srcdir/gui" -R '^wikidict-mysync-adapter$' --output-on-failure
  env -u DISPLAY -u WAYLAND_DISPLAY "$srcdir/gui/src/wikidict" --help | grep -q -- "--json"
  install -dm700 "$srcdir/runtime"
  QT_QPA_PLATFORM=offscreen XDG_RUNTIME_DIR="$srcdir/runtime" XDG_CONFIG_HOME="$srcdir/config" XDG_DATA_HOME="$srcdir/data" \
    timeout 35 "$srcdir/gui/src/wikidict" --gui --smoke
}

package() {
  DESTDIR="$pkgdir" cmake --install "$srcdir/gui"
  test -f "$pkgdir/usr/bin/wikidict" && test ! -L "$pkgdir/usr/bin/wikidict" &&
    test ! -e "$pkgdir/usr/bin/wikidict-gui" && test ! -L "$pkgdir/usr/bin/wikidict-gui" || return 1
}
