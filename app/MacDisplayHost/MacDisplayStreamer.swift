import Foundation
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox
import Combine
import Multiplexer

/// Streams either a newly created virtual Mac display (`Extend` mode via `CGVirtualDisplay`)
/// or an existing physical Mac display (`Mirror` mode: D1, D2, ...) to Android at 60fps
/// using `ScreenCaptureKit` + Apple Silicon hardware `VideoToolbox` H.264.
@MainActor
public final class MacDisplayStreamer: NSObject, ObservableObject {
    @Published public private(set) var isStreaming: Bool = false
    @Published public private(set) var activeMode: MacDisplayMode = .extend
    @Published public private(set) var activeDisplayIndex: Int?
    @Published public private(set) var activeWidth: Int = 0
    @Published public private(set) var activeHeight: Int = 0
    @Published public private(set) var activeFPS: Int = 60
    @Published public private(set) var screenRecordingGranted: Bool = CGPreflightScreenCaptureAccess()
    @Published public private(set) var availableDisplays: [MacDisplayInfo] = []
    @Published public private(set) var statusMessage: String = "Idle"
    @Published public private(set) var lastError: String?
    @Published public private(set) var previewImage: CGImage?

    private let multiplexer: ChannelMultiplexer
    private var virtualDisplay: VirtualDisplayBridge?
    private var stream: SCStream?
    private var encoder: H264HardwareEncoder?
    private let captureQueue = DispatchQueue(label: "dev.jync.sc-capture", qos: .userInteractive)
    private let boundsLock = NSLock()
    private nonisolated(unsafe) var activeEncoderRef: H264HardwareEncoder?
    private nonisolated(unsafe) var streamedDisplayID: CGDirectDisplayID = 0
    private nonisolated(unsafe) var streamedDisplayBounds: CGRect?
    private nonisolated(unsafe) var previewEnabledFlag: Bool = false
    private nonisolated(unsafe) var lastPreviewTimestamp: CFAbsoluteTime = 0
    private var screenObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var startGeneration: UInt64 = 0

    public init(multiplexer: ChannelMultiplexer) {
        self.multiplexer = multiplexer
        super.init()
        refreshDisplays(broadcast: false)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let vdisp = self.virtualDisplay, self.isStreaming {
                    vdisp.saveCurrentOrigin()
                    self.setStreamedDisplay(id: vdisp.displayID, bounds: CGDisplayBounds(vdisp.displayID))
                }
                self.refreshDisplays(broadcast: true)
            }
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let granted = CGPreflightScreenCaptureAccess()
                if self.screenRecordingGranted != granted {
                    self.screenRecordingGranted = granted
                    self.broadcastState()
                }
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    /// Thread-safe bounds (in CoreGraphics global display coordinates) of the currently streamed display,
    /// used by `RemoteInputInjector` to map direct Android touch coordinates onto the exact Mac monitor.
    public nonisolated func currentStreamedDisplayBounds() -> CGRect? {
        boundsLock.lock()
        let did = streamedDisplayID
        let cached = streamedDisplayBounds
        boundsLock.unlock()
        if did != 0 {
            let live = CGDisplayBounds(did)
            if !live.isEmpty { return live }
        }
        return cached
    }

    public func openScreenRecordingSettings() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func setPreviewEnabled(_ enabled: Bool) {
        boundsLock.lock()
        previewEnabledFlag = enabled
        if enabled { lastPreviewTimestamp = 0 }
        boundsLock.unlock()
        if !enabled {
            previewImage = nil
        }
    }

    public func syncStateToAndroid() {
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        refreshDisplays(broadcast: true)
    }

