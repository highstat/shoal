#!/bin/bash
# Builds OpenSSL and libtorrent as static, universal (arm64 + x86_64) libraries in build/deps,
# so a release of Shoal runs on any Mac with macOS 14+ without Homebrew.
# Boost is header-only for libtorrent and is only needed at build time (brew install boost).
set -euo pipefail
cd "$(dirname "$0")/.."

OPENSSL_VERSION=3.5.9
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
LIBTORRENT_VERSION=2.1.3
LIBTORRENT_SHA256=de05681acc564651211b4351af7d633a7a225587f0604611d657729dec299ae6
MIN_MACOS=14.0

ROOT="$PWD/build/deps"
SRC="$PWD/build/deps-src"
STAMP="$ROOT/.stamp"
# Local libtorrent change: try TCP first, fall back to uTP for peers that refuse TCP.
PATCH="$PWD/scripts/libtorrent-tcp-first.patch"
PATCH_SHA="$(shasum -a 256 "$PATCH" | cut -c1-12)"
WANT="openssl-$OPENSSL_VERSION libtorrent-$LIBTORRENT_VERSION+tcp-first-$PATCH_SHA macos-$MIN_MACOS system-ssl-paths"
if [[ -f "$STAMP" && "$(cat "$STAMP")" == "$WANT" ]]; then
  echo "build/deps is up to date ($WANT)"
  exit 0
fi

for tool in cmake ninja curl shasum lipo; do
  command -v "$tool" >/dev/null || { echo "$tool is required (brew install cmake ninja)" >&2; exit 1; }
done
BOOST_INCLUDE="$(brew --prefix boost 2>/dev/null)/include"
[[ -d "$BOOST_INCLUDE/boost" ]] || { echo "Boost headers not found: brew install boost" >&2; exit 1; }
JOBS="$(sysctl -n hw.ncpu)"

rm -rf "$ROOT" "$SRC"
mkdir -p "$ROOT" "$SRC"

fetch() { # url sha256 file
  curl -fsSL --retry 3 -o "$SRC/$3" "$1"
  echo "$2  $SRC/$3" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch for $3" >&2; exit 1; }
}

fetch "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz" \
  "$OPENSSL_SHA256" openssl.tar.gz
fetch "https://github.com/arvidn/libtorrent/releases/download/v$LIBTORRENT_VERSION/libtorrent-rasterbar-$LIBTORRENT_VERSION.tar.gz" \
  "$LIBTORRENT_SHA256" libtorrent.tar.gz

# OpenSSL cannot configure two architectures at once: build each, then merge with lipo.
for arch in arm64 x86_64; do
  echo "==> OpenSSL $OPENSSL_VERSION ($arch)"
  dir="$SRC/openssl-$arch"
  mkdir -p "$dir"
  tar -xzf "$SRC/openssl.tar.gz" -C "$dir" --strip-components 1
  (
    cd "$dir"
    # Stage files under DESTDIR so OpenSSL never embeds the build machine’s home path.
    ./Configure "darwin64-$arch-cc" no-shared no-tests no-docs no-apps no-module \
      --prefix=/usr --openssldir=/etc/ssl --libdir=lib "-mmacosx-version-min=$MIN_MACOS" >/dev/null
    make -j"$JOBS" build_libs >/dev/null
    make DESTDIR="$SRC/openssl-$arch-out" install_dev >/dev/null
  )
done
mkdir -p "$ROOT/lib" "$ROOT/include"
cp -R "$SRC/openssl-arm64-out/usr/include/openssl" "$ROOT/include/"
for lib in libssl libcrypto; do
  lipo -create "$SRC/openssl-arm64-out/usr/lib/$lib.a" "$SRC/openssl-x86_64-out/usr/lib/$lib.a" -output "$ROOT/lib/$lib.a"
done

echo "==> libtorrent $LIBTORRENT_VERSION (arm64 + x86_64)"
mkdir -p "$SRC/libtorrent"
tar -xzf "$SRC/libtorrent.tar.gz" -C "$SRC/libtorrent" --strip-components 1
patch -d "$SRC/libtorrent" -p1 --forward --silent < "$PATCH"
cmake -S "$SRC/libtorrent" -B "$SRC/libtorrent-build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS" \
  -DCMAKE_INSTALL_PREFIX="$ROOT" \
  -DCMAKE_CXX_STANDARD=17 \
  -DBUILD_SHARED_LIBS=OFF \
  -Dencryption=ON \
  -Ddeprecated-functions=OFF \
  -Dwebtorrent=OFF \
  -DOPENSSL_ROOT_DIR="$ROOT" \
  -DOPENSSL_USE_STATIC_LIBS=ON \
  -DBoost_INCLUDE_DIR="$BOOST_INCLUDE" \
  -DCMAKE_PREFIX_PATH="$ROOT" >/dev/null
cmake --build "$SRC/libtorrent-build" -j "$JOBS" >/dev/null
cmake --install "$SRC/libtorrent-build" >/dev/null

for lib in "$ROOT"/lib/*.a; do
  archs="$(lipo -archs "$lib")"
  [[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || { echo "$lib is not universal: $archs" >&2; exit 1; }
done
echo "$WANT" > "$STAMP"
echo "build/deps ready: $(ls "$ROOT/lib" | tr '\n' ' ')"
