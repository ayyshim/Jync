import Foundation

// MARK: - Channel Opcodes

public enum ControlOpcode: UInt8, Sendable {
    case hello = 0x01
    case ping = 0x02
    case pong = 0x03
    case appCatalogRequest = 0x10
    case appCatalogResponse = 0x11
    case launchApp = 0x12
    case screenStart = 0x13
    case screenStop = 0x14
    case screenKeyframe = 0x15
    case foregroundApp = 0x16
    case cameraStart = 0x20
    case cameraStop = 0x21
    case cameraControl = 0x22
    case cameraState = 0x23
    case clipboardSync = 0x30
    case deckState = 0x40
    case deckAction = 0x41
    case macDisplayStart = 0x50
    case macDisplayStop = 0x51
    case macDisplayState = 0x52
    case macDisplayKeyframe = 0x53
}

public enum VideoOpcode: UInt8, Sendable {
    case configH264 = 0x01
    case configH265 = 0x02
    case frameIDR = 0x03
    case frameDelta = 0x04
}

public enum NotificationOpcode: UInt8, Sendable {
    case posted = 0x01
    case removed = 0x02
    case dismiss = 0x03
    case reply = 0x04
}

public enum InputOpcode: UInt8, Sendable {
    case androidTouch = 0x01
    case androidScroll = 0x02
    case androidKey = 0x03
    case androidText = 0x04
    case androidNav = 0x05

    case macMouseMove = 0x10
    case macMouseButton = 0x11
    case macScroll = 0x12
    case macKeyEvent = 0x13
    case macTextInput = 0x14
    case macGesture = 0x15
    case macDisplayTouch = 0x16
}

// MARK: - Control Messages (JSON)

public struct HelloMessage: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let deviceName: String
    public let os: String?
    public let osVersion: String
    public let screenWidth: Int
    public let screenHeight: Int

    public init(
        protocolVersion: Int = 1,
        deviceName: String,
        os: String? = "macos",
        osVersion: String,
        screenWidth: Int = 0,
        screenHeight: Int = 0
    ) {
        self.protocolVersion = protocolVersion
        self.deviceName = deviceName
        self.os = os
        self.osVersion = osVersion
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
    }
}

public struct PingPongMessage: Codable, Equatable, Sendable {
    public let timestampMs: Int64

    public init(timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.timestampMs = timestampMs
    }
}

public struct AndroidAppInfo: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: String { packageName }
    public let packageName: String
    public let label: String
    public let iconPngBase64: String?

    public init(packageName: String, label: String, iconPngBase64: String? = nil) {
        self.packageName = packageName
        self.label = label
        self.iconPngBase64 = iconPngBase64
    }
}

public struct AppCatalogResponse: Codable, Equatable, Sendable {
    public let apps: [AndroidAppInfo]

    public init(apps: [AndroidAppInfo]) {
        self.apps = apps
    }
}

public struct LaunchAppRequest: Codable, Equatable, Sendable {
    public let packageName: String
    public let activityName: String?

    public init(packageName: String, activityName: String? = nil) {
        self.packageName = packageName
        self.activityName = activityName
    }
}

public struct ForegroundAppEvent: Codable, Equatable, Sendable {
    public let packageName: String
    public let isHome: Bool

    public init(packageName: String, isHome: Bool) {
        self.packageName = packageName
        self.isHome = isHome
    }
}

public enum VideoCodecKind: String, Codable, Equatable, Sendable {
    case h264
    case h265
}

public struct ScreenStartRequest: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bitrate: Int
    public let fps: Int
    public let codec: VideoCodecKind

    public init(
        width: Int = 1080,
        height: Int = 2400,
        bitrate: Int = 8_000_000,
        fps: Int = 60,
        codec: VideoCodecKind = .h264
    ) {
        self.width = width
        self.height = height
        self.bitrate = bitrate
        self.fps = fps
        self.codec = codec
    }
}

