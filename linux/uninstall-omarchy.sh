#!/usr/bin/env bash
set -euo pipefail

systemctl --user disable --now jyncd.service 2>/dev/null || true
rm -f "$HOME/.config/systemd/user/jyncd.service"
rm -f "$HOME/.local/share/applications/jync.desktop"
rm -f "$HOME/.local/share/icons/hicolor/512x512/apps/jync.png"
sudo rm -f /usr/local/bin/jyncd /usr/local/bin/jync-waybar /etc/udev/rules.d/99-jync-uinput.rules
systemctl --user daemon-reload 2>/dev/null || true
echo "Jync removed from Omarchy OS."
