import Foundation
import AppKit
import SwiftUI
import Combine
import Multiplexer
import StreamDecoder

@MainActor
final class AppWindowStreamState: ObservableObject {
    @Published var hasReceivedFrame: Bool = false
    @Published var resolutionText: String = ""
}

/// Minimal-chrome native macOS `NSWindowController` hosting a streamed Android app.
@MainActor
public final class AndroidAppWindowController: NSWindowController, NSWindowDelegate {
    public let app: AndroidAppInfo
    public let inputView: AndroidInputCaptureView
    private let streamState = AppWindowStreamState()

    public var onFocus: ((AndroidAppInfo) -> Void)?
    public var onClose: ((AndroidAppInfo) -> Void)?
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
        self.inputView = AndroidInputCaptureView(frame: CGRect(x: 0, y: 0, width: 390, height: 820))
        self.onNavAction = onNavAction

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 856),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = app.label
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.09, alpha: 1.0)
        window.minSize = NSSize(width: 280, height: 480)
        window.contentAspectRatio = NSSize(width: 9, height: 19.5)
        window.center()

        super.init(window: window)
        window.delegate = self

        inputView.onTouch = onTouch
        inputView.onScroll = onScroll
        inputView.onKey = onKey
        inputView.onText = onText

        let hostView = AndroidAppChromeView(
            title: app.label,
            inputView: inputView,
            streamState: streamState,
            onNav: { [weak self] nav in self?.onNavAction?(nav) },
            onRetryStream: { [weak self] in self?.onRequestRefresh?() }
        )
        window.contentView = NSHostingView(rootView: hostView)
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

    public func windowDidBecomeKey(_ notification: Notification) {
        onFocus?(app)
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

private struct AndroidAppChromeView: View {
    let title: String
    let inputView: AndroidInputCaptureView
    @ObservedObject var streamState: AppWindowStreamState
    let onNav: (AndroidNavAction) -> Void
    let onRetryStream: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                InputCaptureRepresentable(view: inputView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !streamState.hasReceivedFrame {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("Waiting for Android screen stream…")
                            .font(.headline)
                            .foregroundColor(.white)
                        Text("Open Jync Companion on your phone and make sure \"Screen Capture (MediaProjection)\" is granted while the screen is unlocked.")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button("Retry Stream") {
                            onRetryStream()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(20)
                }
            }

            HStack(spacing: 24) {
                Button(action: { onNav(.back) }) {
                    Label("Back", systemImage: "chevron.left")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)

                Button(action: { onNav(.home) }) {
                    Label("Home", systemImage: "circle")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)

                Button(action: { onNav(.recents) }) {
                    Label("Apps", systemImage: "square.on.square")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white.opacity(0.85))
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(Color.black.opacity(0.82))
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}
