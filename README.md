<div align="center">
  <img src="assets/jync-butterfly.svg" alt="Jync Logo" width="112" height="112" />
  <h1>Jync</h1>
  <p><strong>Open-source macOS &amp; Omarchy Linux ↔ Unrooted Android Continuity Suite</strong></p>
  <p>Zero root · Zero <code>scrcpy</code> · Zero APK repacking · Ultra-low-latency Direct LAN UDP/WebSocket + Wireless ADB</p>

  <p>
    <a href="https://github.com/ayyshim/jync/releases/latest">
      <img src="https://img.shields.io/github/v/release/ayyshim/jync?style=flat-square&logo=github&label=version&color=38BDF8" alt="Latest Release" />
    </a>
    <a href="https://github.com/ayyshim/jync/actions/workflows/release.yml">
      <img src="https://img.shields.io/github/actions/workflow/status/ayyshim/jync/release.yml?style=flat-square&logo=githubactions&logoColor=white&label=release%20build" alt="Release Build Status" />
    </a>
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/license-MIT-10B981?style=flat-square" alt="MIT License" />
    </a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-13%2B%20(Apple%20Silicon)-1F2937?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+ Apple Silicon" />
    <img src="https://img.shields.io/badge/Omarchy%20Linux-Arch%20%2B%20Hyprland-1793D1?style=flat-square&logo=archlinux&logoColor=white" alt="Omarchy Linux Arch + Hyprland" />
    <img src="https://img.shields.io/badge/Android-11%2B%20(Unrooted)-3DDC84?style=flat-square&logo=android&logoColor=0B1220" alt="Android 11+ Unrooted" />
  </p>

  <p>
    <img src="https://img.shields.io/badge/Go-jyncd-00ADD8?style=flat-square&logo=go&logoColor=white" alt="Go" />
    <img src="https://img.shields.io/badge/Swift-SwiftUI%20%2B%20Metal-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift" />
    <img src="https://img.shields.io/badge/Kotlin-Jetpack%20Compose-7F52FF?style=flat-square&logo=kotlin&logoColor=white" alt="Kotlin" />
  </p>
</div>

---

## Screenshots

<div align="center">
  <img src="assets/screenshots/control-center-monitor.png" alt="Jync Monitor — Extend & Live Multi-Monitor Arrangement" width="820" />
  <p><em><strong>Monitor</strong> — Extend or mirror any display at 60fps with interactive drag-to-arrange live preview</em></p>
</div>

<table>
  <tr>
    <td align="center" width="50%">
      <img src="assets/screenshots/control-center-devices.png" alt="Jync Devices — Wireless ADB & Direct LAN UDP" />
      <br /><sub><strong>Devices</strong> — Wireless ADB tunnel + Direct LAN UDP &amp; 1-click updates</sub>
    </td>
    <td align="center" width="50%">
      <img src="assets/screenshots/control-center-apps.png" alt="Jync Apps & Screen Mirror" />
      <br /><sub><strong>Apps &amp; Screen Mirror</strong> — Native per-app Android windows without <code>scrcpy</code></sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="assets/screenshots/control-center-deck.png" alt="Jync Live App Deck" />
      <br /><sub><strong>Live App Deck</strong> — Focus-synced app launcher &amp; multi-display window controls</sub>
    </td>
    <td align="center" width="50%">
      <img src="assets/screenshots/control-center-trackpad.png" alt="Jync Trackpad & Gestures" />
      <br /><sub><strong>Trackpad &amp; Gestures</strong> — 120Hz Direct LAN UDP multi-touch gestures</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="assets/screenshots/control-center-camera.png" alt="Jync Continuity Camera Studio" />
      <br /><sub><strong>Continuity Camera</strong> — Hardware H.264 Android webcam with rotation &amp; torch</sub>
    </td>
    <td align="center" width="50%">
      <img src="assets/screenshots/control-center-notifications.png" alt="Jync Two-Way Notifications" />
      <br /><sub><strong>Notifications</strong> — Two-way Android ↔ desktop notification sync</sub>
    </td>
  </tr>
</table>

---

## Features

