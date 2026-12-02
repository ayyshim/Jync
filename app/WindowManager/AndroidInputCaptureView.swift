import Foundation
import AppKit
import Multiplexer
import StreamDecoder

public enum EdgeGestureSide: Equatable {
    case leftBack
    case rightBack
    case bottomHome
}

public struct EdgeGestureFeedback: Equatable {
    public let side: EdgeGestureSide
    public let progress: CGFloat      // 0...1
    public let normalizedY: CGFloat   // 0...1 (for left/right indicator placement)
    public let willTriggerRecents: Bool
}

/// Interactive AppKit container wrapping `MetalVideoView` to capture clicks, drags,
/// edge press-and-drag Back/Home/Recents gestures, trackpad swipes, scrolling, and keys.
public final class AndroidInputCaptureView: NSView {
    public let videoView: MetalVideoView
    public var onTouch: ((AndroidTouchEvent) -> Void)?
    public var onScroll: ((AndroidScrollEvent) -> Void)?
    public var onKey: ((UInt16, Bool) -> Void)?
    public var onText: ((String) -> Void)?
    public var onNavAction: ((AndroidNavAction) -> Void)?
    public var onEdgeGestureUpdate: ((EdgeGestureFeedback?) -> Void)?
    public var onResumeInactiveTap: (() -> Void)?

    public var isInactiveFrame: Bool = false

    private var activeEdgeSide: EdgeGestureSide?
    private var edgeStartNorm: CGPoint = .zero
    private var edgeStartTime: TimeInterval = 0
    private var edgeTriggeredDrag = false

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

        if isInactiveFrame {
            onResumeInactiveTap?()
            return
        }

        let local = convert(event.locationInWindow, from: nil)
        guard let norm = videoView.normalizedVideoPoint(for: local) else { return }

        // Detect edge press-and-drag Back (left/right edges) or Home/Recents (bottom edge).
        if norm.x <= 0.085 {
            activeEdgeSide = .leftBack
            edgeStartNorm = norm
            edgeStartTime = event.timestamp
            edgeTriggeredDrag = false
            return
        } else if norm.x >= 0.915 {
            activeEdgeSide = .rightBack
            edgeStartNorm = norm
            edgeStartTime = event.timestamp
            edgeTriggeredDrag = false
            return
        } else if norm.y >= 0.935 {
            activeEdgeSide = .bottomHome
            edgeStartNorm = norm
            edgeStartTime = event.timestamp
            edgeTriggeredDrag = false
            return
        }

