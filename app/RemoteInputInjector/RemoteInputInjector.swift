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

    private let injectQueue = DispatchQueue(label: "dev.jync.remote-input", qos: .userInteractive)
    private let multiplexer: ChannelMultiplexer
    private var leftButtonDown = false
    private var activeObserver: NSObjectProtocol?

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer
        self.accessibilityGranted = Self.checkAccessibilityPermission(prompt: false)

        multiplexer.register(channel: .input) { [weak self] frame in
            self?.handleInputFrame(frame)
        }

        // Silently refresh permission whenever the user switches back from System Settings.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshPermission(prompt: false)
        }
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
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
        case .androidTouch, .androidScroll, .androidKey, .androidText, .androidNav:
            break
        }
    }

    // MARK: - CoreGraphics Event Synthesis

    private func currentCursorLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? CGPoint(x: 100, y: 100)
    }

    private func desktopBounds() -> CGRect {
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

    private func injectMouseMove(dx: Double, dy: Double) {
        let current = currentCursorLocation()
        let bounds = desktopBounds()
        let nextX = max(bounds.minX, min(bounds.maxX - 1, current.x + dx * pointerSensitivity))
        let nextY = max(bounds.minY, min(bounds.maxY - 1, current.y + dy * pointerSensitivity))
        let target = CGPoint(x: nextX, y: nextY)

        let eventType: CGEventType = leftButtonDown ? .leftMouseDragged : .mouseMoved
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: eventType,
            mouseCursorPosition: target,
            mouseButton: .left
        ) else {
            return
        }
        event.setDoubleValueField(.mouseEventDeltaX, value: dx * pointerSensitivity)
        event.setDoubleValueField(.mouseEventDeltaY, value: dy * pointerSensitivity)
        event.post(tap: .cghidEventTap)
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
            if ev.button == .left { leftButtonDown = true }
            postMouse(type: downType, button: cgButton, at: loc, clickState: 1)
        case .up:
            if ev.button == .left { leftButtonDown = false }
            postMouse(type: upType, button: cgButton, at: loc, clickState: 1)
        case .click:
            postMouse(type: downType, button: cgButton, at: loc, clickState: 1)
            postMouse(type: upType, button: cgButton, at: loc, clickState: 1)
        case .doubleClick:
            postMouse(type: downType, button: cgButton, at: loc, clickState: 1)
            postMouse(type: upType, button: cgButton, at: loc, clickState: 1)
            postMouse(type: downType, button: cgButton, at: loc, clickState: 2)
            postMouse(type: upType, button: cgButton, at: loc, clickState: 2)
        }
    }

    private func postMouse(type: CGEventType, button: CGMouseButton, at point: CGPoint, clickState: Int64) {
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            return
        }
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.post(tap: .cghidEventTap)
    }

    private func injectScroll(dx: Int32, dy: Int32) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            return
        }
        event.post(tap: .cghidEventTap)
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
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown) else {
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
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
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
