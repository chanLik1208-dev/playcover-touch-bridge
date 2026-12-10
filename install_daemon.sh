#!/bin/sh
# Installs the PlayTouch daemon as a login item (LaunchAgent): it starts at login, restarts if it dies, and logs to build/daemon.log.
#   sh install_daemon.sh            install / update and start it
#   sh install_daemon.sh uninstall  stop it and remove the LaunchAgent (a running game session is left alone)
set -e
cd "$(dirname "$0")"
ROOT=$(pwd)
LABEL=com.playtouch.daemon
DEST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
if [ "$1" = "uninstall" ]; then
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  rm -f "$DEST"
  echo "已移除 $LABEL"
  exit 0
fi
PYTHON=$(command -v python3 || true)
[ -n "$PYTHON" ] || { echo "找不到 python3"; exit 1; }
case "$ROOT$PYTHON" in *'|'*|*'&'*) echo "路徑裡有 | 或 & ，請改放到別的資料夾"; exit 1;; esac
mkdir -p build "$HOME/Library/LaunchAgents"
sed -e "s|__ROOT__|$ROOT|g" -e "s|__PYTHON__|$PYTHON|g" deploy/com.playtouch.daemon.plist > "$DEST"
plutil -lint "$DEST" >/dev/null
python3 -m py_compile daemon.py
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
launchctl bootstrap "$DOMAIN" "$DEST"
launchctl kickstart -k "$DOMAIN/$LABEL"
echo "已安裝並啟動 $LABEL（log：$ROOT/build/daemon.log）。"
echo "第一次要配對：python3 daemon.py --pair，然後用 iPhone 的 PlayTouch 掃描。"
