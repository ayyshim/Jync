import Foundation
import AppKit
import Combine
import Multiplexer
import ADBManager
import StreamDecoder
import WindowManager
import NotificationBridge
import CameraExtension
import RemoteInputInjector

/// Central macOS application coordinator wiring the multiplexed ADB transport
/// to screen windows, notifications, Continuity Camera, and remote trackpad input.
@MainActor
public final class JyncCoordinator: ObservableObject {
    public let multiplexer: ChannelMultiplexer
    public let adb: ADBConnectionManager
    public let windows: AndroidWindowManager
    public let notifications: NotificationBridge
    public let camera: ContinuityCameraController
    public let remoteInput: RemoteInputInjector

    @Published public private(set) var peerDeviceName: String = "No Android Connected"
    @Published public private(set) var peerOSVersion: String = ""
    @Published public private(set) var rttMs: Int?

    private var cancellables: Set<AnyCancellable> = []

    public init() {
        let mux = ChannelMultiplexer()
        self.multiplexer = mux
        self.adb = ADBConnectionManager(multiplexer: mux)
        self.windows = AndroidWindowManager(multiplexer: mux)
        self.notifications = NotificationBridge(multiplexer: mux)
        self.camera = ContinuityCameraController(multiplexer: mux)
        self.remoteInput = RemoteInputInjector(multiplexer: mux)

        notifications.onOpenApp = { [weak self] packageName in
            self?.windows.openApp(packageName: packageName)
        }

        // Bypass Android 10-15 background activity launch limits via ADB shell when opening apps.
        windows.onLaunchPackageViaADB = { [weak self] packageName in
            guard let self, let serial = self.adb.activeDevice?.serial else { return }
            let runner = self.adb.runner
            Task {
                _ = try? await runner.launchApp(serial: serial, packageName: packageName)
            }
        }

        // Close the corresponding Android app when its macOS window is closed.
        windows.onClosePackageViaADB = { [weak self] packageName in
            guard let self, let serial = self.adb.activeDevice?.serial else { return }
            let runner = self.adb.runner
            Task {
                _ = try? await runner.forceStopApp(serial: serial, packageName: packageName)
            }
        }

        // Route CH_CONTROL frames to the appropriate subsystem.
        mux.register(channel: .control) { [weak self] frame in
            Task { @MainActor [weak self] in
                self?.handleControlFrame(frame)
            }
        }

        // Forward nested ObservableObject updates so SwiftUI views stay live.
        adb.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        windows.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        notifications.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        camera.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        remoteInput.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        adb.$muxState
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self else { return }
                if state == .connected {
                    self.sendHello()
                    self.windows.requestAppCatalog()
                }
            }
            .store(in: &cancellables)

        adb.startDiscovery()
        notifications.requestAuthorization()
    }

    private func sendHello() {
        let hello = HelloMessage(
            deviceName: Host.current().localizedName ?? "Mac",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        multiplexer.sendJSON(hello, channel: .control, type: ControlOpcode.hello.rawValue)
    }

    private func handleControlFrame(_ frame: WireFrame) {
        guard let opcode = ControlOpcode(rawValue: frame.type) else { return }
        switch opcode {
        case .hello:
            if let hello = multiplexer.decodeJSON(HelloMessage.self, from: frame) {
                peerDeviceName = hello.deviceName
                peerOSVersion = hello.osVersion
            }
        case .ping:
            if let ping = multiplexer.decodeJSON(PingPongMessage.self, from: frame) {
                multiplexer.sendJSON(ping, channel: .control, type: ControlOpcode.pong.rawValue)
            }
        case .pong:
            if let pong = multiplexer.decodeJSON(PingPongMessage.self, from: frame) {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                rttMs = max(0, Int(nowMs - pong.timestampMs))
            }
        case .appCatalogResponse:
            windows.handleControlFrame(frame)
        case .cameraState:
            camera.handleControlFrame(frame)
        case .clipboardSync:
            if let msg = multiplexer.decodeJSON(ClipboardSyncMessage.self, from: frame) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(msg.text, forType: .string)
            }
        default:
            break
        }
    }
}
