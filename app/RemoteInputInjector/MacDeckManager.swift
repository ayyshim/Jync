import Foundation
import Darwin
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

private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

private let resolvedAXGetWindowID: AXUIElementGetWindowFn? = {
    let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    guard let sym = dlsym(rtldDefault, "_AXUIElementGetWindow") else { return nil }
    return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
}()

public struct WindowMenuEntry: Sendable, Equatable {
    public let title: String
    public let markChar: String
    public let hasCmdShortcut: Bool
    public let hasSubmenu: Bool
    public let isEnabled: Bool
    public let isSeparator: Bool

    public init(
        title: String,
        markChar: String = "",
        hasCmdShortcut: Bool = false,
        hasSubmenu: Bool = false,
        isEnabled: Bool = true,
        isSeparator: Bool = false
    ) {
        self.title = title
        self.markChar = markChar
        self.hasCmdShortcut = hasCmdShortcut
        self.hasSubmenu = hasSubmenu
        self.isEnabled = isEnabled
        self.isSeparator = isSeparator
    }
}

public struct ParsedWindowMenuItem: Sendable, Equatable {
    public let title: String
    public let isMinimized: Bool
    public let isActive: Bool

    public init(title: String, isMinimized: Bool = false, isActive: Bool = false) {
        self.title = title
        self.isMinimized = isMinimized
        self.isActive = isActive
    }
}

private final class ActiveAppAXObserver {
    private var observer: AXObserver?
    private var observedPid: pid_t = 0
    private var observedElement: AXUIElement?
    private let onEvent: () -> Void
    private var debounceWorkItem: DispatchWorkItem?

    init(onEvent: @escaping () -> Void) {
        self.onEvent = onEvent
    }

    deinit {
        detach()
    }

    func observe(pid: pid_t) {
        guard pid > 0 else {
            detach()
            return
        }
        guard pid != observedPid else { return }
        detach()
        guard AXIsProcessTrusted() else { return }

        var obs: AXObserver?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let box = Unmanaged<ActiveAppAXObserver>.fromOpaque(refcon).takeUnretainedValue()
            box.scheduleNotify()
        }

        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.35)

        let notifications: [CFString] = [
            kAXFocusedWindowChangedNotification as CFString,
            kAXMainWindowChangedNotification as CFString,
            kAXWindowMiniaturizedNotification as CFString,
            kAXWindowDeminiaturizedNotification as CFString,
            kAXWindowCreatedNotification as CFString,
            kAXUIElementDestroyedNotification as CFString,
            kAXTitleChangedNotification as CFString
        ]
        for notif in notifications {
            _ = AXObserverAddNotification(obs, appEl, notif, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        self.observer = obs
        self.observedPid = pid
        self.observedElement = appEl
    }

    func detach() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
        observedElement = nil
        observedPid = 0
    }

    private func scheduleNotify() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.onEvent()
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: item)
    }
}

private struct CGWindowEntry: Sendable {
    let windowId: UInt32
    let pid: pid_t
    let name: String
    let bounds: CGRect
    let displayIndex: Int?
    let isOnscreen: Bool
    let looksFullscreen: Bool
    let zOrder: Int
}

private struct DeckStateSignature: Equatable {
    let bundleId: String
    let isRunning: Bool
    let isMinimized: Bool
    let isFullscreen: Bool
    let isFrontmost: Bool
    let displayIndex: Int?
    let displayCount: Int
    let isOnOtherSpace: Bool
    let windows: [DeckWindowItem]
}

/// Manages pinned Mac apps ("Deck") with full multi-monitor, multi-Space, and
/// multi-window / multi-instance awareness.
///
/// All WindowServer & AXUIElement probes execute off `@MainActor` on `probeQueue`
/// so SwiftUI & mouse injection never stall.
@MainActor
public final class MacDeckManager: ObservableObject {
    private static let defaultsKey = "dev.jync.deck.allowedBundleIDs"

    @Published public private(set) var installedApps: [InstalledMacApp] = []
    @Published public private(set) var allowedBundleIDs: [String] = []
    @Published public private(set) var deckItems: [DeckAppItem] = []
    @Published public private(set) var accessibilityGranted: Bool = AXIsProcessTrusted()