    public func handleControlFrame(_ frame: WireFrame) {
        switch frame.type {
        case ControlOpcode.macDisplayStart.rawValue:
            let req = multiplexer.decodeJSON(MacDisplayStartRequest.self, from: frame) ?? MacDisplayStartRequest()
            Task { @MainActor [weak self] in
                await self?.start(
                    mode: req.mode,
                    displayIndex: req.displayIndex ?? 1,
                    requestedWidth: req.width ?? 1600,
                    requestedHeight: req.height ?? 900,
                    fps: req.fps ?? 60,
                    bitrate: req.bitrate ?? 8_000_000
                )
            }
        case ControlOpcode.macDisplayStop.rawValue:
            Task { @MainActor [weak self] in
                await self?.stop()
            }
        case ControlOpcode.macDisplayKeyframe.rawValue:
            encoder?.requestKeyframe()
        default:
            break
        }
    }

    public func start(
        mode: MacDisplayMode,
        displayIndex: Int = 1,
        requestedWidth: Int = 1600,
        requestedHeight: Int = 900,
        fps: Int = 60,
        bitrate: Int = 8_000_000
    ) async {
        startGeneration &+= 1
        let gen = startGeneration

        let hadVirtualDisplay = (virtualDisplay != nil)
        await stopInternal(broadcast: false)
        lastError = nil
        activeMode = mode

        // When restarting Extend back-to-back with the same stable serial number, give
        // WindowServer a brief moment to finish unregistering the previous virtual display.
        if hadVirtualDisplay && mode == .extend {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard gen == startGeneration else { return }
        }

        let granted = CGPreflightScreenCaptureAccess()
        screenRecordingGranted = granted
        if !granted {
            _ = CGRequestScreenCaptureAccess()
            statusMessage = "Screen Recording permission required"
            lastError = "Grant Screen Recording to Jync in System Settings → Privacy & Security."
            broadcastState()
            return
        }

        let targetFPS = max(15, min(120, fps))
        let targetBitrate = max(2_000_000, min(20_000_000, bitrate))
        var targetDisplayID: CGDirectDisplayID = 0
        var streamWidth = max(800, min(1920, (requestedWidth / 2) * 2))
        var streamHeight = max(480, min(1200, (requestedHeight / 2) * 2))

        if mode == .extend {
            statusMessage = "Creating virtual Jync Display…"
            var created = VirtualDisplayBridge(
                name: "Jync Display",
                width: streamWidth,
                height: streamHeight,
                refreshRate: Double(targetFPS),
                hiDPI: false
            )
            if created == nil {
                // Retry once if WindowServer is still finalizing a recent teardown
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard gen == startGeneration else { return }
                created = VirtualDisplayBridge(
                    name: "Jync Display",
                    width: streamWidth,
                    height: streamHeight,
                    refreshRate: Double(targetFPS),
                    hiDPI: false
                )
            }
            guard let vdisp = created else {
                statusMessage = "Virtual display unavailable"
                lastError = "Could not create virtual display on this macOS version. Try Mirror D1/D2."
                broadcastState()
                return
            }
            virtualDisplay = vdisp
            targetDisplayID = vdisp.displayID
            streamWidth = vdisp.width
            streamHeight = vdisp.height
            // Give WindowServer a brief moment to register the new virtual display, then restore arrangement
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard gen == startGeneration else { return }
            vdisp.restoreArrangementIfNeeded()
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard gen == startGeneration else { return }
        } else {
            let physical = orderedPhysicalScreens()
            guard !physical.isEmpty else {
                statusMessage = "No displays found"
                lastError = "No physical Mac display detected."
                broadcastState()
                return
            }
            let clampedIdx = max(1, min(physical.count, displayIndex))
            let chosen = physical[clampedIdx - 1]
            targetDisplayID = chosen.displayId
            // Match the physical display's native aspect ratio bounded cleanly within 1920x1200
            let aspect = Double(max(1, chosen.width)) / Double(max(1, chosen.height))
            if chosen.width <= 1920 && chosen.height <= 1200 {
                streamWidth = (chosen.width / 2) * 2
                streamHeight = (chosen.height / 2) * 2
            } else if aspect >= 1.6 {
                streamWidth = 1920
                streamHeight = (Int(round(1920.0 / aspect)) / 2) * 2
            } else {
                streamHeight = 1080
                streamWidth = (Int(round(1080.0 * aspect)) / 2) * 2
            }
        }

        // Discover SCDisplay via ScreenCaptureKit (retry briefly after creating virtual display)
        var matchedSCDisplay: SCDisplay?
        var scError: Error?
        let attempts = (mode == .extend) ? 6 : 2
        for attempt in 0..<attempts {
            guard gen == startGeneration else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                if let found = content.displays.first(where: { $0.displayID == targetDisplayID }) {
                    matchedSCDisplay = found
                    break
                }
            } catch {
                scError = error
            }
            if attempt < attempts - 1 {
                try? await Task.sleep(nanoseconds: 220_000_000)
            }
        }

