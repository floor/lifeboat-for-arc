#!/usr/bin/env bash
# Builds Lifeboat.app (a universal binary: arm64 and x86_64) into app/build/.
#
#   bash app/build.sh
#
# Without settings the app is signed ad hoc, with the hardened runtime: enough
# to run it on this Mac. For a release, sign with a Developer ID and notarize:
#
#   SIGN_IDENTITY="Developer ID Application: <Name> (<TEAMID>)" \
#   NOTARY_PROFILE=<notarytool keychain profile> \
#   bash app/build.sh
#
# SIGN_IDENTITY alone signs; NOTARY_PROFILE (needs SIGN_IDENTITY) also sends
# the app to Apple's notary service, staples the ticket, checks it with
# Gatekeeper and writes app/build/Lifeboat-<version>.zip for the release.
# Create the profile once with:
#   xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <TEAMID>
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
ROOT="$(cd "$HERE/.." && pwd -P)"
OUT="$HERE/build"
APP="$OUT/Lifeboat.app"
ENT="$HERE/Lifeboat.entitlements"
SCRIPT="$ROOT/lifeboat"
VERSION="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$SCRIPT")"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
ARCHS="${ARCHS:-arm64 x86_64}"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

[[ -n "$VERSION" ]] || { echo "Could not read VERSION from $SCRIPT" >&2; exit 1; }
if [[ -n "$NOTARY_PROFILE" && -z "$SIGN_IDENTITY" ]]; then
  echo "NOTARY_PROFILE needs SIGN_IDENTITY (a Developer ID Application identity)." >&2
  exit 1
fi

arch_args=()
for a in $ARCHS; do arch_args+=(--arch "$a"); done

echo "Building Lifeboat $VERSION ($BUILD_NUMBER) for: $ARCHS"
swift build -c release --package-path "$HERE" "${arch_args[@]}"
BIN="$(swift build -c release --package-path "$HERE" "${arch_args[@]}" --show-bin-path)/Lifeboat"
[[ -x "$BIN" ]] || { echo "No binary at $BIN" >&2; exit 1; }

# Fresh bundle. Only this script's own output folder is replaced.
mkdir -p "$OUT"
case "$APP" in "$HERE"/build/Lifeboat.app) ;; *) echo "Unexpected output path: $APP" >&2; exit 1 ;; esac
if [[ -e "$APP" ]]; then rm -rf -- "$APP"; fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Lifeboat"
cp "$SCRIPT" "$APP/Contents/Resources/lifeboat"

# The icon is drawn by a script (no image files in the repo).
ICONTMP="$(mktemp -d "${TMPDIR:-/tmp}/lifeboat-icon.XXXXXX")"
swift "$HERE/Icon/make-icon.swift" "$ICONTMP/AppIcon.iconset" >/dev/null
iconutil -c icns "$ICONTMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
case "$ICONTMP" in */lifeboat-icon.*) rm -rf -- "$ICONTMP" ;; esac
printf 'APPL????' > "$APP/Contents/PkgInfo"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleExecutable</key><string>Lifeboat</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleIdentifier</key><string>io.floor.lifeboat-for-arc</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>Lifeboat</string>
	<key>CFBundleDisplayName</key><string>Lifeboat</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSAppleEventsUsageDescription</key><string>Lifeboat asks Finder to move its leftover files to the Trash, so you can still get them back.</string>
	<key>NSHumanReadableCopyright</key><string>Copyright (c) 2026 Floor. MIT License. Not affiliated with The Browser Company.</string>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist" >/dev/null

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "Signing with: $SIGN_IDENTITY"
  codesign --force --options runtime --timestamp --entitlements "$ENT" --sign "$SIGN_IDENTITY" "$APP"
else
  echo "Signing ad hoc (local use only)"
  codesign --force --options runtime --entitlements "$ENT" --sign - "$APP"
fi
codesign --verify --strict --verbose=2 "$APP"
echo "Architectures: $(lipo -archs "$APP/Contents/MacOS/Lifeboat")"

if [[ -n "$NOTARY_PROFILE" ]]; then
  ZIP="$OUT/Lifeboat-$VERSION.zip"
  echo "Sending to Apple's notary service (profile: $NOTARY_PROFILE)"
  ditto -c -k --keepParent "$APP" "$OUT/Lifeboat-notarize.zip"
  xcrun notarytool submit "$OUT/Lifeboat-notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl -a -t exec -vv "$APP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  shasum -a 256 "$ZIP"
  echo "Release file: $ZIP"
fi
echo "Built: $APP"