    private let multiplexer: ChannelMultiplexer
    private var iconCache: [String: String] = [:]
    private var sentIconBundleIDs: Set<String> = []
    private var priorFrames: [String: CGRect] = [:]
    private var lastKnownFullscreen: [String: Bool] = [:]
    private var lastKnownDisplayIndex: [String: Int] = [:]
    private var cachedWindowTitles: [UInt32: String] = [:]
    private var lastSignature: [DeckStateSignature] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activeObserver: NSObjectProtocol?
    private var axObserver: ActiveAppAXObserver?
    private var pollTimer: Timer?
    private var isProbingInBackground = false
    private var pendingReprobe = false
    private var pendingReprobeForce = false
    private let probeQueue = DispatchQueue(label: "dev.jync.deck-probe", qos: .utility)
    private let actionQueue = DispatchQueue(label: "dev.jync.deck-action", qos: .userInteractive)

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer
        scanInstalledApps()
        loadAllowedApps()
        self.axObserver = ActiveAppAXObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.rebuildDeckItems(broadcast: true, forceBroadcast: false)
            }
        }
        if let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            axObserver?.observe(pid: frontPid)
        }
        rebuildDeckItems(broadcast: false, forceBroadcast: false)
        observeWorkspaceEvents()
        startStateWatcher()
    }

    deinit {
        pollTimer?.invalidate()
        axObserver?.detach()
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
        sentIconBundleIDs.removeAll()
        rebuildDeckItems(broadcast: true, forceBroadcast: true)
    }

    public func handleControlFrame(_ frame: WireFrame) {
        guard frame.type == ControlOpcode.deckAction.rawValue,
              let req = multiplexer.decodeJSON(DeckActionRequest.self, from: frame) else {
            return
        }
        perform(
            action: req.action,
            bundleId: req.bundleId,
            windowId: req.windowId,
            pid: req.pid,
            windowTitle: req.windowTitle
        )
    }

    private func runOnActionQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            actionQueue.async {
                cont.resume(returning: work())
            }
        }
    }

    public func perform(
        action: DeckActionKind,
        bundleId: String,
        windowId: UInt32? = nil,
        pid: Int32? = nil,
        windowTitle: String? = nil
    ) {
        accessibilityGranted = AXIsProcessTrusted()
        let matchingApps = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == bundleId && $0.activationPolicy != .prohibited
        }
        let targetApp = pid.flatMap { targetPid in matchingApps.first(where: { $0.processIdentifier == targetPid }) }
            ?? matchingApps.first(where: { $0.activationPolicy == .regular })
            ?? matchingApps.first
        let workspaceFrontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier

        Task { @MainActor [weak self] in
            guard let self else { return }
            let liveFrontmostPid = await self.runOnActionQueue { Self.probeSystemFocusedPID() } ?? workspaceFrontmostPid

            switch action {
            case .smartTap:
                await self.performSmartTap(
                    bundleId: bundleId,
                    running: targetApp,
                    frontmostPid: liveFrontmostPid,
                    windowId: windowId,
                    windowTitle: windowTitle
                )

            case .launch, .focus:
                await self.openOrFocusWindow(
                    bundleId: bundleId,
                    running: targetApp,
                    windowId: windowId,
                    windowTitle: windowTitle
                )

            case .minimize:
                if let targetApp {
                    await self.minimizeTarget(
                        running: targetApp,
                        windowId: windowId,
                        windowTitle: windowTitle
                    )
                }

            case .maximize:
                if let targetApp {
                    await self.openOrFocusWindow(
                        bundleId: bundleId,
                        running: targetApp,
                        windowId: windowId,
                        windowTitle: windowTitle
                    )
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    await self.maximizeTarget(
                        running: targetApp,
                        bundleId: bundleId,
                        windowId: windowId,
                        windowTitle: windowTitle
                    )
                } else {
                    await self.openOrFocusWindow(bundleId: bundleId, running: nil, windowId: nil, windowTitle: nil)
                }

            case .toggleFullscreen:
                if let targetApp {
                    let targetPid = targetApp.processIdentifier
                    let (isTargetFocused, wasOffSpace): (Bool, Bool) = await self.runOnActionQueue {
                        let axWin = Self.findAXWindowSync(pid: targetPid, windowId: windowId, title: windowTitle)
                        let focused = (liveFrontmostPid == targetPid)
                            && Self.isSpecificWindowFocusedSync(pid: targetPid, windowId: windowId)
                        return (focused, axWin == nil)
                    }
                    if !isTargetFocused {
                        await self.openOrFocusWindow(
                            bundleId: bundleId,
                            running: targetApp,
                            windowId: windowId,
                            windowTitle: windowTitle
                        )
                        try? await Task.sleep(nanoseconds: wasOffSpace ? 420_000_000 : 120_000_000)
                    }
                    await self.toggleFullscreenTarget(
                        pid: targetPid,
                        bundleId: bundleId,
                        windowId: windowId,
                        windowTitle: windowTitle
                    )
                } else {
                    await self.openOrFocusWindow(bundleId: bundleId, running: nil, windowId: nil, windowTitle: nil)
                }

            case .moveToNextDisplay:
                if let targetApp {
                    await self.moveTargetDisplay(
                        running: targetApp,
                        bundleId: bundleId,
                        windowId: windowId,
                        windowTitle: windowTitle,
                        direction: 0
                    )
                }

            case .moveToLeftDisplay:
                if let targetApp {
                    await self.moveTargetDisplay(
                        running: targetApp,
                        bundleId: bundleId,
                        windowId: windowId,
                        windowTitle: windowTitle,
                        direction: -1
                    )
                }

            case .moveToRightDisplay:
                if let targetApp {
                    await self.moveTargetDisplay(
                        running: targetApp,
                        bundleId: bundleId,
                        windowId: windowId,
                        windowTitle: windowTitle,
                        direction: 1
                    )
                }

            case .closeWindow:
                if let targetApp {
                    await self.closeSpecificWindow(
                        running: targetApp,
                        windowId: windowId,
                        windowTitle: windowTitle
                    )
                }

            case .quit:
                if let targetApp, pid != nil {
                    targetApp.terminate()
                } else {
                    for app in matchingApps {
                        app.terminate()
                    }
                }
                self.lastKnownFullscreen.removeValue(forKey: bundleId)
                self.lastKnownDisplayIndex.removeValue(forKey: bundleId)
            }

            if let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                self.axObserver?.observe(pid: frontPid)
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            self.rebuildDeckItems(broadcast: true, forceBroadcast: true)
            try? await Task.sleep(nanoseconds: 280_000_000)
            self.rebuildDeckItems(broadcast: true, forceBroadcast: false)
            try? await Task.sleep(nanoseconds: 520_000_000)
            self.rebuildDeckItems(broadcast: true, forceBroadcast: false)
        }
    }

    // MARK: - Smart Tap (App-Level & Specific Window-Level)

    private func performSmartTap(
        bundleId: String,
        running: NSRunningApplication?,
        frontmostPid: pid_t?,
        windowId: UInt32?,
        windowTitle: String?
    ) async {
        guard let running else {
            await openOrFocusWindow(bundleId: bundleId, running: nil, windowId: nil, windowTitle: nil)
            return
        }

        let targetPid = running.processIdentifier
        let hidden = running.isHidden
        let (isTargetMin, isSpecificFocused): (Bool, Bool) = await runOnActionQueue {
            let win = Self.findAXWindowSync(pid: targetPid, windowId: windowId, title: windowTitle)
            let minimized = hidden || (win.map { Self.probeIsWindowMinimized($0) } == true)
            let focused = (frontmostPid == targetPid) && Self.isSpecificWindowFocusedSync(pid: targetPid, windowId: windowId)
            return (minimized, focused)
        }

        // 1. Minimized or hidden -> restore & focus ONLY that window on its display/Space
        if isTargetMin {
            await openOrFocusWindow(bundleId: bundleId, running: running, windowId: windowId, windowTitle: windowTitle)
            return
        }

        // 2. App or specific window is NOT currently focused -> focus & switch to its Space
        //    WITHOUT altering its fullscreen/windowed state or moving monitors!
        if !isSpecificFocused {
            await openOrFocusWindow(bundleId: bundleId, running: running, windowId: windowId, windowTitle: windowTitle)
            return
        }

        // 3. Target window is ALREADY focused -> toggle Fullscreen on THAT exact window!
        await toggleFullscreenTarget(pid: targetPid, bundleId: bundleId, windowId: windowId, windowTitle: windowTitle)
    }

    // MARK: - Space- & Window-Targeted Actions

    /// Reliably activates `running` from a background helper process on macOS 13–26+.
    /// Sets AXFrontmost + activateIgnoringOtherApps, and optionally falls back to
    /// LaunchServices `openApplication(activates: true)` if Cooperative Activation blocks it.
    private func forceActivateApp(
        running: NSRunningApplication,
        bundleId: String,
        allowLaunchServicesFallback: Bool
    ) async {
        let pid = running.processIdentifier
        running.unhide()
        await runOnActionQueue {
            let appEl = Self.makeAXApp(pid)
            _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        running.activate(options: [.activateIgnoringOtherApps])

        if allowLaunchServicesFallback {
            try? await Task.sleep(nanoseconds: 55_000_000)
            let currentFocused = await runOnActionQueue { Self.probeSystemFocusedPID() }
                ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            if currentFocused != pid, let url = running.bundleURL ?? appURL(for: bundleId) {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                cfg.hides = false
                cfg.createsNewApplicationInstance = false
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                await runOnActionQueue {
                    let appEl = Self.makeAXApp(pid)
                    _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
        axObserver?.observe(pid: pid)
    }

    private func openOrFocusWindow(
        bundleId: String,
        running: NSRunningApplication?,
        windowId: UInt32?,
        windowTitle: String?
    ) async {
        guard let running else {
            guard let url = appURL(for: bundleId) else { return }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.hides = false
            cfg.createsNewApplicationInstance = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            return
        }

        let pid = running.processIdentifier
        let lookupTitle = windowTitle ?? windowId.flatMap { cachedWindowTitles[$0] }

        // Probe & unminimize on actionQueue so @MainActor never blocks on slow AX IPC.
        let (hasAXWindow, wasMinimized, hasAnyAXWindow): (Bool, Bool, Bool) = await runOnActionQueue {
            let axWin = Self.findAXWindowSync(pid: pid, windowId: windowId, title: lookupTitle)
            var unminimized = false
            if let axWin {
                if Self.probeIsWindowMinimized(axWin) {
                    _ = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    unminimized = true
                }
                return (true, unminimized, true)
            }
            let allAX = Self.probeStandardWindows(for: pid)
            if windowId == nil {
                for w in allAX where Self.probeIsWindowMinimized(w) {
                    _ = AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    unminimized = true
                }
            }
            return (false, unminimized, !allAX.isEmpty)
        }

        if wasMinimized {
            try? await Task.sleep(nanoseconds: 70_000_000)
        }

        // Case 1: Target window is visible on an active Space (current monitor or another monitor's active Space).
        if hasAXWindow {
            await runOnActionQueue {
                if let axWin = Self.findAXWindowSync(pid: pid, windowId: windowId, title: lookupTitle) {
                    _ = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                    _ = AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                }
            }
            await forceActivateApp(running: running, bundleId: bundleId, allowLaunchServicesFallback: true)
            // Re-assert key/main window after activation so Electron/Chromium windows immediately accept input.
            await runOnActionQueue {
                let appEl = Self.makeAXApp(pid)
                _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                if let axWin = Self.findAXWindowSync(pid: pid, windowId: windowId, title: lookupTitle) {
                    _ = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                    _ = AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                }
            }
            return
        }

        // Case 2: Target window is OFF-SPACE (or minimized on another Space):
        // Press its exact item in the app's native "Window" menu FIRST so macOS performs a single,
        // non-competing Space transition straight to that window, then enforce foreground focus!
        if let lookupTitle, !lookupTitle.isEmpty {
            let switchedViaMenu = await runOnActionQueue {
                Self.selectWindowViaMenuBarSync(pid: pid, title: lookupTitle)
            }
            if switchedViaMenu {
                try? await Task.sleep(nanoseconds: 110_000_000)
                await forceActivateApp(running: running, bundleId: bundleId, allowLaunchServicesFallback: false)
                try? await Task.sleep(nanoseconds: 240_000_000)
                await runOnActionQueue {
                    let appEl = Self.makeAXApp(pid)
                    _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    if let landedWin = Self.findAXWindowSync(pid: pid, windowId: windowId, title: lookupTitle) {
                        _ = AXUIElementSetAttributeValue(landedWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                        _ = AXUIElementSetAttributeValue(landedWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        _ = AXUIElementPerformAction(landedWin, kAXRaiseAction as CFString)
                    }
                }
                return
            }
        }

        // Case 3: App-level tap on a running app with off-Space / minimized-in-Dock / zero windows.
        // Try first Window-menu entry if there are zero active AX windows (unminimizes Dock windows!).
        if !hasAnyAXWindow {
            let menuSwitched = await runOnActionQueue { () -> Bool in
                let menuEntries = Self.probeWindowMenuItems(for: pid)
                if let first = menuEntries.first {
                    return Self.selectWindowViaMenuBarSync(pid: pid, title: first.title)
                }
                return false
            }
            if menuSwitched {
                try? await Task.sleep(nanoseconds: 110_000_000)
                await forceActivateApp(running: running, bundleId: bundleId, allowLaunchServicesFallback: false)
                return
            }
        }

        // Final fallback: LaunchServices openApplication activates & creates a fresh window if needed.
        if let url = running.bundleURL ?? appURL(for: bundleId) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.hides = false
            cfg.createsNewApplicationInstance = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
        await forceActivateApp(running: running, bundleId: bundleId, allowLaunchServicesFallback: false)
    }

    private func minimizeTarget(running: NSRunningApplication, windowId: UInt32?, windowTitle: String?) async {
        let pid = running.processIdentifier
        enum MinResult: Sendable { case done, hideApp, exitFSAndMin }

        let result: MinResult = await runOnActionQueue {
            if let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                ?? Self.visibleStandardWindowSync(for: pid) {
                if Self.probeIsWindowFullscreen(win) {
                    if windowId == nil {
                        return .hideApp
                    }
                    let totalWins = Self.probeStandardWindows(for: pid).count
                    if totalWins <= 1 {
                        return .hideApp
                    }
                    _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
                    return .exitFSAndMin
                }
                if AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                    return .done
                }
                if Self.pressWindowButtonSync(win, attribute: kAXMinimizeButtonAttribute as CFString) {
                    return .done
                }
            }
            return windowId == nil ? .hideApp : .done
        }

        switch result {
        case .done:
            return
        case .hideApp:
            running.hide()
        case .exitFSAndMin:
            try? await Task.sleep(nanoseconds: 550_000_000)
            await runOnActionQueue {
                if let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle) {
                    _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
    }

    private func maximizeTarget(
        running: NSRunningApplication,
        bundleId: String,
        windowId: UInt32?,
        windowTitle: String?
    ) async {
        let pid = running.processIdentifier
        let screens = orderedScreens()
        let screenVisibleFrames = screens.map(\.visibleFrame)
        let screenFullFrames = screens.map(\.frame)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let frameKey = windowId.map { "\(bundleId)#\($0)" } ?? bundleId

        let wasFS: Bool = await runOnActionQueue {
            guard let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                ?? Self.primaryStandardWindowSync(for: pid) else {
                return false
            }
            if Self.probeIsWindowFullscreen(win) {
                _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
                return true
            }
            return false
        }
        if wasFS {
            lastKnownFullscreen[bundleId] = false
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        let existingPrior = priorFrames[frameKey]
        let updatedPrior: CGRect?? = await runOnActionQueue {
            guard let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                ?? Self.primaryStandardWindowSync(for: pid) else {
                return nil
            }
            guard primaryHeight > 0, !screenFullFrames.isEmpty else {
                _ = Self.pressWindowButtonSync(win, attribute: kAXZoomButtonAttribute as CFString)
                return nil
            }

            let screenIdx: Int = {
                if let rect = Self.probeAXFrame(win) {
                    let cocoaCenter = CGPoint(x: rect.midX, y: primaryHeight - rect.midY)
                    if let idx = screenFullFrames.firstIndex(where: { $0.contains(cocoaCenter) }) {
                        return idx
                    }
                }
                return 0
            }()

            let visible = screenVisibleFrames[screenIdx]
            let targetOrigin = CGPoint(x: visible.minX, y: primaryHeight - visible.maxY)
            let targetSize = CGSize(width: visible.width, height: visible.height)
            var nextPrior: CGRect?? = nil

            if let currentRect = Self.probeAXFrame(win) {
                let alreadyMax = abs(currentRect.width - targetSize.width) < 16
                    && abs(currentRect.height - targetSize.height) < 28
                if alreadyMax, let restore = existingPrior {
                    if Self.setWindowFrameSync(win, origin: restore.origin, size: restore.size) {
                        return .some(nil) // clear stored prior frame
                    }
                } else if !alreadyMax {
                    nextPrior = .some(currentRect)
                }
            }

            if Self.setWindowFrameSync(win, origin: targetOrigin, size: targetSize) {
                return nextPrior
            }
            _ = Self.pressWindowButtonSync(win, attribute: kAXZoomButtonAttribute as CFString)
            return nextPrior
        }

        if let outer = updatedPrior {
            if let saved = outer {
                priorFrames[frameKey] = saved
            } else {
                priorFrames.removeValue(forKey: frameKey)
            }
        }
    }

    /// Moves the targeted window across monitors:
    /// - `direction == -1`: one display to the left (clamped at leftmost display)
    /// - `direction == 1`: one display to the right (clamped at rightmost display)
    /// - `direction == 0`: cycle to next display
    private func moveTargetDisplay(
        running: NSRunningApplication,
        bundleId: String,
        windowId: UInt32?,
        windowTitle: String?,
        direction: Int
    ) async {
        let screens = orderedScreens()
        guard screens.count > 1,
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return
        }
        let screenFullFrames = screens.map(\.frame)
        let screenVisibleFrames = screens.map(\.visibleFrame)

        let pid = running.processIdentifier
        let initiallyVisible: Bool = await runOnActionQueue {
            Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle) != nil
        }
        await openOrFocusWindow(bundleId: bundleId, running: running, windowId: windowId, windowTitle: windowTitle)
        try? await Task.sleep(nanoseconds: initiallyVisible ? 120_000_000 : 420_000_000)

        struct MovePlan: Sendable {
            let targetIdx: Int
            let wasFullscreen: Bool
        }
        let plan: MovePlan? = await runOnActionQueue {
            guard let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                ?? Self.primaryStandardWindowSync(for: pid) else {
                return nil
            }
            let currentIdx: Int = {
                if let rect = Self.probeAXFrame(win) {
                    let cocoaCenter = CGPoint(x: rect.midX, y: primaryHeight - rect.midY)
                    if let idx = screenFullFrames.firstIndex(where: { $0.contains(cocoaCenter) }) {
                        return idx
                    }
                }
                return 0
            }()

            let targetIdx: Int
            if direction < 0 {
                guard currentIdx > 0 else { return nil } // Already on leftmost display
                targetIdx = currentIdx - 1
            } else if direction > 0 {
                guard currentIdx < screenFullFrames.count - 1 else { return nil } // Already on rightmost display
                targetIdx = currentIdx + 1
            } else {
                targetIdx = (currentIdx + 1) % screenFullFrames.count
            }

            let wasFS = Self.probeIsWindowFullscreen(win)
            if wasFS {
                _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
            }
            return MovePlan(targetIdx: targetIdx, wasFullscreen: wasFS)
        }

        guard let plan else { return }
        if plan.wasFullscreen {
            lastKnownFullscreen[bundleId] = false
            try? await Task.sleep(nanoseconds: 620_000_000)
        }

        let visible = screenVisibleFrames[plan.targetIdx]
        await runOnActionQueue {
            guard let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                ?? Self.primaryStandardWindowSync(for: pid) else {
                return
            }
            let currentSize = Self.probeAXFrame(win)?.size
                ?? CGSize(width: min(1100, visible.width * 0.85), height: min(760, visible.height * 0.85))
            let newWidth = min(currentSize.width, visible.width)
            let newHeight = min(currentSize.height, visible.height)
            let newOrigin = CGPoint(
                x: visible.minX + (visible.width - newWidth) * 0.5,
                y: primaryHeight - (visible.minY + (visible.height + newHeight) * 0.5)
            )
            _ = Self.setWindowFrameSync(win, origin: newOrigin, size: CGSize(width: newWidth, height: newHeight))
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        lastKnownDisplayIndex[bundleId] = plan.targetIdx + 1

        if plan.wasFullscreen {
            try? await Task.sleep(nanoseconds: 240_000_000)
            await runOnActionQueue {
                if let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                    ?? Self.primaryStandardWindowSync(for: pid) {
                    _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
                }
            }
            lastKnownFullscreen[bundleId] = true
        }
    }

    private func closeSpecificWindow(
        running: NSRunningApplication,
        windowId: UInt32?,
        windowTitle: String?
    ) async {
        let pid = running.processIdentifier
        let closedDirectly: Bool = await runOnActionQueue {
            if let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                ?? Self.primaryStandardWindowSync(for: pid) {
                return Self.pressWindowButtonSync(win, attribute: kAXCloseButtonAttribute as CFString)
            }
            return false
        }
        if closedDirectly { return }

        // Fallback: focus the window and send Cmd+W
        await openOrFocusWindow(bundleId: running.bundleIdentifier ?? "", running: running, windowId: windowId, windowTitle: windowTitle)
        try? await Task.sleep(nanoseconds: 140_000_000)
        postKeyCombo(keyCode: 13, flags: .maskCommand) // Cmd+W
    }

    private func toggleFullscreenTarget(
        pid: pid_t,
        bundleId: String,
        windowId: UInt32?,
        windowTitle: String?
    ) async {
        let newFSState: Bool? = await runOnActionQueue {
            if let win = Self.findAXWindowSync(pid: pid, windowId: windowId, title: windowTitle)
                ?? Self.visibleStandardWindowSync(for: pid)
                ?? Self.primaryStandardWindowSync(for: pid) {
                let currentlyFS = Self.probeIsWindowFullscreen(win)
                let target: CFBoolean = currentlyFS ? kCFBooleanFalse : kCFBooleanTrue
                if AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, target) == .success {
                    return !currentlyFS
                }
                if Self.pressWindowButtonSync(win, attribute: "AXFullScreenButton" as CFString) {
                    return !currentlyFS
                }
            }
            return nil
        }
        if let newFSState {
            lastKnownFullscreen[bundleId] = newFSState
            return
        }
        postKeyCombo(keyCode: 3, flags: [.maskControl, .maskCommand]) // Ctrl+Cmd+F
    }

    // MARK: - Background Multi-Window Enumeration & State Sync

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
        if isProbingInBackground {
            pendingReprobe = true
            if forceBroadcast { pendingReprobeForce = true }
            return
        }
        isProbingInBackground = true

        let allowed = allowedBundleIDs
        let workspaceFrontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let workspaceFrontmostBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let screens = orderedScreens().map(\.frame)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let displayCount = max(1, screens.count)

        struct RunningSnap: Sendable {
            let bundleId: String
            let pid: pid_t
            let isHidden: Bool
        }
        var regularByBundle: [String: [RunningSnap]] = [:]
        var accessoryByBundle: [String: [RunningSnap]] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard let bid = app.bundleIdentifier else { continue }
            let snap = RunningSnap(bundleId: bid, pid: app.processIdentifier, isHidden: app.isHidden)
            if app.activationPolicy == .regular {
                regularByBundle[bid, default: []].append(snap)
            } else if app.activationPolicy == .accessory {
                accessoryByBundle[bid, default: []].append(snap)
            }
        }
        var runningByBundle: [String: [RunningSnap]] = accessoryByBundle
        for (bid, snaps) in regularByBundle {
            runningByBundle[bid] = snaps
        }

        let axTrusted = AXIsProcessTrusted()
        let knownFS = lastKnownFullscreen
        let knownDisp = lastKnownDisplayIndex
        let titleCache = cachedWindowTitles

        struct ProbedAppState: Sendable {
            let bundleId: String
            let isRunning: Bool
            let isMinimized: Bool
            let isFullscreen: Bool
            let isFrontmost: Bool
            let displayIndex: Int?
            let isOnOtherSpace: Bool
            let windows: [DeckWindowItem]
            let discoveredTitles: [UInt32: String]
        }

        probeQueue.async { [weak self] in
            let cgWindowsByPID = Self.probeAllCGWindowsByPID(screenFrames: screens, primaryHeight: primaryHeight)
            let effectiveFrontmostPid = (axTrusted ? Self.probeSystemFocusedPID() : nil) ?? workspaceFrontmostPid
            var probed: [ProbedAppState] = []
            probed.reserveCapacity(allowed.count)

            for bundleId in allowed {
                guard let instances = runningByBundle[bundleId], !instances.isEmpty else {
                    probed.append(ProbedAppState(
                        bundleId: bundleId,
                        isRunning: false,
                        isMinimized: false,
                        isFullscreen: false,
                        isFrontmost: false,
                        displayIndex: nil,
                        isOnOtherSpace: false,
                        windows: [],
                        discoveredTitles: [:]
                    ))
                    continue
                }

                var combinedWindows: [DeckWindowItem] = []
                var discoveredTitles: [UInt32: String] = [:]
                var anyHidden = true
                var anyVisibleStandard = false

                for inst in instances {
                    if !inst.isHidden { anyHidden = false }
                    let cgList = cgWindowsByPID[inst.pid] ?? []
                    var cgById: [UInt32: CGWindowEntry] = [:]
                    for entry in cgList {
                        cgById[entry.windowId] = entry
                    }

                    let axWins = Self.probeStandardWindows(for: inst.pid)
                    let menuItems = Self.probeWindowMenuItems(for: inst.pid)
                    let isInstFrontmost = (effectiveFrontmostPid == inst.pid)
                    let focusedAXWinId: UInt32? = isInstFrontmost
                        ? Self.probeBestFocusedWindowID(for: inst.pid, axWins: axWins, cgList: cgList, menuItems: menuItems)
                        : nil

                    var seenWinIds = Set<UInt32>()
                    var pidWindowTitles: [String] = []

                    for (idx, axWin) in axWins.enumerated() {
                        let rawId = Self.probeWindowID(axWin) ?? UInt32(bitPattern: Int32(inst.pid) &* 1000 &+ Int32(idx + 1))
                        seenWinIds.insert(rawId)

                        let cgMatch = cgById[rawId]
                        let rawTitle = Self.probeWindowTitle(axWin)
                        let cgName = cgMatch?.name ?? ""
                        let bestTitle = !rawTitle.isEmpty ? rawTitle : (!cgName.isEmpty ? cgName : (titleCache[rawId] ?? "Window \(idx + 1)"))
                        if !rawTitle.isEmpty {
                            discoveredTitles[rawId] = rawTitle
                        }
                        pidWindowTitles.append(bestTitle)

                        let isMin = inst.isHidden || Self.probeIsWindowMinimized(axWin)
                        let isFS = Self.probeIsWindowFullscreen(axWin) || (cgMatch?.looksFullscreen == true)
                        let isFocused = isInstFrontmost && !isMin && (focusedAXWinId == rawId || (focusedAXWinId == nil && idx == 0))
                        let dispIdx = cgMatch?.displayIndex ?? Self.probeDisplayIndexForAXWindow(axWin, screenFrames: screens, primaryHeight: primaryHeight)
                        let onOtherSpace = !isMin && !isFocused && (cgMatch.map { !$0.isOnscreen } ?? false)

                        if !isMin { anyVisibleStandard = true }

                        combinedWindows.append(DeckWindowItem(
                            windowId: rawId,
                            pid: inst.pid,
                            title: bestTitle,
                            isFocused: isFocused,
                            isMinimized: isMin,
                            isFullscreen: isFS,
                            displayIndex: dispIdx,
                            isOnOtherSpace: onOtherSpace
                        ))
                    }

                    // Match Window-menu items 1-for-1 against active AX windows so duplicate titles work cleanly.
                    var unmatchedMenuItems = menuItems
                    for existingTitle in pidWindowTitles {
                        if let matchIdx = unmatchedMenuItems.firstIndex(where: { Self.windowTitlesMatch(existingTitle, $0.title) }) {
                            unmatchedMenuItems.remove(at: matchIdx)
                        }
                    }

                    // When Accessibility is trusted, AXUIElement already enumerated every real standard window
                    // on active Spaces. Remaining onscreen CGWindows are internal overlays/toolbars (e.g.
                    // Chrome's NSToolbarFullScreenWindow) and must NOT be promoted to separate Deck windows.
                    var offSpaceCandidates = cgList.filter { entry in
                        guard !seenWinIds.contains(entry.windowId) else { return false }
                        if axTrusted && entry.isOnscreen { return false }
                        return true
                    }
                    offSpaceCandidates.sort { a, b in
                        if a.looksFullscreen != b.looksFullscreen { return a.looksFullscreen }
                        return (a.bounds.width * a.bounds.height) > (b.bounds.width * b.bounds.height)
                    }

                    // If this app populates its macOS Window menu, cap off-Space CGWindows to
                    // unmatched non-minimized menu entries so hidden helper CGWindows cannot slip in.
                    let activeMenuPoolCount = unmatchedMenuItems.count
                    if !menuItems.isEmpty {
                        if activeMenuPoolCount == 0 {
                            offSpaceCandidates.removeAll()
                        } else if offSpaceCandidates.count > activeMenuPoolCount {
                            offSpaceCandidates = Array(offSpaceCandidates.prefix(activeMenuPoolCount))
                        }
                    }

                    for cgEntry in offSpaceCandidates {
                        var matchedMenu: ParsedWindowMenuItem?
                        var title = ""
                        if !cgEntry.name.isEmpty {
                            title = cgEntry.name
                            if let matchIdx = unmatchedMenuItems.firstIndex(where: { Self.windowTitlesMatch(cgEntry.name, $0.title) }) {
                                matchedMenu = unmatchedMenuItems.remove(at: matchIdx)
                            }
                        } else if let cached = titleCache[cgEntry.windowId],
                                  let matchIdx = unmatchedMenuItems.firstIndex(where: { Self.windowTitlesMatch(cached, $0.title) }) {
                            matchedMenu = unmatchedMenuItems.remove(at: matchIdx)
                            title = matchedMenu?.title ?? cached
                        } else if let nonMinIdx = unmatchedMenuItems.firstIndex(where: { !$0.isMinimized }) {
                            matchedMenu = unmatchedMenuItems.remove(at: nonMinIdx)
                            title = matchedMenu?.title ?? ""
                        } else if !unmatchedMenuItems.isEmpty {
                            matchedMenu = unmatchedMenuItems.removeFirst()
                            title = matchedMenu?.title ?? ""
                        } else if let cached = titleCache[cgEntry.windowId], !cached.isEmpty {
                            title = cached
                        }

                        if title.isEmpty {
                            title = "Window \(combinedWindows.count + 1)"
                        } else {
                            discoveredTitles[cgEntry.windowId] = title
                        }

                        let isMin = inst.isHidden || (matchedMenu?.isMinimized == true)
                        let isFocused = isInstFrontmost && !isMin && (matchedMenu?.isActive == true) && !combinedWindows.contains(where: \.isFocused)
                        if !isMin { anyVisibleStandard = true }

                        combinedWindows.append(DeckWindowItem(
                            windowId: cgEntry.windowId,
                            pid: inst.pid,
                            title: title,
                            isFocused: isFocused,
                            isMinimized: isMin,
                            isFullscreen: cgEntry.looksFullscreen,
                            displayIndex: cgEntry.displayIndex,
                            isOnOtherSpace: !cgEntry.isOnscreen && !isMin
                        ))
                    }

                    // Synthesize remaining minimized-on-other-Space windows from the Window menu
                    // (e.g. a window minimized to the Dock on another Space whose CGWindow shrank to a thumbnail).
                    for (mIdx, menuEntry) in unmatchedMenuItems.enumerated() where menuEntry.isMinimized {
                        let syntheticId = UInt32(bitPattern: Int32(inst.pid) &* 10_000 &+ Int32(900 + mIdx))
                        discoveredTitles[syntheticId] = menuEntry.title
                        combinedWindows.append(DeckWindowItem(
                            windowId: syntheticId,
                            pid: inst.pid,
                            title: menuEntry.title,
                            isFocused: false,
                            isMinimized: true,
                            isFullscreen: false,
                            displayIndex: knownDisp[bundleId],
                            isOnOtherSpace: true
                        ))
                    }
                }

                // Sort windows cleanly: Focused first, then active-Space visible, then off-Space, then minimized
                combinedWindows.sort { a, b in
                    if a.isFocused != b.isFocused { return a.isFocused }
                    if a.isMinimized != b.isMinimized { return !a.isMinimized }
                    if a.isOnOtherSpace != b.isOnOtherSpace { return !a.isOnOtherSpace }
                    return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
                }

                let appIsMinimized: Bool = {
                    if anyHidden { return true }
                    if !combinedWindows.isEmpty {
                        return combinedWindows.allSatisfy(\.isMinimized)
                    }
                    return false
                }()

                let appIsFullscreen: Bool = {
                    if !combinedWindows.isEmpty {
                        return combinedWindows.contains(where: { !$0.isMinimized && $0.isFullscreen })
                    }
                    return knownFS[bundleId] ?? false
                }()

                let matchesLivePid = effectiveFrontmostPid.map { pid in instances.contains(where: { $0.pid == pid }) } ?? false
                let appIsFrontmost: Bool = {
                    guard !appIsMinimized else { return false }
                    if effectiveFrontmostPid != nil {
                        return matchesLivePid
                    }
                    return workspaceFrontmostBundleId == bundleId
                }()
                let primaryDisplay = combinedWindows.first?.displayIndex ?? knownDisp[bundleId]
                let onOtherSpace = !appIsMinimized && !appIsFrontmost && !combinedWindows.isEmpty && combinedWindows.allSatisfy(\.isOnOtherSpace) && !anyVisibleStandard

                probed.append(ProbedAppState(
                    bundleId: bundleId,
                    isRunning: true,
                    isMinimized: appIsMinimized,
                    isFullscreen: appIsFullscreen,
                    isFrontmost: appIsFrontmost,
                    displayIndex: primaryDisplay,
                    isOnOtherSpace: onOtherSpace,
                    windows: combinedWindows,
                    discoveredTitles: discoveredTitles
                ))
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isProbingInBackground = false

                if let livePid = effectiveFrontmostPid {
                    self.axObserver?.observe(pid: livePid)
                }

                var items: [DeckAppItem] = []
                var signatures: [DeckStateSignature] = []
                var activeWindowIDs = Set<UInt32>()

                for p in probed {
                    guard let url = self.appURL(for: p.bundleId) else { continue }
                    let name = self.installedApps.first(where: { $0.bundleId == p.bundleId })?.name
                        ?? url.deletingPathExtension().lastPathComponent
                    let shouldIncludeIcon = !self.sentIconBundleIDs.contains(p.bundleId)
                    let icon = shouldIncludeIcon ? self.cachedPngIcon(bundleId: p.bundleId, appURL: url) : nil

                    for w in p.windows {
                        activeWindowIDs.insert(w.windowId)
                    }
                    for (wid, t) in p.discoveredTitles {
                        self.cachedWindowTitles[wid] = t
                    }

                    if p.isRunning {
                        self.lastKnownFullscreen[p.bundleId] = p.isFullscreen
                        if let dIdx = p.displayIndex {
                            self.lastKnownDisplayIndex[p.bundleId] = dIdx
                        }
                    } else {
                        self.lastKnownFullscreen.removeValue(forKey: p.bundleId)
                        self.lastKnownDisplayIndex.removeValue(forKey: p.bundleId)
                    }

                    signatures.append(DeckStateSignature(
                        bundleId: p.bundleId,
                        isRunning: p.isRunning,
                        isMinimized: p.isMinimized,
                        isFullscreen: p.isFullscreen,
                        isFrontmost: p.isFrontmost,
                        displayIndex: p.displayIndex,
                        displayCount: displayCount,
                        isOnOtherSpace: p.isOnOtherSpace,
                        windows: p.windows
                    ))
                    items.append(DeckAppItem(
                        bundleId: p.bundleId,
                        name: name,
                        isRunning: p.isRunning,
                        isMinimized: p.isMinimized,
                        isFullscreen: p.isFullscreen,
                        isFrontmost: p.isFrontmost,
                        displayIndex: p.displayIndex,
                        displayCount: displayCount,
                        isOnOtherSpace: p.isOnOtherSpace,
                        windows: p.windows.isEmpty ? nil : p.windows,
                        iconPngBase64: icon
                    ))
                }

                self.cachedWindowTitles = self.cachedWindowTitles.filter { activeWindowIDs.contains($0.key) }

                let changed = (signatures != self.lastSignature)
                self.lastSignature = signatures
                if changed || self.deckItems.count != items.count {
                    self.deckItems = items
                }

                if broadcast && (forceBroadcast || changed) {
                    for item in items where item.iconPngBase64 != nil {
                        self.sentIconBundleIDs.insert(item.bundleId)
                    }
                    self.multiplexer.sendJSON(
                        DeckStateMessage(apps: items),
                        channel: .control,
                        type: ControlOpcode.deckState.rawValue
                    )
                }

                if self.pendingReprobe {
                    let rerunForce = self.pendingReprobeForce
                    self.pendingReprobe = false
                    self.pendingReprobeForce = false
                    self.rebuildDeckItems(broadcast: true, forceBroadcast: rerunForce)
                }
            }
        }
    }

    private func observeWorkspaceEvents() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                        self.axObserver?.observe(pid: frontPid)
                    }
                    self.rebuildDeckItems(broadcast: true, forceBroadcast: false)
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
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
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

    // MARK: - Window Lookup & Cross-Space Menu Switching Helpers

    private func orderedScreens() -> [NSScreen] {
        NSScreen.screens.sorted { a, b in
            if abs(a.frame.minX - b.frame.minX) > 20 {
                return a.frame.minX < b.frame.minX
            }
            return a.frame.minY < b.frame.minY
        }
    }

    private func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .privateState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Background-Safe Nonisolated AX Helpers & Probes

    private nonisolated static func makeAXApp(_ pid: pid_t) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.35)
        return el
    }

    private nonisolated static func probeSystemFocusedPID() -> pid_t? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.25)
        var focusedAppRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &focusedAppRef) == .success,
              let focusedAppRef else {
            return nil
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(focusedAppRef as! AXUIElement, &pid) == .success, pid > 0 else {
            return nil
        }
        return pid
    }

    private nonisolated static func findAXWindowSync(pid: pid_t, windowId: UInt32?, title: String?) -> AXUIElement? {
        let windows = probeStandardWindows(for: pid)
        if let windowId {
            if let exact = windows.first(where: { probeWindowID($0) == windowId }) {
                return exact
            }
        }
        if let title, !title.isEmpty {
            if let byExact = windows.first(where: { probeWindowTitle($0).caseInsensitiveCompare(title) == .orderedSame }) {
                return byExact
            }
            if let byMatch = windows.first(where: { windowTitlesMatch(probeWindowTitle($0), title) }) {
                return byMatch
            }
        }
        return windowId == nil ? primaryStandardWindowSync(for: pid) : nil
    }

    private nonisolated static func isSpecificWindowFocusedSync(pid: pid_t, windowId: UInt32?) -> Bool {
        guard let windowId else { return true }
        let axWins = probeStandardWindows(for: pid)
        guard let focusedId = probeBestFocusedWindowID(for: pid, axWins: axWins, cgList: [], menuItems: []) else {
            return false
        }
        return focusedId == windowId
    }

    private nonisolated static func primaryStandardWindowSync(for pid: pid_t) -> AXUIElement? {
        let appElement = makeAXApp(pid)
        for attr in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attr, &ref) == .success, let ref {
                return (ref as! AXUIElement)
            }
        }
        return visibleStandardWindowSync(for: pid) ?? probeStandardWindows(for: pid).first
    }

    private nonisolated static func visibleStandardWindowSync(for pid: pid_t) -> AXUIElement? {
        probeStandardWindows(for: pid).first(where: { !probeIsWindowMinimized($0) })
    }

    /// Uses the app's native "Window" AXMenuBar menu to switch straight to an off-Space or minimized window!
    private nonisolated static func selectWindowViaMenuBarSync(pid: pid_t, title: String) -> Bool {
        let appElement = makeAXApp(pid)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBarRef else {
            return false
        }
        let menuBar = menuBarRef as! AXUIElement
        var barItemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &barItemsRef) == .success,
              let barItems = barItemsRef as? [AXUIElement] else {
            return false
        }

        for barItem in barItems {
            let barTitle = probeAXTitle(barItem)
            guard barTitle.caseInsensitiveCompare("Window") == .orderedSame else { continue }
            var subMenusRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(barItem, kAXChildrenAttribute as CFString, &subMenusRef) == .success,
                  let subMenus = subMenusRef as? [AXUIElement],
                  let windowMenu = subMenus.first else {
                continue
            }
            var itemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(windowMenu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                  let items = itemsRef as? [AXUIElement] else {
                continue
            }

            // Restrict matching to the actual open-windows portion of the Window menu
            // so we never accidentally press a command item like "Move All to <Display>".
            let parsedEntries = items.map { ($0, buildWindowMenuEntry($0)) }
            let validWindowTitles = Set(extractWindowItemsFromMenuItems(parsedEntries.map(\.1)).map { $0.title.lowercased() })
            let candidateElements = parsedEntries.filter { validWindowTitles.contains($0.1.title.lowercased()) }.map(\.0)
            let searchPool = candidateElements.isEmpty ? items : candidateElements

            if let exact = searchPool.first(where: { probeAXTitle($0).caseInsensitiveCompare(title) == .orderedSame }) {
                return AXUIElementPerformAction(exact, kAXPressAction as CFString) == .success
            }
            if let matched = searchPool.first(where: { windowTitlesMatch(probeAXTitle($0), title) }) {
                return AXUIElementPerformAction(matched, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    private nonisolated static func pressWindowButtonSync(_ win: AXUIElement, attribute: CFString) -> Bool {
        var btnRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, attribute, &btnRef) == .success, let btnRef else {
            return false
        }
        let btn = btnRef as! AXUIElement
        return AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success
    }

    private nonisolated static func setWindowFrameSync(_ win: AXUIElement, origin: CGPoint, size: CGSize) -> Bool {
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

    private nonisolated static func probeWindowID(_ win: AXUIElement) -> UInt32? {
        guard let fn = resolvedAXGetWindowID else { return nil }
        var wid: CGWindowID = 0
        guard fn(win, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    /// Multi-stage focused window resolver for single- & multi-window apps across monitors and Spaces:
    /// 1. `kAXFocusedWindowAttribute` (only when it resolves to a valid window ID)
    /// 2. `kAXMainWindowAttribute` (fallthrough if focused window returned a popover/nil)
    /// 3. Per-window `kAXFocusedAttribute` / `kAXMainAttribute`
    /// 4. Window-menu active checkmark (`✓`) matched to an AX window title
    /// 5. Frontmost onscreen CGWindow z-order for this PID
    private nonisolated static func probeBestFocusedWindowID(
        for pid: pid_t,
        axWins: [AXUIElement],
        cgList: [CGWindowEntry],
        menuItems: [ParsedWindowMenuItem]
    ) -> UInt32? {
        let appElement = makeAXApp(pid)
        let axIds = Set(axWins.compactMap { probeWindowID($0) })

        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &ref) == .success,
           let ref,
           let wid = probeWindowID(ref as! AXUIElement),
           axIds.isEmpty || axIds.contains(wid) {
            return wid
        }

        ref = nil
        if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &ref) == .success,
           let ref,
           let wid = probeWindowID(ref as! AXUIElement),
           axIds.isEmpty || axIds.contains(wid) {
            return wid
        }

        // Check individual AX windows for AXFocused or AXMain
        for win in axWins {
            var boolRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXFocusedAttribute as CFString, &boolRef) == .success,
               (boolRef as? Bool) == true,
               let wid = probeWindowID(win) {
                return wid
            }
        }
        for win in axWins {
            var boolRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXMainAttribute as CFString, &boolRef) == .success,
               (boolRef as? Bool) == true,
               let wid = probeWindowID(win) {
                return wid
            }
        }

        // Check Window-menu active checkmark ("✓") matched against AX windows
        if let activeMenu = menuItems.first(where: \.isActive) {
            for win in axWins {
                if windowTitlesMatch(probeWindowTitle(win), activeMenu.title),
                   let wid = probeWindowID(win) {
                    return wid
                }
            }
        }

        // Fallback to topmost onscreen WindowServer z-order belonging to this PID
        if let topCG = cgList.filter({ $0.isOnscreen && (axIds.isEmpty || axIds.contains($0.windowId)) })
            .min(by: { $0.zOrder < $1.zOrder }) {
            return topCG.windowId
        }
        return nil
    }

    private nonisolated static func probeWindowTitle(_ win: AXUIElement) -> String {
        probeAXTitle(win)
    }

    private nonisolated static func probeAXTitle(_ el: AXUIElement) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &ref) == .success,
              let str = ref as? String else {
            return ""
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func probeAXFrame(_ win: AXUIElement) -> CGRect? {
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

    private nonisolated static func probeDisplayIndexForAXWindow(
        _ win: AXUIElement,
        screenFrames: [CGRect],
        primaryHeight: CGFloat
    ) -> Int? {
        guard primaryHeight > 0, let rect = probeAXFrame(win) else { return nil }
        let cocoaCenter = CGPoint(x: rect.midX, y: primaryHeight - rect.midY)
        for (idx, frame) in screenFrames.enumerated() {
            if frame.contains(cocoaCenter) { return idx + 1 }
        }
        return nil
    }

    public nonisolated static func isLikelyPhantomCGWindow(
        rect: CGRect,
        isOnscreen: Bool,
        alpha: Double,
        primaryHeight: CGFloat,
        screenFrames: [CGRect]
    ) -> Bool {
        if alpha <= 0.01 { return true }
        if rect.width < 160 || rect.height < 160 { return true }

        // macOS allocates a hidden 500x500 backing window at Cocoa origin (0, 0)
        // (CG origin (0, primaryHeight - 500)) for Cocoa/Chromium/Tauri/SwiftUI apps.
        if !isOnscreen
            && abs(rect.origin.x) <= 2
            && abs(rect.origin.y - (primaryHeight - 500)) <= 2
            && abs(rect.width - 500) <= 2
            && abs(rect.height - 500) <= 2 {
            return true
        }

        // Fullscreen toolbar/menu-bar overlay container (e.g. Chrome's NSToolbarFullScreenWindow)
        if rect.height <= 200 {
            for frame in screenFrames {
                let topCGY = primaryHeight - frame.maxY
                if abs(rect.width - frame.width) <= 4
                    && abs(rect.minX - frame.minX) <= 4
                    && abs(rect.minY - topCGY) <= 4 {
                    return true
                }
            }
        }
        return false
    }

    public nonisolated static func windowTitlesMatch(_ a: String, _ b: String) -> Bool {
        let lhs = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = b.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs.caseInsensitiveCompare(rhs) == .orderedSame { return true }
        let shorter = min(lhs.count, rhs.count)
        if shorter >= 4 && (lhs.localizedCaseInsensitiveContains(rhs) || rhs.localizedCaseInsensitiveContains(lhs)) {
            return true
        }
        // Handle macOS/Chrome middle- or end-truncated Window menu titles containing "…"
        for (truncated, full) in [(lhs, rhs), (rhs, lhs)] {
            if let range = truncated.range(of: "…") ?? truncated.range(of: "...") {
                let prefix = String(truncated[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let suffix = String(truncated[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                let prefixOK = prefix.count >= 4 && full.lowercased().hasPrefix(prefix.lowercased())
                let suffixOK = suffix.isEmpty || full.lowercased().hasSuffix(suffix.lowercased())
                if prefixOK && suffixOK { return true }
            }
        }
        return false
    }

    public nonisolated static func extractWindowTitlesFromMenuItems(_ entries: [WindowMenuEntry]) -> [String] {
        extractWindowItemsFromMenuItems(entries).map(\.title)
    }

    public nonisolated static func extractWindowItemsFromMenuItems(_ entries: [WindowMenuEntry]) -> [ParsedWindowMenuItem] {
        let alwaysExcludedExact: Set<String> = [
            "minimize", "minimize all", "zoom", "zoom all", "fill", "center",
            "move & resize", "full screen tile", "tile window to left of screen",
            "tile window to right of screen", "move window to left side of screen",
            "move window to right side of screen", "replace tiled window",
            "remove window from set", "bring all to front", "arrange in front",
            "merge all windows", "show previous tab", "show next tab",
            "select next tab", "select previous tab", "move tab to new window",
            "duplicate tab", "pin tab", "mute site", "close other tabs",
            "show as tab", "show tab bar", "show all tabs", "close window",
            "cycle through windows", "name window...", "name window…",
            "switch window...", "switch window…", "downloads", "history",
            "extensions", "task manager", "bookmarks", "bookmark manager",
            "developer", "tab overview", "always show toolbar in full screen",
            "always show full urls", "confirm to quit"
        ]
        let displayMovePrefixes = [
            "move to ", "move all to ", "move window to ", "tile window ",
            "replace tiled ", "remove window from "
        ]
        let extraCommandPrefixes = [
            "always show ", "group tab", "move tab ", "switch window"
        ]

        func isDisplayOrSystemCommand(_ entry: WindowMenuEntry, strictCommands: Bool) -> Bool {
            if entry.isSeparator || entry.title.isEmpty { return true }
            if entry.hasSubmenu || entry.hasCmdShortcut || !entry.isEnabled { return true }
            let lower = entry.title.lowercased()
            if alwaysExcludedExact.contains(lower) { return true }
            if entry.markChar.isEmpty && displayMovePrefixes.contains(where: { lower.hasPrefix($0) }) {
                return true
            }
            if strictCommands && extraCommandPrefixes.contains(where: { lower.hasPrefix($0) }) {
                return true
            }
            return false
        }

        func splitSections(_ slice: ArraySlice<WindowMenuEntry>) -> [[WindowMenuEntry]] {
            var sections: [[WindowMenuEntry]] = []
            var current: [WindowMenuEntry] = []
            for item in slice {
                if item.isSeparator || item.title.isEmpty {
                    if !current.isEmpty {
                        sections.append(current)
                        current = []
                    }
                } else {
                    current.append(item)
                }
            }
            if !current.isEmpty {
                sections.append(current)
            }
            return sections
        }

        func isWindowMark(_ mark: String) -> Bool {
            mark == "✓" || mark == "♦" || mark == "•" || mark == "–" || mark == "-"
        }

        func toParsed(_ section: [WindowMenuEntry]) -> [ParsedWindowMenuItem] {
            section.map { entry in
                ParsedWindowMenuItem(
                    title: entry.title,
                    isMinimized: entry.markChar == "♦",
                    isActive: entry.markChar == "✓"
                )
            }
        }

        // Standard AppKit/Chromium/Electron Window menus place all open windows
        // strictly AFTER "Bring All to Front" (with macOS 15+/26+ sometimes adding
        // "Move to <Display>" / "Move All to <Display>" below the window list).
        if let bringIdx = entries.firstIndex(where: {
            let lower = $0.title.lowercased()
            return lower == "bring all to front" || lower == "arrange in front"
        }) {
            let afterBring = entries[(bringIdx + 1)...]
            let candidateSections = splitSections(afterBring).compactMap { sec -> [WindowMenuEntry]? in
                let filtered = sec.filter { !isDisplayOrSystemCommand($0, strictCommands: false) }
                return filtered.isEmpty ? nil : filtered
            }
            if let marked = candidateSections.first(where: { $0.contains(where: { isWindowMark($0.markChar) }) }) {
                return toParsed(marked)
            }
            return candidateSections.first.map(toParsed) ?? []
        }

        // Fallback for custom Window menus without "Bring All to Front":
        let candidateSections = splitSections(entries[...]).compactMap { sec -> [WindowMenuEntry]? in
            let filtered = sec.filter { !isDisplayOrSystemCommand($0, strictCommands: true) }
            return filtered.isEmpty ? nil : filtered
        }
        if let marked = candidateSections.last(where: { $0.contains(where: { isWindowMark($0.markChar) }) }) {
            return toParsed(marked)
        }
        return candidateSections.last.map(toParsed) ?? []
    }

    private nonisolated static func probeAllCGWindowsByPID(
        screenFrames: [CGRect],
        primaryHeight: CGFloat
    ) -> [pid_t: [CGWindowEntry]] {
        guard primaryHeight > 0,
              let rawList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }

        var byPID: [pid_t: [CGWindowEntry]] = [:]
        for (zIdx, info) in rawList.enumerated() {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pidInt = info[kCGWindowOwnerPID as String] as? Int32,
                  let winNum = info[kCGWindowNumber as String] as? UInt32,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            if isLikelyPhantomCGWindow(
                rect: cgRect,
                isOnscreen: isOnscreen,
                alpha: alpha,
                primaryHeight: primaryHeight,
                screenFrames: screenFrames
            ) {
                continue
            }

            let name = (info[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let cocoaCenter = CGPoint(x: cgRect.midX, y: primaryHeight - cgRect.midY)

            var matchedDisplayIndex: Int?
            var matchedFrame: CGRect?
            for (idx, frame) in screenFrames.enumerated() {
                if frame.contains(cocoaCenter) {
                    matchedDisplayIndex = idx + 1
                    matchedFrame = frame
                    break
                }
            }
            if matchedDisplayIndex == nil, let nearest = screenFrames.enumerated().min(by: {
                hypot($0.element.midX - cocoaCenter.x, $0.element.midY - cocoaCenter.y) <
                hypot($1.element.midX - cocoaCenter.x, $1.element.midY - cocoaCenter.y)
            }) {
                matchedDisplayIndex = nearest.offset + 1
                matchedFrame = nearest.element
            }

            let looksFS: Bool = {
                guard let frame = matchedFrame else { return false }
                return abs(cgRect.width - frame.width) <= 4 && abs(cgRect.height - frame.height) <= 4
            }()

            byPID[pidInt, default: []].append(CGWindowEntry(
                windowId: winNum,
                pid: pidInt,
                name: name,
                bounds: cgRect,
                displayIndex: matchedDisplayIndex,
                isOnscreen: isOnscreen,
                looksFullscreen: looksFS,
                zOrder: zIdx
            ))
        }
        return byPID
    }

    private nonisolated static func probeStandardWindows(for pid: pid_t) -> [AXUIElement] {
        let appElement = makeAXApp(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let allWindows = value as? [AXUIElement] else {
            return []
        }
        let excludedSubroles: Set<String> = [
            "AXDialog",
            "AXSystemDialog",
            "AXFloatingWindow",
            "AXSystemFloatingWindow",
            "AXSheet",
            "AXDrawer",
            "AXPopover",
            "AXHelpTag",
            "AXUnknown"
        ]
        return allWindows.filter { win in
            var subroleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success,
               let subrole = subroleRef as? String {
                if subrole == (kAXStandardWindowSubrole as String) { return true }
                if excludedSubroles.contains(subrole) { return false }
            }
            if probeIsWindowMinimized(win) { return true }
            if let rect = probeAXFrame(win) {
                return rect.width >= 160 && rect.height >= 160
            }
            return false
        }
    }

    private nonisolated static func buildWindowMenuEntry(_ item: AXUIElement) -> WindowMenuEntry {
        let title = probeAXTitle(item)

        var markRef: CFTypeRef?
        let mark: String = (AXUIElementCopyAttributeValue(item, "AXMenuItemMarkChar" as CFString, &markRef) == .success)
            ? ((markRef as? String) ?? "")
            : ""

        var cmdCharRef: CFTypeRef?
        let hasCmdChar = AXUIElementCopyAttributeValue(item, "AXMenuItemCmdChar" as CFString, &cmdCharRef) == .success
            && !((cmdCharRef as? String)?.isEmpty ?? true)

        var cmdVKeyRef: CFTypeRef?
        let hasCmdVKey = AXUIElementCopyAttributeValue(item, "AXMenuItemCmdVirtualKey" as CFString, &cmdVKeyRef) == .success
            && ((cmdVKeyRef as? Int) ?? 0) != 0

        var childrenRef: CFTypeRef?
        let hasSubmenu = AXUIElementCopyAttributeValue(item, kAXChildrenAttribute as CFString, &childrenRef) == .success
            && !((childrenRef as? [AXUIElement])?.isEmpty ?? true)

        var enabledRef: CFTypeRef?
        let isEnabled = (AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef) == .success)
            ? ((enabledRef as? Bool) ?? true)
            : true

        var roleDescRef: CFTypeRef?
        let roleDesc = (AXUIElementCopyAttributeValue(item, kAXRoleDescriptionAttribute as CFString, &roleDescRef) == .success)
            ? ((roleDescRef as? String)?.lowercased() ?? "")
            : ""

        let isSep = title.isEmpty || roleDesc.contains("separator")
        return WindowMenuEntry(
            title: title,
            markChar: mark,
            hasCmdShortcut: hasCmdChar || hasCmdVKey,
            hasSubmenu: hasSubmenu,
            isEnabled: isEnabled,
            isSeparator: isSep
        )
    }

    private nonisolated static func probeWindowMenuItems(for pid: pid_t) -> [ParsedWindowMenuItem] {
        let appElement = makeAXApp(pid)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBarRef else {
            return []
        }
        let menuBar = menuBarRef as! AXUIElement
        var barItemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &barItemsRef) == .success,
              let barItems = barItemsRef as? [AXUIElement] else {
            return []
        }

        for barItem in barItems {
            guard probeAXTitle(barItem).caseInsensitiveCompare("Window") == .orderedSame else { continue }
            var subMenusRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(barItem, kAXChildrenAttribute as CFString, &subMenusRef) == .success,
                  let subMenus = subMenusRef as? [AXUIElement],
                  let windowMenu = subMenus.first else {
                continue
            }
            var itemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(windowMenu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                  let items = itemsRef as? [AXUIElement] else {
                continue
            }

            let entries = items.map { buildWindowMenuEntry($0) }
            return extractWindowItemsFromMenuItems(entries)
        }
        return []
    }

    private nonisolated static func probeIsWindowMinimized(_ win: AXUIElement) -> Bool {
        var minimizedRef: CFTypeRef?
        let ok = AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minimizedRef) == .success
        return ok && (minimizedRef as? Bool == true)
    }

    private nonisolated static func probeIsWindowFullscreen(_ win: AXUIElement) -> Bool {
        var fsRef: CFTypeRef?
        let ok = AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success
        return ok && (fsRef as? Bool == true)
    }
}
