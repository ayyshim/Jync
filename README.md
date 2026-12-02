# Jync

Open-source **macOS 13+ ↔ Unrooted Android 11+ Continuity Suite** over Wireless ADB — built directly on native macOS and Android frameworks with **zero root**, **zero `scrcpy`**, and **zero APK repacking/hooking**.

## Features

1. **Wireless ADB & Multiplexed Tunneling (`ADBManager` / `Multiplexer`)**
   - Bonjour/mDNS auto-discovery (`_adb-tls-pairing._tcp`, `_adb-tls-connect._tcp`), `adb pair` & `adb connect`, single loopback tunnel (`adb forward tcp:27183 localabstract:jync_mux`) multiplexing all 5 channels, and automatic reconnection on sleep or wireless debugging port rotation.
2. **Custom Screen & Per-App Native Windows (`StreamDecoder` / `WindowManager`)**
   - Android `MediaProjection` + `VirtualDisplay` + hardware `MediaCodec` (H.264/H.265) decoded on macOS via `VideoToolbox` and rendered zero-copy via `Metal` inside minimal-chrome per-app `NSWindow`s.
   - Synced Android app catalog (`PackageManager`), `⌘⇧J` floating Spotlight-style app switcher, and pointer/scroll/keyboard forwarding via Android `AccessibilityService`.
3. **Real-Time Two-Way Notification Sync (`NotificationBridge` / `notifications`)**
   - Android `NotificationListenerService` ↔ macOS `UNUserNotificationCenter` banners with `RemoteInput` inline text replies, two-way dismissal, and click-to-open inside the matching macOS app window.
4. **Continuity Camera — Android as a Native macOS Webcam (`CameraExtension` / `camera`)**
   - Android `CameraX` + hardware `MediaCodec` H.264 stream decoded via `VideoToolbox` and pushed into a bundled **CoreMediaIO Camera Extension (`CMIOExtension`)**, exposing Android's camera directly in Zoom, Google Meet, FaceTime, OBS, and browsers with remote lens, torch, resolution/FPS, and pause controls.
5. **Wireless Mac Trackpad & Keyboard (`RemoteInputInjector` / `trackpad`)**
   - Dedicated Android multi-touch trackpad (single-finger move/tap, two-finger right-click and scroll), macOS shortcut bar, and soft-keyboard text entry injected system-wide via CoreGraphics `CGEvent`.

## Repository Layout

```text
jync/
├── protocol/                   # Shared 12-byte multiplexed wire spec & JSON schemas
├── app/                        # macOS native app & CMIOExtension (Swift 5.10, macOS 13+)
│   ├── ADBManager/             # Wireless ADB mDNS discovery, pairing, port forwarding
│   ├── Multiplexer/            # 12-byte big-endian binary framing + 5-channel router
│   ├── StreamDecoder/          # VideoToolbox H.264/H.265 hardware decoder + Metal view
│   ├── WindowManager/          # Per-app NSWindow lifecycle, ⌘⇧J launcher, Mac->Android input
│   ├── NotificationBridge/     # UNUserNotificationCenter sync & inline reply bridge
│   ├── CameraExtension/        # CoreMediaIO (CMIOExtension) virtual webcam provider & client
│   ├── RemoteInputInjector/    # CoreGraphics CGEvent mouse, scroll & keyboard injector
│   ├── JyncApp/                # Menu bar app, Control Center, pairing & camera studio UI
│   ├── Extensions/             # JyncCameraExtension.systemextension entry point & plist
│   ├── Tests/JyncTests/        # Swift unit tests
│   ├── build-app.sh            # Packages local Jync.app without XcodeGen
│   └── project.yml             # XcodeGen spec for signed .app + CMIOExtension bundle
└── companion/                  # Android companion app (Kotlin, minSdk 30, Jetpack Compose)
    └── app/src/main/java/dev/jync/companion/
        ├── connection/         # LocalServerSocket ("jync_mux") + ForegroundService orchestrator
        ├── streaming/          # MediaProjection + VirtualDisplay + MediaCodec + AppCatalog
        ├── input/              # AccessibilityService gesture/key/text dispatcher
        ├── notifications/      # NotificationListenerService + RemoteInput inline reply
        ├── camera/             # CameraX + MediaCodec H.264 Continuity Camera streamer
        ├── trackpad/           # Multi-touch Mac Trackpad & keyboard UI + binary sender
        └── ui/                 # Jetpack Compose Status, Permissions, Camera & Trackpad tabs
```

## Quick Start

### 1. macOS App (`app/`)

- **Build & run tests (SwiftPM):**
  ```bash
  cd app
  swift test
  swift run JyncApp
  ```
- **Package a local `Jync.app` bundle (no XcodeGen required — enables `UNUserNotificationCenter` & Menu Bar mode):**
  ```bash
  cd app
  ./build-app.sh
  open dist/Jync.app
  ```
- **Bundle & sign with CoreMediaIO Continuity Camera (`CMIOExtension`):**
  macOS requires system extensions to be embedded inside a signed `.app` bundle with an Apple Developer Team ID:
  ```bash
  cd app
  brew install xcodegen
  xcodegen generate
  open Jync.xcodeproj
  ```
  Select your Development Team on both `Jync` and `JyncCameraExtension` targets, build/run, and click **Install Virtual Webcam Extension** in Jync Control Center → Continuity Camera.

### 2. Android Companion (`companion/`)

Open `companion/` in Android Studio (or run Gradle with Android SDK 35 + JDK 17):
```bash
cd companion
./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

### 3. Pairing & Permissions (Unrooted)

1. On Android (11+): enable **Developer options → Wireless debugging**.
2. Open **Jync Companion** on Android and grant the one-time permissions you want (`MediaProjection`, `Notification Listener`, `Accessibility Service`, `Camera`).
3. Open **Jync** on macOS → **Control Center → Wireless ADB**, pair once with the 6-digit Wireless Debugging code (`adb pair`), and connect (`adb connect`). Jync automatically creates `adb forward tcp:27183 localabstract:jync_mux`.
4. For the Wireless Mac Trackpad, grant macOS **Accessibility** permission in **Control Center → Trackpad & Setup**.

## Protocol

See [protocol/README.md](protocol/README.md) and [protocol/schemas/](protocol/schemas/) for the 12-byte big-endian frame format, channel IDs (`0x01`–`0x05`), binary input layouts, and JSON control/notification schemas.

## License

MIT — see [LICENSE](LICENSE).
