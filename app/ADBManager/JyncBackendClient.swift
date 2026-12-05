import Foundation
import AppKit

public struct BackendStatusSnapshot: Codable, Equatable, Sendable {
    public let adbInstalled: Bool
    public let adbPath: String?
    public let activeDevice: BackendDevice?
    public let adbConnected: Bool
    public let lanWsConnected: Bool
    public let lanUdpActive: Bool
    public let macConnected: Bool
    public let transportMode: String
    public let rttMs: Int
    public let lanHosts: [String]?
    public let wsPort: Int
    public let udpPort: Int
    public let lastMessage: String
    public let udpPacketCount: UInt64
}

public struct BackendDevice: Codable, Equatable, Sendable {
    public let serial: String
    public let state: String
    public let model: String?
    public let product: String?
    public let displayName: String
    public let isOnline: Bool

    public func toADBDevice() -> ADBDevice {
        ADBDevice(
            serial: serial,
            state: state,
            model: model,
            product: product,
            transportID: nil
        )
    }
}

public struct BackendDiscoveredService: Codable, Equatable, Sendable {
    public let name: String
    public let kind: String
    public let host: String
    public let port: Int

    public func toADBService() -> ADBDiscoveredService {
        ADBDiscoveredService(
            name: name,
            kind: kind == "pairing" ? .pairing : .connect,
            host: host,
            port: port
        )
    }
}

public struct BackendKnownDevice: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: String { serial }
    public let serial: String
    public let model: String?
    public let displayName: String
    public let lastHost: String?
    public let lastPort: Int?
    public let lastSeenMs: Int64
    public let transportMode: String?
}

public struct BackendDevicesResponse: Codable, Sendable {
    public let adbInstalled: Bool
    public let adbPath: String?
    public let devices: [BackendDevice]
    public let services: [BackendDiscoveredService]
    public let knownDevices: [BackendKnownDevice]?
}

/// Supervises the local Go `jyncd` daemon (`http://127.0.0.1:27186`, Direct LAN UDP `:27185`)
/// and provides typed async REST calls so ADB & network heavy lifting stays inside Go.
@MainActor
public final class JyncBackendClient: ObservableObject {
    public let baseURL: URL
    public let wsMacURL: URL

    @Published public private(set) var isDaemonRunning: Bool = false
    @Published public private(set) var status: BackendStatusSnapshot?

    private var managedProcess: Process?
    private let session: URLSession

    public init(port: Int = 27186) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.wsMacURL = URL(string: "ws://127.0.0.1:\(port)/ws/mac")!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: cfg)
    }

    public func ensureStarted() async -> Bool {
        if await checkHealth() {
            isDaemonRunning = true
            return true
        }

        guard let binaryURL = locateDaemonBinary() else {
            isDaemonRunning = false
            return false
        }

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = ["-http", "0.0.0.0:27186", "-udp", "0.0.0.0:27185", "-adb-port", "27183"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            managedProcess = proc
        } catch {
            isDaemonRunning = false
            return false
        }

        // Wait up to 2.5s for jyncd HTTP server to bind
        for _ in 0..<25 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if await checkHealth() {
                isDaemonRunning = true
                return true
            }
        }
        isDaemonRunning = false
        return false
    }

    public func shutdown() {
        if let proc = managedProcess, proc.isRunning {
            proc.terminate()
        }
        managedProcess = nil
        isDaemonRunning = false
    }

    public func checkHealth() async -> Bool {
        let url = baseURL.appendingPathComponent("api/health")
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.2
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    @discardableResult
    public func fetchStatus() async -> BackendStatusSnapshot? {
        let url = baseURL.appendingPathComponent("api/status")
        do {
            let (data, resp) = try await session.data(from: url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let snap = try JSONDecoder().decode(BackendStatusSnapshot.self, from: data)
            self.status = snap
            self.isDaemonRunning = true
            return snap
        } catch {
            self.isDaemonRunning = false
            return nil
        }
    }

    public func fetchDevices() async throws -> BackendDevicesResponse {
        let url = baseURL.appendingPathComponent("api/devices")
        let (data, _) = try await session.data(from: url)
        return try JSONDecoder().decode(BackendDevicesResponse.self, from: data)
    }

    public func pair(host: String, port: Int, code: String) async throws -> String {
        let body: [String: Any] = ["host": host, "port": port, "code": code]
        let (data, resp) = try await postJSON("api/adb/pair", body: body)
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if (resp as? HTTPURLResponse)?.statusCode != 200 {
            throw NSError(domain: "JyncBackend", code: 1, userInfo: [
                NSLocalizedDescriptionKey: (obj["error"] as? String) ?? "Pairing failed"
            ])
        }
        return (obj["output"] as? String) ?? "Paired successfully"
    }

    public func connect(host: String? = nil, port: Int? = nil, serial: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let host { body["host"] = host }
        if let port { body["port"] = port }
        if let serial { body["serial"] = serial }
        let (data, resp) = try await postJSON("api/adb/connect", body: body)
        if (resp as? HTTPURLResponse)?.statusCode != 200 {
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            throw NSError(domain: "JyncBackend", code: 2, userInfo: [
                NSLocalizedDescriptionKey: (obj["error"] as? String) ?? "Connect failed"
            ])
        }
    }

    public func disconnect() async {
        _ = try? await postJSON("api/adb/disconnect", body: [:])
    }

    public func forgetKnownDevice(serial: String) async -> [BackendKnownDevice]? {
        guard let (data, resp) = try? await postJSON("api/devices/forget", body: ["serial": serial]),
              (resp as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        struct ForgetResp: Codable { let knownDevices: [BackendKnownDevice]? }
        return (try? JSONDecoder().decode(ForgetResp.self, from: data))?.knownDevices
    }

    public func launchApp(packageName: String) async {
        _ = try? await postJSON("api/apps/launch", body: ["packageName": packageName])
    }

    public func forceStopApp(packageName: String) async {
        _ = try? await postJSON("api/apps/stop", body: ["packageName": packageName])
    }

    private func postJSON(_ path: String, body: [String: Any]) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await session.data(for: req)
    }

    private func locateDaemonBinary() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let resURL = Bundle.main.url(forResource: "jyncd", withExtension: nil) {
            candidates.append(resURL)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/jyncd"))
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/jyncd"))

        // Dev fallback relative to repo root
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("server/bin/jyncd"))
        candidates.append(cwd.appendingPathComponent("../server/bin/jyncd"))

        for url in candidates where fm.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }
}
