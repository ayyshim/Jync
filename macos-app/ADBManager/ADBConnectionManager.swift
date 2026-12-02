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
    private var reconnectTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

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
                self.muxState = newState
                if case .failed(let reason) = newState {
                    self.lastLogMessage = "Tunnel interrupted: \(reason)"
                    self.scheduleAutoReconnect()
                }
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lastLogMessage = "macOS woke from sleep — verifying ADB tunnel"
                self?.scheduleAutoReconnect()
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
        discovery.start { [weak self] services in
            Task { @MainActor [weak self] in
                self?.discoveredServices = services
            }
        }
        Task { await refreshDevices() }
    }

    public func stopDiscovery() {
        discovery.stop()
    }

    public func refreshDevices() async {
        do {
            let list = try await runner.devices()
            self.devices = list
            if activeDevice == nil, let firstOnline = list.first(where: \.isOnline) {
                self.activeDevice = firstOnline
            }
        } catch {
            self.lastLogMessage = error.localizedDescription
        }
    }

    public func pair(host: String, port: Int, code: String) async throws -> String {
        lastLogMessage = "Pairing with \(host):\(port)…"
        let output = try await runner.pair(host: host, port: port, code: code)
        lastLogMessage = output
        await refreshDevices()
        return output
    }

    public func connectAndEstablishTunnel(host: String, port: Int) async throws {
        lastLogMessage = "Connecting to \(host):\(port)…"
        let result = try await runner.connect(host: host, port: port)
        lastLogMessage = result
        await refreshDevices()

        let serial = "\(host):\(port)"
        let matched = devices.first(where: { $0.serial == serial && $0.isOnline })
            ?? devices.first(where: \.isOnline)
        guard let device = matched else {
            throw ADBError.commandFailed(arguments: ["connect", serial], code: 1, stderr: "Device not online")
        }
        try await establishTunnel(for: device)
    }

    public func establishTunnel(for device: ADBDevice) async throws {
        activeDevice = device
        try await runner.forward(serial: device.serial, localPort: localMuxPort, remoteAbstract: "jync_mux")
        try? await runner.reverse(serial: device.serial, remotePort: reverseFallbackPort, localPort: reverseFallbackPort)
        lastLogMessage = "Loopback tunnel active on 127.0.0.1:\(localMuxPort)"
        multiplexer.connect(host: "127.0.0.1", port: localMuxPort)
    }

    public func disconnect() {
        reconnectTask?.cancel()
        multiplexer.disconnect()
        lastLogMessage = "Disconnected"
    }

    /// Re-resolves wireless debugging endpoints after Doze/sleep port rotation and restores tunnels.
    public func scheduleAutoReconnect() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            let delays: [UInt64] = [1, 2, 4, 8, 12]
            for seconds in delays {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                if Task.isCancelled || self.muxState == .connected { return }

                await self.refreshDevices()
                if let online = self.devices.first(where: \.isOnline) {
                    do {
                        try await self.establishTunnel(for: online)
                        return
                    } catch {
                        self.lastLogMessage = "Reconnect tunnel retry: \(error.localizedDescription)"
                    }
                } else if let connectService = self.discoveredServices.first(where: { $0.kind == .connect }) {
                    do {
                        try await self.connectAndEstablishTunnel(
                            host: connectService.host,
                            port: connectService.port
                        )
                        return
                    } catch {
                        self.lastLogMessage = "mDNS reconnect retry: \(error.localizedDescription)"
                    }
                }
            }
        }
    }
}
