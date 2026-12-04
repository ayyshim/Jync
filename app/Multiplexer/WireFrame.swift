import Foundation

/// Logical channel identifiers carried over Jync's single multiplexed ADB tunnel.
public enum ChannelID: UInt8, Sendable, CaseIterable {
    case control = 0x01
    case screenVideo = 0x02
    case cameraVideo = 0x03
    case notifications = 0x04
    case input = 0x05
    case macDisplayVideo = 0x06
}

/// Errors produced while parsing framed packets from a byte stream.
public enum WireFrameError: Error, Equatable, Sendable {
    case invalidMagic(UInt8, UInt8)
    case unknownChannel(UInt8)
    case payloadTooLarge(UInt32)
}

/// A single multiplexed packet with a 12-byte big-endian binary header.
///
/// Header format:
/// - `0..1`: ASCII `"JY"` (`0x4A`, `0x59`)
/// - `2`: `ChannelID` (`UInt8`)
/// - `3`: channel-specific message opcode (`UInt8`)
/// - `4..7`: payload length (`UInt32`, big-endian)
/// - `8..11`: sequence number (`UInt32`, big-endian)
public struct WireFrame: Equatable, Sendable {
    public static let magic0: UInt8 = 0x4A // 'J'
    public static let magic1: UInt8 = 0x59 // 'Y'
    public static let headerSize: Int = 12
    public static let maxPayloadLength: UInt32 = 16 * 1024 * 1024

    public let channel: ChannelID
    public let type: UInt8
    public let sequence: UInt32
    public let payload: Data

    public init(channel: ChannelID, type: UInt8, sequence: UInt32 = 0, payload: Data = Data()) {
        self.channel = channel
        self.type = type
        self.sequence = sequence
        self.payload = payload
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.headerSize + payload.count)
        out.append(Self.magic0)
        out.append(Self.magic1)
        out.append(channel.rawValue)
        out.append(type)

        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }

        var seq = sequence.bigEndian
        withUnsafeBytes(of: &seq) { out.append(contentsOf: $0) }

        out.append(payload)
        return out
    }
}

/// Incremental stream decoder that handles fragmented reads and coalesced frames.
public struct WireFrameParser: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    /// Extracts all complete frames currently available in the buffer.
    public mutating func nextFrames() throws -> [WireFrame] {
        var frames: [WireFrame] = []
        while buffer.count >= WireFrame.headerSize {
            let start = buffer.startIndex
            let m0 = buffer[start]
            let m1 = buffer[start + 1]
            guard m0 == WireFrame.magic0, m1 == WireFrame.magic1 else {
                buffer.removeAll(keepingCapacity: false)
                throw WireFrameError.invalidMagic(m0, m1)
            }

            let rawChannel = buffer[start + 2]
            guard let channel = ChannelID(rawValue: rawChannel) else {
                buffer.removeAll(keepingCapacity: false)
                throw WireFrameError.unknownChannel(rawChannel)
            }

            let msgType = buffer[start + 3]
            let payloadLen = readUInt32BE(at: start + 4)
            guard payloadLen <= WireFrame.maxPayloadLength else {
                buffer.removeAll(keepingCapacity: false)
                throw WireFrameError.payloadTooLarge(payloadLen)
            }

            let totalSize = WireFrame.headerSize + Int(payloadLen)
            guard buffer.count >= totalSize else {
                break
            }

            let seq = readUInt32BE(at: start + 8)
            let payloadStart = start + WireFrame.headerSize
            let payloadEnd = start + totalSize
            let payload = Data(buffer[payloadStart..<payloadEnd])

            buffer.removeFirst(totalSize)
            frames.append(WireFrame(channel: channel, type: msgType, sequence: seq, payload: payload))
        }
        return frames
    }

    private func readUInt32BE(at index: Data.Index) -> UInt32 {
        let b0 = UInt32(buffer[index]) << 24
        let b1 = UInt32(buffer[index + 1]) << 16
        let b2 = UInt32(buffer[index + 2]) << 8
        let b3 = UInt32(buffer[index + 3])
        return b0 | b1 | b2 | b3
    }
}
