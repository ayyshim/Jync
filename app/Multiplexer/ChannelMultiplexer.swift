import Foundation
import Network

/// Connection lifecycle state for the multiplexed transport.
public enum MultiplexerState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case failed(String)
}

/// Manages the local transport to `jyncd` (`ws://127.0.0.1:27186/ws/mac`) or direct ADB loopback TCP
/// (`127.0.0.1:27183`) and routes framed binary + JSON packets to per-channel handlers.
public final class ChannelMultiplexer: @unchecked Sendable {
    public typealias FrameHandler = @Sendable (WireFrame) -> Void
    public typealias StateHandler = @Sendable (MultiplexerState) -> Void

    private let queue = DispatchQueue(label: "dev.jync.multiplexer", qos: .userInteractive)
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    private var connection: NWConnection?
    private var isWebSocketMode: Bool = false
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

    /// Connects to Go `jyncd` over native localhost WebSocket (`ws://127.0.0.1:27186/ws/mac`).
    public func connectWebSocket(url: URL = URL(string: "ws://127.0.0.1:27186/ws/mac")!) {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownLocked()
            self.isWebSocketMode = true
            self.state = .connecting

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true

            let wsOptions = NWProtocolWebSocket.Options()
            wsOptions.autoReplyPing = true
            wsOptions.maximumMessageSize = 20 * 1024 * 1024

            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

            let conn = NWConnection(to: .url(url), using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.state = .connected
                    self.receiveWebSocketLoopLocked(conn)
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

    /// Connects directly to the local ADB loopback endpoint (`adb forward tcp:<port> localabstract:jync_mux`).
    public func connect(host: String = "127.0.0.1", port: UInt16 = 27183) {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownLocked()
            self.isWebSocketMode = false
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
                    self.receiveTCPLoopLocked(conn)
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

            if self.isWebSocketMode {
                let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
                let ctx = NWConnection.ContentContext(identifier: "jync_frame", metadata: [meta])
                conn.send(content: bytes, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] error in
                    if let error {
                        self?.state = .failed(error.localizedDescription)
                    }
                })
            } else {
                conn.send(content: bytes, completion: .contentProcessed { [weak self] error in
                    if let error {
                        self?.state = .failed(error.localizedDescription)
                    }
                })
            }
        }
    }

    public func sendJSON<T: Encodable>(_ value: T, channel: ChannelID, type: UInt8) {
        guard let data = try? jsonEncoder.encode(value) else { return }
        send(channel: channel, type: type, payload: data)
    }

    public func decodeJSON<T: Decodable>(_ type: T.Type, from frame: WireFrame) -> T? {
        try? jsonDecoder.decode(type, from: frame.payload)
    }

    // MARK: - Receive Loops

    private func receiveWebSocketLoopLocked(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            if let data = content, data.count >= WireFrame.headerSize {
                // Zero-copy fast decode of single binary WireFrame per WS message
                let s = data.startIndex
                if data[s] == WireFrame.magic0,
                   data[s + 1] == WireFrame.magic1,
                   let ch = ChannelID(rawValue: data[s + 2]) {
                    let opcode = data[s + 3]
                    let length = (UInt32(data[s + 4]) << 24)
                        | (UInt32(data[s + 5]) << 16)
                        | (UInt32(data[s + 6]) << 8)
                        | UInt32(data[s + 7])
                    let seq = (UInt32(data[s + 8]) << 24)
                        | (UInt32(data[s + 9]) << 16)
                        | (UInt32(data[s + 10]) << 8)
                        | UInt32(data[s + 11])
                    let total = WireFrame.headerSize + Int(length)
                    if total <= data.count {
                        let payload = length > 0 ? data[(s + WireFrame.headerSize)..<(s + total)] : Data()
                        let frame = WireFrame(channel: ch, type: opcode, sequence: seq, payload: Data(payload))
                        self.handlers[ch]?(frame)
                    }
                }
            }

            if let error {
                self.teardownLocked()
                self.state = .failed(error.localizedDescription)
                return
            }

            if let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               wsMeta.opcode == .close {
                self.teardownLocked()
                self.state = .disconnected
                return
            }

            self.receiveWebSocketLoopLocked(conn)
        }
    }

    private func receiveTCPLoopLocked(_ conn: NWConnection) {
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

            self.receiveTCPLoopLocked(conn)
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