public enum CameraLens: String, Codable, Equatable, Sendable {
    case rear
    case front
}

public struct CameraStartRequest: Codable, Equatable, Sendable {
    public let lens: CameraLens
    public let width: Int
    public let height: Int
    public let fps: Int
    public let bitrate: Int

    public init(
        lens: CameraLens = .rear,
        width: Int = 1920,
        height: Int = 1080,
        fps: Int = 30,
        bitrate: Int = 4_000_000
    ) {
        self.lens = lens
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
    }
}

public struct CameraControlRequest: Codable, Equatable, Sendable {
    public let lens: CameraLens?
    public let torch: Bool?
    public let width: Int?
    public let height: Int?
    public let fps: Int?
    public let paused: Bool?

    public init(
        lens: CameraLens? = nil,
        torch: Bool? = nil,
        width: Int? = nil,
        height: Int? = nil,
        fps: Int? = nil,
        paused: Bool? = nil
    ) {
        self.lens = lens
        self.torch = torch
        self.width = width
        self.height = height
        self.fps = fps
        self.paused = paused
    }
}

public struct CameraStateEvent: Codable, Equatable, Sendable {
    public let active: Bool
    public let paused: Bool
    public let lens: CameraLens
    public let torch: Bool
    public let width: Int
    public let height: Int
    public let fps: Int
    public let rotationDegrees: Int?

    public init(
        active: Bool,
        paused: Bool,
        lens: CameraLens,
        torch: Bool,
        width: Int,
        height: Int,
        fps: Int,
        rotationDegrees: Int? = nil
    ) {
        self.active = active
        self.paused = paused
        self.lens = lens
        self.torch = torch
        self.width = width
        self.height = height
        self.fps = fps
        self.rotationDegrees = rotationDegrees
    }
}

public struct ClipboardSyncMessage: Codable, Equatable, Sendable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

// MARK: - Mac Deck Messages (JSON)

public struct DeckWindowItem: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: UInt32 { windowId }
    public let windowId: UInt32
    public let pid: Int32
    public let title: String
    public let isFocused: Bool
    public let isMinimized: Bool
    public let isFullscreen: Bool
    public let displayIndex: Int?
    public let isOnOtherSpace: Bool

    public init(
        windowId: UInt32,
        pid: Int32,
        title: String,
        isFocused: Bool = false,
        isMinimized: Bool = false,
        isFullscreen: Bool = false,
        displayIndex: Int? = nil,
        isOnOtherSpace: Bool = false
    ) {
        self.windowId = windowId
        self.pid = pid
        self.title = title
        self.isFocused = isFocused
        self.isMinimized = isMinimized
        self.isFullscreen = isFullscreen
        self.displayIndex = displayIndex
        self.isOnOtherSpace = isOnOtherSpace
    }
}

public struct DeckAppItem: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: String { bundleId }
    public let bundleId: String
    public let name: String
    public let isRunning: Bool
    public let isMinimized: Bool
    public let isFullscreen: Bool
    public let isFrontmost: Bool
    public let displayIndex: Int?
    public let displayCount: Int?
    public let isOnOtherSpace: Bool?
    public let windows: [DeckWindowItem]?
    public let iconPngBase64: String?

    public init(
        bundleId: String,
        name: String,
        isRunning: Bool,
        isMinimized: Bool = false,
        isFullscreen: Bool = false,
        isFrontmost: Bool = false,
        displayIndex: Int? = nil,
        displayCount: Int? = nil,
        isOnOtherSpace: Bool? = nil,
        windows: [DeckWindowItem]? = nil,
        iconPngBase64: String? = nil
    ) {
        self.bundleId = bundleId
        self.name = name
        self.isRunning = isRunning
        self.isMinimized = isMinimized
        self.isFullscreen = isFullscreen
        self.isFrontmost = isFrontmost
        self.displayIndex = displayIndex
        self.displayCount = displayCount
        self.isOnOtherSpace = isOnOtherSpace
        self.windows = windows
        self.iconPngBase64 = iconPngBase64
    }
}

