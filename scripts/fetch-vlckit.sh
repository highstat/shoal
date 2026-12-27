#!/bin/bash
# Fetches VideoLAN's universal VLCKit.xcframework (LGPL 2.1) for the built-in player into build/vendor.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=3.7.3
URL="https://download.videolan.org/pub/cocoapods/prod/VLCKit-3.7.3-319ed2c0-79128878.tar.xz"
SHA256=019afdae4e2e2d0f3ac325fac8f7ba0af25dca70b9d157df7d60db88e0be8e5d

DEST="build/vendor"
STAMP="$DEST/.vlckit"
if [[ -f "$STAMP" && "$(cat "$STAMP")" == "$VERSION" && -d "$DEST/VLCKit.xcframework" ]]; then exit 0; fi

echo "Fetching VLCKit $VERSION"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/vlckit.tar.xz" "$URL"
echo "$SHA256  $WORK/vlckit.tar.xz" | shasum -a 256 -c - >/dev/null || { echo "VLCKit checksum mismatch" >&2; exit 1; }
tar -xJf "$WORK/vlckit.tar.xz" -C "$WORK"
mkdir -p "$DEST"
rm -rf "$DEST/VLCKit.xcframework"
mv "$WORK/VLCKit - binary package/VLCKit.xcframework" "$DEST/"
echo "$VERSION" > "$STAMP"
