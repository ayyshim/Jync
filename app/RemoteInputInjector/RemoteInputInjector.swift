import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Combine
import Multiplexer

/// Injects native macOS mouse movement, clicks, two-finger scrolling, keyboard shortcuts,
/// and UTF-8 text received from Android's wireless Trackpad & Keyboard mode via CoreGraphics `CGEvent`.
public final class RemoteInputInjector: ObservableObject, @unchecked Sendable {
    @Published public private(set) var accessibilityGranted: Bool = false
    @Published public var isEnabled: Bool = true
    @Published public var pointerSensitivity: Double = 1.4
    @Published public var naturalScrolling: Bool = true
    public var activeDisplayBoundsProvider: (@Sendable () -> CGRect?)?

    private let injectQueue = DispatchQueue(label: "dev.jync.remote-input", qos: .userInteractive)
    private let privateEventSource = CGEventSource(stateID: .privateState)
    private let multiplexer: ChannelMultiplexer
    private var leftButtonDown = false
    private var lastLeftClickTime: TimeInterval = 0
    private var lastLeftClickLocation: CGPoint = .zero
    private var leftClickStreak: Int64 = 0
    private var cachedBounds: CGRect = .zero
    private var trackedCursor: CGPoint?
    private var lastMoveTimestamp: TimeInterval = 0
    private var activeObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer
        self.accessibilityGranted = Self.checkAccessibilityPermission(prompt: false)
        self.cachedBounds = Self.computeDesktopBounds()

        multiplexer.register(channel: .input) { [weak self] frame in
            self?.handleInputFrame(frame)
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshPermission(prompt: false)
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let updated = Self.computeDesktopBounds()
            self?.injectQueue.async {
                self?.cachedBounds = updated
                self?.trackedCursor = nil
            }
        }
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    @discardableResult
    public static func checkAccessibilityPermission(prompt: Bool) -> Bool {
        if !prompt {
            return AXIsProcessTrusted()
        }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func refreshPermission(prompt: Bool = false) {
        let granted = Self.checkAccessibilityPermission(prompt: prompt)
        DispatchQueue.main.async {
            if self.accessibilityGranted != granted {
                self.accessibilityGranted = granted
            }
        }
    }

    public func handleInputFrame(_ frame: WireFrame) {
        guard isEnabled else { return }
        guard let opcode = InputOpcode(rawValue: frame.type) else { return }

        switch opcode {
        case .macMouseMove:
            guard let ev = MacMouseMoveEvent.decode(from: frame.payload) else { return }
            injectQueue.async { [weak self] in
                self?.injectMouseMove(dx: Double(ev.dx), dy: Double(ev.dy))
            }
        case .macMouseButton:
            guard let ev = MacMouseButtonEvent.decode(from: frame.payload) else { return }
            injectQueue.async { [weak self] in
                self?.injectMouseButton(ev)
            }
        case .macScroll:
            guard let ev = MacScrollEvent.decode(from: frame.payload) else { return }
            injectQueue.async { [weak self] in
                self?.injectScroll(dx: Int32(ev.dx), dy: Int32(ev.dy))
            }
        case .macKeyEvent:
            guard let ev = MacKeyEvent.decode(from: frame.payload) else { return }
            injectQueue.async { [weak self] in
                self?.injectKeyEvent(ev)
            }
        case .macTextInput:
            guard let text = String(data: frame.payload, encoding: .utf8), !text.isEmpty else { return }
            injectQueue.async { [weak self] in
                self?.injectUnicodeText(text)
            }
        case .macGesture:
            guard let raw = frame.payload.first, let gesture = MacGestureKind(rawValue: raw) else { return }
            injectQueue.async { [weak self] in
                self?.injectGesture(gesture)
            }
        case .macDisplayTouch:
            guard let ev = MacDisplayTouchEvent.decode(from: frame.payload) else { return }
            injectQueue.async { [weak self] in
                self?.injectDisplayTouch(ev)
            }
        case .androidTouch, .androidScroll, .androidKey, .androidText, .androidNav:
            break
        }
    }

    // MARK: - CoreGraphics Event Synthesis

    private func currentCursorLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? CGPoint(x: 100, y: 100)
    }