        guard gen == startGeneration else { return }

        guard let scDisplay = matchedSCDisplay else {
            virtualDisplay = nil
            statusMessage = "Capture failed"
            lastError = scError?.localizedDescription ?? "Could not attach ScreenCaptureKit to display."
            broadcastState()
            return
        }

        do {
            let mux = self.multiplexer
            let h264 = try H264HardwareEncoder(
                width: streamWidth,
                height: streamHeight,
                fps: targetFPS,
                bitrate: targetBitrate
            ) { isConfig, isIDR, ptsUs, annexB in
                let packet = VideoPacket(ptsUs: ptsUs, annexBData: annexB).encode()
                let opcode: VideoOpcode = isConfig ? .configH264 : (isIDR ? .frameIDR : .frameDelta)
                mux.send(channel: .macDisplayVideo, type: opcode.rawValue, payload: packet)
            }
            self.encoder = h264
            setActiveEncoder(h264)

            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = streamWidth
            cfg.height = streamHeight
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            cfg.showsCursor = true
            // 3-surface IOSurface pool ensures async VideoToolbox encode never starves ScreenCaptureKit
            cfg.queueDepth = 3

            let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            try await scStream.startCapture()

            guard gen == startGeneration else {
                try? await scStream.stopCapture()
                return
            }

            self.stream = scStream
            setStreamedDisplay(id: targetDisplayID, bounds: CGDisplayBounds(targetDisplayID))
            refreshDisplays(broadcast: false)

            self.isStreaming = true
            self.activeWidth = streamWidth
            self.activeHeight = streamHeight
            self.activeFPS = targetFPS
            self.activeDisplayIndex = (mode == .extend)
                ? (availableDisplays.count + 1)
                : max(1, min(max(1, availableDisplays.count), displayIndex))
            self.statusMessage = mode == .extend
                ? "Extending as Jync Display (\(streamWidth)×\(streamHeight))"
                : "Mirroring Display \(self.activeDisplayIndex ?? 1) (\(streamWidth)×\(streamHeight))"
            self.lastError = nil
            broadcastState()
        } catch {
            await stopInternal(broadcast: false)
            statusMessage = "Stream error"
            lastError = error.localizedDescription
            broadcastState()
        }
    }

    public func stop() async {
        startGeneration &+= 1
        await stopInternal(broadcast: true)
    }

    public func shutdownSync() {
        startGeneration &+= 1
        let activeStream = stream
        stream = nil
        if let activeStream {
            Task { try? await activeStream.stopCapture() }
        }
        setActiveEncoder(nil)
        encoder?.invalidate()
        encoder = nil
        virtualDisplay?.saveCurrentOrigin()
        virtualDisplay = nil
        setStreamedDisplay(id: 0, bounds: nil)
        isStreaming = false
    }

    // MARK: - Internal Lifecycle & Display Discovery

    private func stopInternal(broadcast: Bool) async {
        if let activeStream = stream {
            stream = nil
            try? await activeStream.stopCapture()
        }
        setActiveEncoder(nil)
        encoder?.invalidate()
        encoder = nil
        virtualDisplay?.saveCurrentOrigin()
        virtualDisplay = nil
        setStreamedDisplay(id: 0, bounds: nil)
        isStreaming = false
        activeDisplayIndex = nil
        activeWidth = 0
        activeHeight = 0
        previewImage = nil
        statusMessage = "Idle"
        refreshDisplays(broadcast: broadcast)
    }

    private func setActiveEncoder(_ enc: H264HardwareEncoder?) {
        boundsLock.lock()
        activeEncoderRef = enc
        boundsLock.unlock()
    }

    private nonisolated func currentActiveEncoder() -> H264HardwareEncoder? {
        boundsLock.lock()
        let enc = activeEncoderRef
        boundsLock.unlock()
        return enc
    }

    private func setStreamedDisplay(id: CGDirectDisplayID, bounds: CGRect?) {
        boundsLock.lock()
        streamedDisplayID = id
        streamedDisplayBounds = bounds
        boundsLock.unlock()
    }

    private func refreshDisplays(broadcast: Bool) {
        availableDisplays = orderedPhysicalScreens()
        if broadcast {
            broadcastState()
        }
    }

    /// Physical (non-Jync-virtual) screens sorted left-to-right matching `MacDeckManager` (`D1`, `D2`, ...).
    private func orderedPhysicalScreens() -> [MacDisplayInfo] {
        let virtualID = virtualDisplay?.displayID
        let sorted = NSScreen.screens.sorted { a, b in
            if abs(a.frame.minX - b.frame.minX) > 20 {
                return a.frame.minX < b.frame.minX
            }
            return a.frame.minY < b.frame.minY
        }

        var result: [MacDisplayInfo] = []
        for screen in sorted {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let did = CGDirectDisplayID(num.uint32Value)
            if did == virtualID { continue }
            let idx = result.count + 1
            let name = screen.localizedName.isEmpty ? "Display \(idx)" : screen.localizedName
            result.append(MacDisplayInfo(
                index: idx,
                displayId: did,
                name: name,
                width: Int(screen.frame.width),
                height: Int(screen.frame.height),
                isVirtual: false
            ))
        }
        return result
    }

    private func broadcastState() {
        let event = MacDisplayStateEvent(
            active: isStreaming,
            mode: activeMode,
            activeDisplayIndex: activeDisplayIndex,
            width: activeWidth,
            height: activeHeight,
            fps: activeFPS,
            permissionGranted: screenRecordingGranted,
            errorMessage: lastError,
            displays: availableDisplays
        )
        multiplexer.sendJSON(event, channel: .control, type: ControlOpcode.macDisplayState.rawValue)
    }
}

