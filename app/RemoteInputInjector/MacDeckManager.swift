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
    let displayIndex: Int?
    let displayCount: Int
    let isOnOtherSpace: Bool
}

private struct WindowPlacementSnapshot {
    let displayIndex: Int?
    let isOnOtherSpace: Bool
    let looksFullscreenByBounds: Bool
    let hasStandardLayerWindow: Bool
}

/// Manages the user's pinned Mac apps ("Deck") with full multi-monitor & macOS Space awareness.
///
/// Smart Tap Rules (evaluated authoritatively on macOS at the moment the tap arrives):
/// - Closed -> Launch app
/// - Minimized/Hidden -> Restore & focus on its current display/Space
/// - Running & Unfocused (same Space, another Space, fullscreen Space, or another monitor) ->
///   Switch to its Space & focus it WITHOUT altering its fullscreen/windowed state or moving monitors
/// - Running & Already Focused -> Toggle Fullscreen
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
    private var lastSignature: [DeckStateSignature] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activeObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var isProbingInBackground = false
    private let probeQueue = DispatchQueue(label: "dev.jync.deck-probe", qos: .utility)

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
        sentIconBundleIDs.removeAll()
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
        let frontmostBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        Task { @MainActor [weak self] in
            guard let self else { return }

            switch action {
            case .smartTap:
                await self.performSmartTap(
                    bundleId: bundleId,
                    running: running,
                    frontmostBundleId: frontmostBundleId
                )

            case .launch, .focus:
                await self.openOrFocusPreservingSpace(bundleId: bundleId, running: running)

            case .minimize:
                if let running {
                    await self.minimizeApplication(running)
                }

            case .maximize:
                if let running {
                    await self.openOrFocusPreservingSpace(bundleId: bundleId, running: running)
                    try? await Task.sleep(nanoseconds: 160_000_000)
                    await self.maximizeApplication(running, bundleId: bundleId)
                } else {
                    await self.openOrFocusPreservingSpace(bundleId: bundleId, running: nil)
                }

            case .toggleFullscreen:
                if let running {
                    let placement = self.windowPlacementByPID()[running.processIdentifier]
                    if self.isApplicationMinimized(running, placement: placement) {
                        // Restore first, then enter fullscreen if user explicitly swiped up / chose Fullscreen.
                        await self.openOrFocusPreservingSpace(bundleId: bundleId, running: running)
                        try? await Task.sleep(nanoseconds: 240_000_000)
                        self.toggleFullscreenFrontWindow(pid: running.processIdentifier, bundleId: bundleId)
                    } else {
                        let alreadyFrontmost = (frontmostBundleId == bundleId)
                        if !alreadyFrontmost {
                            await self.focusApplicationPreservingFullscreen(bundleId: bundleId, running: running)
                            // Wait long enough for any Space swoosh animation to land before toggling fullscreen.
                            try? await Task.sleep(nanoseconds: placement?.isOnOtherSpace == true ? 480_000_000 : 140_000_000)
                        }
                        self.toggleFullscreenFrontWindow(pid: running.processIdentifier, bundleId: bundleId)
                    }
                } else {
                    await self.openOrFocusPreservingSpace(bundleId: bundleId, running: nil)
                }

            case .moveToNextDisplay:
                if let running {
                    await self.moveApplicationToNextDisplay(running, bundleId: bundleId)
                }

            case .quit:
                running?.terminate()
                self.lastKnownFullscreen.removeValue(forKey: bundleId)
                self.lastKnownDisplayIndex.removeValue(forKey: bundleId)
            }

            // Refresh quickly and again after macOS Space/fullscreen animation completes.
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.rebuildDeckItems(broadcast: true, forceBroadcast: true)
            try? await Task.sleep(nanoseconds: 700_000_000)
            self.rebuildDeckItems(broadcast: true, forceBroadcast: false)
        }
    }

    // MARK: - Smart Tap Logic (Authoritative on macOS)

    private func performSmartTap(
        bundleId: String,
        running: NSRunningApplication?,
        frontmostBundleId: String?
    ) async {
        // 1. Not running -> launch
        guard let running else {
            await openOrFocusPreservingSpace(bundleId: bundleId, running: nil)
            return
        }

        let placement = windowPlacementByPID()[running.processIdentifier]
        let minimized = isApplicationMinimized(running, placement: placement)

        // 2. Minimized or hidden -> restore & focus on its current display/Space
        if minimized {
            await openOrFocusPreservingSpace(bundleId: bundleId, running: running)
            return
        }

        // 3. Running & NOT currently focused -> switch to its Space/Monitor & focus ONLY
        //    (strictly preserves fullscreen or windowed state!)
        if frontmostBundleId != bundleId {
            let hasWindow = placement?.hasStandardLayerWindow == true || !standardWindows(for: running.processIdentifier).isEmpty
            await focusApplicationPreservingFullscreen(bundleId: bundleId, running: running, hasOpenWindow: hasWindow)
            return
        }

        // 4. Already focused & visible -> toggle Fullscreen!
        toggleFullscreenFrontWindow(pid: running.processIdentifier, bundleId: bundleId)
    }

    // MARK: - Space- & Monitor-Preserving Activation & Window Actions

    private func openOrFocusPreservingSpace(bundleId: String, running: NSRunningApplication?) async {
        if let running {
            unminimizeWindows(pid: running.processIdentifier)
            running.unhide()
            await focusApplicationPreservingFullscreen(bundleId: bundleId, running: running)
            if let win = primaryStandardWindow(for: running.processIdentifier), !isWindowFullscreen(win) {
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

    /// Brings an already-running app to the front and lets macOS swoosh to its existing Space
    /// (including a Fullscreen Space on any connected monitor) WITHOUT modifying its fullscreen state.
    private func focusApplicationPreservingFullscreen(
        bundleId: String,
        running: NSRunningApplication,
        hasOpenWindow: Bool = true
    ) async {
        running.unhide()
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: running)
            running.activate(options: [])
        } else {
            running.activate(options: [.activateIgnoringOtherApps])
        }

        // Only invoke slower LaunchServices `openApplication` when the app has zero open windows
        // (so apps like Finder/Safari/Chrome open a fresh window without adding latency to normal focus switches).
        if !hasOpenWindow, let url = running.bundleURL ?? appURL(for: bundleId) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.hides = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
    }

    private func minimizeApplication(_ running: NSRunningApplication) async {
        let pid = running.processIdentifier
        let placement = windowPlacementByPID()[pid]
        let isFS = isApplicationFullscreen(pid: pid, bundleId: running.bundleIdentifier ?? "", placement: placement)

        if isFS {
            // macOS forbids minimizing a native fullscreen Space window directly; hide cleanly instead.
            running.hide()
            return
        }

        if let win = visibleStandardWindow(for: pid) {
            if AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                return
            }
            if pressWindowButton(win, attribute: kAXMinimizeButtonAttribute as CFString) {
                return
            }
        }
        running.hide()
    }

    private func maximizeApplication(_ running: NSRunningApplication, bundleId: String) async {
        let pid = running.processIdentifier
        guard let win = primaryStandardWindow(for: pid) else { return }

        if isWindowFullscreen(win) {
            _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
            lastKnownFullscreen[bundleId] = false
            try? await Task.sleep(nanoseconds: 500_000_000)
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

    private func moveApplicationToNextDisplay(_ running: NSRunningApplication, bundleId: String) async {
        let screens = orderedScreens()
        guard screens.count > 1,
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return
        }

        await openOrFocusPreservingSpace(bundleId: bundleId, running: running)
        try? await Task.sleep(nanoseconds: 200_000_000)

        let pid = running.processIdentifier
        guard let win = primaryStandardWindow(for: pid) else { return }

        let wasFullscreen = isWindowFullscreen(win)
        if wasFullscreen {
            _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
            lastKnownFullscreen[bundleId] = false
            try? await Task.sleep(nanoseconds: 650_000_000)
        }

        let currentScreen = screenContaining(window: win) ?? NSScreen.main ?? screens[0]
        let currentIdx = screens.firstIndex(where: { $0 == currentScreen }) ?? 0
        let nextScreen = screens[(currentIdx + 1) % screens.count]

        let visible = nextScreen.visibleFrame
        let currentSize = windowFrame(win)?.size ?? CGSize(width: min(1100, visible.width * 0.85), height: min(760, visible.height * 0.85))
        let newWidth = min(currentSize.width, visible.width)
        let newHeight = min(currentSize.height, visible.height)
        let newOrigin = CGPoint(
            x: visible.minX + (visible.width - newWidth) * 0.5,
            y: primaryHeight - (visible.minY + (visible.height + newHeight) * 0.5)
        )

        _ = setWindowFrame(win, origin: newOrigin, size: CGSize(width: newWidth, height: newHeight))
        lastKnownDisplayIndex[bundleId] = ((currentIdx + 1) % screens.count) + 1

        if wasFullscreen {
            try? await Task.sleep(nanoseconds: 250_000_000)
            _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
            lastKnownFullscreen[bundleId] = true
        }
    }

    private func toggleFullscreenFrontWindow(pid: pid_t, bundleId: String) {
        if let win = visibleStandardWindow(for: pid) ?? primaryStandardWindow(for: pid) {
            let currentlyFS = isWindowFullscreen(win)
            let target: CFBoolean = currentlyFS ? kCFBooleanFalse : kCFBooleanTrue
            if AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, target) == .success {
                lastKnownFullscreen[bundleId] = !currentlyFS
                return
            }
            if pressWindowButton(win, attribute: "AXFullScreenButton" as CFString) {
                lastKnownFullscreen[bundleId] = !currentlyFS
                return
            }
        }
        // Universal macOS fallback (Ctrl + Cmd + F) for Chrome/Electron/apps where AXFullScreen is read-only.
        postKeyCombo(keyCode: 3, flags: [.maskControl, .maskCommand])
    }

    // MARK: - Cross-Space & Multi-Monitor Introspection (`CGWindowList` + `AXUIElement`)

    /// Deterministic left-to-right ordering of connected displays (1-based index shown as D1, D2, ...).
    private func orderedScreens() -> [NSScreen] {
        NSScreen.screens.sorted { a, b in
            if abs(a.frame.minX - b.frame.minX) > 20 {
                return a.frame.minX < b.frame.minX
            }
            return a.frame.minY < b.frame.minY
        }
    }

    /// Scans all layer-0 application windows across ALL macOS Spaces and ALL monitors.
    private func windowPlacementByPID() -> [pid_t: WindowPlacementSnapshot] {
        let screens = orderedScreens()
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return [:] }
        guard let rawList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }

        // Track best window snapshot per PID (preferring onscreen or largest standard window).
        var result: [pid_t: (score: CGFloat, snapshot: WindowPlacementSnapshot)] = [:]

        for info in rawList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pidInt = info[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            // Skip tiny utility/helper/cursor windows.
            guard cgRect.width >= 120, cgRect.height >= 120 else { continue }

            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let cocoaCenter = CGPoint(x: cgRect.midX, y: primaryHeight - cgRect.midY)

            var matchedDisplayIndex: Int?
            var matchedScreen: NSScreen?
            for (idx, screen) in screens.enumerated() {
                if screen.frame.contains(cocoaCenter) {
                    matchedDisplayIndex = idx + 1
                    matchedScreen = screen
                    break
                }
            }
            if matchedDisplayIndex == nil, let nearest = screens.enumerated().min(by: {
                hypot($0.element.frame.midX - cocoaCenter.x, $0.element.frame.midY - cocoaCenter.y) <
                hypot($1.element.frame.midX - cocoaCenter.x, $1.element.frame.midY - cocoaCenter.y)
            }) {
                matchedDisplayIndex = nearest.offset + 1
                matchedScreen = nearest.element
            }

            // Native macOS Fullscreen windows span the full screen frame (including menu bar height).
            let looksFS: Bool = {
                guard let screen = matchedScreen else { return false }
                let widthMatch = abs(cgRect.width - screen.frame.width) <= 4
                let heightMatch = abs(cgRect.height - screen.frame.height) <= 4
                return widthMatch && heightMatch
            }()

            let area = cgRect.width * cgRect.height
            let score = area + (isOnscreen ? 10_000_000 : 0) + (looksFS ? 5_000_000 : 0)

            let snap = WindowPlacementSnapshot(
                displayIndex: matchedDisplayIndex,
                isOnOtherSpace: !isOnscreen,
                looksFullscreenByBounds: looksFS,
                hasStandardLayerWindow: true
            )

            if let existing = result[pidInt] {
                if score > existing.score {
                    result[pidInt] = (score, snap)
                }
            } else {
                result[pidInt] = (score, snap)
            }
        }

        return result.mapValues(\.snapshot)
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
        if isProbingInBackground && !forceBroadcast { return }
        isProbingInBackground = true

        // Snapshot cheap AppKit metadata on MainActor, then run ALL AXUIElement & CGWindowList IPC off MainActor!
        let allowed = allowedBundleIDs
        let frontmostID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let screens = orderedScreens().map(\.frame)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let displayCount = max(1, screens.count)

        struct RunningSnap: Sendable {
            let bundleId: String
            let pid: pid_t
            let isHidden: Bool
        }
        var runningByBundle: [String: RunningSnap] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let bid = app.bundleIdentifier {
                runningByBundle[bid] = RunningSnap(bundleId: bid, pid: app.processIdentifier, isHidden: app.isHidden)
            }
        }
        let knownFS = lastKnownFullscreen
        let knownDisp = lastKnownDisplayIndex

        struct ProbedAppState: Sendable {
            let bundleId: String
            let isRunning: Bool
            let isMinimized: Bool
            let isFullscreen: Bool
            let isFrontmost: Bool
            let displayIndex: Int?
            let isOnOtherSpace: Bool
        }

        probeQueue.async { [weak self] in
            let placements = Self.probeWindowPlacementByPID(screenFrames: screens, primaryHeight: primaryHeight)
            var probed: [ProbedAppState] = []
            probed.reserveCapacity(allowed.count)

            for bundleId in allowed {
                guard let run = runningByBundle[bundleId] else {
                    probed.append(ProbedAppState(
                        bundleId: bundleId,
                        isRunning: false,
                        isMinimized: false,
                        isFullscreen: false,
                        isFrontmost: false,
                        displayIndex: nil,
                        isOnOtherSpace: false
                    ))
                    continue
                }

                let placement = placements[run.pid]
                let axWins = Self.probeStandardWindows(for: run.pid)

                let isMinimized: Bool = {
                    if run.isHidden { return true }
                    if !axWins.isEmpty {
                        let allMin = axWins.allSatisfy { Self.probeIsWindowMinimized($0) }
                        if allMin {
                            return placement?.looksFullscreenByBounds != true
                        }
                        return false
                    }
                    return false
                }()

                let isFullscreen: Bool = {
                    if !axWins.isEmpty {
                        return axWins.contains(where: { Self.probeIsWindowFullscreen($0) })
                    }
                    if placement?.looksFullscreenByBounds == true {
                        return true
                    }
                    return knownFS[bundleId] ?? false
                }()

                let isFrontmost = (frontmostID == bundleId) && !isMinimized
                let displayIndex = placement?.displayIndex ?? knownDisp[bundleId]
                let isOnOtherSpace = !isMinimized && !isFrontmost && (placement?.isOnOtherSpace ?? false)

                probed.append(ProbedAppState(
                    bundleId: bundleId,
                    isRunning: true,
                    isMinimized: isMinimized,
                    isFullscreen: isFullscreen,
                    isFrontmost: isFrontmost,
                    displayIndex: displayIndex,
                    isOnOtherSpace: isOnOtherSpace
                ))
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isProbingInBackground = false

                var items: [DeckAppItem] = []
                var signatures: [DeckStateSignature] = []

                for p in probed {
                    guard let url = self.appURL(for: p.bundleId) else { continue }
                    let name = self.installedApps.first(where: { $0.bundleId == p.bundleId })?.name
                        ?? url.deletingPathExtension().lastPathComponent
                    let shouldIncludeIcon = !self.sentIconBundleIDs.contains(p.bundleId)
                    let icon = shouldIncludeIcon ? self.cachedPngIcon(bundleId: p.bundleId, appURL: url) : nil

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
                        isOnOtherSpace: p.isOnOtherSpace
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
                        iconPngBase64: icon
                    ))
                }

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
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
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

    // MARK: - Background-Safe Nonisolated Probes

    private nonisolated static func probeWindowPlacementByPID(
        screenFrames: [CGRect],
        primaryHeight: CGFloat
    ) -> [pid_t: WindowPlacementSnapshot] {
        guard primaryHeight > 0,
              let rawList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }

        var result: [pid_t: (score: CGFloat, snapshot: WindowPlacementSnapshot)] = [:]
        for info in rawList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pidInt = info[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            guard cgRect.width >= 120, cgRect.height >= 120 else { continue }

            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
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

            let area = cgRect.width * cgRect.height
            let score = area + (isOnscreen ? 10_000_000 : 0) + (looksFS ? 5_000_000 : 0)
            let snap = WindowPlacementSnapshot(
                displayIndex: matchedDisplayIndex,
                isOnOtherSpace: !isOnscreen,
                looksFullscreenByBounds: looksFS,
                hasStandardLayerWindow: true
            )
            if let existing = result[pidInt] {
                if score > existing.score { result[pidInt] = (score, snap) }
            } else {
                result[pidInt] = (score, snap)
            }
        }
        return result.mapValues(\.snapshot)
    }

    private nonisolated static func probeStandardWindows(for pid: pid_t) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let allWindows = value as? [AXUIElement] else {
            return []
        }
        let standard = allWindows.filter { win in
            var subroleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success,
               let subrole = subroleRef as? String {
                if subrole == (kAXStandardWindowSubrole as String) { return true }
                if subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXFloatingWindow" {
                    return false
                }
            }
            return true
        }
        return standard.isEmpty ? allWindows : standard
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

    private func isApplicationMinimized(_ app: NSRunningApplication, placement: WindowPlacementSnapshot?) -> Bool {
        if app.isHidden { return true }
        let windows = standardWindows(for: app.processIdentifier)
        if !windows.isEmpty {
            let allAXMin = windows.allSatisfy { isWindowMinimized($0) }
            if allAXMin {
                // If an off-Space fullscreen window exists in CGWindowList, the app is NOT minimized.
                if placement?.looksFullscreenByBounds == true {
                    return false
                }
                return true
            }
            return false
        }
        // No AX windows on the active Space: if CGWindowList shows a standard window on another Space, it's open!
        return false
    }

    private func isApplicationFullscreen(pid: pid_t, bundleId: String, placement: WindowPlacementSnapshot?) -> Bool {
        let axWins = standardWindows(for: pid)
        if !axWins.isEmpty {
            let axFS = axWins.contains(where: { isWindowFullscreen($0) })
            lastKnownFullscreen[bundleId] = axFS
            return axFS
        }
        // App lives on another Space (off-Space windows are hidden from AXUIElement):
        // infer reliably from full-display CGWindowBounds + last known AX fullscreen state.
        if let placement, placement.looksFullscreenByBounds {
            lastKnownFullscreen[bundleId] = true
            return true
        }
        return lastKnownFullscreen[bundleId] ?? false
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