    private static func computeDesktopBounds() -> CGRect {
        var displayCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else {
            return CGDisplayBounds(CGMainDisplayID())
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetOnlineDisplayList(displayCount, &displays, &displayCount)
        return displays.reduce(CGRect.null) { acc, displayID in
            acc.union(CGDisplayBounds(displayID))
        }
    }

    /// Returns ONLY physically pressed hardware modifier flags on the Mac keyboard.
    /// Prevents synthesized keyboard shortcuts (like Ctrl+Arrow for Spaces) from leaking
    /// sticky `.maskControl` onto subsequent left-clicks (which macOS treats as Right Click!).
    private static func physicalModifierFlags() -> CGEventFlags {
        var flags: CGEventFlags = []
        if CGEventSource.keyState(.hidSystemState, key: 59) || CGEventSource.keyState(.hidSystemState, key: 62) {
            flags.insert(.maskControl)
        }
        if CGEventSource.keyState(.hidSystemState, key: 55) || CGEventSource.keyState(.hidSystemState, key: 54) {
            flags.insert(.maskCommand)
        }
        if CGEventSource.keyState(.hidSystemState, key: 58) || CGEventSource.keyState(.hidSystemState, key: 61) {
            flags.insert(.maskAlternate)
        }
        if CGEventSource.keyState(.hidSystemState, key: 56) || CGEventSource.keyState(.hidSystemState, key: 60) {
            flags.insert(.maskShift)
        }
        return flags
    }

    private func injectMouseMove(dx: Double, dy: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        // Sync cursor from WindowServer only after idle (>100ms) so consecutive moves skip CGEvent IPC
        let current: CGPoint
        if let tracked = trackedCursor, (now - lastMoveTimestamp) < 0.10 {
            current = tracked
        } else {
            current = currentCursorLocation()
        }
        lastMoveTimestamp = now

        let bounds = cachedBounds.isEmpty ? Self.computeDesktopBounds() : cachedBounds
        let speed = hypot(dx, dy)
        let accel = 1.0 + min(speed / 16.0, 2.4)
        let scaledX = dx * pointerSensitivity * accel
        let scaledY = dy * pointerSensitivity * accel
        let nextX = max(bounds.minX, min(bounds.maxX - 1, current.x + scaledX))
        let nextY = max(bounds.minY, min(bounds.maxY - 1, current.y + scaledY))
        let target = CGPoint(x: nextX, y: nextY)
        trackedCursor = target

        let eventType: CGEventType = leftButtonDown ? .leftMouseDragged : .mouseMoved
        guard let event = CGEvent(
            mouseEventSource: privateEventSource,
            mouseType: eventType,
            mouseCursorPosition: target,
            mouseButton: .left
        ) else {
            return
        }
        event.flags = Self.physicalModifierFlags()
        event.setDoubleValueField(.mouseEventDeltaX, value: scaledX)
        event.setDoubleValueField(.mouseEventDeltaY, value: scaledY)
        event.post(tap: .cghidEventTap)
    }

    private func injectDisplayTouch(_ ev: MacDisplayTouchEvent) {
        let displayRect: CGRect = {
            if let rect = activeDisplayBoundsProvider?(), !rect.isEmpty {
                return rect
            }
            return CGDisplayBounds(CGMainDisplayID())
        }()
        let clampedX = max(0.0, min(1.0, Double(ev.normX)))
        let clampedY = max(0.0, min(1.0, Double(ev.normY)))
        let target = CGPoint(
            x: displayRect.minX + clampedX * max(1.0, displayRect.width - 1.0),
            y: displayRect.minY + clampedY * max(1.0, displayRect.height - 1.0)
        )
        trackedCursor = target
        lastMoveTimestamp = CFAbsoluteTimeGetCurrent()

        switch ev.action {
        case .move:
            let moveType: CGEventType = leftButtonDown ? .leftMouseDragged : .mouseMoved
            postMouse(type: moveType, button: .left, at: target, clickState: 1)
        case .down:
            leftButtonDown = true
            leftClickStreak = 0
            postMouse(type: .mouseMoved, button: .left, at: target, clickState: 1)
            postMouse(type: .leftMouseDown, button: .left, at: target, clickState: 1)
        case .up:
            leftButtonDown = false
            postMouse(type: .leftMouseUp, button: .left, at: target, clickState: 1)
        case .click:
            let now = CFAbsoluteTimeGetCurrent()
            let maxInterval = max(0.45, NSEvent.doubleClickInterval)
            let dist = hypot(target.x - lastLeftClickLocation.x, target.y - lastLeftClickLocation.y)
            if (now - lastLeftClickTime) <= maxInterval && dist <= 16.0 {
                leftClickStreak = (leftClickStreak % 3) + 1
            } else {
                leftClickStreak = 1
            }
            lastLeftClickTime = now
            lastLeftClickLocation = target
            postMouse(type: .mouseMoved, button: .left, at: target, clickState: 1)
            postMouse(type: .leftMouseDown, button: .left, at: target, clickState: leftClickStreak)
            postMouse(type: .leftMouseUp, button: .left, at: target, clickState: leftClickStreak)
        case .doubleClick:
            lastLeftClickTime = CFAbsoluteTimeGetCurrent()
            lastLeftClickLocation = target
            leftClickStreak = 2
            postMouse(type: .mouseMoved, button: .left, at: target, clickState: 1)
            postMouse(type: .leftMouseDown, button: .left, at: target, clickState: 1)
            postMouse(type: .leftMouseUp, button: .left, at: target, clickState: 1)
            postMouse(type: .leftMouseDown, button: .left, at: target, clickState: 2)
            postMouse(type: .leftMouseUp, button: .left, at: target, clickState: 2)
        case .rightClick:
            leftClickStreak = 0
            postMouse(type: .mouseMoved, button: .left, at: target, clickState: 1)
            postMouse(type: .rightMouseDown, button: .right, at: target, clickState: 1)
            postMouse(type: .rightMouseUp, button: .right, at: target, clickState: 1)
        }
    }

    private func injectMouseButton(_ ev: MacMouseButtonEvent) {
        let loc = currentCursorLocation()
        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) = {
            switch ev.button {
            case .left:   return (.leftMouseDown, .leftMouseUp, .left)
            case .right:  return (.rightMouseDown, .rightMouseUp, .right)
            case .middle: return (.otherMouseDown, .otherMouseUp, .center)
            }
        }()

        switch ev.state {
        case .down:
            if ev.button == .left {
                leftButtonDown = true
                leftClickStreak = 0
            }
            postMouse(type: downType, button: cgButton, at: loc, clickState: 1)
        case .up:
            if ev.button == .left { leftButtonDown = false }
            postMouse(type: upType, button: cgButton, at: loc, clickState: 1)
        case .click:
            if ev.button == .left {
                let now = CFAbsoluteTimeGetCurrent()
                let maxInterval = max(0.45, NSEvent.doubleClickInterval)
                let dist = hypot(loc.x - lastLeftClickLocation.x, loc.y - lastLeftClickLocation.y)
                if (now - lastLeftClickTime) <= maxInterval && dist <= 12.0 {
                    leftClickStreak = (leftClickStreak % 3) + 1
                } else {
                    leftClickStreak = 1
                }
                lastLeftClickTime = now
                lastLeftClickLocation = loc
                postMouse(type: downType, button: cgButton, at: loc, clickState: leftClickStreak)
                postMouse(type: upType, button: cgButton, at: loc, clickState: leftClickStreak)
            } else {
                leftClickStreak = 0
                postMouse(type: downType, button: cgButton, at: loc, clickState: 1)
                postMouse(type: upType, button: cgButton, at: loc, clickState: 1)
            }
        case .doubleClick:
            if ev.button == .left {
                lastLeftClickTime = CFAbsoluteTimeGetCurrent()
                lastLeftClickLocation = loc
                leftClickStreak = 2
            }
            postMouse(type: downType, button: cgButton, at: loc, clickState: 1)
            postMouse(type: upType, button: cgButton, at: loc, clickState: 1)
            postMouse(type: downType, button: cgButton, at: loc, clickState: 2)
            postMouse(type: upType, button: cgButton, at: loc, clickState: 2)
        }
    }

