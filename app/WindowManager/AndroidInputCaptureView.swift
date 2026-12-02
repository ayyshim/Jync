import Foundation
import AppKit
import Multiplexer
import StreamDecoder

/// Interactive AppKit container wrapping `MetalVideoView` to capture pointer,
/// scroll, and keyboard input and send it to Android's `AccessibilityService`.
public final class AndroidInputCaptureView: NSView {
    public let videoView: MetalVideoView
    public var onTouch: ((AndroidTouchEvent) -> Void)?
    public var onScroll: ((AndroidScrollEvent) -> Void)?
    public var onKey: ((UInt16, Bool) -> Void)?
    public var onText: ((String) -> Void)?

    public override var acceptsFirstResponder: Bool { true }

    public override init(frame: CGRect = .zero) {
        self.videoView = MetalVideoView(frame: frame)
        super.init(frame: frame)
        videoView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(videoView)
        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: trailingAnchor),
            videoView.topAnchor.constraint(equalTo: topAnchor),
            videoView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        self.videoView = MetalVideoView(frame: .zero)
        super.init(coder: coder)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        emitTouch(event, action: .down)
    }

    public override func mouseDragged(with event: NSEvent) {
        emitTouch(event, action: .move)
    }

    public override func mouseUp(with event: NSEvent) {
        emitTouch(event, action: .up)
    }

    public override func scrollWheel(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let norm = videoView.normalizedVideoPoint(for: local) else { return }
        let dx = clampInt16(event.scrollingDeltaX * 3.0)
        let dy = clampInt16(event.scrollingDeltaY * 3.0)
        guard dx != 0 || dy != 0 else { return }
        onScroll?(AndroidScrollEvent(normalizedX: Double(norm.x), normalizedY: Double(norm.y), dx: dx, dy: dy))
    }

    public override func keyDown(with event: NSEvent) {
        if let androidCode = Self.mapMacKeyCodeToAndroid(event.keyCode) {
            onKey?(androidCode, true)
            onKey?(androidCode, false)
            return
        }
        if let chars = event.characters, !chars.isEmpty,
           !event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.control) {
            onText?(chars)
        }
    }

    private func emitTouch(_ event: NSEvent, action: AndroidTouchAction) {
        let local = convert(event.locationInWindow, from: nil)
        guard let norm = videoView.normalizedVideoPoint(for: local) else { return }
        onTouch?(AndroidTouchEvent(action: action, normalizedX: Double(norm.x), normalizedY: Double(norm.y)))
    }

    private func clampInt16(_ value: CGFloat) -> Int16 {
        let clamped = max(CGFloat(Int16.min), min(CGFloat(Int16.max), value.rounded()))
        return Int16(clamped)
    }

    /// Maps common macOS virtual keycodes to Android `KeyEvent.KEYCODE_*` constants.
    public static func mapMacKeyCodeToAndroid(_ macKeyCode: UInt16) -> UInt16? {
        switch macKeyCode {
        case 36, 76: return 66  // Return / Enter -> KEYCODE_ENTER
        case 51:     return 67  // Delete -> KEYCODE_DEL
        case 53:     return 4   // Escape -> KEYCODE_BACK
        case 48:     return 61  // Tab -> KEYCODE_TAB
        case 123:    return 21  // Left -> KEYCODE_DPAD_LEFT
        case 124:    return 22  // Right -> KEYCODE_DPAD_RIGHT
        case 125:    return 20  // Down -> KEYCODE_DPAD_DOWN
        case 126:    return 19  // Up -> KEYCODE_DPAD_UP
        default:     return nil
        }
    }
}
