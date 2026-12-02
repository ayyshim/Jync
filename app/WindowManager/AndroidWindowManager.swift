import Foundation
import AppKit
import SwiftUI
import Combine
import Multiplexer
import StreamDecoder

/// Coordinates the synced Android app catalog, floating Spotlight-style launcher,
/// per-app native macOS `NSWindow` instances, and screen stream routing.
@MainActor
public final class AndroidWindowManager: ObservableObject {
    @Published public private(set) var apps: [AndroidAppInfo] = []
    @Published public private(set) var focusedPackageName: String?
    @Published public private(set) var isStreaming: Bool = false

    private let multiplexer: ChannelMultiplexer
    private let decoder: VideoToolboxDecoder
    private var windowControllers: [String: AndroidAppWindowController] = [:]
    private var launcherPanel: NSPanel?

    /// Optional ADB-backed app launcher to bypass Android 10–15 background activity launch limits.
    public var onLaunchPackageViaADB: ((String) -> Void)?

    /// Optional ADB-backed stopper invoked when closing an app's macOS window.
    public var onClosePackageViaADB: ((String) -> Void)?

    public init(multiplexer: ChannelMultiplexer, decoder: VideoToolboxDecoder = VideoToolboxDecoder()) {
        self.multiplexer = multiplexer
        self.decoder = decoder

        self.decoder.setFrameHandler { [weak self] frame in
            Task { @MainActor [weak self] in
                self?.routeDecodedFrame(frame)
            }
        }

        self.multiplexer.register(channel: .screenVideo) { [weak self] wireFrame in
            self?.decoder.ingest(frame: wireFrame)
        }
    }

    public func handleControlFrame(_ frame: WireFrame) {
        guard frame.type == ControlOpcode.appCatalogResponse.rawValue else { return }
        if let response = multiplexer.decodeJSON(AppCatalogResponse.self, from: frame) {
            self.apps = response.apps.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        }
    }

    public func requestAppCatalog() {
        multiplexer.send(channel: .control, type: ControlOpcode.appCatalogRequest.rawValue)
    }

    public func startScreenStream(
        width: Int = 1080,
        height: Int = 2400,
        bitrate: Int = 8_000_000,
        fps: Int = 60,
        codec: VideoCodecKind = .h264
    ) {
        let req = ScreenStartRequest(width: width, height: height, bitrate: bitrate, fps: fps, codec: codec)
        multiplexer.sendJSON(req, channel: .control, type: ControlOpcode.screenStart.rawValue)
        isStreaming = true
    }

    public func stopScreenStream() {
        multiplexer.send(channel: .control, type: ControlOpcode.screenStop.rawValue)
        decoder.reset()
        isStreaming = false
    }

    public func openFullPhoneMirror() {
        let mirrorApp = AndroidAppInfo(packageName: "__jync_full_mirror__", label: "Android Mirror")
        openApp(mirrorApp, shouldLaunchPackage: false)
    }

    public func openApp(packageName: String) {
        let app = apps.first(where: { $0.packageName == packageName })
            ?? AndroidAppInfo(packageName: packageName, label: packageName)
        openApp(app, shouldLaunchPackage: true)
    }

