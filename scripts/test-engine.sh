#!/bin/bash
# Exercise the same ABI and libraries as the current build, entirely on loopback.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [[ "${SHOAL_DEPS:-}" == 1 ]]; then
  export PKG_CONFIG_PATH="$PWD/build/deps/lib/pkgconfig"
  export PKG_CONFIG_LIBDIR="$PKG_CONFIG_PATH"
  extra=(-I"$PWD/build/deps/include" -I"$(brew --prefix boost)/include" -framework Security)
else
  extra=(-I"$(brew --prefix)/include" -L"$(brew --prefix)/lib")
fi
# pkg-config expands flags for the exact libtorrent build (in particular TORRENT_ABI_VERSION).
"${CXX:-c++}" -std=c++17 "${extra[@]}" $(pkg-config --cflags libtorrent-rasterbar) \
  Tests/engine.cpp -o "$work/engine-tests" $(pkg-config --libs libtorrent-rasterbar)
"$work/engine-tests" "$work/state"
swiftc -swift-version 6 -parse-as-library Metadata/*.swift Tests/MetadataChecks.swift -o "$work/metadata-tests"
"$work/metadata-tests" "$work/state"