| Feature | macOS (13+) | Omarchy Linux (Arch + Hyprland) | Android Companion (11+) |
| --- | :---: | :---: | :---: |
| **Interactive External Monitor (Extend + Mirror D1/D2)** | Virtual `CGVirtualDisplay` + `ScreenCaptureKit` + Apple Silicon `VideoToolbox` (up to 120Hz) | Native `hyprctl output create headless` + `wf-recorder` (VAAPI / zerolatency x264) | Async hardware `MediaCodec` (`c2.qti.avc.decoder.low_latency`) + 1:1 touchscreen |
| **Wireless Trackpad & Multi-Touch Gestures** | CoreGraphics `CGEvent` + Frosted Glass trail + pinch/scroll lock + Spaces swipes | Kernel `/dev/uinput` mouse/keyboard + Hyprland workspace/Expo/Walker gestures | 120Hz Direct LAN UDP (~2–5ms) + configurable `70-30` / `100-0` / `0-100` layout |
| **Live App Deck** | Pinned apps, live `AXObserver` focus sync, 4-way monitor/fullscreen/minimize swipes | Hyprland IPC (`.socket2.sock`) focus sync + `.desktop` icons + 4-way monitor swipes | Touch Deck with app icons, multi-window switcher, and directional swipes |
| **Android App Mirroring** | Hardware `VideoToolbox` + `Metal` per-app native windows + `⌘⇧J` launcher | Embedded WebCodecs `<canvas>` live viewer + Android app launcher | `MediaProjection` + `VirtualDisplay` + `AccessibilityService` input |
| **Two-Way Notifications** | Native `UNUserNotificationCenter` with inline replies & dismiss | `notify-send` (`mako`/`swaync`) + Web Control Center dismiss/reply | `NotificationListenerService` + `RemoteInput` inline replies |
| **Continuity Camera** | CoreMediaIO (`CMIOExtension`) virtual webcam | `v4l2loopback` virtual webcam (`/dev/videoX`) via `ffmpeg` | `CameraX` hardware H.264 stream (rear/front + torch) |
| **1-Click Self-Updater** | Updates `Jync.app` (preserving local code-signing) + Android split APK | Updates `jyncd` + Android split APK | Automatic CPU ABI matching (`arm64-v8a` / `armeabi-v7a` / `x86_64`) |

---

## Installation

