import Foundation
import CoreMedia
import CoreMediaIO
import CoreVideo
import IOKit.audio

/// Shared identifiers between the Jync macOS app and the bundled `CMIOExtension`.
public enum JyncCameraIdentifiers {
    public static let extensionBundleID = "dev.jync.macos.camera-extension"
    public static let deviceUUID = UUID(uuidString: "8B1C3D42-7E91-4B6A-9E45-10A2B3C4D5E6")!
    public static let sourceStreamUUID = UUID(uuidString: "9C2D4E53-8F02-4C7B-8F56-21B3C4D5E6F7")!
    public static let sinkStreamUUID = UUID(uuidString: "AD3E5F64-9013-4D8C-9067-32C4D5E6F708")!
    public static let deviceLocalizedName = "Jync Continuity Camera"
    public static let manufacturer = "Jync Open Source"
    public static let clientStateNotification = Notification.Name("dev.jync.camera.clientStateChanged")
}

/// CoreMediaIO `CMIOExtensionProviderSource` exposing Android's camera feed as a native
/// macOS system webcam consumable by Zoom, Google Meet, FaceTime, OBS, and browsers.
public final class JyncCameraProviderSource: NSObject, CMIOExtensionProviderSource {
    public private(set) var provider: CMIOExtensionProvider!
    public private(set) var deviceSource: JyncCameraDeviceSource!

    public init(clientQueue: DispatchQueue?) {
        super.init()
        self.provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        self.deviceSource = JyncCameraDeviceSource(localizedName: JyncCameraIdentifiers.deviceLocalizedName)
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            NSLog("JyncCameraExtension: failed to add CMIOExtensionDevice: \(error.localizedDescription)")
        }
    }

    public var availableProperties: Set<CMIOExtensionProperty> {
        [.providerManufacturer]
    }

    public func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let props = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            props.manufacturer = JyncCameraIdentifiers.manufacturer
        }
        return props
    }

    public func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}

    public func connect(to client: CMIOExtensionClient) throws {}
    public func disconnect(from client: CMIOExtensionClient) {}
}

/// Virtual camera device exposing a `.source` stream (read by macOS apps) and a `.sink` stream
/// (written by the host Jync app after VideoToolbox decoding).
public final class JyncCameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    public private(set) var device: CMIOExtensionDevice!
    public private(set) var videoSourceStream: JyncCameraOutputStreamSource!
    public private(set) var videoSinkStream: JyncCameraSinkStreamSource!

    private let streamFormat: CMIOExtensionStreamFormat

    public init(localizedName: String) {
        var formatDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: 1920,
            height: 1080,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        let frameDuration = CMTime(value: 1, timescale: 30)
        self.streamFormat = CMIOExtensionStreamFormat(
            formatDescription: formatDesc!,
            maxFrameDuration: frameDuration,
            minFrameDuration: CMTime(value: 1, timescale: 60),
            validFrameDurations: nil
        )

        super.init()

        self.device = CMIOExtensionDevice(
            localizedName: localizedName,
            deviceID: JyncCameraIdentifiers.deviceUUID,
            legacyDeviceID: nil,
            source: self
        )

        self.videoSourceStream = JyncCameraOutputStreamSource(
            localizedName: "Jync Video",
            streamID: JyncCameraIdentifiers.sourceStreamUUID,
            streamFormat: streamFormat,
            device: device
        )

        self.videoSinkStream = JyncCameraSinkStreamSource(
            localizedName: "Jync Frame Sink",
            streamID: JyncCameraIdentifiers.sinkStreamUUID,
            streamFormat: streamFormat,
            device: device
        ) { [weak self] sampleBuffer in
            self?.videoSourceStream.push(sampleBuffer: sampleBuffer)
        }

        do {
            try device.addStream(videoSourceStream.stream)
            try device.addStream(videoSinkStream.stream)
        } catch {
            NSLog("JyncCameraExtension: failed to register streams: \(error.localizedDescription)")
        }
    }

    public var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel]
    }

    public func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let props = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            props.transportType = Int(kIOAudioDeviceTransportTypeVirtual)
        }
        if properties.contains(.deviceModel) {
            props.model = "Jync Android Continuity Camera"
        }
        return props
    }

    public func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}
}

/// Output stream consumed by Zoom, Meet, FaceTime, OBS, and browsers.
public final class JyncCameraOutputStreamSource: NSObject, CMIOExtensionStreamSource {
    public private(set) var stream: CMIOExtensionStream!
    private let streamFormat: CMIOExtensionStreamFormat
    private let stateQueue = DispatchQueue(label: "dev.jync.cmio.output")
    private var activeClientCount: Int = 0
    private var standbyTimer: DispatchSourceTimer?
    private var lastExternalFrameTime: CFAbsoluteTime = 0

