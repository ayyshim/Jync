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
import MacDisplayHost

/// Central macOS application coordinator wiring the multiplexed ADB transport
/// to screen windows, Mac Deck, notifications, Continuity Camera, and remote trackpad input.
@MainActor
public final class JyncCoordinator: ObservableObject {
    public let multiplexer: ChannelMultiplexer
    public let adbInstaller: ADBInstaller
    public let adb: ADBConnectionManager
    public let windows: AndroidWindowManager
    public let notifications: NotificationBridge
    public let camera: ContinuityCameraController
    public let remoteInput: RemoteInputInjector
    public let deck: MacDeckManager
    public let macDisplay: MacDisplayStreamer

    @Published public private(set) var peerDeviceName: String = "No Android Connected"
    @Published public private(set) var peerOSVersion: String = ""
    @Published public private(set) var rttMs: Int?

    private var cancellables: Set<AnyCancellable> = []

    public init() {
        let mux = ChannelMultiplexer()
        let runner = ADBRunner()
        self.multiplexer = mux
        self.adbInstaller = ADBInstaller(runner: runner)
        self.adb = ADBConnectionManager(multiplexer: mux)
        self.windows = AndroidWindowManager(multiplexer: mux)
        self.notifications = NotificationBridge(multiplexer: mux)
        self.camera = ContinuityCameraController(multiplexer: mux)
        self.remoteInput = RemoteInputInjector(multiplexer: mux)
        self.deck = MacDeckManager(multiplexer: mux)
        self.macDisplay = MacDisplayStreamer(multiplexer: mux)

        let displayHost = self.macDisplay
        self.remoteInput.activeDisplayBoundsProvider = { [weak displayHost] in
            displayHost?.currentStreamedDisplayBounds()
        }

        notifications.onOpenApp = { [weak self] packageName in
            self?.windows.openApp(packageName: packageName)
        }

        windows.onLaunchPackageViaADB = { [weak self] packageName in
            self?.adb.launchApp(packageName: packageName)
        }

        windows.onClosePackageViaADB = { [weak self] packageName in
            self?.adb.forceStopApp(packageName: packageName)
        }

        mux.register(channel: .control) { [weak self] frame in
            Task { @MainActor [weak self] in
                self?.handleControlFrame(frame)
            }
        }

        adbInstaller.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        adb.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        windows.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        notifications.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        camera.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        remoteInput.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        deck.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        macDisplay.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        adb.$muxState
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self else { return }
                if state == .connected {
                    self.sendHello()
                    self.windows.requestAppCatalog()
                    self.deck.syncDeckStateToAndroid()
                    self.macDisplay.syncStateToAndroid()
                } else if state == .disconnected {
                    Task { @MainActor [weak self] in
                        await self?.macDisplay.stop()
                    }
                }
            }
            .store(in: &cancellables)

        adb.$backendRttMs
            .sink { [weak self] ms in
                if let ms { self?.rttMs = ms }
            }
            .store(in: &cancellables)

        if adbInstaller.isInstalled {
            adb.startDiscovery()
        }
        notifications.requestAuthorization()
    }

    public func shutdown() {
        macDisplay.shutdownSync()
        adb.shutdown()
    }

    public func installADBAndStart() async {
        let installed = await adbInstaller.installAndConfigure()
        if installed {
            adb.startDiscovery()
        }
    }

    private func sendHello() {
        let hello = HelloMessage(
            deviceName: Host.current().localizedName ?? "Mac",
            os: "macos",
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
                windows.requestAppCatalog()
                deck.syncDeckStateToAndroid()
                macDisplay.syncStateToAndroid()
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
        case .appCatalogResponse, .foregroundApp:
            windows.handleControlFrame(frame)
        case .cameraState:
            camera.handleControlFrame(frame)
        case .deckAction:
            deck.handleControlFrame(frame)
        case .macDisplayStart, .macDisplayStop, .macDisplayKeyframe:
            macDisplay.handleControlFrame(frame)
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
