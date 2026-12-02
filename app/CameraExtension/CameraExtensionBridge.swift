import Foundation
import AppKit
import CoreMedia
import CoreMediaIO
import SystemExtensions
import Combine
import Multiplexer
import StreamDecoder

/// Installs/deactivates the bundled `JyncCameraExtension.systemextension` via `OSSystemExtensionManager`.
@MainActor
public final class CameraExtensionInstaller: NSObject, ObservableObject {
    @Published public private(set) var statusText: String = ""
    @Published public private(set) var isActive: Bool = false
    @Published public private(set) var canActivateExtension: Bool = false

    public override init() {
        super.init()
        evaluateBundleEnvironment()
    }

    public func evaluateBundleEnvironment() {
        let bundleURL = Bundle.main.bundleURL
        let extDir = bundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true)
        let hasEmbeddedExtension = (try? FileManager.default.contentsOfDirectory(atPath: extDir.path))?
            .contains(where: { $0.hasSuffix(".systemextension") }) ?? false
        let isInApplications = bundleURL.path.hasPrefix("/Applications/")

        if !hasEmbeddedExtension {
            canActivateExtension = false
            statusText = "Live preview works below. System-wide webcam (Zoom/Meet/OBS) requires signing via Xcode (`xcodegen generate`)."
        } else if !isInApplications {
            canActivateExtension = false
            statusText = "Move Jync.app to /Applications to activate the CoreMediaIO System Extension."
        } else {
            canActivateExtension = true
            statusText = isActive
                ? "Active — Visible in Zoom, Meet, FaceTime & OBS"
                : "Ready to install virtual webcam system extension"
        }
    }

    public func activateExtension() {
        evaluateBundleEnvironment()
        guard canActivateExtension else { return }
        statusText = "Requesting system extension approval…"
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: JyncCameraIdentifiers.extensionBundleID,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    public func deactivateExtension() {
        statusText = "Deactivating system extension…"
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: JyncCameraIdentifiers.extensionBundleID,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }
}

extension CameraExtensionInstaller: OSSystemExtensionRequestDelegate {
    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    nonisolated public func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            self.statusText = "Approve Jync Camera Extension in System Settings → Privacy & Security"
        }
    }

    nonisolated public func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            self.isActive = (result == .completed)
            self.statusText = (result == .completed)
                ? "Active — Visible in Zoom, Meet, FaceTime & OBS"
                : "Will complete on reboot"
        }
    }

    nonisolated public func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Task { @MainActor in
            self.isActive = false
            self.statusText = "Extension error: \(error.localizedDescription)"
        }
    }
}

