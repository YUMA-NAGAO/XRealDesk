#!/bin/bash
# XRealDesk (macOS 27 / MacBook Air M1 16GB 最適化版) ワンクリックインストーラー
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_APP="$SCRIPT_DIR/XRealDesk.app"
DEST_APP="/Applications/XRealDesk.app"

echo "============================================================"
echo "  XRealDesk 1.2.3 インストーラー (macOS 27 / M1 Air 120Hz省電力版)"
echo "============================================================"
echo ""

if [ ! -d "$SRC_APP" ]; then
  echo "エラー: XRealDesk.app が同じフォルダに見つかりません。"
  echo "DMG または解凍フォルダ内からこのスクリプトを実行してください。"
  read -r -p "Enterキーで閉じます..."
  exit 1
fi

# 公式 Nebula が起動中なら案内
if pgrep -i -f 'Nebula\.app' >/dev/null 2>&1; then
  echo "⚠️  公式 Nebula for Mac が起動中です。"
  echo "   USB HID の取り合いを避けるため、Nebula を終了してから使用してください。"
  echo ""
fi

# 既存の XRealDesk を安全に終了（仮想ディスプレイのウィンドウ保護）
if pgrep -f 'MacOS/XRealDesk$' >/dev/null 2>&1; then
  echo "起動中の XRealDesk を終了しています..."
  osascript -e 'tell application id "com.xrealdesk.app" to quit' 2>/dev/null || true
  sleep 1
  pkill -f 'MacOS/XRealDesk$' 2>/dev/null || true
  sleep 1
fi

echo "1/4  /Applications/XRealDesk.app へインストール中..."
rm -rf "$DEST_APP"
ditto --norsrc "$SRC_APP" "$DEST_APP"

echo "2/4  隔離属性 (quarantine) を解除中..."
xattr -cr "$DEST_APP" 2>/dev/null || true

# ローカル署名証明書があればそれで再署名（権限をアップデート後も維持）
IDENTITY="XRealDesk Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  codesign --force --deep --options runtime --sign "$IDENTITY" "$DEST_APP" >/dev/null 2>&1 || true
  echo "     ローカル証明書 '$IDENTITY' で署名しました。"
fi

echo "3/4  署名を検証中..."
codesign --verify --deep --strict "$DEST_APP"
echo "     OK: 署名検証パス"
echo ""

echo "4/4  環境診断結果:"
echo "------------------------------------------------------------"
"$DEST_APP/Contents/MacOS/XRealDesk" --diagnose || true
echo "------------------------------------------------------------"
echo ""
echo "✅ インストール完了！ XRealDesk 1.2.3 を起動します..."
echo "   ・初回は「画面収録」の許可を求められます。"
echo "   ・アップデート後に画面切替フォーカスが効かない場合は、"
echo "     システム設定 → プライバシーとセキュリティ → アクセシビリティ で"
echo "     旧 XRealDesk を「−」で削除して「＋」で再追加してください。"
echo "   ・MacBook Air M1 16GB では自動で「120Hz Eco」プロファイルが選ばれます。"
echo "   ・メニューバーのメガネアイコンから操作できます（ショートカット: ⌃⌥X / ⌃⌥1〜3）。"
echo ""

open "$DEST_APP"
read -r -p "Enterキーでこのウィンドウを閉じます..."
