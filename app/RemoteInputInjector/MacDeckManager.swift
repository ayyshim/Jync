import Foundation
import AppKit
import ApplicationServices
import Combine
import Multiplexer

public struct InstalledMacApp: Identifiable, Hashable, Sendable {
    public var id: String { bundleId }
    public let bundleId: String
    public let name: String
    public let appURL: URL

    public init(bundleId: String, name: String, appURL: URL) {
        self.bundleId = bundleId
        self.name = name
        self.appURL = appURL
    }
}

/// Manages the user's pinned Mac apps ("Deck"), tracks their live running/frontmost state,
/// syncs them with Android Companion, and executes remote Launch, Focus, Minimize, and Maximize actions.
@MainActor
public final class MacDeckManager: ObservableObject {
    private static let defaultsKey = "dev.jync.deck.allowedBundleIDs"

    @Published public private(set) var installedApps: [InstalledMacApp] = []
    @Published public private(set) var allowedBundleIDs: [String] = []
    @Published public private(set) var deckItems: [DeckAppItem] = []

    private let multiplexer: ChannelMultiplexer
    private var iconCache: [String: String] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer
        scanInstalledApps()
        loadAllowedApps()
        rebuildDeckItems(broadcast: false)
        observeWorkspaceEvents()
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
    }

    public func scanInstalledApps() {
        let fm = FileManager.default
        let searchDirs = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]

        var seen = Set<String>()
        var found: [InstalledMacApp] = []

        for dir in searchDirs {
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls where url.pathExtension == "app" {
                guard let bundle = Bundle(url: url),
                      let bundleId = bundle.bundleIdentifier,
                      seen.insert(bundleId).inserted else {
                    continue
                }
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                found.append(InstalledMacApp(bundleId: bundleId, name: name, appURL: url))
            }
        }

        installedApps = found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func isAllowed(_ bundleId: String) -> Bool {
        allowedBundleIDs.contains(bundleId)
    }

    public func toggleAllowed(_ bundleId: String) {
        if let idx = allowedBundleIDs.firstIndex(of: bundleId) {
            allowedBundleIDs.remove(at: idx)
        } else {
            allowedBundleIDs.append(bundleId)
        }
        UserDefaults.standard.set(allowedBundleIDs, forKey: Self.defaultsKey)
        rebuildDeckItems(broadcast: true)
    }

    public func syncDeckStateToAndroid() {
        rebuildDeckItems(broadcast: true)
    }

    public func handleControlFrame(_ frame: WireFrame) {
        guard frame.type == ControlOpcode.deckAction.rawValue,
              let req = multiplexer.decodeJSON(DeckActionRequest.self, from: frame) else {
            return
        }
        perform(action: req.action, bundleId: req.bundleId)
    }

    public func perform(action: DeckActionKind, bundleId: String) {
        let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId })

        switch action {
        case .launch, .focus:
            if let running {
                unminimizeWindows(pid: running.processIdentifier)
                running.unhide()
                running.activate(options: [.activateIgnoringOtherApps])
            } else if let appURL = appURL(for: bundleId) {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        self?.rebuildDeckItems(broadcast: true)
                    }
                }
            }
        case .minimize:
            if let running {
                if !minimizeFrontWindow(pid: running.processIdentifier) {
                    running.hide()
                }
            }
        case .maximize:
            if let running {
                unminimizeWindows(pid: running.processIdentifier)
                running.activate(options: [.activateIgnoringOtherApps])
                maximizeFrontWindow(pid: running.processIdentifier)
            }
        case .toggleFullscreen:
            if let running {
                if isApplicationMinimized(running) {
                    unminimizeWindows(pid: running.processIdentifier)
                    running.unhide()
                    running.activate(options: [.activateIgnoringOtherApps])
                } else {
                    running.activate(options: [.activateIgnoringOtherApps])
                    toggleFullscreenFrontWindow(pid: running.processIdentifier)
                }
            } else if let appURL = appURL(for: bundleId) {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        self?.rebuildDeckItems(broadcast: true)
                    }
                }
            }
        case .quit:
            running?.terminate()
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.rebuildDeckItems(broadcast: true)
        }
    }

    // MARK: - Internal Helpers

    private func loadAllowedApps() {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey), !saved.isEmpty {
            allowedBundleIDs = saved
            return
        }
        // Seed sensible default Mac apps that actually exist on this Mac.
        let defaults = [
            "com.apple.Safari",
            "com.apple.Terminal",
            "com.apple.Notes",
            "com.apple.Music",
            "com.google.Chrome",
            "com.microsoft.VSCode",
            "com.spotify.client",
            "com.tinyspeck.slackmacgap"
        ]
        let availableSet = Set(installedApps.map(\.bundleId))
        allowedBundleIDs = defaults.filter { availableSet.contains($0) }
        if allowedBundleIDs.isEmpty {
            allowedBundleIDs = Array(installedApps.prefix(6).map(\.bundleId))
        }
    }

    private func appURL(for bundleId: String) -> URL? {
        installedApps.first(where: { $0.bundleId == bundleId })?.appURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
    }

    private func rebuildDeckItems(broadcast: Bool) {
        let runningApps = NSWorkspace.shared.runningApplications
        var runningByBundle: [String: NSRunningApplication] = [:]
        for app in runningApps {
            if let bid = app.bundleIdentifier {
                runningByBundle[bid] = app
            }
        }
        let frontmostID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        var items: [DeckAppItem] = []
        for bundleId in allowedBundleIDs {
            guard let url = appURL(for: bundleId) else { continue }
            let name = installedApps.first(where: { $0.bundleId == bundleId })?.name
                ?? url.deletingPathExtension().lastPathComponent
            let icon = cachedPngIcon(bundleId: bundleId, appURL: url)
            let runningApp = runningByBundle[bundleId]
            let isRunning = (runningApp != nil)
            let isMinimized = runningApp.map { isApplicationMinimized($0) } ?? false
            let isFullscreen = runningApp.map { isApplicationFullscreen(pid: $0.processIdentifier) } ?? false

            items.append(
                DeckAppItem(
                    bundleId: bundleId,
                    name: name,
                    isRunning: isRunning,
                    isMinimized: isMinimized,
                    isFullscreen: isFullscreen,
                    isFrontmost: (frontmostID == bundleId),
                    iconPngBase64: icon
                )
            )
        }

        deckItems = items
        if broadcast {
            multiplexer.sendJSON(
                DeckStateMessage(apps: items),
                channel: .control,
                type: ControlOpcode.deckState.rawValue
            )
        }
    }

    private func observeWorkspaceEvents() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildDeckItems(broadcast: true)
                }
            }
            workspaceObservers.append(obs)
        }
    }

    private func cachedPngIcon(bundleId: String, appURL: URL) -> String? {
        if let cached = iconCache[bundleId] { return cached }
        let nsIcon = NSWorkspace.shared.icon(forFile: appURL.path)
        let targetSize = NSSize(width: 64, height: 64)
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 64,
            pixelsHigh: 64,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let bitmap else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        nsIcon.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let b64 = png.base64EncodedString()
        iconCache[bundleId] = b64
        return b64
    }

    // MARK: - Accessibility Window Controls (Minimize / Maximize / Unminimize)

    private func axWindows(for pid: pid_t) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else {
            return []
        }
        return windows
    }

    private func isApplicationMinimized(_ app: NSRunningApplication) -> Bool {
        if app.isHidden { return true }
        let windows = axWindows(for: app.processIdentifier)
        guard !windows.isEmpty else { return false }
        return windows.allSatisfy { win in
            var minimizedRef: CFTypeRef?
            let ok = AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minimizedRef) == .success
            return ok && (minimizedRef as? Bool == true)
        }
    }

    private func isApplicationFullscreen(pid: pid_t) -> Bool {
        guard let win = axWindows(for: pid).first else { return false }
        var fsRef: CFTypeRef?
        let ok = AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success
        return ok && (fsRef as? Bool == true)
    }

    private func toggleFullscreenFrontWindow(pid: pid_t) {
        guard let win = axWindows(for: pid).first else { return }
        let currentlyFS = isApplicationFullscreen(pid: pid)
        let target: CFBoolean = currentlyFS ? kCFBooleanFalse : kCFBooleanTrue
        if AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, target) == .success {
            return
        }
        // Fallback: zoom / maximize if the app does not support native AXFullScreen.
        maximizeFrontWindow(pid: pid)
    }

    private func minimizeFrontWindow(pid: pid_t) -> Bool {
        guard let win = axWindows(for: pid).first else { return false }
        return AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
    }

    private func unminimizeWindows(pid: pid_t) {
        for win in axWindows(for: pid) {
            _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    private func maximizeFrontWindow(pid: pid_t) {
        guard let win = axWindows(for: pid).first else { return }
        // First try setting the window frame to the active screen's visible frame (non-destructive maximize).
        if let screenFrame = NSScreen.main?.visibleFrame {
            let fullHeight = NSScreen.main?.frame.height ?? screenFrame.height
            var origin = CGPoint(x: screenFrame.minX, y: fullHeight - screenFrame.maxY)
            var size = CGSize(width: screenFrame.width, height: screenFrame.height)
            if let posVal = AXValueCreate(.cgPoint, &origin),
               let sizeVal = AXValueCreate(.cgSize, &size) {
                let pOK = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal) == .success
                let sOK = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal) == .success
                if pOK && sOK { return }
            }
        }
        // Fallback: press the macOS window zoom button.
        var zoomRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXZoomButtonAttribute as CFString, &zoomRef) == .success,
           let zoomRef {
            let zoomButton = zoomRef as! AXUIElement
            _ = AXUIElementPerformAction(zoomButton, kAXPressAction as CFString)
        }
    }
}
