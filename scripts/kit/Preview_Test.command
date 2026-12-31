#!/bin/bash
# XRealDesk プレビューテスト（XREALグラス未接続でも仮想ディスプレイ＋Metal描画を確認）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/XRealDesk.app"
[ -d "$APP" ] || APP="$SCRIPT_DIR/XRealDesk.app"

if [ ! -d "$APP" ]; then
  echo "エラー: XRealDesk.app が見つかりません。先に Install_XRealDesk.command を実行してください。"
  read -r -p "Enterキーで閉じます..."
  exit 1
fi

echo "XRealDesk をプレビューモードで起動します..."
echo "（仮想ディスプレイが作成され、プレビューウィンドウにMetal描画されます）"
echo "終了するにはメニューバーのメガネアイコン → Quit XRealDesk を選んでください。"
echo ""
"$APP/Contents/MacOS/XRealDesk" --preview
