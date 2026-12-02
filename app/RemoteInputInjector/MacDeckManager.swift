import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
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

private struct DeckStateSignature: Equatable {
    let bundleId: String
    let isRunning: Bool
    let isMinimized: Bool
    let isFullscreen: Bool
    let isFrontmost: Bool
}

/// Manages the user's pinned Mac apps ("Deck"), tracks their live running/minimized/fullscreen state,
/// syncs them with Android Companion, and executes reliable Launch, Focus, Minimize, Maximize,
/// and Toggle Fullscreen actions across Cocoa, Safari, Chrome, and Electron apps.
@MainActor
public final class MacDeckManager: ObservableObject {
    private static let defaultsKey = "dev.jync.deck.allowedBundleIDs"

    @Published public private(set) var installedApps: [InstalledMacApp] = []
    @Published public private(set) var allowedBundleIDs: [String] = []
    @Published public private(set) var deckItems: [DeckAppItem] = []
    @Published public private(set) var accessibilityGranted: Bool = AXIsProcessTrusted()

    private let multiplexer: ChannelMultiplexer
    private var iconCache: [String: String] = [:]
    private var priorFrames: [String: CGRect] = [:]
    private var lastSignature: [DeckStateSignature] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activeObserver: NSObjectProtocol?
    private var pollTimer: Timer?

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer
        scanInstalledApps()
        loadAllowedApps()
        rebuildDeckItems(broadcast: false, forceBroadcast: false)
        observeWorkspaceEvents()
        startStateWatcher()
    }

    deinit {
        pollTimer?.invalidate()
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    public func openAccessibilitySettings() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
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
        rebuildDeckItems(broadcast: true, forceBroadcast: true)
    }

    public func syncDeckStateToAndroid() {
        accessibilityGranted = AXIsProcessTrusted()
        rebuildDeckItems(broadcast: true, forceBroadcast: true)
    }

    public func handleControlFrame(_ frame: WireFrame) {
        guard frame.type == ControlOpcode.deckAction.rawValue,
              let req = multiplexer.decodeJSON(DeckActionRequest.self, from: frame) else {
            return
        }
        perform(action: req.action, bundleId: req.bundleId)
    }

    public func perform(action: DeckActionKind, bundleId: String) {
        accessibilityGranted = AXIsProcessTrusted()
        let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId })

        Task { @MainActor [weak self] in
            guard let self else { return }

            switch action {
            case .launch, .focus:
                await self.openOrRestore(bundleId: bundleId, running: running)

            case .minimize:
                if let running {
                    await self.minimizeApplication(running)
                }

            case .maximize:
                if let running {
                    await self.openOrRestore(bundleId: bundleId, running: running)
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    await self.maximizeApplication(running, bundleId: bundleId)
                } else {
                    await self.openOrRestore(bundleId: bundleId, running: nil)
                }

            case .toggleFullscreen:
                if let running {
                    if self.isApplicationMinimized(running) {
                        await self.openOrRestore(bundleId: bundleId, running: running)
                    } else {
                        await self.activateApplication(bundleId: bundleId, running: running)
                        try? await Task.sleep(nanoseconds: 130_000_000)
                        self.toggleFullscreenFrontWindow(pid: running.processIdentifier)
                    }
                } else {
                    await self.openOrRestore(bundleId: bundleId, running: nil)
                }

            case .quit:
                running?.terminate()
            }

            // Refresh quickly and again after macOS fullscreen/genie animation completes.
            try? await Task.sleep(nanoseconds: 280_000_000)
            self.rebuildDeckItems(broadcast: true, forceBroadcast: true)
            try? await Task.sleep(nanoseconds: 650_000_000)
            self.rebuildDeckItems(broadcast: true, forceBroadcast: false)
        }
    }

    // MARK: - Reliable Activation & Window Actions

    private func openOrRestore(bundleId: String, running: NSRunningApplication?) async {
        if let running {
            unminimizeWindows(pid: running.processIdentifier)
            running.unhide()
            await activateApplication(bundleId: bundleId, running: running)
            // Raise main/standard window explicitly after activation.
            if let win = primaryStandardWindow(for: running.processIdentifier) {
                _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            }
            return
        }

        guard let url = appURL(for: bundleId) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        cfg.hides = false
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    }

    private func activateApplication(bundleId: String, running: NSRunningApplication) async {
        running.unhide()
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: running)
            running.activate(options: [])
        } else {
            running.activate(options: [.activateIgnoringOtherApps])
        }
        // `NSWorkspace.openApplication` reliably brings already-running apps to front on macOS 14+
        // and reopens a window if the app was running with zero open windows.
        if let url = running.bundleURL ?? appURL(for: bundleId) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.hides = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
    }

    private func minimizeApplication(_ running: NSRunningApplication) async {
        let pid = running.processIdentifier
        if let win = visibleStandardWindow(for: pid) {
            if isWindowFullscreen(win) {
                // Fullscreen windows cannot be directly minimized; hide the app cleanly.
                running.hide()
                return
            }
            if AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                return
            }
            if pressWindowButton(win, attribute: kAXMinimizeButtonAttribute as CFString) {
                return
            }
        }
        // Always guarantee visual minimize/hide even if Accessibility is not granted or app blocks AXMinimized.
        running.hide()
    }

    private func maximizeApplication(_ running: NSRunningApplication, bundleId: String) async {
        let pid = running.processIdentifier
        guard let win = primaryStandardWindow(for: pid) else { return }

        if isWindowFullscreen(win) {
            _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
            try? await Task.sleep(nanoseconds: 450_000_000)
        }

        let targetScreen = screenContaining(window: win) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen,
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            _ = pressWindowButton(win, attribute: kAXZoomButtonAttribute as CFString)
            return
        }

        let visible = screen.visibleFrame
        let targetOrigin = CGPoint(x: visible.minX, y: primaryHeight - visible.maxY)
        let targetSize = CGSize(width: visible.width, height: visible.height)

        if let currentRect = windowFrame(win) {
            let alreadyMaximized = abs(currentRect.width - targetSize.width) < 16
                && abs(currentRect.height - targetSize.height) < 28
            if alreadyMaximized, let restore = priorFrames.removeValue(forKey: bundleId) {
                if setWindowFrame(win, origin: restore.origin, size: restore.size) {
                    return
                }
            } else if !alreadyMaximized {
                priorFrames[bundleId] = currentRect
            }
        }

        if setWindowFrame(win, origin: targetOrigin, size: targetSize) {
            return
        }
        _ = pressWindowButton(win, attribute: kAXZoomButtonAttribute as CFString)
    }

    private func toggleFullscreenFrontWindow(pid: pid_t) {
        if let win = visibleStandardWindow(for: pid) ?? primaryStandardWindow(for: pid) {
            let currentlyFS = isWindowFullscreen(win)
            let target: CFBoolean = currentlyFS ? kCFBooleanFalse : kCFBooleanTrue
            if AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, target) == .success {
                return
            }
            if pressWindowButton(win, attribute: "AXFullScreenButton" as CFString) {
                return
            }
        }
        // Universal macOS fallback (Ctrl + Cmd + F) for Chrome/Electron/apps where AXFullScreen is read-only.
        postKeyCombo(keyCode: 3, flags: [.maskControl, .maskCommand])
    }

    // MARK: - Internal State & Live Sync

    private func loadAllowedApps() {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey), !saved.isEmpty {
            allowedBundleIDs = saved
            return
        }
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

    private func rebuildDeckItems(broadcast: Bool, forceBroadcast: Bool) {
        let runningApps = NSWorkspace.shared.runningApplications
        var runningByBundle: [String: NSRunningApplication] = [:]
        for app in runningApps {
            if let bid = app.bundleIdentifier {
                runningByBundle[bid] = app
            }
        }
        let frontmostID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        var items: [DeckAppItem] = []
        var signatures: [DeckStateSignature] = []

        for bundleId in allowedBundleIDs {
            guard let url = appURL(for: bundleId) else { continue }
            let name = installedApps.first(where: { $0.bundleId == bundleId })?.name
                ?? url.deletingPathExtension().lastPathComponent
            let icon = cachedPngIcon(bundleId: bundleId, appURL: url)
            let runningApp = runningByBundle[bundleId]
            let isRunning = (runningApp != nil)
            let isMinimized = runningApp.map { isApplicationMinimized($0) } ?? false
            let isFullscreen = runningApp.map { isApplicationFullscreen(pid: $0.processIdentifier) } ?? false
            let isFrontmost = (frontmostID == bundleId) && !isMinimized

            signatures.append(
                DeckStateSignature(
                    bundleId: bundleId,
                    isRunning: isRunning,
                    isMinimized: isMinimized,
                    isFullscreen: isFullscreen,
                    isFrontmost: isFrontmost
                )
            )
            items.append(
                DeckAppItem(
                    bundleId: bundleId,
                    name: name,
                    isRunning: isRunning,
                    isMinimized: isMinimized,
                    isFullscreen: isFullscreen,
                    isFrontmost: isFrontmost,
                    iconPngBase64: icon
                )
            )
        }

        let changed = (signatures != lastSignature)
        lastSignature = signatures
        if changed || deckItems.count != items.count {
            deckItems = items
        }

        if broadcast && (forceBroadcast || changed) {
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
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildDeckItems(broadcast: true, forceBroadcast: false)
                }
            }
            workspaceObservers.append(obs)
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.accessibilityGranted = AXIsProcessTrusted()
            }
        }
    }

    private func startStateWatcher() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.allowedBundleIDs.isEmpty else { return }
                let trusted = AXIsProcessTrusted()
                if self.accessibilityGranted != trusted {
                    self.accessibilityGranted = trusted
                }
                self.rebuildDeckItems(broadcast: true, forceBroadcast: false)
            }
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

    // MARK: - Accessibility Window Introspection & Helpers

    private func standardWindows(for pid: pid_t) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let allWindows = value as? [AXUIElement] else {
            return []
        }

        let standard = allWindows.filter { win in
            var subroleRef: CFTypeRef?
            let hasSubrole = AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success
            if hasSubrole, let subrole = subroleRef as? String {
                if subrole == (kAXStandardWindowSubrole as String) { return true }
                if subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXFloatingWindow" {
                    return false
                }
            }
            if let rect = windowFrame(win) {
                return rect.width >= 120 && rect.height >= 120
            }
            return true
        }
        return standard.isEmpty ? allWindows : standard
    }

    private func primaryStandardWindow(for pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        for attr in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attr, &ref) == .success, let ref {
                return (ref as! AXUIElement)
            }
        }
        return visibleStandardWindow(for: pid) ?? standardWindows(for: pid).first
    }

    private func visibleStandardWindow(for pid: pid_t) -> AXUIElement? {
        standardWindows(for: pid).first(where: { !isWindowMinimized($0) })
    }

    private func isWindowMinimized(_ win: AXUIElement) -> Bool {
        var minimizedRef: CFTypeRef?
        let ok = AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minimizedRef) == .success
        return ok && (minimizedRef as? Bool == true)
    }

    private func isWindowFullscreen(_ win: AXUIElement) -> Bool {
        var fsRef: CFTypeRef?
        let ok = AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success
        return ok && (fsRef as? Bool == true)
    }

    private func isApplicationMinimized(_ app: NSRunningApplication) -> Bool {
        if app.isHidden { return true }
        let windows = standardWindows(for: app.processIdentifier)
        guard !windows.isEmpty else { return false }
        return windows.allSatisfy { isWindowMinimized($0) }
    }

    private func isApplicationFullscreen(pid: pid_t) -> Bool {
        standardWindows(for: pid).contains(where: { isWindowFullscreen($0) })
    }

    private func unminimizeWindows(pid: pid_t) {
        for win in standardWindows(for: pid) {
            if isWindowMinimized(win) {
                _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
        }
    }

    private func pressWindowButton(_ win: AXUIElement, attribute: CFString) -> Bool {
        var btnRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, attribute, &btnRef) == .success,
              let btnRef else {
            return false
        }
        let btn = btnRef as! AXUIElement
        return AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success
    }

    private func windowFrame(_ win: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private func setWindowFrame(_ win: AXUIElement, origin: CGPoint, size: CGSize) -> Bool {
        var mutableOrigin = origin
        var mutableSize = size
        guard let posVal = AXValueCreate(.cgPoint, &mutableOrigin),
              let sizeVal = AXValueCreate(.cgSize, &mutableSize) else {
            return false
        }
        let pOK = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal) == .success
        let sOK = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal) == .success
        return pOK && sOK
    }

    private func screenContaining(window win: AXUIElement) -> NSScreen? {
        guard let rect = windowFrame(win),
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return nil
        }
        let cocoaCenter = CGPoint(x: rect.midX, y: primaryHeight - rect.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(cocoaCenter) })
    }

    private func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}
