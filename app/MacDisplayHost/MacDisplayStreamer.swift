import Foundation
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox
import Combine
import Multiplexer

public struct ArrangedDisplayItem: Identifiable, Equatable, Sendable {
    public var id: CGDirectDisplayID { displayID }
    public let displayID: CGDirectDisplayID
    public let label: String
    public let name: String
    public let bounds: CGRect
    public let isVirtual: Bool
    public let isMain: Bool
    public let physicalIndex: Int?

    public init(
        displayID: CGDirectDisplayID,
        label: String,
        name: String,
        bounds: CGRect,
        isVirtual: Bool,
        isMain: Bool,
        physicalIndex: Int?
    ) {
        self.displayID = displayID
        self.label = label
        self.name = name
        self.bounds = bounds
        self.isVirtual = isVirtual
        self.isMain = isMain
        self.physicalIndex = physicalIndex
    }
}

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
    @Published public private(set) var arrangedDisplays: [ArrangedDisplayItem] = []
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
        arrangedDisplays = buildArrangedDisplays()
        if broadcast {
            broadcastState()
        }
    }

    /// Returns all online macOS displays (physical D1/D2/... + virtual Jync Display if active)
    /// with their exact CoreGraphics top-left bounds for the interactive arrangement canvas.
    private func buildArrangedDisplays() -> [ArrangedDisplayItem] {
        let virtualID = virtualDisplay?.displayID
        let mainID = CGMainDisplayID()

        var physicalIndexByID: [CGDirectDisplayID: Int] = [:]
        var physicalNameByID: [CGDirectDisplayID: String] = [:]
        for d in availableDisplays {
            physicalIndexByID[d.displayId] = d.index
            physicalNameByID[d.displayId] = d.name
        }

        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &onlineIDs, &count)

        var items: [ArrangedDisplayItem] = []
        for i in 0..<Int(count) {
            let did = onlineIDs[i]
            let bounds = CGDisplayBounds(did)
            guard !bounds.isEmpty else { continue }
            let isVirt = (virtualID != nil && did == virtualID)
            let pIdx = physicalIndexByID[did]
            let label = isVirt ? "Jync" : (pIdx.map { "D\($0)" } ?? "D\(i + 1)")
            let name = isVirt ? "Jync Display" : (physicalNameByID[did] ?? label)
            items.append(ArrangedDisplayItem(
                displayID: did,
                label: label,
                name: name,
                bounds: bounds,
                isVirtual: isVirt,
                isMain: did == mainID,
                physicalIndex: pIdx
            ))
        }
        return items
    }

    /// Rearranges a macOS display (physical or virtual Jync Display) to the nearest valid
    /// edge-snapped position relative to the other displays and persists it via CoreGraphics.
    public func rearrangeDisplay(displayID: CGDirectDisplayID, toProposedOrigin proposedOrigin: CGPoint) {
        let current = buildArrangedDisplays()
        guard let moving = current.first(where: { $0.displayID == displayID }) else { return }
        let others = current.filter { $0.displayID != displayID }
        guard !others.isEmpty else { return }

        let snapped = Self.snapDisplayOrigin(
            movingSize: moving.bounds.size,
            proposedOrigin: proposedOrigin,
            otherRects: others.map(\.bounds)
        )

        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let cfg = configRef else { return }

        if moving.isMain {
            // Keep macOS main display anchored at (0, 0) so the menu bar stays on the primary screen,
            // and shift all other displays inversely by the drag delta.
            let dx = snapped.x - moving.bounds.origin.x
            let dy = snapped.y - moving.bounds.origin.y
            for other in others {
                let nx = Int32((other.bounds.origin.x - dx).rounded())
                let ny = Int32((other.bounds.origin.y - dy).rounded())
                CGConfigureDisplayOrigin(cfg, other.displayID, nx, ny)
            }
        } else {
            CGConfigureDisplayOrigin(cfg, displayID, Int32(snapped.x.rounded()), Int32(snapped.y.rounded()))
        }

        if CGCompleteDisplayConfiguration(cfg, .permanently) == .success {
            if let vdisp = virtualDisplay {
                vdisp.saveCurrentOrigin()
                if isStreaming && activeMode == .extend {
                    setStreamedDisplay(id: vdisp.displayID, bounds: CGDisplayBounds(vdisp.displayID))
                }
            } else if isStreaming {
                boundsLock.lock()
                let sid = streamedDisplayID
                boundsLock.unlock()
                if sid != 0 {
                    setStreamedDisplay(id: sid, bounds: CGDisplayBounds(sid))
                }
            }
            refreshDisplays(broadcast: true)
        }
    }

    /// Snaps a dragged display cleanly flush against the nearest non-overlapping edge of another display
    /// (left, right, top, or bottom), with alignment snapping when near corners/edges.
    public nonisolated static func snapDisplayOrigin(
        movingSize: CGSize,
        proposedOrigin: CGPoint,
        otherRects: [CGRect]
    ) -> CGPoint {
        guard !otherRects.isEmpty else { return proposedOrigin }

        let alignThreshold: CGFloat = 70
        let minOverlap: CGFloat = 40
        var bestOrigin: CGPoint?
        var bestDistSq = CGFloat.greatestFiniteMagnitude

        func evaluateCandidate(_ origin: CGPoint) {
            let rect = CGRect(origin: origin, size: movingSize)
            // Reject overlapping placements (shrink by 2pt tolerance so touching edges are allowed)
            let inset = rect.insetBy(dx: 2, dy: 2)
            for other in otherRects {
                if inset.intersects(other) { return }
            }
            let dx = origin.x - proposedOrigin.x
            let dy = origin.y - proposedOrigin.y
            let d2 = dx * dx + dy * dy
            if d2 < bestDistSq {
                bestDistSq = d2
                bestOrigin = origin
            }
        }

        func snapAxis(_ val: CGFloat, movingLen: CGFloat, targetMin: CGFloat, targetMax: CGFloat) -> CGFloat {
            let minBound = targetMin - movingLen + minOverlap
            let maxBound = targetMax - minOverlap
            var clamped = min(max(val, minBound), maxBound)
            let targetCenter = (targetMin + targetMax - movingLen) * 0.5
            for anchor in [targetMin, targetMax - movingLen, targetCenter] {
                if abs(clamped - anchor) <= alignThreshold {
                    clamped = anchor
                    break
                }
            }
            return clamped
        }

        for other in otherRects {
            // Left of `other`
            let yLR = snapAxis(proposedOrigin.y, movingLen: movingSize.height, targetMin: other.minY, targetMax: other.maxY)
            evaluateCandidate(CGPoint(x: other.minX - movingSize.width, y: yLR))
            // Right of `other`
            evaluateCandidate(CGPoint(x: other.maxX, y: yLR))

            // Above `other`
            let xTB = snapAxis(proposedOrigin.x, movingLen: movingSize.width, targetMin: other.minX, targetMax: other.maxX)
            evaluateCandidate(CGPoint(x: xTB, y: other.minY - movingSize.height))
            // Below `other`
            evaluateCandidate(CGPoint(x: xTB, y: other.maxY))
        }

        return bestOrigin ?? proposedOrigin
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