public struct DeckStateMessage: Codable, Equatable, Sendable {
    public let apps: [DeckAppItem]

    public init(apps: [DeckAppItem]) {
        self.apps = apps
    }
}

public enum DeckActionKind: String, Codable, Equatable, Sendable {
    case smartTap
    case launch
    case focus
    case minimize
    case maximize
    case toggleFullscreen
    case moveToNextDisplay
    case moveToLeftDisplay
    case moveToRightDisplay
    case closeWindow
    case quit
}

public struct DeckActionRequest: Codable, Equatable, Sendable {
    public let bundleId: String
    public let action: DeckActionKind
    public let windowId: UInt32?
    public let pid: Int32?
    public let windowTitle: String?

    public init(
        bundleId: String,
        action: DeckActionKind,
        windowId: UInt32? = nil,
        pid: Int32? = nil,
        windowTitle: String? = nil
    ) {
        self.bundleId = bundleId
        self.action = action
        self.windowId = windowId
        self.pid = pid
        self.windowTitle = windowTitle
    }
}

// MARK: - Mac -> Android External Monitor Messages (JSON)

public enum MacDisplayMode: String, Codable, Equatable, Sendable {
    case extend
    case mirror
}

public struct MacDisplayInfo: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: UInt32 { displayId }
    public let index: Int
    public let displayId: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let isVirtual: Bool

    public init(
        index: Int,
        displayId: UInt32,
        name: String,
        width: Int,
        height: Int,
        isVirtual: Bool = false
    ) {
        self.index = index
        self.displayId = displayId
        self.name = name
        self.width = width
        self.height = height
        self.isVirtual = isVirtual
    }
}

public struct MacDisplayStartRequest: Codable, Equatable, Sendable {
    public let mode: MacDisplayMode
    public let displayIndex: Int?
    public let width: Int?
    public let height: Int?
    public let fps: Int?
    public let bitrate: Int?

    public init(
        mode: MacDisplayMode = .extend,
        displayIndex: Int? = 1,
        width: Int? = 1920,
        height: Int? = 1080,
        fps: Int? = 60,
        bitrate: Int? = 8_000_000
    ) {
        self.mode = mode
        self.displayIndex = displayIndex
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
    }
}

public struct MacDisplayStateEvent: Codable, Equatable, Sendable {
    public let active: Bool
    public let mode: MacDisplayMode
    public let activeDisplayIndex: Int?
    public let width: Int
    public let height: Int
    public let fps: Int
    public let permissionGranted: Bool
    public let errorMessage: String?
    public let displays: [MacDisplayInfo]

    public init(
        active: Bool,
        mode: MacDisplayMode,
        activeDisplayIndex: Int? = nil,
        width: Int = 0,
        height: Int = 0,
        fps: Int = 60,
        permissionGranted: Bool = true,
        errorMessage: String? = nil,
        displays: [MacDisplayInfo] = []
    ) {
        self.active = active
        self.mode = mode
        self.activeDisplayIndex = activeDisplayIndex
        self.width = width
        self.height = height
        self.fps = fps
        self.permissionGranted = permissionGranted
        self.errorMessage = errorMessage
        self.displays = displays
    }
}

// MARK: - Notification Messages (JSON)

public struct NotificationPostedEvent: Codable, Equatable, Identifiable, Sendable {
    public var id: String { key }
    public let key: String
    public let packageName: String
    public let appName: String
    public let title: String
    public let text: String
    public let timestampMs: Int64
    public let iconPngBase64: String?
    public let replyActionKey: String?
    public let replyLabel: String?

