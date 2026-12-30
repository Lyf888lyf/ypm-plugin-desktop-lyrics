#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT_DIR/native/Sources/DesktopLyrics.swift"
OUT_DIR="$ROOT_DIR/bin"
OUT="$OUT_DIR/desktop-lyrics"

mkdir -p "$OUT_DIR"

echo "Compiling native macOS arm64 desktop lyrics binary..."
swiftc \
  -O \
  -target arm64-apple-macosx13.0 \
  -framework AppKit \
  -framework CoreText \
  -framework CoreGraphics \
  -framework Foundation \
  "$SRC" \
  -o "$OUT"

chmod 755 "$OUT"

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "$OUT" >/dev/null 2>&1 || true
fi

echo "Built: $OUT"
file "$OUT"
ls -lh "$OUT"
