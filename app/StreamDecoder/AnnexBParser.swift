import Foundation

/// Parsed NAL unit stripped of its Annex-B start code (`0x000001` or `0x00000001`).
public struct NALUnit: Equatable, Sendable {
    public let data: Data

    public init(data: Data) {
        self.data = data
    }

    /// H.264 NAL unit type (`nal_unit_type`, lower 5 bits of byte 0).
    public var h264Type: UInt8? {
        guard let first = data.first else { return nil }
        return first & 0x1F
    }

    /// H.265/HEVC NAL unit type (`nal_unit_type`, bits 1..6 of byte 0).
    public var h265Type: UInt8? {
        guard let first = data.first else { return nil }
        return (first >> 1) & 0x3F
    }
}

/// Splits Annex-B H.264/H.265 byte streams into NALUs and converts them into
/// 4-byte length-prefixed AVCC/HVCC payloads for Apple VideoToolbox.
public enum AnnexBParser {
    public static func splitNALUnits(_ annexB: Data) -> [NALUnit] {
        let bytes = [UInt8](annexB)
        let count = bytes.count
        guard count >= 4 else { return [] }

        var starts: [(startCodeIndex: Int, payloadIndex: Int)] = []
        var i = 0
        while i + 2 < count {
            if bytes[i] == 0x00 && bytes[i + 1] == 0x00 {
                if bytes[i + 2] == 0x01 {
                    starts.append((i, i + 3))
                    i += 3
                    continue
                } else if i + 3 < count && bytes[i + 2] == 0x00 && bytes[i + 3] == 0x01 {
                    starts.append((i, i + 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }

        guard !starts.isEmpty else {
            return [NALUnit(data: annexB)]
        }

        var units: [NALUnit] = []
        units.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let payloadStart = starts[idx].payloadIndex
            let payloadEnd = (idx + 1 < starts.count) ? starts[idx + 1].startCodeIndex : count
            if payloadEnd > payloadStart {
                units.append(NALUnit(data: Data(bytes[payloadStart..<payloadEnd])))
            }
        }
        return units
    }

    /// Packs non-parameter-set NAL units into AVCC/HVCC 4-byte big-endian length-prefixed format.
    public static func packLengthPrefixed(_ units: [NALUnit]) -> Data {
        var total = 0
        for unit in units { total += 4 + unit.data.count }

        var output = Data(capacity: total)
        for unit in units {
            var beLen = UInt32(unit.data.count).bigEndian
            withUnsafeBytes(of: &beLen) { output.append(contentsOf: $0) }
            output.append(unit.data)
        }
        return output
    }
}