    public init(
        key: String,
        packageName: String,
        appName: String,
        title: String,
        text: String,
        timestampMs: Int64,
        iconPngBase64: String? = nil,
        replyActionKey: String? = nil,
        replyLabel: String? = nil
    ) {
        self.key = key
        self.packageName = packageName
        self.appName = appName
        self.title = title
        self.text = text
        self.timestampMs = timestampMs
        self.iconPngBase64 = iconPngBase64
        self.replyActionKey = replyActionKey
        self.replyLabel = replyLabel
    }
}

public struct NotificationDismissMessage: Codable, Equatable, Sendable {
    public let key: String

    public init(key: String) {
        self.key = key
    }
}

public struct NotificationReplyMessage: Codable, Equatable, Sendable {
    public let key: String
    public let replyActionKey: String
    public let text: String

    public init(key: String, replyActionKey: String, text: String) {
        self.key = key
        self.replyActionKey = replyActionKey
        self.text = text
    }
}

// MARK: - Video Packet Helper (8-byte Big-Endian PTS + Annex-B NALUs)

public struct VideoPacket: Equatable, Sendable {
    public let ptsUs: UInt64
    public let annexBData: Data

    public init(ptsUs: UInt64, annexBData: Data) {
        self.ptsUs = ptsUs
        self.annexBData = annexBData
    }

    public func encode() -> Data {
        var data = Data(capacity: 8 + annexBData.count)
        var bePts = ptsUs.bigEndian
        withUnsafeBytes(of: &bePts) { data.append(contentsOf: $0) }
        data.append(annexBData)
        return data
    }

    public static func decode(from data: Data) -> VideoPacket? {
        guard data.count >= 8 else { return nil }
        var rawPts: UInt64 = 0
        for i in 0..<8 {
            rawPts = (rawPts << 8) | UInt64(data[data.startIndex + i])
        }
        let body = Data(data[(data.startIndex + 8)...])
        return VideoPacket(ptsUs: rawPts, annexBData: body)
    }
}

// MARK: - Compact Binary Remote Input Packets

public enum AndroidTouchAction: UInt8, Sendable {
    case down = 0
    case move = 1
    case up = 2
}

public struct AndroidTouchEvent: Equatable, Sendable {
    public let action: AndroidTouchAction
    public let normX: UInt16 // 0..65535
    public let normY: UInt16 // 0..65535

    public init(action: AndroidTouchAction, normalizedX: Double, normalizedY: Double) {
        self.action = action
        self.normX = UInt16(max(0, min(65535, Int((normalizedX * 65535.0).rounded()))))
        self.normY = UInt16(max(0, min(65535, Int((normalizedY * 65535.0).rounded()))))
    }

    public init(action: AndroidTouchAction, normX: UInt16, normY: UInt16) {
        self.action = action
        self.normX = normX
        self.normY = normY
    }

    public func encode() -> Data {
        var out = Data(capacity: 5)
        out.append(action.rawValue)
        out.append(UInt8((normX >> 8) & 0xFF))
        out.append(UInt8(normX & 0xFF))
        out.append(UInt8((normY >> 8) & 0xFF))
        out.append(UInt8(normY & 0xFF))
        return out
    }

    public static func decode(from data: Data) -> AndroidTouchEvent? {
        guard data.count == 5, let action = AndroidTouchAction(rawValue: data[data.startIndex]) else {
            return nil
        }
        let i = data.startIndex
        let nx = (UInt16(data[i + 1]) << 8) | UInt16(data[i + 2])
        let ny = (UInt16(data[i + 3]) << 8) | UInt16(data[i + 4])
        return AndroidTouchEvent(action: action, normX: nx, normY: ny)
    }
}

public struct AndroidScrollEvent: Equatable, Sendable {
    public let normX: UInt16
    public let normY: UInt16
    public let dx: Int16
    public let dy: Int16

