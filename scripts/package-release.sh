#!/bin/bash
# Build and package a versioned macOS arm64 release archive + SHA-256 checksum.
#
# Optional Developer ID signing & notarization (falls back to ad-hoc signing when unset):
#   CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE="rexchrome-notary" \
#   ./scripts/package-release.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
DIST_DIR="$ROOT/dist"
ARCH="$(uname -m)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Sources/RexChrome/Info.plist")"
STAGE_NAME="rexchrome-${VERSION}-macos-${ARCH}"
STAGE_DIR="$DIST_DIR/$STAGE_NAME"
ARCHIVE="$DIST_DIR/${STAGE_NAME}.tar.gz"
CHECKSUM="$DIST_DIR/${STAGE_NAME}.tar.gz.sha256"

echo "==> Building RexChrome.app v${VERSION} (${ARCH})..."
make -C "$ROOT" test
make -C "$ROOT" build

rm -rf "$STAGE_DIR" "$ARCHIVE" "$CHECKSUM"
mkdir -p "$STAGE_DIR"

cp -R "$ROOT/build/RexChrome.app" "$STAGE_DIR/"
cp "$ROOT/THIRD_PARTY_LICENSES.txt" "$STAGE_DIR/RexChrome.app/Contents/Resources/"
cp "$ROOT/README.md" "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_LICENSES.txt" "$ROOT/AGENTS.md" "$STAGE_DIR/"
mkdir -p "$STAGE_DIR/lua"
cp "$ROOT/lua/init.lua" "$STAGE_DIR/lua/"

APP="$STAGE_DIR/RexChrome.app"

if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  echo "==> Signing with Developer ID identity: $CODESIGN_IDENTITY"
  # Sign nested helper bundles and CEF framework inside-out with hardened runtime.
  ENTITLEMENTS="$(mktemp /tmp/rexchrome-entitlements.XXXXXX.plist)"
  trap 'rm -f "$ENTITLEMENTS"' EXIT
  cat > "$ENTITLEMENTS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.cs.allow-jit</key><true/>
  <key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
  <key>com.apple.security.cs.disable-library-validation</key><true/>
  <key>com.apple.security.device.bluetooth</key><true/>
  <key>com.apple.security.device.camera</key><true/>
  <key>com.apple.security.device.audio-input</key><true/>
</dict>
</plist>
EOF
  find "$APP/Contents/Frameworks" -maxdepth 1 -name "RexChrome Helper*.app" -print0 | while IFS= read -r -d '' helper; do
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$CODESIGN_IDENTITY" "$helper"
  done
  codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" \
    "$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$CODESIGN_IDENTITY" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"

  if [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "==> Submitting to Apple notarization (profile: $NOTARY_PROFILE)..."
    NOTARY_ZIP="$DIST_DIR/${STAGE_NAME}-notary.zip"
    ditto -c -k --keepParent "$APP" "$NOTARY_ZIP"
    xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    rm -f "$NOTARY_ZIP"
  else
    echo "Note: NOTARY_PROFILE not set; skipping xcrun notarytool submission."
  fi
else
  echo "==> Re-signing ad-hoc (set CODESIGN_IDENTITY and NOTARY_PROFILE for Developer ID distribution)..."
  codesign --force --sign - --deep "$APP"
fi

echo "==> Packaging $ARCHIVE ..."
tar -C "$DIST_DIR" -czf "$ARCHIVE" "$STAGE_NAME"
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$ARCHIVE")" > "$(basename "$CHECKSUM")")
rm -rf "$STAGE_DIR"

echo "==> Release artifacts ready:"
ls -lh "$ARCHIVE" "$CHECKSUM"
cat "$CHECKSUM"
