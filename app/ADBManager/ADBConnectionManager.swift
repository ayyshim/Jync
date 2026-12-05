import Foundation
import AppKit
import Combine
import Multiplexer

public struct JyncUpdateStatus: Codable, Equatable, Sendable {
    public let repo: String?
    public let currentVersion: String
    public let latestVersion: String?
    public let updateAvailable: Bool
    public let releaseUrl: String?
    public let desktopAssetName: String?
    public let androidAssetName: String?
    public let androidAbi: String?
    public let androidConnected: Bool
    public let inProgress: Bool
    public let stage: String
    public let message: String?
    public let error: String?
}

/// High-level connection lifecycle manager.
///
/// Primary mode: supervises the local Go `jyncd` backend daemon (`http://127.0.0.1:27186`,
/// Direct LAN UDP `:27185`, ADB tunnel `:27183`) so ADB orchestration and split LAN/ADB
/// transports run off the Swift UI process.
/// Fallback mode: runs local `ADBRunner` directly if the `jyncd` binary is unavailable.
@MainActor
public final class ADBConnectionManager: ObservableObject {
    @Published public private(set) var discoveredServices: [ADBDiscoveredService] = []
    @Published public private(set) var devices: [ADBDevice] = []
    @Published public private(set) var knownDevices: [BackendKnownDevice] = []
    @Published public private(set) var activeDevice: ADBDevice?
    @Published public private(set) var muxState: MultiplexerState = .disconnected
    @Published public private(set) var lastLogMessage: String = "Idle"
    @Published public private(set) var isBackendRunning: Bool = false
    @Published public private(set) var transportMode: String = "disconnected" // "direct_lan", "adb_tunnel", "disconnected"
    @Published public private(set) var backendRttMs: Int?
    @Published public private(set) var updateStatus: JyncUpdateStatus?

    public let localMuxPort: UInt16
    public let reverseFallbackPort: UInt16
    public let runner: ADBRunner
    public let multiplexer: ChannelMultiplexer
    public let backend: JyncBackendClient

    private let discovery = ADBDiscovery()
    private var bonjourServices: [ADBDiscoveredService] = []
    private var adbMdnsServices: [ADBDiscoveredService] = []
    private var reconnectTask: Task<Void, Never>?
    private var statusPollTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var autoConnectEnabled: Bool = true
    private var isEstablishingTunnel: Bool = false
    private var wsTransportConnected: Bool = false

