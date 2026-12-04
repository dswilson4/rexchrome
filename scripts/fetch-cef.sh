#!/bin/bash
# Fetch and SHA-1 verify the pinned macOS arm64 CEF minimal binary distribution.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CEF_VERSION="158.0.7+g8900448+chromium-158.0.8127.108"
CEF_ARCH="macosarm64"
CEF_TYPE="minimal"
CEF_ARCHIVE="cef_binary_${CEF_VERSION}_${CEF_ARCH}_${CEF_TYPE}.tar.bz2"
CEF_SHA1="065a3f6ef3b792f634a000043e66904435a40b9f"
CEF_URL_ENCODED="${CEF_ARCHIVE//+/%2B}"
CEF_URL="https://cef-builds.spotifycdn.com/${CEF_URL_ENCODED}"

DEST_DIR="$ROOT/third_party/cef"
EXTRACTED_DIR="$DEST_DIR/cef_binary_${CEF_VERSION}_${CEF_ARCH}_${CEF_TYPE}"
ARCHIVE_PATH="$DEST_DIR/$CEF_ARCHIVE"

mkdir -p "$DEST_DIR"

if [ -d "$EXTRACTED_DIR/Release/Chromium Embedded Framework.framework" ]; then
  echo "CEF already extracted at $EXTRACTED_DIR"
  ln -sfn "$EXTRACTED_DIR" "$DEST_DIR/current"
  exit 0
fi

if [ ! -f "$ARCHIVE_PATH" ]; then
  echo "Downloading $CEF_URL ..."
  curl -fL --progress-bar "$CEF_URL" -o "${ARCHIVE_PATH}.part"
  mv "${ARCHIVE_PATH}.part" "$ARCHIVE_PATH"
fi

echo "Verifying SHA-1 ($CEF_SHA1) ..."
ACTUAL_SHA1="$(shasum -a 1 "$ARCHIVE_PATH" | awk '{print $1}')"
if [ "$ACTUAL_SHA1" != "$CEF_SHA1" ]; then
  echo "ERROR: SHA-1 mismatch! expected=$CEF_SHA1 actual=$ACTUAL_SHA1" >&2
  rm -f "$ARCHIVE_PATH"
  exit 1
fi

echo "Extracting $CEF_ARCHIVE ..."
tar -xjf "$ARCHIVE_PATH" -C "$DEST_DIR"
ln -sfn "$EXTRACTED_DIR" "$DEST_DIR/current"
echo "Ready: $DEST_DIR/current"
