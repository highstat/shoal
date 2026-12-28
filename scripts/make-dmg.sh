#!/bin/bash
# Builds a universal (Apple silicon + Intel) Shoal.app that needs nothing from Homebrew at run
# time, and packs it into a disk image.
#
#   ./scripts/make-dmg.sh      → dist/Shoal-<version>.dmg and dist/Shoal.dmg
#
# Needs Xcode, Homebrew (cmake ninja boost pkg-config xcodegen) for building, and uv or pipx:
# dmgbuild writes the Finder layout straight into the image, so it also runs in CI.
# The app is ad-hoc signed, not notarized. On first launch macOS asks people to allow it in
# System Settings › Privacy & Security; the disk image background says so.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"
VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' project.yml | head -1)"
[[ -n "$VERSION" ]] || { echo "MARKETING_VERSION not found in project.yml" >&2; exit 1; }
OUT="${SHOAL_DIST:-$HERE/dist}"
DMG="$OUT/Shoal-$VERSION.dmg"
DD="$HERE/build/release-dd"
DMGBUILD_VERSION="1.6.5"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
step() { printf '\033[2m==>\033[0m %s\n' "$*"; }

step "Static universal libtorrent and OpenSSL"
./scripts/build-deps.sh

step "Testing the release engine on loopback"
SHOAL_DEPS=1 ./scripts/test-engine.sh

step "VLCKit for the built-in player"
./scripts/fetch-vlckit.sh

step "Building Shoal $VERSION (arm64 + x86_64)"
SHOAL_DEPS=1 ./scripts/gen-config.sh
xcodegen generate --quiet
xcodebuild -project Shoal.xcodeproj -scheme Shoal -configuration Release -derivedDataPath "$DD" \
  -destination 'generic/platform=macOS' \
  build > "$WORK/xcodebuild.log" 2>&1 || { tail -40 "$WORK/xcodebuild.log" >&2; exit 1; }
cp -R "$DD/Build/Products/Release/Shoal.app" "$WORK/Shoal.app"
APP="$WORK/Shoal.app"

step "Checking the bundle"
python3 scripts/check-bundle-paths.py "$APP"
for notice in Licenses/*.txt; do
  cmp "$notice" "$APP/Contents/Resources/$(basename "$notice")"
done
status=0
while IFS= read -r -d '' file; do
  file -b "$file" | grep -q 'Mach-O' || continue
  archs="$(lipo -archs "$file")"
  if [[ "$archs" != *arm64* || "$archs" != *x86_64* ]]; then
    echo "not universal ($archs): ${file#$APP/}" >&2; status=1
  fi
  # Only system libraries and the bundle's own files may be loaded at run time.
  bad="$(otool -L "$file" | awk '/^\t/ {print $1}' | sort -u | grep -vE '^(/System/|/usr/lib/|@rpath/|@executable_path/|@loader_path/)' || true)"
  if [[ -n "$bad" ]]; then
    echo "links outside the system in ${file#$APP/}:" >&2; echo "$bad" >&2; status=1
  fi
done < <(find "$APP" -type f -perm -u+x -print0)
[[ $status == 0 ]] || exit 1
codesign --verify --deep --strict "$APP"

step "Drawing the window background"
swift "$HERE/scripts/dmg-background.swift" "$WORK/background.png" 1
swift "$HERE/scripts/dmg-background.swift" "$WORK/background@2x.png" 2
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" -out "$WORK/background.tiff" 2>/dev/null

ICNS="$WORK/Shoal.icns"
ICONSET="$WORK/Shoal.iconset"
mkdir -p "$ICONSET"
cp App/Assets.xcassets/AppIcon.appiconset/icon_*.png "$ICONSET/"
iconutil -c icns "$ICONSET" -o "$ICNS"

cat > "$WORK/settings.py" <<'PY'
import os
work = os.environ["SHOAL_DMG_WORK"]
app = os.path.join(work, "Shoal.app")
files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(work, "Shoal.icns")
background = os.path.join(work, "background.tiff")
format = "ULFO"
# No hide_extensions: it sets Finder info on the bundle, which breaks `codesign --strict`.
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
window_rect = ((240, 140), (640, 480))
icon_size = 128
text_size = 13
arrange_by = None
# Matches scripts/dmg-background.swift. The image's own files sit far below the window,
# out of sight for people who have Finder show hidden files.
icon_locations = {
    "Shoal.app": (180, 190),
    "Applications": (460, 190),
    ".background.tiff": (180, 1400),
    ".VolumeIcon.icns": (460, 1400),
}
PY

step "Packing the disk image"
mkdir -p "$OUT"
rm -f "$DMG"
if command -v uvx >/dev/null; then
  DMGBUILD=(uvx --quiet --native-tls --from "dmgbuild==$DMGBUILD_VERSION" dmgbuild)
elif command -v pipx >/dev/null; then
  DMGBUILD=(pipx run --spec "dmgbuild==$DMGBUILD_VERSION" dmgbuild)
else
  echo "Install uv (https://docs.astral.sh/uv/) or pipx to build the disk image." >&2; exit 1
fi
SHOAL_DMG_WORK="$WORK" "${DMGBUILD[@]}" -s "$WORK/settings.py" "Shoal" "$DMG" 2> >(grep -v 'is deprecated' >&2) >/dev/null
hdiutil verify -quiet "$DMG"
# The copy people get must still pass a strict signature check.
MNT="$WORK/mnt"
mkdir -p "$MNT"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MNT" "$DMG" 2> >(grep -v 'is deprecated' >&2)
codesign --verify --deep --strict "$MNT/Shoal.app" || { hdiutil detach -quiet "$MNT"; echo "signature check failed inside the disk image" >&2; exit 1; }
hdiutil detach -quiet "$MNT"
# Same file without the version, so .../releases/latest/download/Shoal.dmg always works.
cp "$DMG" "$OUT/Shoal.dmg"
(cd "$OUT" && shasum -a 256 "Shoal-$VERSION.dmg" Shoal.dmg > SHA256SUMS)

printf '\033[32m✓\033[0m %s (%s)\n' "${DMG/#$HERE\//}" "$(du -h "$DMG" | cut -f1 | tr -d ' ')"