    private func postMouse(type: CGEventType, button: CGMouseButton, at point: CGPoint, clickState: Int64) {
        guard let event = CGEvent(
            mouseEventSource: privateEventSource,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            return
        }
        // Explicitly apply only real physical keyboard modifiers so sticky synthetic Ctrl never causes Right Click!
        event.flags = Self.physicalModifierFlags()
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.post(tap: .cghidEventTap)
    }

    private func injectScroll(dx: Int32, dy: Int32) {
        let sign: Int32 = naturalScrolling ? 1 : -1
        guard let event = CGEvent(
            scrollWheelEvent2Source: privateEventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy * sign,
            wheel2: dx * sign,
            wheel3: 0
        ) else {
            return
        }
        event.flags = Self.physicalModifierFlags()
        event.post(tap: .cghidEventTap)
    }

    private func injectGesture(_ gesture: MacGestureKind) {
        let arrowCtrlFlags: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
        switch gesture {
        case .missionControl:
            postKeyCombo(keyCode: 126, flags: arrowCtrlFlags) // Ctrl + Up
        case .appExpose:
            postKeyCombo(keyCode: 125, flags: arrowCtrlFlags) // Ctrl + Down
        case .spaceLeft:
            postKeyCombo(keyCode: 123, flags: arrowCtrlFlags) // Ctrl + Left
        case .spaceRight:
            postKeyCombo(keyCode: 124, flags: arrowCtrlFlags) // Ctrl + Right
        case .showDesktop:
            postKeyCombo(keyCode: 103, flags: [.maskSecondaryFn]) // F11
        case .launchpad:
            postKeyCombo(keyCode: 49, flags: .maskCommand)  // Cmd + Space (Spotlight/Launch)
        case .zoomIn:
            postKeyCombo(keyCode: 24, flags: .maskCommand)  // Cmd + '='
        case .zoomOut:
            postKeyCombo(keyCode: 27, flags: .maskCommand)  // Cmd + '-'
        case .navBack:
            postKeyCombo(keyCode: 33, flags: .maskCommand)  // Cmd + '['
        case .navForward:
            postKeyCombo(keyCode: 30, flags: .maskCommand)  // Cmd + ']'
        }
    }

