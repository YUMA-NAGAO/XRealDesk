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

# このMacで作成した署名と既存アプリを確認してから置き換える。
source "$SCRIPT_DIR/signing.sh"
xr_find_identity
if [[ -z "$xr_identity" ]]; then
  echo "このMacにはキットの署名を照合するための専用鍵がありません。"
  echo "配布元は確認できません。自分でこのMac上で作成したキットだけを使用してください。"
  read -r -p "このMacで自分で作成したキットですか？ [y/N] " own_build
  [[ "$own_build" == y || "$own_build" == Y ]] || exit 1
fi
echo "署名を確認して /Applications にインストールしています..."
xr_install "$SRC_APP"
echo "インストールが完了しました。XRealDesk を起動します。"
echo "初回または署名の切り替え時は、画面収録と必要に応じてアクセシビリティを許可してください。"
open "$DEST_APP"
read -r -p "Enterキーでこのウィンドウを閉じます..."