    public init(normalizedX: Double, normalizedY: Double, dx: Int16, dy: Int16) {
        self.normX = UInt16(max(0, min(65535, Int((normalizedX * 65535.0).rounded()))))
        self.normY = UInt16(max(0, min(65535, Int((normalizedY * 65535.0).rounded()))))
        self.dx = dx
        self.dy = dy
    }

    public init(normX: UInt16, normY: UInt16, dx: Int16, dy: Int16) {
        self.normX = normX
        self.normY = normY
        self.dx = dx
        self.dy = dy
    }

    public func encode() -> Data {
        var out = Data(capacity: 8)
        appendUInt16BE(normX, to: &out)
        appendUInt16BE(normY, to: &out)
        appendInt16BE(dx, to: &out)
        appendInt16BE(dy, to: &out)
        return out
    }

    public static func decode(from data: Data) -> AndroidScrollEvent? {
        guard data.count == 8 else { return nil }
        let i = data.startIndex
        return AndroidScrollEvent(
            normX: readUInt16BE(data, at: i),
            normY: readUInt16BE(data, at: i + 2),
            dx: readInt16BE(data, at: i + 4),
            dy: readInt16BE(data, at: i + 6)
        )
    }
}

public enum AndroidNavAction: UInt8, Sendable {
    case back = 1
    case home = 2
    case recents = 3
}

public struct MacMouseMoveEvent: Equatable, Sendable {
    public let dx: Int16
    public let dy: Int16

    public init(dx: Int16, dy: Int16) {
        self.dx = dx
        self.dy = dy
    }

    public func encode() -> Data {
        var out = Data(capacity: 4)
        appendInt16BE(dx, to: &out)
        appendInt16BE(dy, to: &out)
        return out
    }

    public static func decode(from data: Data) -> MacMouseMoveEvent? {
        guard data.count == 4 else { return nil }
        let i = data.startIndex
        return MacMouseMoveEvent(dx: readInt16BE(data, at: i), dy: readInt16BE(data, at: i + 2))
    }
}

public enum MacMouseButton: UInt8, Sendable {
    case left = 0
    case right = 1
    case middle = 2
}

public enum MacButtonState: UInt8, Sendable {
    case down = 0
    case up = 1
    case click = 2
    case doubleClick = 3
}

public struct MacMouseButtonEvent: Equatable, Sendable {
    public let button: MacMouseButton
    public let state: MacButtonState

    public init(button: MacMouseButton, state: MacButtonState) {
        self.button = button
        self.state = state
    }

    public func encode() -> Data {
        Data([button.rawValue, state.rawValue])
    }

    public static func decode(from data: Data) -> MacMouseButtonEvent? {
        guard data.count == 2,
              let btn = MacMouseButton(rawValue: data[data.startIndex]),
              let st = MacButtonState(rawValue: data[data.startIndex + 1]) else {
            return nil
        }
        return MacMouseButtonEvent(button: btn, state: st)
    }
}

public struct MacScrollEvent: Equatable, Sendable {
    public let dx: Int16
    public let dy: Int16

    public init(dx: Int16, dy: Int16) {
        self.dx = dx
        self.dy = dy
    }

    public func encode() -> Data {
        var out = Data(capacity: 4)
        appendInt16BE(dx, to: &out)
        appendInt16BE(dy, to: &out)
        return out
    }

    public static func decode(from data: Data) -> MacScrollEvent? {
        guard data.count == 4 else { return nil }
        let i = data.startIndex
        return MacScrollEvent(dx: readInt16BE(data, at: i), dy: readInt16BE(data, at: i + 2))
    }
}

public enum MacGestureKind: UInt8, Equatable, Sendable {
    case missionControl = 0x01
    case appExpose = 0x02
    case spaceLeft = 0x03
    case spaceRight = 0x04
    case showDesktop = 0x05
    case launchpad = 0x06
    case zoomIn = 0x07
    case zoomOut = 0x08
    case navBack = 0x09
    case navForward = 0x0A
}