// MARK: - ScreenCaptureKit Delegates

extension MacDisplayStreamer: SCStreamOutput, SCStreamDelegate {
    nonisolated public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        // Only encode complete frames (skip idle/blank status buffers)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let frameStatus = SCFrameStatus(rawValue: statusRaw),
           frameStatus != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)

        // Zero MainActor hops on the 60/120fps capture hot path!
        currentActiveEncoder()?.encode(pixelBuffer: pixelBuffer, pts: pts, duration: dur)

        // Optional throttled (~8fps) live preview snapshot ONLY when Control Center's Monitor tab is visible
        let now = CFAbsoluteTimeGetCurrent()
        boundsLock.lock()
        let shouldRenderPreview = previewEnabledFlag && (now - lastPreviewTimestamp >= 0.125)
        if shouldRenderPreview {
            lastPreviewTimestamp = now
        }
        boundsLock.unlock()

        if shouldRenderPreview {
            var cgImg: CGImage?
            if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImg) == noErr,
               let cgImg {
                Task { @MainActor [weak self] in
                    self?.previewImage = cgImg
                }
            }
        }
    }

    nonisolated public func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.stream === stream else { return }
            let nsErr = error as NSError
            let isUserStopped = (nsErr.domain == SCStreamErrorDomain && nsErr.code == SCStreamError.userStopped.rawValue)
            self.lastError = isUserStopped ? nil : error.localizedDescription
            await self.stopInternal(broadcast: true)
        }
    }
}
