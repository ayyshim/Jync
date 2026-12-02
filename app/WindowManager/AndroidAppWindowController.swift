import Foundation
import AppKit
import SwiftUI
import Combine
import Multiplexer
import StreamDecoder

/// Borderless, resizable, miniaturizable phone-cutout window with full keyboard focus support.
private final class CutoutPhoneWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class AppWindowStreamState: ObservableObject {
    @Published var hasReceivedFrame: Bool = false
    @Published var resolutionText: String = ""
    @Published var isActiveApp: Bool = true
    @Published var edgeFeedback: EdgeGestureFeedback?
}

/// Clean phone-cutout native macOS `NSWindowController` hosting a streamed Android app.
/// - Zero bottom toolbar; pure rounded phone glass cutout with hover-only top window controls.
/// - Supports edge press-and-drag Back/Home/Recents gestures.
/// - Syncs minimize/deminiaturize with Android and renders inactive frames in GPU greyscale.
@MainActor
public final class AndroidAppWindowController: NSWindowController, NSWindowDelegate {
    public let app: AndroidAppInfo
    public let inputView: AndroidInputCaptureView
    private let streamState = AppWindowStreamState()

    private var suppressNextMinimizeSync = false
    private var suppressNextDeminiaturizeSync = false

    public var isActiveApp: Bool { streamState.isActiveApp }

    public var onFocus: ((AndroidAppInfo) -> Void)?
    public var onClose: ((AndroidAppInfo) -> Void)?
    public var onUserMinimize: ((AndroidAppInfo) -> Void)?
    public var onUserDeminiaturize: ((AndroidAppInfo) -> Void)?
    public var onResumeInactiveTap: ((AndroidAppInfo) -> Void)?
    public var onNavAction: ((AndroidNavAction) -> Void)?
    public var onRequestRefresh: (() -> Void)?