        activeEdgeSide = nil
        onTouch?(AndroidTouchEvent(action: .down, normalizedX: Double(norm.x), normalizedY: Double(norm.y)))
    }

    public override func mouseDragged(with event: NSEvent) {
        if isInactiveFrame { return }

        let local = convert(event.locationInWindow, from: nil)
        guard let norm = videoView.normalizedVideoPoint(for: local) else { return }

        if let side = activeEdgeSide {
            switch side {
            case .leftBack:
                let inward = norm.x - edgeStartNorm.x
                if inward > 0.025 {
                    edgeTriggeredDrag = true
                    let progress = max(0, min(1, inward / 0.14))
                    onEdgeGestureUpdate?(EdgeGestureFeedback(
                        side: .leftBack,
                        progress: progress,
                        normalizedY: norm.y,
                        willTriggerRecents: false
                    ))
                } else {
                    onEdgeGestureUpdate?(nil)
                }
            case .rightBack:
                let inward = edgeStartNorm.x - norm.x
                if inward > 0.025 {
                    edgeTriggeredDrag = true
                    let progress = max(0, min(1, inward / 0.14))
                    onEdgeGestureUpdate?(EdgeGestureFeedback(
                        side: .rightBack,
                        progress: progress,
                        normalizedY: norm.y,
                        willTriggerRecents: false
                    ))
                } else {
                    onEdgeGestureUpdate?(nil)
                }
            case .bottomHome:
                let upward = edgeStartNorm.y - norm.y
                if upward > 0.025 {
                    edgeTriggeredDrag = true
                    let progress = max(0, min(1, upward / 0.12))
                    let heldLong = (event.timestamp - edgeStartTime) >= 0.38
                    onEdgeGestureUpdate?(EdgeGestureFeedback(
                        side: .bottomHome,
                        progress: progress,
                        normalizedY: norm.y,
                        willTriggerRecents: heldLong && progress >= 0.75
                    ))
                } else {
                    onEdgeGestureUpdate?(nil)
                }
            }
            return
        }

        onTouch?(AndroidTouchEvent(action: .move, normalizedX: Double(norm.x), normalizedY: Double(norm.y)))
    }

    public override func mouseUp(with event: NSEvent) {
        if isInactiveFrame { return }

        let local = convert(event.locationInWindow, from: nil)
        let norm = videoView.normalizedVideoPoint(for: local) ?? edgeStartNorm

        if let side = activeEdgeSide {
            activeEdgeSide = nil
            onEdgeGestureUpdate?(nil)

            switch side {
            case .leftBack:
                let inward = norm.x - edgeStartNorm.x
                if inward >= 0.095 {
                    onNavAction?(.back)
                    return
                }
            case .rightBack:
                let inward = edgeStartNorm.x - norm.x
                if inward >= 0.095 {
                    onNavAction?(.back)
                    return
                }
            case .bottomHome:
                let upward = edgeStartNorm.y - norm.y
                if upward >= 0.085 {
                    let heldLong = (event.timestamp - edgeStartTime) >= 0.38
                    onNavAction?(heldLong ? .recents : .home)
                    return
                }
            }

            // User tapped near the edge without dragging inward — fall through as a normal Android tap.
            if !edgeTriggeredDrag {
                onTouch?(AndroidTouchEvent(action: .down, normalizedX: Double(edgeStartNorm.x), normalizedY: Double(edgeStartNorm.y)))
                onTouch?(AndroidTouchEvent(action: .up, normalizedX: Double(norm.x), normalizedY: Double(norm.y)))
            }
            return
        }

        onTouch?(AndroidTouchEvent(action: .up, normalizedX: Double(norm.x), normalizedY: Double(norm.y)))
    }

    public override func otherMouseDown(with event: NSEvent) {
        if isInactiveFrame {
            onResumeInactiveTap?()
            return
        }
        // Standard mouse Back side-button triggers Android Back.
        if event.buttonNumber == 3 {
            onNavAction?(.back)
        } else {
            super.otherMouseDown(with: event)
        }
    }

    public override func swipe(with event: NSEvent) {
        if isInactiveFrame { return }
        // Native Mac trackpad 3-finger swipe right/left triggers Android Back.
        if event.deltaX > 0 {
            onNavAction?(.back)
        } else if event.deltaY > 0 {
            onNavAction?(.home)
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        if isInactiveFrame { return }
        let local = convert(event.locationInWindow, from: nil)
        guard let norm = videoView.normalizedVideoPoint(for: local) else { return }
        let dx = clampInt16(event.scrollingDeltaX * 3.0)
        let dy = clampInt16(event.scrollingDeltaY * 3.0)
        guard dx != 0 || dy != 0 else { return }
        onScroll?(AndroidScrollEvent(normalizedX: Double(norm.x), normalizedY: Double(norm.y), dx: dx, dy: dy))
    }

    public override func keyDown(with event: NSEvent) {
        if isInactiveFrame {
            onResumeInactiveTap?()
            return
        }

        // Cmd+[ -> Back, Cmd+H -> Home
        if event.modifierFlags.contains(.command) {
            if event.keyCode == 33 { // '['
                onNavAction?(.back)
                return
            }
            if event.keyCode == 4 { // 'H'
                onNavAction?(.home)
                return
            }
        }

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
