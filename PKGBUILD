pkgname=smallthingz.wikidict
pkgver=0.1.0
pkgrel=12
pkgdesc='Offline Wiktionary reader for WikiBlob dictionaries'
arch=(x86_64)
url=https://github.com/SmallThingz/wikidict
license=(LicenseRef-Unknown)
depends=('qt6-base>=6.8' qt6-svg hicolor-icon-theme zlib xz glibc libgcc libstdc++)
makedepends=(cmake nlohmann-json rust)
optdepends=("speech-dispatcher: read words aloud" "espeak-ng: alternate speech engine")
options=(!debug !lto)

build() {
  cmake -S "$startdir/desktop" -B "$srcdir/gui" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr -DSMALLTHINGZ_UI="${SMALLTHINGZ_UI:-$startdir/../ui}"
  cmake --build "$srcdir/gui"
}

check() {
  env -u DISPLAY -u WAYLAND_DISPLAY "$srcdir/gui/src/wikidict-gui" --help | grep -q -- "--json"
  install -dm700 "$srcdir/runtime"
  QT_QPA_PLATFORM=offscreen XDG_RUNTIME_DIR="$srcdir/runtime" XDG_CONFIG_HOME="$srcdir/config" XDG_DATA_HOME="$srcdir/data" \
    timeout 35 "$srcdir/gui/src/wikidict-gui" --gui --smoke
}

package() {
  DESTDIR="$pkgdir" cmake --install "$srcdir/gui"
  ln -s wikidict-gui "$pkgdir/usr/bin/wikidict"
}