public struct MacKeyModifiers: OptionSet, Equatable, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let command = MacKeyModifiers(rawValue: 1 << 0)
    public static let shift   = MacKeyModifiers(rawValue: 1 << 1)
    public static let option  = MacKeyModifiers(rawValue: 1 << 2)
    public static let control = MacKeyModifiers(rawValue: 1 << 3)
}

public enum MacKeyState: UInt8, Sendable {
    case down = 0
    case up = 1
    case press = 2
}

public struct MacKeyEvent: Equatable, Sendable {
    public let state: MacKeyState
    public let keyCode: UInt16
    public let modifiers: MacKeyModifiers

    public init(state: MacKeyState, keyCode: UInt16, modifiers: MacKeyModifiers = []) {
        self.state = state
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public func encode() -> Data {
        var out = Data(capacity: 5)
        out.append(state.rawValue)
        appendUInt16BE(keyCode, to: &out)
        appendUInt16BE(modifiers.rawValue, to: &out)
        return out
    }

    public static func decode(from data: Data) -> MacKeyEvent? {
        guard data.count == 5, let st = MacKeyState(rawValue: data[data.startIndex]) else {
            return nil
        }
        let i = data.startIndex
        let code = readUInt16BE(data, at: i + 1)
        let mods = MacKeyModifiers(rawValue: readUInt16BE(data, at: i + 3))
        return MacKeyEvent(state: st, keyCode: code, modifiers: mods)
    }
}

public enum MacDisplayTouchAction: UInt8, Equatable, Sendable {
    case move = 0
    case down = 1
    case up = 2
    case click = 3
    case doubleClick = 4
    case rightClick = 5
}

/// Direct touchscreen coordinate on the streamed Mac display (normalized `0.0...1.0`).
public struct MacDisplayTouchEvent: Equatable, Sendable {
    public let action: MacDisplayTouchAction
    public let normX: Float
    public let normY: Float

    public init(action: MacDisplayTouchAction, normX: Float, normY: Float) {
        self.action = action
        self.normX = normX
        self.normY = normY
    }

    public func encode() -> Data {
        var out = Data(capacity: 10)
        out.append(action.rawValue)
        out.append(0)
        var xBits = normX.bitPattern.bigEndian
        var yBits = normY.bitPattern.bigEndian
        withUnsafeBytes(of: &xBits) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &yBits) { out.append(contentsOf: $0) }
        return out
    }

    public static func decode(from data: Data) -> MacDisplayTouchEvent? {
        guard data.count == 10,
              let act = MacDisplayTouchAction(rawValue: data[data.startIndex]) else {
            return nil
        }
        let i = data.startIndex
        let xBits = readUInt32BE(data, at: i + 2)
        let yBits = readUInt32BE(data, at: i + 6)
        return MacDisplayTouchEvent(
            action: act,
            normX: Float(bitPattern: xBits),
            normY: Float(bitPattern: yBits)
        )
    }
}

// MARK: - Binary Helpers

@inline(__always)
private func readUInt32BE(_ data: Data, at index: Data.Index) -> UInt32 {
    (UInt32(data[index]) << 24)
        | (UInt32(data[index + 1]) << 16)
        | (UInt32(data[index + 2]) << 8)
        | UInt32(data[index + 3])
}

@inline(__always)
private func appendUInt16BE(_ value: UInt16, to data: inout Data) {
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

@inline(__always)
private func appendInt16BE(_ value: Int16, to data: inout Data) {
    appendUInt16BE(UInt16(bitPattern: value), to: &data)
}

@inline(__always)
private func readUInt16BE(_ data: Data, at index: Data.Index) -> UInt16 {
    (UInt16(data[index]) << 8) | UInt16(data[index + 1])
}

@inline(__always)
private func readInt16BE(_ data: Data, at index: Data.Index) -> Int16 {
    Int16(bitPattern: readUInt16BE(data, at: index))
}
