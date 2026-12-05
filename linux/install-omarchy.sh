#!/usr/bin/env bash
set -euo pipefail

# Installs Jync Continuity Suite for Omarchy OS (Arch Linux + Hyprland + PipeWire + Waybar).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "==> Installing Omarchy runtime dependencies (android-tools, wf-recorder, grim, ffmpeg, libnotify, wl-clipboard, wtype)..."
if command -v pacman >/dev/null 2>&1; then
    sudo pacman -S --needed --noconfirm android-tools wf-recorder grim ffmpeg libnotify wl-clipboard wtype || true
fi

BIN_SRC=""
if [ -x "$SCRIPT_DIR/jyncd" ]; then
    BIN_SRC="$SCRIPT_DIR/jyncd"
elif [ -x "$ROOT_DIR/server/bin/jyncd" ]; then
    BIN_SRC="$ROOT_DIR/server/bin/jyncd"
elif command -v go >/dev/null 2>&1 && [ -d "$ROOT_DIR/server" ]; then
    echo "==> Building jyncd from source..."
    (cd "$ROOT_DIR/server" && go build -buildvcs=false -o "$ROOT_DIR/server/bin/jyncd" ./cmd/jyncd)
    BIN_SRC="$ROOT_DIR/server/bin/jyncd"
else
    echo "Error: jyncd binary not found and Go is not installed." >&2
    exit 1
fi

echo "==> Installing /usr/local/bin/jyncd and /usr/local/bin/jync-waybar..."
sudo install -Dm755 "$BIN_SRC" /usr/local/bin/jyncd
sudo install -Dm755 "$SCRIPT_DIR/jync-waybar.sh" /usr/local/bin/jync-waybar

echo "==> Installing kernel /dev/uinput rule for rootless Trackpad & Touch input..."
sudo install -Dm644 "$SCRIPT_DIR/99-jync-uinput.rules" /etc/udev/rules.d/99-jync-uinput.rules
sudo modprobe uinput || true
sudo usermod -aG input "$USER" || true
sudo udevadm control --reload-rules && sudo udevadm trigger --name-match=uinput || true
sudo setfacl -m "u:${USER}:rw" /dev/uinput 2>/dev/null || true

echo "==> Installing app icon & launcher entry..."
ICON_SRC=""
if [ -f "$SCRIPT_DIR/jync-icon-512.png" ]; then
    ICON_SRC="$SCRIPT_DIR/jync-icon-512.png"
elif [ -f "$ROOT_DIR/assets/jync-icon-512.png" ]; then
    ICON_SRC="$ROOT_DIR/assets/jync-icon-512.png"
fi
if [ -n "$ICON_SRC" ]; then
    install -Dm644 "$ICON_SRC" "$HOME/.local/share/icons/hicolor/512x512/apps/jync.png"
fi
install -Dm644 "$SCRIPT_DIR/jync.desktop" "$HOME/.local/share/applications/jync.desktop"

echo "==> Enabling systemd user service (jyncd.service)..."
install -Dm644 "$SCRIPT_DIR/jyncd.service" "$HOME/.config/systemd/user/jyncd.service"
systemctl --user daemon-reload
systemctl --user enable --now jyncd.service || true

echo ""
echo "Jync for Omarchy OS installed!"
echo "  Control Center: http://127.0.0.1:27186  (or launch 'Jync' from Walker/app menu)"
echo "  Waybar module:  add \"custom/jync\" running /usr/local/bin/jync-waybar"
echo "  Note: Log out & back in once if this was your first time joining the 'input' group."
echo "  Optional Continuity Camera: sudo pacman -S v4l2loopback-dkms && sudo modprobe v4l2loopback card_label='Jync Camera' exclusive_caps=1"