    public func openApp(_ app: AndroidAppInfo, shouldLaunchPackage: Bool = true) {
        closeLauncher()

        if let existing = windowControllers[app.packageName] {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            let controller = AndroidAppWindowController(
                app: app,
                onTouch: { [weak self] ev in
                    self?.multiplexer.send(channel: .input, type: InputOpcode.androidTouch.rawValue, payload: ev.encode())
                },
                onScroll: { [weak self] ev in
                    self?.multiplexer.send(channel: .input, type: InputOpcode.androidScroll.rawValue, payload: ev.encode())
                },
                onKey: { [weak self] keyCode, isDown in
                    var data = Data(capacity: 3)
                    data.append(isDown ? 0 : 1)
                    data.append(UInt8((keyCode >> 8) & 0xFF))
                    data.append(UInt8(keyCode & 0xFF))
                    self?.multiplexer.send(channel: .input, type: InputOpcode.androidKey.rawValue, payload: data)
                },
                onText: { [weak self] text in
                    if let payload = text.data(using: .utf8) {
                        self?.multiplexer.send(channel: .input, type: InputOpcode.androidText.rawValue, payload: payload)
                    }
                },
                onNavAction: { [weak self] nav in
                    self?.multiplexer.send(channel: .input, type: InputOpcode.androidNav.rawValue, payload: Data([nav.rawValue]))
                }
            )
            controller.onFocus = { [weak self] focusedApp in
                self?.handleWindowFocused(focusedApp)
            }
            controller.onClose = { [weak self] closedApp in
                self?.handleWindowClosed(closedApp)
            }
            controller.onRequestRefresh = { [weak self] in
                self?.startScreenStream()
                self?.multiplexer.send(channel: .control, type: ControlOpcode.screenKeyframe.rawValue)
            }
            windowControllers[app.packageName] = controller
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        focusedPackageName = app.packageName
        // Always send SCREEN_START so Android resumes transmission + resends cached SPS/PPS + IDR.
        startScreenStream()
        if shouldLaunchPackage {
            onLaunchPackageViaADB?(app.packageName)
            multiplexer.sendJSON(
                LaunchAppRequest(packageName: app.packageName),
                channel: .control,
                type: ControlOpcode.launchApp.rawValue
            )
        }
        multiplexer.send(channel: .control, type: ControlOpcode.screenKeyframe.rawValue)
    }

    // MARK: - Spotlight-Style Floating App Launcher

    public func toggleLauncher() {
        if let panel = launcherPanel, panel.isVisible {
            closeLauncher()
            return
        }
        if apps.isEmpty { requestAppCatalog() }

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 480, height: 380),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.center()

        let root = AndroidAppLauncherView(windowManager: self) { [weak self] selected in
            self?.openApp(selected)
        } onDismiss: { [weak self] in
            self?.closeLauncher()
        }
        panel.contentView = NSHostingView(rootView: root)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        launcherPanel = panel
    }

    public func closeLauncher() {
        launcherPanel?.orderOut(nil)
        launcherPanel = nil
    }

    // MARK: - Frame Routing

    private func routeDecodedFrame(_ frame: DecodedVideoFrame) {
        if let focused = focusedPackageName, let controller = windowControllers[focused] {
            controller.submit(frame: frame)
            return
        }
        windowControllers.values.first?.submit(frame: frame)
    }

    private func handleWindowFocused(_ app: AndroidAppInfo) {
        let changed = focusedPackageName != app.packageName
        focusedPackageName = app.packageName
        if changed && app.packageName != "__jync_full_mirror__" {
            onLaunchPackageViaADB?(app.packageName)
            multiplexer.sendJSON(
                LaunchAppRequest(packageName: app.packageName),
                channel: .control,
                type: ControlOpcode.launchApp.rawValue
            )
            multiplexer.send(channel: .control, type: ControlOpcode.screenKeyframe.rawValue)
        }
    }

    private func handleWindowClosed(_ app: AndroidAppInfo) {
        windowControllers.removeValue(forKey: app.packageName)
        if app.packageName != "__jync_full_mirror__" {
            onClosePackageViaADB?(app.packageName)
        }
        if focusedPackageName == app.packageName {
            focusedPackageName = windowControllers.keys.first
        }
        if windowControllers.isEmpty && isStreaming {
            stopScreenStream()
        }
    }
}

/// Spotlight-style Android app switcher presented in a floating `NSPanel`.
public struct AndroidAppLauncherView: View {
    @ObservedObject var windowManager: AndroidWindowManager
    let onSelect: (AndroidAppInfo) -> Void
    let onDismiss: () -> Void

    @State private var query: String = ""

    private var filteredApps: [AndroidAppInfo] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return windowManager.apps }
        return windowManager.apps.filter {
            $0.label.lowercased().contains(q) || $0.packageName.lowercased().contains(q)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Search Android apps…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                Button("Mirror") {
                    windowManager.openFullPhoneMirror()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(14)

            Divider()

            if filteredApps.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "apps.iphone")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary)
                    Text(windowManager.apps.isEmpty ? "Connect Android companion to load apps" : "No matching apps")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 12) {
                        ForEach(filteredApps) { app in
                            Button(action: { onSelect(app) }) {
                                VStack(spacing: 6) {
                                    appIconView(for: app)
                                        .frame(width: 44, height: 44)
                                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                    Text(app.label)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(8)
                                .background(Color.primary.opacity(0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(14)
                }
            }
        }
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func appIconView(for app: AndroidAppInfo) -> some View {
        if let b64 = app.iconPngBase64,
           let data = Data(base64Encoded: b64),
           let nsImage = NSImage(data: data) {
            Image(nsImage: nsImage).resizable().scaledToFit()
        } else {
            ZStack {
                Color.accentColor.opacity(0.2)
                Text(String(app.label.prefix(2)).uppercased())
                    .font(.system(size: 14, weight: .bold))
            }
        }
    }
}
