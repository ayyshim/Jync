# Jync Multiplexed Wire Protocol (v1)

Jync communicates between the macOS app and the unrooted Android companion over a single ADB-tunneled TCP loopback socket (`adb forward tcp:27183 localabstract:jync_mux`). All control messages, H.264/H.265 screen frames, H.264 Continuity Camera frames, two-way notifications, and low-latency input events are multiplexed over this connection using a 12-byte big-endian binary header.

## Transport

- **Primary Tunnel:** `adb forward tcp:27183 localabstract:jync_mux`
- **Reverse Fallback (optional):** `adb reverse tcp:27184 tcp:27184`
- **Byte Order:** Network byte order (Big-Endian) for all binary integer fields.
- **Max Frame Payload:** `16,777,216` bytes (16 MiB).

## Frame Header (12 Bytes)

| Offset | Size | Type | Field | Description |
|---|---|---|---|---|
| `0..1` | 2 B | ASCII | `magic` | Fixed bytes `0x4A 0x59` (`"JY"`) |
| `2` | 1 B | `UInt8` | `channel` | Logical channel ID (`0x01`–`0x05`) |
| `3` | 1 B | `UInt8` | `type` | Channel-specific message/frame opcode |
| `4..7` | 4 B | `UInt32` | `length` | Payload length in bytes |
| `8..11` | 4 B | `UInt32` | `sequence` | Monotonic per-channel sequence number |
| `12..` | `length` B | bytes | `payload` | UTF-8 JSON or compact binary payload |

## Logical Channels

### `0x01` Control (`CH_CONTROL`, UTF-8 JSON)

| Opcode | Name | Direction | Payload |
|---|---|---|---|
| `0x01` | `HELLO` | Both | `{ protocolVersion, deviceName, osVersion, screenWidth, screenHeight }` |
| `0x02` | `PING` | Both | `{ timestampMs }` |
| `0x03` | `PONG` | Both | `{ timestampMs }` |
| `0x10` | `APP_CATALOG_REQ` | Mac → Android | `{}` |
| `0x11` | `APP_CATALOG_RES` | Android → Mac | `{ apps: [{ packageName, label, iconPngBase64 }] }` |
| `0x12` | `LAUNCH_APP` | Mac → Android | `{ packageName, activityName? }` |
| `0x13` | `SCREEN_START` | Mac → Android | `{ width, height, bitrate, fps, codec }` |
| `0x14` | `SCREEN_STOP` | Mac → Android | `{}` |
| `0x15` | `SCREEN_KEYFRAME` | Mac → Android | `{}` |
| `0x20` | `CAMERA_START` | Mac → Android | `{ lens, width, height, fps, bitrate }` |
| `0x21` | `CAMERA_STOP` | Mac → Android | `{}` |
| `0x22` | `CAMERA_CONTROL` | Mac → Android | `{ lens?, torch?, width?, height?, fps?, paused? }` |
| `0x23` | `CAMERA_STATE` | Android → Mac | `{ active, paused, lens, torch, width, height, fps }` |
| `0x30` | `CLIPBOARD_SYNC` | Both | `{ text }` |

### `0x02` Screen Video (`CH_SCREEN_VIDEO`, Binary)

| Opcode | Name | Payload Layout |
|---|---|---|
| `0x01` | `VIDEO_CONFIG_H264` | Raw Annex-B SPS/PPS bytes |
| `0x02` | `VIDEO_CONFIG_H265` | Raw Annex-B VPS/SPS/PPS bytes |
| `0x03` | `VIDEO_FRAME_IDR` | `ptsUs: UInt64` (8 B) + Annex-B keyframe NALUs |
| `0x04` | `VIDEO_FRAME_DELTA` | `ptsUs: UInt64` (8 B) + Annex-B delta NALUs |

### `0x03` Continuity Camera Video (`CH_CAMERA_VIDEO`, Binary)

| Opcode | Name | Payload Layout |
|---|---|---|
| `0x01` | `CAMERA_CONFIG_H264` | Raw Annex-B SPS/PPS bytes |
| `0x03` | `CAMERA_FRAME_IDR` | `ptsUs: UInt64` (8 B) + Annex-B keyframe NALUs |
| `0x04` | `CAMERA_FRAME_DELTA` | `ptsUs: UInt64` (8 B) + Annex-B delta NALUs |

### `0x04` Notifications (`CH_NOTIFICATIONS`, UTF-8 JSON)

| Opcode | Name | Direction | Payload |
|---|---|---|---|
| `0x01` | `NOTIF_POSTED` | Android → Mac | `{ key, packageName, appName, title, text, timestampMs, iconPngBase64?, replyActionKey?, replyLabel? }` |
| `0x02` | `NOTIF_REMOVED` | Android → Mac | `{ key }` |
| `0x03` | `NOTIF_DISMISS` | Mac → Android | `{ key }` |
| `0x04` | `NOTIF_REPLY` | Mac → Android | `{ key, replyActionKey, text }` |

### `0x05` Remote Input (`CH_INPUT`, Compact Binary)

#### Mac → Android (AccessibilityService)
- `0x01` `ANDROID_TOUCH` (5 B): `action: UInt8 (0=DOWN,1=MOVE,2=UP)` | `normX: UInt16 (0..65535)` | `normY: UInt16 (0..65535)`
- `0x02` `ANDROID_SCROLL` (8 B): `normX: UInt16` | `normY: UInt16` | `dx: Int16` | `dy: Int16`
- `0x03` `ANDROID_KEY` (3 B): `action: UInt8 (0=DOWN,1=UP)` | `androidKeyCode: UInt16`
- `0x04` `ANDROID_TEXT` (N B): UTF-8 text string
- `0x05` `ANDROID_NAV` (1 B): `navAction: UInt8 (1=BACK, 2=HOME, 3=RECENTS)`

#### Android → Mac (CoreGraphics `CGEvent`)
- `0x10` `MAC_MOUSE_MOVE` (4 B): `dx: Int16` | `dy: Int16`
- `0x11` `MAC_MOUSE_BUTTON` (2 B): `button: UInt8 (0=LEFT,1=RIGHT,2=MIDDLE)` | `state: UInt8 (0=DOWN,1=UP,2=CLICK,3=DOUBLE_CLICK)`
- `0x12` `MAC_SCROLL` (4 B): `dx: Int16` | `dy: Int16`
- `0x13` `MAC_KEY_EVENT` (5 B): `state: UInt8 (0=DOWN,1=UP,2=PRESS)` | `macKeyCode: UInt16` | `modifiers: UInt16 (bit0=Cmd, bit1=Shift, bit2=Opt, bit3=Ctrl)`
- `0x14` `MAC_TEXT_INPUT` (N B): UTF-8 text string
