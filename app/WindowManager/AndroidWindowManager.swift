import Foundation
import AppKit
import SwiftUI
import Combine
import Multiplexer
import StreamDecoder

/// Coordinates the synced Android app catalog, floating Spotlight-style launcher,
/// per-app clean-cutout macOS `NSWindow` instances, bidirectional minimize/open sync,
/// greyscale inactive frames, and screen stream routing.
@MainActor
public final class AndroidWindowManager: ObservableObject {
    public static let fullMirrorPackage = "__jync_full_mirror__"

    @Published public private(set) var apps: [AndroidAppInfo] = []
    @Published public private(set) var focusedPackageName: String?
    @Published public private(set) var activeAndroidPackage: String?
    @Published public private(set) var isAndroidOnHome: Bool = false
    @Published public private(set) var isStreaming: Bool = false

    private let multiplexer: ChannelMultiplexer
    private let decoder: VideoToolboxDecoder
    private var windowControllers: [String: AndroidAppWindowController] = [:]
    private var launcherPanel: NSPanel?

    // Short grace period right after Mac launches an app so initial frames route to it
    // before Android emits TYPE_WINDOW_STATE_CHANGED.
    private var launchGracePackage: String?
    private var launchGraceUntil: Date = .distantPast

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
        guard let opcode = ControlOpcode(rawValue: frame.type) else { return }
        switch opcode {
        case .appCatalogResponse:
            if let response = multiplexer.decodeJSON(AppCatalogResponse.self, from: frame) {
                self.apps = response.apps.sorted {
                    $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending
                }
            }
        case .foregroundApp:
            if let ev = multiplexer.decodeJSON(ForegroundAppEvent.self, from: frame) {
                handleAndroidForegroundChanged(packageName: ev.packageName, isHome: ev.isHome)
            }
        default:
            break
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
        let mirrorApp = AndroidAppInfo(packageName: Self.fullMirrorPackage, label: "Android Mirror")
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
            if existing.window?.isMiniaturized == true {
                existing.deminiaturizeFromAndroid()
            }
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
            controller.onUserMinimize = { [weak self] minimizedApp in
                self?.handleUserMinimizedWindow(minimizedApp)
            }
            controller.onUserDeminiaturize = { [weak self] restoredApp in
                self?.handleUserRestoredWindow(restoredApp)
            }
            controller.onResumeInactiveTap = { [weak self] tappedApp in
                self?.activateAndroidAppWindow(tappedApp)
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

        activateAndroidAppWindow(app, launchPackage: shouldLaunchPackage)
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

    // MARK: - Bidirectional Android ↔ Mac Sync & Frame Routing

    private func handleAndroidForegroundChanged(packageName: String, isHome: Bool) {
        let previousActivePkg = activeAndroidPackage
        activeAndroidPackage = packageName
        isAndroidOnHome = isHome

        // Ignore transient stale events during the short window right after Mac explicitly launches an app.
        if Date() < launchGraceUntil, let gracePkg = launchGracePackage, packageName != gracePkg {
            return
        }

        if isHome {
            // User minimized app to Home on Android -> freeze frames greyscale & minimize the active app frame in sync!
            for (pkg, ctrl) in windowControllers where pkg != Self.fullMirrorPackage {
                ctrl.setActive(false)
                if pkg == previousActivePkg || pkg == focusedPackageName {
                    ctrl.miniaturizeFromAndroid()
                }
            }
            pauseStreamIfNoVisibleActiveFrames()
            return
        }

        // User opened/maximized/switched to `packageName` on Android!
        var matchedOpenFrame = false
        for (pkg, ctrl) in windowControllers {
            if pkg == Self.fullMirrorPackage {
                ctrl.setActive(true)
            } else if pkg == packageName {
                matchedOpenFrame = true
                focusedPackageName = packageName
                if ctrl.window?.isMiniaturized == true {
                    ctrl.deminiaturizeFromAndroid()
                }
                ctrl.setActive(true)
            } else {
                // Other open app frames become inactive -> freeze on their greyscaled last frame!
                ctrl.setActive(false)
            }
        }

        if matchedOpenFrame {
            if !isStreaming {
                startScreenStream()
            }
            multiplexer.send(channel: .control, type: ControlOpcode.screenKeyframe.rawValue)
        }
    }

    private func activateAndroidAppWindow(_ app: AndroidAppInfo, launchPackage: Bool = true) {
        let isMirror = (app.packageName == Self.fullMirrorPackage)
        focusedPackageName = app.packageName

        if !isMirror {
            launchGracePackage = app.packageName
            launchGraceUntil = Date().addingTimeInterval(1.6)
            activeAndroidPackage = app.packageName
            isAndroidOnHome = false
        }

        for (pkg, ctrl) in windowControllers {
            if pkg == Self.fullMirrorPackage {
                ctrl.setActive(true)
            } else {
                ctrl.setActive(pkg == app.packageName)
            }
        }

        startScreenStream()
        if launchPackage && !isMirror {
            onLaunchPackageViaADB?(app.packageName)
            multiplexer.sendJSON(
                LaunchAppRequest(packageName: app.packageName),
                channel: .control,
                type: ControlOpcode.launchApp.rawValue
            )
        }
        multiplexer.send(channel: .control, type: ControlOpcode.screenKeyframe.rawValue)
    }

    private func routeDecodedFrame(_ frame: DecodedVideoFrame) {
        // Full phone mirror always receives live frames if visible.
        if let mirror = windowControllers[Self.fullMirrorPackage],
           mirror.window?.isMiniaturized != true {
            mirror.submit(frame: frame)
        }

        // Determine which specific Android app window owns this decoded frame.
        let targetPkg: String?
        if Date() < launchGraceUntil, let gracePkg = launchGracePackage {
            targetPkg = gracePkg
        } else if !isAndroidOnHome, let activePkg = activeAndroidPackage {
            targetPkg = activePkg
        } else if activeAndroidPackage == nil {
            // Accessibility foreground sync not yet received — fall back to focused package.
            targetPkg = focusedPackageName
        } else {
            targetPkg = nil
        }

        if let pkg = targetPkg,
           pkg != Self.fullMirrorPackage,
           let ctrl = windowControllers[pkg],
           ctrl.isActiveApp,
           ctrl.window?.isMiniaturized != true {
            ctrl.submit(frame: frame)
        }
    }

    private func handleWindowFocused(_ app: AndroidAppInfo) {
        let isMirror = (app.packageName == Self.fullMirrorPackage)
        let needsReactivate = focusedPackageName != app.packageName
            || (!isMirror && activeAndroidPackage != app.packageName)
            || windowControllers[app.packageName]?.isActiveApp == false

        if needsReactivate {
            activateAndroidAppWindow(app, launchPackage: !isMirror)
        }
    }

    private func handleUserMinimizedWindow(_ app: AndroidAppInfo) {
        guard let ctrl = windowControllers[app.packageName] else { return }
        ctrl.setActive(false)

        if app.packageName != Self.fullMirrorPackage,
           (activeAndroidPackage == app.packageName || focusedPackageName == app.packageName) {
            // Minimize the active app on Android to Home in sync!
            multiplexer.send(
                channel: .input,
                type: InputOpcode.androidNav.rawValue,
                payload: Data([AndroidNavAction.home.rawValue])
            )
            isAndroidOnHome = true
        }

        pauseStreamIfNoVisibleActiveFrames()
    }

    private func handleUserRestoredWindow(_ app: AndroidAppInfo) {
        activateAndroidAppWindow(app, launchPackage: app.packageName != Self.fullMirrorPackage)
    }

    private func handleWindowClosed(_ app: AndroidAppInfo) {
        windowControllers.removeValue(forKey: app.packageName)
        if app.packageName != Self.fullMirrorPackage {
            onClosePackageViaADB?(app.packageName)
        }
        if focusedPackageName == app.packageName {
            focusedPackageName = windowControllers.keys.first
        }
        pauseStreamIfNoVisibleActiveFrames()
    }

    private func pauseStreamIfNoVisibleActiveFrames() {
        let hasVisibleActive = windowControllers.values.contains { ctrl in
            ctrl.window?.isMiniaturized != true && ctrl.isActiveApp
        }
        if !hasVisibleActive && isStreaming {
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
