#!/bin/bash
# XRealDesk macOS 27 / M1 Air 診断スクリプト
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/XRealDesk.app"
[ -d "$APP" ] || APP="$SCRIPT_DIR/XRealDesk.app"

echo "============================================================"
echo "  XRealDesk 環境診断 (macOS 27 / MacBook Air M1 16GB)"
echo "============================================================"
echo ""

echo "--- 1. システム情報 ---"
sw_vers
sysctl -n machdep.cpu.brand_string hw.model hw.memsize | paste -sd ' | ' -
echo ""

echo "--- 2. XRealDesk 内部診断 ---"
if [ -x "$APP/Contents/MacOS/XRealDesk" ]; then
  "$APP/Contents/MacOS/XRealDesk" --diagnose || true
else
  echo "XRealDesk.app が見つかりません。"
fi
echo ""

echo "--- 3. XREAL USB デバイス検出 (VID 0x3318) ---"
ioreg -p IOUSB -l 2>/dev/null | grep -iE 'xreal|nreal|0x3318|13080' -A 3 -B 1 | head -n 30 || echo "XREAL USB デバイス未検出（グラス未接続）"
echo ""

echo "--- 4. 最新ログ (~/Library/Logs/XRealDesk.log) ---"
if [ -f "$HOME/Library/Logs/XRealDesk.log" ]; then
  tail -n 30 "$HOME/Library/Logs/XRealDesk.log"
else
  echo "(エラーログなし)"
fi
echo ""
read -r -p "Enterキーで閉じます..."
