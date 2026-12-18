#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
app="$HOME/.local/share/applications/session-desk.desktop"
mkdir -p "$(dirname "$app")"
if { test -e "$app" || test -L "$app"; } && ! grep -Fqx 'X-SessionDesk-Managed=true' "$app"; then
    echo "同名の別のランチャーがあるため変更しません" >&2
    exit 1
fi
/usr/bin/python3 -B -c 'from PyQt5 import QtCore,QtWidgets,QtNetwork'
cat > "$app" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Session Desk
Comment=AIセッションを検索して再開
Exec=/usr/bin/python3 -B "$PWD/linux/desk.py"
Icon=$PWD/SessionDesk.png
Terminal=false
Categories=Utility;
Keywords=Codex;Claude;Grok;Antigravity;AI;
StartupNotify=false
X-SessionDesk-Managed=true
DESKTOP
desktop-file-validate "$app"
echo "$app"
