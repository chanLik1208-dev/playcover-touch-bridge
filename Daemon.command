#!/bin/sh
# 雙擊開啟 PlayTouch 遊戲庫服務（掛在背景，關掉這個終端機視窗或按 Ctrl+C 就停止）。
# 第一次使用：先在終端機執行 python3 daemon.py --pair，用 iPhone 的 PlayTouch 掃 QR。
cd "$(dirname "$0")" || exit 1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
echo "PlayTouch 遊戲庫服務啟動中（port 19469）。Ctrl+C 停止。"
exec python3 daemon.py