/// Discovers the registered Jync virtual camera's CoreMediaIO sink stream and pushes
/// decoded `CMSampleBuffer` frames into it.
public final class CMIOSinkStreamClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.jync.cmio.sink-client")
    private var deviceID: CMIOObjectID = CMIOObjectID(kCMIOObjectUnknown)
    private var sinkStreamID: CMIOObjectID = CMIOObjectID(kCMIOObjectUnknown)
    private var bufferQueue: CMSimpleQueue?
    private var isStarted = false

    public init() {}

    deinit {
        disconnect()
    }

    public func connectIfNeeded() -> Bool {
        queue.sync {
            if isStarted, bufferQueue != nil { return true }
            return discoverAndStartSinkLocked()
        }
    }

    public func enqueue(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            if !self.isStarted && !self.discoverAndStartSinkLocked() {
                return
            }
            guard let bufferQueue = self.bufferQueue else { return }
            if CMSimpleQueueGetCount(bufferQueue) < CMSimpleQueueGetCapacity(bufferQueue) {
                let retained = Unmanaged.passRetained(sampleBuffer).toOpaque()
                if CMSimpleQueueEnqueue(bufferQueue, element: retained) != noErr {
                    Unmanaged<CMSampleBuffer>.fromOpaque(retained).release()
                }
            }
        }
    }

    public func disconnect() {
        queue.sync {
            if isStarted && deviceID != CMIOObjectID(kCMIOObjectUnknown) && sinkStreamID != CMIOObjectID(kCMIOObjectUnknown) {
                CMIODeviceStopStream(deviceID, sinkStreamID)
            }
            isStarted = false
            bufferQueue = nil
            sinkStreamID = CMIOObjectID(kCMIOObjectUnknown)
            deviceID = CMIOObjectID(kCMIOObjectUnknown)
        }
    }

    private func discoverAndStartSinkLocked() -> Bool {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }

        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.size
        var devices = [CMIOObjectID](repeating: 0, count: count)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, dataSize, &used, &devices) == noErr else {
            return false
        }

        for dev in devices {
            guard deviceName(for: dev) == JyncCameraIdentifiers.deviceLocalizedName else { continue }
            guard let sink = findSinkStream(for: dev) else { continue }

            var unmanagedQueue: Unmanaged<CMSimpleQueue>?
            let status = CMIOStreamCopyBufferQueue(
                sink,
                { _, _, _ in },
                nil,
                &unmanagedQueue
            )
            guard status == noErr, let q = unmanagedQueue?.takeRetainedValue() else { continue }
            guard CMIODeviceStartStream(dev, sink) == noErr else { continue }

            self.deviceID = dev
            self.sinkStreamID = sink
            self.bufferQueue = q
            self.isStarted = true
            return true
        }
        return false
    }

    private func deviceName(for objectID: CMIOObjectID) -> String? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var cfName: CFString?
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &cfName) { ptr in
            CMIOObjectGetPropertyData(objectID, &addr, 0, nil, size, &used, ptr)
        }
        guard status == noErr, let cfName else { return nil }
        return cfName as String
    }

    private func findSinkStream(for deviceID: CMIOObjectID) -> CMIOObjectID? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return nil
        }
        let count = Int(size) / MemoryLayout<CMIOObjectID>.size
        var streams = [CMIOObjectID](repeating: 0, count: count)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(deviceID, &addr, 0, nil, size, &used, &streams) == noErr else {
            return nil
        }

        for stream in streams {
            var dirAddr = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            var direction: UInt32 = 1 // 0 = output/sink into device, 1 = input/source from device
            var dirUsed: UInt32 = 0
            let status = CMIOObjectGetPropertyData(
                stream,
                &dirAddr,
                0,
                nil,
                UInt32(MemoryLayout<UInt32>.size),
                &dirUsed,
                &direction
            )
            if status == noErr && direction == 0 {
                return stream
            }
        }
        return nil
    }
}

/// High-level macOS controller wiring Android `CH_CAMERA_VIDEO` -> `VideoToolboxDecoder` ->
/// `CMIOExtension` sink + local preview + remote lens/torch/FPS controls.
@MainActor
public final class ContinuityCameraController: ObservableObject {
    @Published public private(set) var isStreaming: Bool = false
    @Published public private(set) var isPaused: Bool = false
    @Published public private(set) var hasReceivedFrame: Bool = false
    @Published public private(set) var lens: CameraLens = .rear
    @Published public private(set) var torchEnabled: Bool = false
    @Published public private(set) var width: Int = 1280
    @Published public private(set) var height: Int = 720
    @Published public private(set) var fps: Int = 30
    @Published public var rotationDegrees: Int = 90 {
        didSet {
            previewView.rotationDegrees = rotationDegrees
            popoutVideoView?.rotationDegrees = rotationDegrees
        }
    }

    public let previewView = MetalVideoView()
    public let installer = CameraExtensionInstaller()

    private let multiplexer: ChannelMultiplexer
    private let decoder = VideoToolboxDecoder()
    private let sinkClient = CMIOSinkStreamClient()
    private var clientObserver: NSObjectProtocol?
    private var popoutWindow: NSWindow?
    private var popoutVideoView: MetalVideoView?

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer

        let sink = self.sinkClient
        let preview = self.previewView
        preview.rotationDegrees = self.rotationDegrees
        self.decoder.setFrameHandler { [weak self] frame in
            if let sampleBuffer = frame.makeSampleBuffer() {
                sink.enqueue(sampleBuffer)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.hasReceivedFrame {
                    self.hasReceivedFrame = true
                }
                preview.submit(frame: frame)
                self.popoutVideoView?.submit(frame: frame)
            }
        }

        self.multiplexer.register(channel: .cameraVideo) { [weak self] wireFrame in
            self?.decoder.ingest(frame: wireFrame)
        }

        // Automatically start/stop Android camera when Zoom/Meet/FaceTime opens the virtual webcam.
        self.clientObserver = DistributedNotificationCenter.default().addObserver(
            forName: JyncCameraIdentifiers.clientStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let command = note.object as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                if command == "start" && !self.isStreaming {
                    self.startCamera()
                } else if command == "stop" && self.isStreaming {
                    self.stopCamera()
                }
            }
        }
    }

    deinit {
        if let clientObserver {
            DistributedNotificationCenter.default().removeObserver(clientObserver)
        }
    }

    public func handleControlFrame(_ frame: WireFrame) {
        guard frame.type == ControlOpcode.cameraState.rawValue,
              let state = multiplexer.decodeJSON(CameraStateEvent.self, from: frame) else {
            return
        }
        isStreaming = state.active
        isPaused = state.paused
        lens = state.lens
        torchEnabled = state.torch
        width = state.width
        height = state.height
        fps = state.fps
        if let rot = state.rotationDegrees {
            rotationDegrees = rot
        }
        let mirrored = (state.lens == .front)
        previewView.isMirrored = mirrored
        popoutVideoView?.isMirrored = mirrored
    }

    public func rotateClockwise() {
        rotationDegrees = (rotationDegrees + 90) % 360
    }

    /// Opens a clean borderless live camera feed window suitable for OBS Virtual Camera capture
    /// (enables immediate Google Meet / Zoom usage even without an Apple Developer Team ID).
    public func openPopoutFeedWindow() {
        if let existing = popoutWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let video = MetalVideoView(frame: CGRect(x: 0, y: 0, width: 960, height: 540))
        video.rotationDegrees = rotationDegrees
        video.isMirrored = (lens == .front)

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Jync Continuity Camera Feed"
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .black
        window.contentView = video
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        popoutVideoView = video
        popoutWindow = window
    }

    public func startCamera() {
        let req = CameraStartRequest(lens: lens, width: width, height: height, fps: fps, bitrate: 4_000_000)
        multiplexer.sendJSON(req, channel: .control, type: ControlOpcode.cameraStart.rawValue)
        isStreaming = true
        isPaused = false
    }

    public func stopCamera() {
        multiplexer.send(channel: .control, type: ControlOpcode.cameraStop.rawValue)
        decoder.reset()
        sinkClient.disconnect()
        previewView.clearFrame()
        popoutVideoView?.clearFrame()
        isStreaming = false
        isPaused = false
        hasReceivedFrame = false
        torchEnabled = false
    }

    public func setLens(_ newLens: CameraLens) {
        lens = newLens
        if newLens == .front { torchEnabled = false }
        previewView.isMirrored = (newLens == .front)
        popoutVideoView?.isMirrored = (newLens == .front)
        sendCameraControl(CameraControlRequest(lens: newLens, torch: newLens == .front ? false : nil))
    }

    public func toggleTorch() {
        guard lens == .rear else { return }
        torchEnabled.toggle()
        sendCameraControl(CameraControlRequest(torch: torchEnabled))
    }

    public func setProfile(width: Int, height: Int, fps: Int) {
        self.width = width
        self.height = height
        self.fps = fps
        sendCameraControl(CameraControlRequest(width: width, height: height, fps: fps))
    }

    public func togglePause() {
        isPaused.toggle()
        sendCameraControl(CameraControlRequest(paused: isPaused))
    }

    private func sendCameraControl(_ control: CameraControlRequest) {
        multiplexer.sendJSON(control, channel: .control, type: ControlOpcode.cameraControl.rawValue)
    }
}