    public init(
        app: AndroidAppInfo,
        onTouch: @escaping (AndroidTouchEvent) -> Void,
        onScroll: @escaping (AndroidScrollEvent) -> Void,
        onKey: @escaping (UInt16, Bool) -> Void,
        onText: @escaping (String) -> Void,
        onNavAction: @escaping (AndroidNavAction) -> Void
    ) {
        self.app = app
        self.inputView = AndroidInputCaptureView(frame: CGRect(x: 0, y: 0, width: 376, height: 816))
        self.onNavAction = onNavAction

        let window = CutoutPhoneWindow(
            contentRect: CGRect(x: 0, y: 0, width: 376, height: 816),
            styleMask: [.borderless, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = app.label
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 260, height: 540)
        window.contentAspectRatio = NSSize(width: 9, height: 19.5)
        window.center()

        super.init(window: window)
        window.delegate = self

        inputView.onTouch = onTouch
        inputView.onScroll = onScroll
        inputView.onKey = onKey
        inputView.onText = onText
        inputView.onNavAction = { [weak self] nav in
            self?.onNavAction?(nav)
        }
        inputView.onEdgeGestureUpdate = { [weak self] fb in
            DispatchQueue.main.async {
                self?.streamState.edgeFeedback = fb
            }
        }
        inputView.onResumeInactiveTap = { [weak self] in
            guard let self else { return }
            self.onResumeInactiveTap?(self.app)
        }

        let hostView = AndroidCutoutChromeView(
            title: app.label,
            inputView: inputView,
            streamState: streamState,
            onCloseWindow: { [weak self] in self?.window?.close() },
            onMinimizeWindow: { [weak self] in self?.window?.miniaturize(nil) },
            onResumeTap: { [weak self] in
                guard let self else { return }
                self.onResumeInactiveTap?(self.app)
            },
            onRetryStream: { [weak self] in self?.onRequestRefresh?() }
        )
        let hosting = NSHostingView(rootView: hostView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView = hosting
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public func submit(frame: DecodedVideoFrame) {
        if !streamState.hasReceivedFrame {
            streamState.hasReceivedFrame = true
        }
        streamState.resolutionText = "\(frame.width)×\(frame.height)"
        inputView.videoView.submit(frame: frame)
    }

    public func setActive(_ active: Bool) {
        streamState.isActiveApp = active
        inputView.isInactiveFrame = !active
        inputView.videoView.isGrayscale = !active
    }

    public func miniaturizeFromAndroid() {
        guard let window, !window.isMiniaturized else { return }
        suppressNextMinimizeSync = true
        window.miniaturize(nil)
    }

    public func deminiaturizeFromAndroid() {
        guard let window else { return }
        if window.isMiniaturized {
            suppressNextDeminiaturizeSync = true
            window.deminiaturize(nil)
        }
        window.orderFront(nil)
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        onFocus?(app)
    }

    public func windowWillMiniaturize(_ notification: Notification) {
        if suppressNextMinimizeSync {
            suppressNextMinimizeSync = false
            return
        }
        onUserMinimize?(app)
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        if suppressNextDeminiaturizeSync {
            suppressNextDeminiaturizeSync = false
            return
        }
        onUserDeminiaturize?(app)
    }

    public func windowWillClose(_ notification: Notification) {
        onClose?(app)
    }
}

private struct InputCaptureRepresentable: NSViewRepresentable {
    let view: AndroidInputCaptureView
    func makeNSView(context: Context) -> AndroidInputCaptureView { view }
    func updateNSView(_ nsView: AndroidInputCaptureView, context: Context) {}
}

/// Invisible AppKit handle allowing smooth dragging of the borderless cutout window from its top hover bar.
private struct WindowDragHandleView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragStripNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragStripNSView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

private struct AndroidCutoutChromeView: View {
    let title: String
    let inputView: AndroidInputCaptureView
    @ObservedObject var streamState: AppWindowStreamState
    let onCloseWindow: () -> Void
    let onMinimizeWindow: () -> Void
    let onResumeTap: () -> Void
    let onRetryStream: () -> Void

    @State private var hoveringTop = false

    private let cutoutCornerRadius: CGFloat = 34

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                // Full-bleed edge-to-edge live/greyscale Android stream
                InputCaptureRepresentable(view: inputView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Waiting for stream overlay
                if !streamState.hasReceivedFrame {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("Waiting for Android stream…")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                        Text("Grant \"Screen Mirroring\" in Jync Companion while your phone is unlocked.")
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.68))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button("Retry Stream") {
                            onRetryStream()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(22)
                }

                // Inactive Greyscale Pill (click anywhere on frame to resume app on Android)
                if streamState.hasReceivedFrame && !streamState.isActiveApp {
                    VStack {
                        Spacer()
                        Button(action: onResumeTap) {
                            HStack(spacing: 7) {
                                Image(systemName: "pause.circle.fill")
                                    .font(.system(size: 13))
                                Text("\(title) paused · Click to open")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .overlay(
                                Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 26)
                    }
                    .transition(.opacity)
                }

                // Live Edge Press-and-Drag Back / Home / Recents Gesture Indicator
                if let fb = streamState.edgeFeedback {
                    edgeGestureOverlay(fb, size: geo.size)
                        .allowsHitTesting(false)
                }

                // Minimal Top Hover-Only Cutout Control Capsule (Close / Minimize / Drag)
                VStack {
                    ZStack {
                        Color.clear
                            .frame(height: 44)
                            .contentShape(Rectangle())

                        if hoveringTop || !streamState.hasReceivedFrame {
                            HStack(spacing: 8) {
                                Button(action: onCloseWindow) {
                                    Circle()
                                        .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                                        .frame(width: 11, height: 11)
                                }
                                .buttonStyle(.plain)
                                .help("Close window & stop app on Android")

                                Button(action: onMinimizeWindow) {
                                    Circle()
                                        .fill(Color(red: 1.0, green: 0.74, blue: 0.18))
                                        .frame(width: 11, height: 11)
                                }
                                .buttonStyle(.plain)
                                .help("Minimize frame & minimize app on Android")

                                Text(title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(.white.opacity(0.92))
                                    .lineLimit(1)
                                    .padding(.leading, 2)
                                    .overlay(WindowDragHandleView())
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .overlay(
                                Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75)
                            )
                            .padding(.top, 10)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .onHover { over in
                        withAnimation(.easeInOut(duration: 0.18)) {
                            hoveringTop = over
                        }
                    }

                    Spacer()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cutoutCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cutoutCornerRadius, style: .continuous)
                    .stroke(
                        Color.white.opacity(streamState.isActiveApp ? 0.22 : 0.10),
                        lineWidth: 1.25
                    )
                    .allowsHitTesting(false)
            )
        }
    }

    @ViewBuilder
    private func edgeGestureOverlay(_ fb: EdgeGestureFeedback, size: CGSize) -> some View {
        switch fb.side {
        case .leftBack:
            let yPos = max(80, min(size.height - 80, fb.normalizedY * size.height))
            HStack {
                ZStack {
                    Capsule()
                        .fill(fb.progress >= 0.68 ? Color.cyan.opacity(0.85) : Color.black.opacity(0.65))
                        .frame(width: 28 + fb.progress * 18, height: 48)
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                }
                .padding(.leading, 6)
                Spacer()
            }
            .position(x: size.width / 2, y: yPos)

        case .rightBack:
            let yPos = max(80, min(size.height - 80, fb.normalizedY * size.height))
            HStack {
                Spacer()
                ZStack {
                    Capsule()
                        .fill(fb.progress >= 0.68 ? Color.cyan.opacity(0.85) : Color.black.opacity(0.65))
                        .frame(width: 28 + fb.progress * 18, height: 48)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                }
                .padding(.trailing, 6)
            }
            .position(x: size.width / 2, y: yPos)

        case .bottomHome:
            VStack {
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: fb.willTriggerRecents ? "square.on.square" : "house.fill")
                        .font(.system(size: 12, weight: .bold))
                    Text(fb.willTriggerRecents ? "Recents" : "Home")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(fb.progress >= 0.70 ? Color.cyan.opacity(0.85) : Color.black.opacity(0.72))
                .clipShape(Capsule())
                .padding(.bottom, 14 + fb.progress * 26)
            }
        }
    }
}
