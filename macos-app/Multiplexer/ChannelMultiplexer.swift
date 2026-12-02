import Foundation
import Network

/// Connection lifecycle state for the multiplexed loopback socket.
public enum MultiplexerState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case failed(String)
}

/// Manages a single TCP loopback connection to the ADB-forwarded Android companion
/// and routes framed binary + JSON packets to per-channel handlers.
public final class ChannelMultiplexer: @unchecked Sendable {
    public typealias FrameHandler = @Sendable (WireFrame) -> Void
    public typealias StateHandler = @Sendable (MultiplexerState) -> Void

    private let queue = DispatchQueue(label: "dev.jync.multiplexer", qos: .userInteractive)
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    private var connection: NWConnection?
    private var parser = WireFrameParser()
    private var sequences: [ChannelID: UInt32] = [:]
    private var handlers: [ChannelID: FrameHandler] = [:]
    private var stateHandler: StateHandler?
    private var pingTimer: DispatchSourceTimer?

    public private(set) var state: MultiplexerState = .disconnected {
        didSet {
            let current = state
            stateHandler?(current)
        }
    }

    public init() {}

    public func onStateChange(_ handler: @escaping StateHandler) {
        queue.async {
            self.stateHandler = handler
        }
    }

    public func register(channel: ChannelID, handler: @escaping FrameHandler) {
        queue.async {
            self.handlers[channel] = handler
        }
    }

    /// Connects to the local loopback endpoint established via `adb forward tcp:<port> localabstract:jync_mux`.
    public func connect(host: String = "127.0.0.1", port: UInt16 = 27183) {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownLocked()
            self.state = .connecting

            let nwHost = NWEndpoint.Host(host)
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                self.state = .failed("Invalid port \(port)")
                return
            }

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)

            let conn = NWConnection(host: nwHost, port: nwPort, using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.state = .connected
                    self.startHeartbeatLocked()
                    self.receiveLoopLocked(conn)
                case .failed(let err):
                    self.stopHeartbeatLocked()
                    self.state = .failed(err.localizedDescription)
                case .cancelled:
                    self.stopHeartbeatLocked()
                    self.state = .disconnected
                default:
                    break
                }
            }

            conn.start(queue: self.queue)
        }
    }

    public func disconnect() {
        queue.async {
            self.teardownLocked()
            self.state = .disconnected
        }
    }

    public func send(channel: ChannelID, type: UInt8, payload: Data = Data()) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let conn = self.connection, self.state == .connected else { return }
            let nextSeq = (self.sequences[channel] ?? 0) &+ 1
            self.sequences[channel] = nextSeq

            let frame = WireFrame(channel: channel, type: type, sequence: nextSeq, payload: payload)
            let bytes = frame.encode()
            conn.send(content: bytes, completion: .contentProcessed { [weak self] error in
                if let error {
                    self?.state = .failed(error.localizedDescription)
                }
            })
        }
    }

    public func sendJSON<T: Encodable>(_ value: T, channel: ChannelID, type: UInt8) {
        guard let data = try? jsonEncoder.encode(value) else { return }
        send(channel: channel, type: type, payload: data)
    }

    public func decodeJSON<T: Decodable>(_ type: T.Type, from frame: WireFrame) -> T? {
        try? jsonDecoder.decode(type, from: frame.payload)
    }

    // MARK: - Internal Queue-Isolated Helpers

    private func receiveLoopLocked(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let data = content, !data.isEmpty {
                self.parser.append(data)
                do {
                    let frames = try self.parser.nextFrames()
                    for frame in frames {
                        self.handlers[frame.channel]?(frame)
                    }
                } catch {
                    self.teardownLocked()
                    self.state = .failed("Framing error: \(error)")
                    return
                }
            }

            if let error {
                self.teardownLocked()
                self.state = .failed(error.localizedDescription)
                return
            }

            if isComplete {
                self.teardownLocked()
                self.state = .disconnected
                return
            }

            self.receiveLoopLocked(conn)
        }
    }

    private func startHeartbeatLocked() {
        stopHeartbeatLocked()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.state == .connected else { return }
            self.sendJSON(PingPongMessage(), channel: .control, type: ControlOpcode.ping.rawValue)
        }
        timer.resume()
        pingTimer = timer
    }

    private func stopHeartbeatLocked() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    private func teardownLocked() {
        stopHeartbeatLocked()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        parser.reset()
    }
}