Download the latest release from [GitHub Releases](https://github.com/ayyshim/jync/releases/latest).

### 1. Android Companion (Required for both macOS & Omarchy)

1. Download the split APK matching your phone from [Releases](https://github.com/ayyshim/jync/releases/latest):
   - **`jync-companion-vX.Y.Z-arm64-v8a.apk`** *(recommended for modern Android phones)*
   - `jync-companion-vX.Y.Z-armeabi-v7a.apk` *(older 32-bit ARM)*
   - `jync-companion-vX.Y.Z-x86_64.apk` *(emulators / x86 tablets)*
   - `jync-companion-vX.Y.Z-universal.apk` *(works on any device)*
2. Install the APK on your Android 11+ phone.
3. On your phone, enable **Settings → Developer options → Wireless debugging**.
4. Open **Jync Companion** and grant the optional permissions you want to use (Notifications, Accessibility for screen control, Camera for Continuity Cam).

---

### 2. macOS Setup

#### Install from Release `.dmg`
1. Download **`Jync-vX.Y.Z-macos-arm64.dmg`** from [Releases](https://github.com/ayyshim/jync/releases/latest).
2. Open the `.dmg` and drag **Jync.app** into **Applications**.
3. Because open-source release builds are not Apple-notarized yet, macOS Gatekeeper may show *"Apple could not verify Jync.app / Move to Trash"* when downloaded from a browser. Clear the browser quarantine flag once:
   ```bash
   xattr -cr /Applications/Jync.app
   open /Applications/Jync.app
   ```
   *(Or click **Done**, then go to **System Settings → Privacy & Security → scroll to Security → Open Anyway**.)*
4. Launch **Jync** and grant:
   - **Accessibility** (*System Settings → Privacy & Security → Accessibility*) — for Trackpad, Deck, and Monitor touch control.
   - **Screen Recording** (*System Settings → Privacy & Security → Screen Recording*) — for Extend & Mirror Mac Monitor.

#### Persist macOS Permissions Across Rebuilds (Recommended for Local Builds)
Ad-hoc signatures reset macOS TCC permissions on every rebuild. Run this once to create a local `"Jync Local Dev"` signing certificate so Accessibility and Screen Recording stay granted permanently:
```bash
./app/setup-codesign.sh
```

#### Pair & Connect
1. Open **Jync Control Center → Devices**.
2. On Android, open **Developer options → Wireless debugging → Pair device with pairing code**.
3. Enter the **IP:Port** and **6-digit code** in Jync and click **Pair**, then connect using the main Wireless Debugging **IP:Port**.
4. Once connected, Jync automatically upgrades Trackpad, Deck, and Monitor streams to **Direct LAN UDP (`:27185`) + Direct LAN WebSocket (`:27186`)**.

---

### 3. Omarchy Linux Setup (Arch + Hyprland + PipeWire + Waybar)

#### Check your CPU architecture
```bash
uname -m
```
- `x86_64` → download **`jync-omarchy-vX.Y.Z-linux-amd64.tar.gz`**
- `aarch64` → download **`jync-omarchy-vX.Y.Z-linux-arm64.tar.gz`**

#### Install
```bash
tar -xzf jync-omarchy-vX.Y.Z-linux-amd64.tar.gz   # or linux-arm64
cd jync-omarchy-vX.Y.Z-linux-amd64
./install-omarchy.sh
```

`install-omarchy.sh` automatically:
- Installs Arch runtime dependencies (`android-tools`, `wf-recorder`, `ffmpeg`, `libnotify`, `wl-clipboard`, `wtype`)
- Installs `/usr/local/bin/jyncd` and `/usr/local/bin/jync-waybar`
- Configures `/dev/uinput` (`99-jync-uinput.rules` with `uaccess` + `input` group) for rootless Trackpad & Monitor touch
- Installs the **Jync** launcher entry + icon in Walker and enables `jyncd.service` via `systemd --user`

#### Open Control Center & Pair
- Launch **Jync** from Walker, or open **`http://127.0.0.1:27186`**.
- Pair/Connect your phone under **Devices** (or via terminal: `adb pair <IP>:<PORT> <CODE>` then `adb connect <IP>:<PORT>`).

#### Optional: Waybar Status Module
Add `"custom/jync"` to your Waybar config (`~/.config/waybar/config.jsonc`):
```json
"custom/jync": {
  "exec": "/usr/local/bin/jync-waybar",
  "return-type": "json",
  "interval": 3,
  "on-click": "chromium --app=http://127.0.0.1:27186"
}
```

#### Optional: Continuity Camera on Omarchy (`v4l2loopback`)
```bash
sudo pacman -S v4l2loopback-dkms
sudo modprobe v4l2loopback card_label="Jync Camera" exclusive_caps=1
```

#### Uninstall on Omarchy
```bash
./uninstall-omarchy.sh
```

---

## Updating Jync

Open **Jync Control Center** (on either macOS or Omarchy Linux) and click **Check Updates** in the sidebar footer to update:
- **Both** desktop host + connected Android Companion (automatically downloads the exact split ABI APK for your phone)
- **Desktop only** (`Jync.app` on macOS, `jyncd` on Omarchy)
- **Companion APK only** (installed over ADB)

<div align="center">
  <img src="assets/screenshots/control-center-updater.png" alt="Jync 1-Click Self-Updater" width="360" />
</div>

---

## Building from Source

### macOS (`app/` + `server/`)
```bash
# Run Go & Swift tests
(cd server && go test -race ./...)
(cd app && swift test)

# Build Jync.app (includes Go jyncd + AppIcon.icns)
./app/build-app.sh release

# Optional: build macOS .dmg
./app/build-dmg.sh v0.1.0
```

### Omarchy Linux (`server/` + `linux/`)
```bash
cd server
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -buildvcs=false -o bin/jyncd ./cmd/jyncd
../linux/install-omarchy.sh
```

### Android Companion (`companion/`)
```bash
cd companion
./gradlew testDebugUnitTest assembleDebug

# Build split release APKs (arm64-v8a, armeabi-v7a, x86_64, universal)
JYNC_SPLIT_APKS=true ./gradlew assembleRelease -x lintVitalRelease
```

---

## Architecture

```text
jync/
├── assets/                     # Jync Butterfly SVG, 512px PNG, macOS AppIcon.icns & README screenshots
├── protocol/                   # Shared 12-byte multiplexed wire protocol & schemas
├── server/                     # Go jyncd daemon (Direct LAN UDP/WS + ADB + Omarchy Linux host + Self-Updater)
│   ├── cmd/jyncd/              # Unified daemon entrypoint (macOS & Linux)
│   └── internal/
│       ├── adb/                # ADB discovery, pairing, forwarding
│       ├── hub/                # Prioritized multi-channel router + REST/WS APIs
│       ├── linuxhost/          # Omarchy host: uinput, Hyprland Deck/Display, Notifications, Camera, Web UI
│       ├── protocol/           # Binary framing + UDP fast-path codec
│       ├── updater/            # GitHub Releases self-updater (macOS DMG, Omarchy tarball, split APKs)
│       └── ws/                 # Zero-dependency RFC 6455 WebSocket server
├── linux/                      # Omarchy OS installer, udev uinput rule, systemd service, Waybar & PKGBUILD
├── app/                        # Native macOS app (Swift 5.10, SwiftUI, ScreenCaptureKit, VideoToolbox, CGVirtualDisplay)
├── companion/                  # Android companion app (Kotlin, Jetpack Compose, async MediaCodec, CameraX)
└── .github/workflows/          # Automated vX.Y.Z release builds (macOS DMG, Omarchy Linux, split APKs)
```

## License

MIT — see [LICENSE](LICENSE).
