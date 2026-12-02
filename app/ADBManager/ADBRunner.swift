import Foundation

public enum ADBError: Error, LocalizedError, Sendable {
    case binaryNotFound
    case commandFailed(arguments: [String], code: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Could not locate the `adb` binary. Install Android Platform-Tools or set ANDROID_HOME."
        case let .commandFailed(arguments, code, stderr):
            return "adb \(arguments.joined(separator: " ")) failed (exit \(code)): \(stderr)"
        }
    }
}

/// Thin async wrapper around the local `adb` CLI for pairing, connecting, and port tunneling.
public struct ADBRunner: Sendable {
    public let explicitPath: String?

    public init(adbPath: String? = nil) {
        self.explicitPath = adbPath
    }

    public func resolveExecutable() throws -> URL {
        let fm = FileManager.default
        var candidates: [String] = []
        if let explicitPath, !explicitPath.isEmpty {
            candidates.append(explicitPath)
        }
        let env = ProcessInfo.processInfo.environment
        if let androidHome = env["ANDROID_HOME"] {
            candidates.append("\(androidHome)/platform-tools/adb")
        }
        if let sdkRoot = env["ANDROID_SDK_ROOT"] {
            candidates.append("\(sdkRoot)/platform-tools/adb")
        }
        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append(contentsOf: [
            "\(home)/Library/Application Support/Jync/platform-tools/adb",
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/usr/bin/adb"
        ])

        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        throw ADBError.binaryNotFound
    }

    @discardableResult
    public func run(_ arguments: [String]) async throws -> String {
        let exe = try resolveExecutable()
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = exe
            process.arguments = arguments

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            process.terminationHandler = { proc in
                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let outStr = String(data: outData, encoding: .utf8) ?? ""
                let errStr = String(data: errData, encoding: .utf8) ?? ""

                if proc.terminationStatus == 0 {
                    continuation.resume(returning: outStr.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    let message = errStr.isEmpty ? outStr : errStr
                    continuation.resume(
                        throwing: ADBError.commandFailed(
                            arguments: arguments,
                            code: proc.terminationStatus,
                            stderr: message.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    )
                }
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    public func pair(host: String, port: Int, code: String) async throws -> String {
        try await run(["pair", "\(host):\(port)", code])
    }

    public func connect(host: String, port: Int) async throws -> String {
        try await run(["connect", "\(host):\(port)"])
    }

    public func disconnect(serial: String) async throws {
        _ = try await run(["disconnect", serial])
    }

    public func devices() async throws -> [ADBDevice] {
        let output = try await run(["devices", "-l"])
        return ADBDeviceParser.parse(output: output)
    }

    /// Queries `adb mdns services` as a fallback alongside Bonjour discovery.
    public func mdnsServices() async throws -> [ADBDiscoveredService] {
        let output = try await run(["mdns", "services"])
        var results: [ADBDiscoveredService] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("List of") { continue }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 3 else { continue }
            let name = parts[0]
            let rawType = parts[1]
            let addrParts = parts[2].split(separator: ":")
            guard addrParts.count == 2, let port = Int(addrParts[1]) else { continue }
            let kind: ADBServiceKind = rawType.contains("pairing") ? .pairing : .connect
            results.append(
                ADBDiscoveredService(name: name, kind: kind, host: String(addrParts[0]), port: port)
            )
        }
        return results
    }

    public func forward(
        serial: String,
        localPort: UInt16 = 27183,
        remoteAbstract: String = "jync_mux"
    ) async throws {
        _ = try await run([
            "-s", serial,
            "forward",
            "tcp:\(localPort)",
            "localabstract:\(remoteAbstract)"
        ])
    }

    public func reverse(
        serial: String,
        remotePort: UInt16 = 27184,
        localPort: UInt16 = 27184
    ) async throws {
        _ = try await run([
            "-s", serial,
            "reverse",
            "tcp:\(remotePort)",
            "tcp:\(localPort)"
        ])
    }

    public func removeForward(serial: String, localPort: UInt16 = 27183) async throws {
        _ = try await run(["-s", serial, "forward", "--remove", "tcp:\(localPort)"])
    }

    public func launchApp(serial: String, packageName: String) async throws {
        // Wake the device display if asleep before launching the target activity.
        _ = try? await run(["-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"])
        _ = try await run([
            "-s", serial,
            "shell", "monkey", "-p", packageName,
            "-c", "android.intent.category.LAUNCHER", "1"
        ])
    }

    public func forceStopApp(serial: String, packageName: String) async throws {
        _ = try await run(["-s", serial, "shell", "am", "force-stop", packageName])
    }
}
