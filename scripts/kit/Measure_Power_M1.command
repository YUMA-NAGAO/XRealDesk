#!/bin/bash
# MacBook Air M1 (16GB) 120Hz 消費電力計測スクリプト（バッテリー駆動・輝度固定で実行推奨）
set -euo pipefail

echo "============================================================"
echo "  XRealDesk 120Hz 実測消費電力ベンチマーク (M1 Air)"
echo "============================================================"
echo "※ 電源アダプタを外し、画面輝度を固定した状態で 60 秒間計測します。"
echo "※ powermetrics 実行のため管理者パスワードの入力が必要です。"
echo ""

OUT_DIR="$HOME/Library/Logs/XRealDesk"
mkdir -p "$OUT_DIR"
STAMP=$(date +%Y%m%d-%H%M%S)
PM_FILE="$OUT_DIR/power-$STAMP.pm.txt"
BATT_FILE="$OUT_DIR/power-$STAMP.batt.txt"

echo "計測開始（60秒間そのままお待ちください）..."
sudo powermetrics --samplers cpu_power,gpu_power,tasks,thermal --show-process-gpu -i 5000 -n 12 > "$PM_FILE" &
PM_PID=$!

for _ in $(seq 1 6); do
  pmset -g rawbatt | grep -oE -- '-?[0-9]+mA' || true
  ioreg -rn AppleSmartBattery | grep -E '^ +"Voltage"' || true
  sleep 10
done > "$BATT_FILE"

wait $PM_PID

echo ""
echo "==================== 計測結果サマリー ===================="
awk '/^Combined Power/{s+=$(NF-1);n++} /^GPU Power/{g+=$(NF-1);m++} /^CPU Power/{c+=$(NF-1);k++}
     END{ if(n>0) printf "SoC Combined: %.0f mW  (CPU: %.0f mW, GPU: %.0f mW)\n", s/n, (k>0?c/k:0), (m>0?g/m:0) }' "$PM_FILE"
awk '/mA/{a+=$1;n++} /Voltage/{v+=$NF;k++}
     END{ if(n>0 && k>0) printf "Battery Total Draw: %.2f W\n", -(a/n)*(v/k)/1e6 }' "$BATT_FILE"
echo "--- XRealDesk / WindowServer ---"
grep -E 'XRealDesk|WindowServer' "$PM_FILE" | tail -n 6 || true
echo "詳細ログ: $PM_FILE"
echo "=========================================================="
read -r -p "Enterキーで閉じます..."