    private func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        postKey(keyCode: keyCode, keyDown: true, flags: flags)
        postKey(keyCode: keyCode, keyDown: false, flags: flags)
    }

    private func injectKeyEvent(_ ev: MacKeyEvent) {
        let flags = Self.cgEventFlags(for: ev.modifiers)
        let keyCode = CGKeyCode(ev.keyCode)

        switch ev.state {
        case .down:
            postKey(keyCode: keyCode, keyDown: true, flags: flags)
        case .up:
            postKey(keyCode: keyCode, keyDown: false, flags: flags)
        case .press:
            postKey(keyCode: keyCode, keyDown: true, flags: flags)
            postKey(keyCode: keyCode, keyDown: false, flags: flags)
        }
    }

    private func postKey(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: privateEventSource, virtualKey: keyCode, keyDown: keyDown) else {
            return
        }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func injectUnicodeText(_ text: String) {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }

        // Post in small chunks so macOS text buffers never drop characters.
        let chunkSize = 16
        var offset = 0
        while offset < utf16.count {
            let end = min(offset + chunkSize, utf16.count)
            var slice = Array(utf16[offset..<end])
            if let down = CGEvent(keyboardEventSource: privateEventSource, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: privateEventSource, virtualKey: 0, keyDown: false) {
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            offset = end
        }
    }

    public static func cgEventFlags(for modifiers: MacKeyModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.shift)   { flags.insert(.maskShift) }
        if modifiers.contains(.option)  { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        return flags
    }
}
