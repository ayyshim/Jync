import Foundation

/// Automatically downloads and configures official Google Android Platform-Tools (`adb`)
/// into `~/Library/Application Support/Jync/platform-tools/` without requiring sudo or Homebrew.
@MainActor
public final class ADBInstaller: ObservableObject {
    @Published public private(set) var isInstalled: Bool = false
    @Published public private(set) var resolvedPath: String?
    @Published public private(set) var isInstalling: Bool = false
    @Published public private(set) var installLogs: [String] = []
    @Published public private(set) var errorMessage: String?

    private let runner: ADBRunner

    public init(runner: ADBRunner = ADBRunner()) {
        self.runner = runner
        checkInstallation()
    }

    @discardableResult
    public func checkInstallation() -> Bool {
        if let url = try? runner.resolveExecutable() {
            isInstalled = true
            resolvedPath = url.path
            errorMessage = nil
            return true
        }
        isInstalled = false
        resolvedPath = nil
        return false
    }

    public func installAndConfigure() async -> Bool {
        guard !isInstalling else { return false }
        isInstalling = true
        errorMessage = nil
        installLogs = ["Downloading official Google Android Platform-Tools…"]
        defer { isInstalling = false }

        let fm = FileManager.default
        let appSupport = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Jync", isDirectory: true)
        let zipURL = appSupport.appendingPathComponent("platform-tools-latest-darwin.zip")
        let targetADB = appSupport.appendingPathComponent("platform-tools/adb")

        do {
            try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)

            let downloadURL = URL(string: "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip")!
            let (tempFile, response) = try await URLSession.shared.download(from: downloadURL)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw NSError(domain: "ADBInstaller", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))"
                ])
            }

            if fm.fileExists(atPath: zipURL.path) {
                try fm.removeItem(at: zipURL)
            }
            try fm.moveItem(at: tempFile, to: zipURL)
            installLogs.append("Extracting into ~/Library/Application Support/Jync/platform-tools/…")

            let existingDir = appSupport.appendingPathComponent("platform-tools")
            if fm.fileExists(atPath: existingDir.path) {
                try fm.removeItem(at: existingDir)
            }

            try await runTool("/usr/bin/unzip", args: ["-o", "-q", zipURL.path, "-d", appSupport.path])
            try? fm.removeItem(at: zipURL)
            try await runTool("/bin/chmod", args: ["+x", targetADB.path])

            // Remove quarantine attribute if present so macOS executes cleanly.
            _ = try? await runTool("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", existingDir.path])

            installLogs.append("Verifying adb installation…")
            let version = try await runner.run(["version"])
            let firstLine = version.split(whereSeparator: \.isNewline).first.map(String.init) ?? "adb ready"
            installLogs.append("✓ Configured: \(firstLine)")

            _ = checkInstallation()
            return isInstalled
        } catch {
            errorMessage = error.localizedDescription
            installLogs.append("Error: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func runTool(_ executable: String, args: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            let out = Pipe()
            let err = Pipe()
            proc.standardOutput = out
            proc.standardError = err
            proc.terminationHandler = { p in
                let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let outText = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if p.terminationStatus == 0 {
                    continuation.resume(returning: outText)
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "ADBInstaller",
                        code: Int(p.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? outText : errText]
                    ))
                }
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
