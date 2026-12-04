import Foundation
import CoreMedia
import CoreVideo
import QuartzCore
import VideoToolbox

/// Hardware-accelerated Apple Silicon / VideoToolbox ultra-low-latency H.264 encoder
/// producing Annex-B (`0x00 0x00 0x00 0x01`) NAL units ready for Jync's wire protocol.
///
/// Configured specifically for minimum glass-to-glass display latency:
/// - `EnableLowLatencyRateControl` (Apple Silicon zero-lookahead hardware RC)
/// - `ConstrainedBaseline` + `CAVLC` (zero B-frames, zero DPB reorder buffering on Android MediaCodec)
/// - `MaxFrameDelayCount = 1`, `PrioritizeEncodingSpeedOverQuality = true`, `AllowOpenGOP = false`
/// - Encodes directly on the ScreenCaptureKit `captureQueue` without an extra dispatch hop.
final class H264HardwareEncoder: @unchecked Sendable {
    typealias OutputHandler = @Sendable (_ isConfig: Bool, _ isIDR: Bool, _ ptsUs: UInt64, _ annexB: Data) -> Void

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private let outputHandler: OutputHandler
    private var forceNextKeyframe = true
    private var lastConfigAnnexB: Data?
    private var lastPixelBuffer: CVPixelBuffer?
    private var isClosed = false

    init(
        width: Int,
        height: Int,
        fps: Int,
        bitrate: Int,
        onEncoded: @escaping OutputHandler
    ) throws {
        self.outputHandler = onEncoded

        var created: VTCompressionSession?
        var encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        var useLowLatencyRC = false
        if #available(macOS 11.3, *) {
            encoderSpec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            useLowLatencyRC = true
        }
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let session = created else {
            throw NSError(domain: "JyncH264Encoder", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed (\(status))"
            ])
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowOpenGOP, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 1))
        if #available(macOS 14.0, *) {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                value: kCFBooleanTrue
            )
        }
        // Constrained Baseline + CAVLC guarantees zero reorder/DPB buffering inside Android hardware MediaCodec
        let profileStatus = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel
        )
        if profileStatus != noErr {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ProfileLevel,
                value: kVTProfileLevel_H264_Baseline_AutoLevel
            )
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CAVLC)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))

        // Only apply DataRateLimits when hardware LowLatencyRateControl is unavailable,
        // since combining both can disable low-latency RC on Apple Silicon.
        if !useLowLatencyRC {
            let bytesPerSec = max(bitrate / 6, 400_000)
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_DataRateLimits,
                value: [NSNumber(value: bytesPerSec), NSNumber(value: 1.0)] as CFArray
            )
        }

        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    deinit {
        invalidate()
    }

    func requestKeyframe() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        forceNextKeyframe = true
        let cfg = lastConfigAnnexB
        let cachedPixelBuffer = lastPixelBuffer
        let activeSession = session
        lock.unlock()

        if let cfg {
            outputHandler(true, false, 0, cfg)
        }

        // ScreenCaptureKit does not emit new frames while an extended virtual desktop is static.
        // Immediately re-encode the latest captured pixel buffer as a forced IDR so a newly attached
        // Android SurfaceView renders instantly instead of sitting on a black screen!
        if let cachedPixelBuffer, let activeSession {
            let nowPts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000)
            let frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            lock.lock()
            forceNextKeyframe = false
            lock.unlock()

            VTCompressionSessionEncodeFrame(
                activeSession,
                imageBuffer: cachedPixelBuffer,
                presentationTimeStamp: nowPts,
                duration: .invalid,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { [weak self] status, _, sampleBuffer in
                guard let self, status == noErr, let sampleBuffer else { return }
                self.handleEncodedSample(sampleBuffer)
            }
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime) {
        lock.lock()
        guard !isClosed, let session = self.session else {
            lock.unlock()
            return
        }
        lastPixelBuffer = pixelBuffer
        var frameProps: CFDictionary?
        if forceNextKeyframe {
            forceNextKeyframe = false
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }
        lock.unlock()

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else { return }
            self.handleEncodedSample(sampleBuffer)
        }
    }

    func invalidate() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let s = session
        session = nil
        lastPixelBuffer = nil
        lock.unlock()

        if let s {
            VTCompressionSessionInvalidate(s)
        }
    }

    // MARK: - AVCC -> Annex-B Packaging

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let closed = isClosed
        lock.unlock()
        guard !closed else { return }

        let isKeyframe: Bool = {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
                  let first = attachments.first else {
                return true
            }
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            return !notSync
        }()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs: UInt64 = pts.isValid && pts.seconds.isFinite && pts.seconds >= 0
            ? UInt64(pts.seconds * 1_000_000.0)
            : UInt64(CFAbsoluteTimeGetCurrent() * 1_000_000.0)

        // Emit Annex-B SPS + PPS config ahead of every keyframe
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if let configData = extractAnnexBConfig(from: formatDesc) {
                lock.lock()
                lastConfigAnnexB = configData
                lock.unlock()
                outputHandler(true, false, ptsUs, configData)
            }
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let basePtr = dataPointer, totalLength > 4 else {
            return
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var annexB = Data(capacity: totalLength + 32)
        var offset = 0

        while offset + 4 <= totalLength {
            var bigEndianLen: UInt32 = 0
            memcpy(&bigEndianLen, basePtr.advanced(by: offset), 4)
            let nalLen = Int(UInt32(bigEndian: bigEndianLen))
            offset += 4
            guard nalLen > 0, offset + nalLen <= totalLength else { break }

            annexB.append(contentsOf: startCode)
            basePtr.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: nalLen) { bytePtr in
                annexB.append(bytePtr, count: nalLen)
            }
            offset += nalLen
        }

        guard !annexB.isEmpty else { return }
        outputHandler(false, isKeyframe, ptsUs, annexB)
    }

    private func extractAnnexBConfig(from formatDesc: CMFormatDescription) -> Data? {
        var paramCount = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &paramCount,
            nalUnitHeaderLengthOut: nil
        ) == noErr, paramCount > 0 else {
            return nil
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var out = Data()
        for idx in 0..<paramCount {
            var ptr: UnsafePointer<UInt8>?
            var len = 0
            let res = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: idx,
                parameterSetPointerOut: &ptr,
                parameterSetSizeOut: &len,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            if res == noErr, let ptr, len > 0 {
                out.append(contentsOf: startCode)
                out.append(ptr, count: len)
            }
        }
        return out.isEmpty ? nil : out
    }
}
