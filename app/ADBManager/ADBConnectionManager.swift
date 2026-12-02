import Foundation
import AppKit
import Combine
import Multiplexer

/// High-level wireless ADB lifecycle manager handling mDNS discovery, pairing,
/// loopback tunnel orchestration, and automatic reconnection on sleep or port changes.
@MainActor
public final class ADBConnectionManager: ObservableObject {
    @Published public private(set) var discoveredServices: [ADBDiscoveredService] = []
    @Published public private(set) var devices: [ADBDevice] = []
    @Published public private(set) var activeDevice: ADBDevice?
    @Published public private(set) var muxState: MultiplexerState = .disconnected
    @Published public private(set) var lastLogMessage: String = "Idle"

    public let localMuxPort: UInt16
    public let reverseFallbackPort: UInt16
    public let runner: ADBRunner
    public let multiplexer: ChannelMultiplexer

    private let discovery = ADBDiscovery()
    private var bonjourServices: [ADBDiscoveredService] = []
    private var adbMdnsServices: [ADBDiscoveredService] = []
    private var reconnectTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var autoConnectEnabled: Bool = true
    private var isEstablishingTunnel: Bool = false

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

        multiplexer.onStateChange { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.muxState
                self.muxState = newState
                switch newState {
                case .connected:
                    self.reconnectTask?.cancel()
                    if let dev = self.activeDevice {
                        self.lastLogMessage = "Connected to \(dev.displayName) via 127.0.0.1:\(self.localMuxPort)"
                    }
                case .failed(let reason):
                    self.lastLogMessage = "Tunnel interrupted: \(reason)"
                    if self.autoConnectEnabled {
                        self.scheduleAutoReconnect()
                    }
                case .disconnected:
                    // Re-attempt automatically if the companion socket was not listening yet or closed.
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
                self.lastLogMessage = "macOS woke from sleep — verifying ADB tunnel"
                self.scheduleAutoReconnect()
            }
        }
    }

    deinit {
        discovery.stop()
        reconnectTask?.cancel()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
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
        Task {
            await refreshDevices(autoConnect: true)
        }
    }

    public func stopDiscovery() {
        discovery.stop()
    }

    public func refreshDevices(autoConnect: Bool = true) async {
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

    public func pair(host: String, port: Int, code: String) async throws -> String {
        lastLogMessage = "Pairing with \(host):\(port)…"
        let output = try await runner.pair(host: host, port: port, code: code)
        lastLogMessage = output
        await refreshDevices(autoConnect: true)
        return output
    }

    public func connectAndEstablishTunnel(host: String, port: Int) async throws {
        autoConnectEnabled = true
        lastLogMessage = "Connecting to \(host):\(port)…"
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
        try await runner.forward(serial: device.serial, localPort: localMuxPort, remoteAbstract: "jync_mux")
        try? await runner.reverse(serial: device.serial, remotePort: reverseFallbackPort, localPort: reverseFallbackPort)
        lastLogMessage = "Loopback tunnel active on 127.0.0.1:\(localMuxPort) (\(device.displayName))"
        multiplexer.connect(host: "127.0.0.1", port: localMuxPort)
    }

    public func disconnect() {
        autoConnectEnabled = false
        reconnectTask?.cancel()
        multiplexer.disconnect()
        lastLogMessage = "Disconnected"
    }

    /// Re-resolves wireless debugging endpoints after Doze/sleep port rotation or companion startup.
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

    private func pickPreferredOnlineDevice(from list: [ADBDevice]) -> ADBDevice? {
        let online = list.filter(\.isOnline)
        // Prefer explicit host:port or USB serial over mDNS service-name serials when both appear.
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