    public init(
        adbPath: String? = nil,
        localMuxPort: UInt16 = 27183,
        reverseFallbackPort: UInt16 = 27184,
        multiplexer: ChannelMultiplexer = ChannelMultiplexer()
    ) {
        self.runner = ADBRunner(adbPath: adbPath)
        self.localMuxPort = localMuxPort
        self.reverseFallbackPort = reverseFallbackPort
        self.multiplexer = multiplexer
        self.backend = JyncBackendClient(port: 27186)

        multiplexer.onStateChange { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.wsTransportConnected = (newState == .connected)

                if self.isBackendRunning {
                    // In Go jyncd mode, muxState tracks end-to-end Android reachability
                    // (both /ws/mac AND Android linked to jyncd).
                    if newState != .connected {
                        self.muxState = .disconnected
                        if self.autoConnectEnabled {
                            self.scheduleBackendWSReconnect()
                        }
                    } else if let snap = self.backend.status,
                              snap.adbConnected || snap.lanWsConnected || snap.lanUdpActive {
                        self.muxState = .connected
                    }
                    return
                }

                // Direct Swift ADB fallback mode
                let previous = self.muxState
                self.muxState = newState
                switch newState {
                case .connected:
                    self.reconnectTask?.cancel()
                    self.transportMode = "adb_tunnel"
                    if let dev = self.activeDevice {
                        self.lastLogMessage = "Connected to \(dev.displayName) via 127.0.0.1:\(self.localMuxPort)"
                    }
                case .failed(let reason):
                    self.transportMode = "disconnected"
                    self.lastLogMessage = "Tunnel interrupted: \(reason)"
                    if self.autoConnectEnabled {
                        self.scheduleAutoReconnect()
                    }
                case .disconnected:
                    self.transportMode = "disconnected"
                    if self.autoConnectEnabled && previous != .disconnected {
                        self.lastLogMessage = "Waiting for Android Companion…"
                        self.scheduleAutoReconnect()
                    }
                case .connecting:
                    break
                }
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.autoConnectEnabled else { return }
                self.lastLogMessage = "macOS woke from sleep — verifying connection"
                if self.isBackendRunning {
                    await self.pollBackendStatusOnce()
                } else {
                    self.scheduleAutoReconnect()
                }
            }
        }
    }

    deinit {
        discovery.stop()
        reconnectTask?.cancel()
        statusPollTask?.cancel()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    public func shutdown() {
        statusPollTask?.cancel()
        reconnectTask?.cancel()
        multiplexer.disconnect()
        backend.shutdown()
    }

    public func startDiscovery() {
        autoConnectEnabled = true
        discovery.start { [weak self] services in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.bonjourServices = services
                self.mergeDiscoveredServices()
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let daemonReady = await self.backend.ensureStarted()
            self.isBackendRunning = daemonReady
            if daemonReady {
                self.lastLogMessage = "jyncd active (:27186 WS / :27185 UDP)"
                self.multiplexer.connectWebSocket(url: self.backend.wsMacURL)
                self.startBackendStatusLoop()
                await self.refreshDevices(autoConnect: true)
            } else {
                await self.refreshDevices(autoConnect: true)
            }
        }
    }

    public func stopDiscovery() {
        discovery.stop()
    }

    public func refreshDevices(autoConnect: Bool = true) async {
        if isBackendRunning {
            do {
                let res = try await backend.fetchDevices()
                self.devices = res.devices.map { $0.toADBDevice() }
                self.adbMdnsServices = res.services.map { $0.toADBService() }
                if let known = res.knownDevices {
                    self.knownDevices = known
                }
                self.mergeDiscoveredServices()
                await pollBackendStatusOnce()
                if autoConnect && autoConnectEnabled && muxState != .connected {
                    if let dev = pickPreferredOnlineDevice(from: self.devices) {
                        try? await establishTunnel(for: dev)
                    }
                }
                return
            } catch {
                self.lastLogMessage = error.localizedDescription
            }
        }

        // Local Swift ADB fallback
        do {
            let list = try await runner.devices()
            self.devices = list
            if let mdns = try? await runner.mdnsServices() {
                self.adbMdnsServices = mdns
                self.mergeDiscoveredServices()
            }

            let preferredOnline = pickPreferredOnlineDevice(from: list)
            if let device = preferredOnline {
                if activeDevice == nil {
                    activeDevice = device
                }
                if autoConnect && autoConnectEnabled && muxState != .connected && muxState != .connecting {
                    try? await establishTunnel(for: device)
                }
            } else if autoConnect && autoConnectEnabled && muxState != .connected {
                if let connectSvc = discoveredServices.first(where: { $0.kind == .connect }) {
                    try? await connectAndEstablishTunnel(host: connectSvc.host, port: connectSvc.port)
                }
            }
        } catch {
            self.lastLogMessage = error.localizedDescription
        }
    }

    public func forgetKnownDevice(serial: String) async {
        if isBackendRunning, let updated = await backend.forgetKnownDevice(serial: serial) {
            self.knownDevices = updated
        } else {
            self.knownDevices.removeAll { $0.serial == serial }
        }
    }

    public func connectKnownDevice(_ known: BackendKnownDevice) async throws {
        autoConnectEnabled = true
        if let host = known.lastHost, !host.isEmpty, let port = known.lastPort, port > 0 {
            try await connectAndEstablishTunnel(host: host, port: port)
            return
        }
        if isBackendRunning {
            try await backend.connect(serial: known.serial)
            await pollBackendStatusOnce()
            return
        }
        let dev = ADBDevice(serial: known.serial, state: "device", model: known.model)
        try await establishTunnel(for: dev)
    }

    public func pair(host: String, port: Int, code: String) async throws -> String {
        lastLogMessage = "Pairing with \(host):\(port)…"
        if isBackendRunning {
            let output = try await backend.pair(host: host, port: port, code: code)
            lastLogMessage = output
            await refreshDevices(autoConnect: true)
            return output
        }
        let output = try await runner.pair(host: host, port: port, code: code)
        lastLogMessage = output
        await refreshDevices(autoConnect: true)
        return output
    }

    public func connectAndEstablishTunnel(host: String, port: Int) async throws {
        autoConnectEnabled = true
        lastLogMessage = "Connecting to \(host):\(port)…"
        if isBackendRunning {
            try await backend.connect(host: host, port: port)
            if !wsTransportConnected {
                multiplexer.connectWebSocket(url: backend.wsMacURL)
            }
            await pollBackendStatusOnce()
            return
        }

        let result = try await runner.connect(host: host, port: port)
        lastLogMessage = result
        let list = try await runner.devices()
        self.devices = list

        let serial = "\(host):\(port)"
        let matched = list.first(where: { $0.serial == serial && $0.isOnline })
            ?? pickPreferredOnlineDevice(from: list)
        guard let device = matched else {
            throw ADBError.commandFailed(arguments: ["connect", serial], code: 1, stderr: "Device not online")
        }
        try await establishTunnel(for: device)
    }

    public func establishTunnel(for device: ADBDevice) async throws {
        guard !isEstablishingTunnel else { return }
        isEstablishingTunnel = true
        defer { isEstablishingTunnel = false }

        autoConnectEnabled = true
        activeDevice = device

        if isBackendRunning {
            try await backend.connect(serial: device.serial)
            if !wsTransportConnected {
                multiplexer.connectWebSocket(url: backend.wsMacURL)
            }
            await pollBackendStatusOnce()
            return
        }

        try await runner.forward(serial: device.serial, localPort: localMuxPort, remoteAbstract: "jync_mux")
        try? await runner.reverse(serial: device.serial, remotePort: reverseFallbackPort, localPort: reverseFallbackPort)
        lastLogMessage = "Loopback tunnel active on 127.0.0.1:\(localMuxPort) (\(device.displayName))"
        multiplexer.connect(host: "127.0.0.1", port: localMuxPort)
    }

    public func disconnect() {
        autoConnectEnabled = false
        reconnectTask?.cancel()
        if isBackendRunning {
            Task { await backend.disconnect() }
            muxState = .disconnected
            transportMode = "disconnected"
            backendRttMs = nil
            lastLogMessage = "Disconnected"
            return
        }
        multiplexer.disconnect()
        lastLogMessage = "Disconnected"
    }

    public func launchApp(packageName: String) {
        if isBackendRunning {
            Task { await backend.launchApp(packageName: packageName) }
            return
        }
        guard let serial = activeDevice?.serial else { return }
        let r = runner
        Task { _ = try? await r.launchApp(serial: serial, packageName: packageName) }
    }

    public func forceStopApp(packageName: String) {
        if isBackendRunning {
            Task { await backend.forceStopApp(packageName: packageName) }
            return
        }
        guard let serial = activeDevice?.serial else { return }
        let r = runner
        Task { _ = try? await r.forceStopApp(serial: serial, packageName: packageName) }
    }

    // MARK: - Go jyncd Status Polling

    private func startBackendStatusLoop() {
        statusPollTask?.cancel()
        statusPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollBackendStatusOnce()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    private func pollBackendStatusOnce() async {
        guard let snap = await backend.fetchStatus() else {
            if isBackendRunning { isBackendRunning = false }
            return
        }
        if !isBackendRunning { isBackendRunning = true }
        if transportMode != snap.transportMode { transportMode = snap.transportMode }
        let nextRtt: Int? = snap.rttMs >= 0 ? snap.rttMs : nil
        if backendRttMs != nextRtt { backendRttMs = nextRtt }
        if let dev = snap.activeDevice {
            let converted = dev.toADBDevice()
            if activeDevice != converted { activeDevice = converted }
        }
        if lastLogMessage != snap.lastMessage { lastLogMessage = snap.lastMessage }

        let androidLinked = snap.adbConnected || snap.lanWsConnected || snap.lanUdpActive
        if androidLinked {
            if !wsTransportConnected {
                multiplexer.connectWebSocket(url: backend.wsMacURL)
            } else if muxState != .connected {
                muxState = .connected
            }
        } else if muxState != .disconnected {
            muxState = .disconnected
        }
    }

    private func scheduleBackendWSReconnect() {
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.isBackendRunning, self.autoConnectEnabled, !self.wsTransportConnected else { return }
            self.multiplexer.connectWebSocket(url: self.backend.wsMacURL)
        }
    }

    /// Re-resolves wireless debugging endpoints in local Swift ADB fallback mode.
    public func scheduleAutoReconnect() {
        guard autoConnectEnabled else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            let delays: [UInt64] = [2, 3, 5, 8, 12]
            var attempt = 0
            while !Task.isCancelled && self.autoConnectEnabled && self.muxState != .connected {
                let seconds = delays[min(attempt, delays.count - 1)]
                attempt += 1
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                if Task.isCancelled || !self.autoConnectEnabled || self.muxState == .connected { return }
                await self.refreshDevices(autoConnect: true)
            }
        }
    }

    public func checkForUpdates() async {
        guard let url = URL(string: "http://127.0.0.1:27186/api/update/check") else { return }
        if let (data, _) = try? await URLSession.shared.data(from: url),
           let decoded = try? JSONDecoder().decode(JyncUpdateStatus.self, from: data) {
            updateStatus = decoded
        }
    }

    public func refreshUpdateStatus() async {
        guard let url = URL(string: "http://127.0.0.1:27186/api/update/status") else { return }
        if let (data, _) = try? await URLSession.shared.data(from: url),
           let decoded = try? JSONDecoder().decode(JyncUpdateStatus.self, from: data) {
            updateStatus = decoded
        }
    }

    public func applyUpdate(target: String = "both") async {
        guard let url = URL(string: "http://127.0.0.1:27186/api/update/apply") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["target": target])
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let decoded = try? JSONDecoder().decode(JyncUpdateStatus.self, from: data) {
            updateStatus = decoded
        }
        // Poll live progress while updating
        for _ in 0..<90 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await refreshUpdateStatus()
            if updateStatus?.inProgress != true {
                break
            }
        }
    }

    private func pickPreferredOnlineDevice(from list: [ADBDevice]) -> ADBDevice? {
        let online = list.filter(\.isOnline)
        return online.first(where: { !$0.serial.contains("._adb-tls-") }) ?? online.first
    }

    private func mergeDiscoveredServices() {
        var byAddress: [String: ADBDiscoveredService] = [:]
        for item in adbMdnsServices {
            byAddress["\(item.kind.rawValue)::\(item.address)"] = item
        }
        for item in bonjourServices {
            byAddress["\(item.kind.rawValue)::\(item.address)"] = item
        }
        discoveredServices = byAddress.values.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .connect }
            return lhs.address < rhs.address
        }
    }
}
