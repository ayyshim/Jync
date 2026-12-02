import Foundation

public enum ADBServiceKind: String, Equatable, Sendable {
    case pairing = "_adb-tls-pairing._tcp."
    case connect = "_adb-tls-connect._tcp."
}

/// An Android 11+ Wireless Debugging endpoint discovered over mDNS / Bonjour.
public struct ADBDiscoveredService: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(kind.rawValue)::\(name)" }
    public let name: String
    public let kind: ADBServiceKind
    public let host: String
    public let port: Int

    public var address: String { "\(host):\(port)" }

    public init(name: String, kind: ADBServiceKind, host: String, port: Int) {
        self.name = name
        self.kind = kind
        self.host = host
        self.port = port
    }
}

/// A connected or known device reported by `adb devices -l`.
public struct ADBDevice: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { serial }
    public let serial: String
    public let state: String
    public let model: String?
    public let product: String?
    public let transportID: String?

    public var isOnline: Bool { state == "device" }
    public var displayName: String {
        (model ?? serial).replacingOccurrences(of: "_", with: " ")
    }

    public init(
        serial: String,
        state: String,
        model: String? = nil,
        product: String? = nil,
        transportID: String? = nil
    ) {
        self.serial = serial
        self.state = state
        self.model = model
        self.product = product
        self.transportID = transportID
    }
}

/// Parses `adb devices -l` stdout lines into structured `ADBDevice` values.
public enum ADBDeviceParser {
    public static func parse(output: String) -> [ADBDevice] {
        var devices: [ADBDevice] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }

            let serial = parts[0]
            let state = parts[1]
            var model: String?
            var product: String?
            var transportID: String?

            for token in parts.dropFirst(2) {
                if let value = token.splitPrefix("model:") {
                    model = value
                } else if let value = token.splitPrefix("product:") {
                    product = value
                } else if let value = token.splitPrefix("transport_id:") {
                    transportID = value
                }
            }

            devices.append(
                ADBDevice(
                    serial: serial,
                    state: state,
                    model: model,
                    product: product,
                    transportID: transportID
                )
            )
        }
        return devices
    }
}

private extension String {
    func splitPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}