    public init(
        localizedName: String,
        streamID: UUID,
        streamFormat: CMIOExtensionStreamFormat,
        device: CMIOExtensionDevice
    ) {
        self.streamFormat = streamFormat
        super.init()
        self.stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .source,
            clockType: .hostTime,
            source: self
        )
    }

    public var formats: [CMIOExtensionStreamFormat] { [streamFormat] }

    public var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration]
    }

    public func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            props.activeFormatIndex = 0
        }
        if properties.contains(.streamFrameDuration) {
            props.frameDuration = CMTime(value: 1, timescale: 30)
        }
        return props
    }

    public func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    public func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    public func startStream() throws {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.activeClientCount += 1
            if self.activeClientCount == 1 {
                self.notifyHostApp(streamingRequested: true)
                self.startStandbyGeneratorLocked()
            }
        }
    }

    public func stopStream() throws {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.activeClientCount = max(0, self.activeClientCount - 1)
            if self.activeClientCount == 0 {
                self.stopStandbyGeneratorLocked()
                self.notifyHostApp(streamingRequested: false)
            }
        }
    }

    /// Forwards a decoded Android camera `CMSampleBuffer` to all active macOS camera clients.
    public func push(sampleBuffer: CMSampleBuffer) {
        stateQueue.async { [weak self] in
            guard let self, self.activeClientCount > 0 else { return }
            self.lastExternalFrameTime = CFAbsoluteTimeGetCurrent()
            let hostTimeNs = UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1_000_000_000)
            self.stream.send(
                sampleBuffer,
                discontinuity: [],
                hostTimeInNanoseconds: hostTimeNs
            )
        }
    }

    private func startStandbyGeneratorLocked() {
        stopStandbyGeneratorLocked()
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Only send dark standby frames if no Android frame arrived in the last 1 second.
            if CFAbsoluteTimeGetCurrent() - self.lastExternalFrameTime < 1.0 { return }
            if let standby = Self.makeStandbySampleBuffer(width: 1920, height: 1080) {
                let hostTimeNs = UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1_000_000_000)
                self.stream.send(standby, discontinuity: [], hostTimeInNanoseconds: hostTimeNs)
            }
        }
        timer.resume()
        standbyTimer = timer
    }

    private func stopStandbyGeneratorLocked() {
        standbyTimer?.cancel()
        standbyTimer = nil
    }

    private func notifyHostApp(streamingRequested: Bool) {
        DistributedNotificationCenter.default().postNotificationName(
            JyncCameraIdentifiers.clientStateNotification,
            object: streamingRequested ? "start" : "stop",
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private static func makeStandbySampleBuffer(width: Int, height: Int) -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        ) == kCVReturnSuccess, let pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            memset(base, 0x16, bytesPerRow * height)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var desc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &desc
        ) == noErr, let desc else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr else {
            return nil
        }
        return sample
    }
}

/// Sink stream receiving decoded `CMSampleBuffer` frames pushed by `JyncApp` over CoreMediaIO IPC.
public final class JyncCameraSinkStreamSource: NSObject, CMIOExtensionStreamSource {
    public private(set) var stream: CMIOExtensionStream!
    private let streamFormat: CMIOExtensionStreamFormat
    private let onSampleBuffer: (CMSampleBuffer) -> Void
    private let sinkQueue = DispatchQueue(label: "dev.jync.cmio.sink")
    private var consumeTimer: DispatchSourceTimer?
    private var client: CMIOExtensionClient?

    public init(
        localizedName: String,
        streamID: UUID,
        streamFormat: CMIOExtensionStreamFormat,
        device: CMIOExtensionDevice,
        onSampleBuffer: @escaping (CMSampleBuffer) -> Void
    ) {
        self.streamFormat = streamFormat
        self.onSampleBuffer = onSampleBuffer
        super.init()
        self.stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .sink,
            clockType: .hostTime,
            source: self
        )
    }

    public var formats: [CMIOExtensionStreamFormat] { [streamFormat] }
    public var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex] }

    public func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        props.activeFormatIndex = 0
        return props
    }

    public func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    public func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    public func startStream() throws {
        sinkQueue.async { [weak self] in
            guard let self else { return }
            self.stopTimerLocked()
            let timer = DispatchSource.makeTimerSource(queue: self.sinkQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(16))
            timer.setEventHandler { [weak self] in
                guard let self, let client = self.client else { return }
                self.stream.consumeSampleBuffer(from: client) { sampleBuffer, _, _, _, _ in
                    if let sampleBuffer {
                        self.onSampleBuffer(sampleBuffer)
                    }
                }
            }
            timer.resume()
            self.consumeTimer = timer
        }
    }

    public func stopStream() throws {
        sinkQueue.async { [weak self] in
            self?.stopTimerLocked()
            self?.client = nil
        }
    }

    private func stopTimerLocked() {
        consumeTimer?.cancel()
        consumeTimer = nil
    }
}
