#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN_ID="macos.desktop-lyrics"
BIN="$ROOT_DIR/bin/desktop-lyrics"

if [[ ! -x "$BIN" ]]; then
  "$ROOT_DIR/scripts/build.sh"
fi

# Detect YesPlayMusic plugin directory (YesPlayMusic v3 Go uses YesPlayMusic-go)
TARGET_BASE=""
if [[ -d "$HOME/Library/Application Support/YesPlayMusic-go" ]]; then
  TARGET_BASE="$HOME/Library/Application Support/YesPlayMusic-go/plugins"
elif [[ -d "$HOME/Library/Application Support/YesPlayMusic" ]]; then
  TARGET_BASE="$HOME/Library/Application Support/YesPlayMusic/plugins"
else
  TARGET_BASE="$HOME/Library/Application Support/YesPlayMusic-go/plugins"
fi

TARGET_DIR="$TARGET_BASE/$PLUGIN_ID"
mkdir -p "$TARGET_DIR/bin" "$TARGET_DIR/locales"

cp "$ROOT_DIR/plugin.json" "$TARGET_DIR/plugin.json"
cp "$ROOT_DIR/index.js" "$TARGET_DIR/index.js"
cp "$ROOT_DIR/icon.png" "$TARGET_DIR/icon.png"
cp "$ROOT_DIR/locales/"*.json "$TARGET_DIR/locales/"
rm -f "$TARGET_DIR/bin/desktop-lyrics"
cp "$BIN" "$TARGET_DIR/bin/desktop-lyrics"
chmod 755 "$TARGET_DIR/bin/desktop-lyrics"

echo "Installed plugin to: $TARGET_DIR"
echo ""
echo "Next steps in YesPlayMusic:"
echo "  1. 打开「设置 → 插件」，点击「重新加载」"
echo "  2. 找到「桌面歌词 (macOS)」，点击卡片右上角「⋯」勾选「允许运行本机程序」"
echo "  3. （可选）进入插件「设置」勾选「允许播放与暂停」并保存，以启用悬浮工具栏播控"
