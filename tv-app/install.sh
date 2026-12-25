#!/usr/bin/env bash
# Đóng gói và cài MovistX lên TV Samsung: ./install.sh <IP của TV> <tên certificate profile>
set -euo pipefail
[ "$#" -eq 2 ] || { echo "Dùng: $0 <IP TV> <certificate profile>" >&2; exit 1; }
TV_IP="$1"; PROFILE="$2"
STUDIO="${TIZEN_STUDIO:-$HOME/tizen-studio}"
export PATH="$STUDIO/tools/ide/bin:$STUDIO/tools:$PATH"
command -v tizen >/dev/null && command -v sdb >/dev/null || { echo "Chưa cài Tizen Studio CLI" >&2; exit 1; }
DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d)"
cp "$DIR/index.html" "$DIR/config.xml" "$DIR/icon.png" "$OUT/"
if [ -f "$DIR/addons.local.js" ]; then cp "$DIR/addons.local.js" "$OUT/"; else echo "window.MOVISTX_ADDONS = [];" > "$OUT/addons.local.js"; fi
tizen package -t wgt -s "$PROFILE" -- "$OUT"
sdb connect "$TV_IP"
TARGET="$(sdb devices | awk -v ip="$TV_IP" 'index($1, ip) == 1 {print $3}')"
[ -n "$TARGET" ] || { echo "Không thấy TV. Kiểm tra Developer Mode và IP máy tính đã nhập trên TV." >&2; exit 1; }
tizen install -n MovistX.wgt -t "$TARGET" -- "$OUT"
echo "Xong. Mở MovistX trong mục Apps của TV."
