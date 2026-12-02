import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import Multiplexer

public struct DecodedVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let presentationTimeUs: UInt64
    public let width: Int
    public let height: Int

    public init(pixelBuffer: CVPixelBuffer, presentationTimeUs: UInt64) {
        self.pixelBuffer = pixelBuffer
        self.presentationTimeUs = presentationTimeUs
        self.width = CVPixelBufferGetWidth(pixelBuffer)
        self.height = CVPixelBufferGetHeight(pixelBuffer)
    }

    /// Wraps this decoded pixel buffer into a `CMSampleBuffer` suitable for `CMIOExtension` or `AVSampleBufferDisplayLayer`.
    public func makeSampleBuffer() -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else { return nil }

        let pts = CMTime(value: Int64(presentationTimeUs), timescale: 1_000_000)
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else { return nil }
        return sampleBuffer
    }
}

/// Hardware-accelerated H.264 / H.265 Annex-B decoder built directly on Apple VideoToolbox.
public final class VideoToolboxDecoder: @unchecked Sendable {
    public typealias FrameCallback = @Sendable (DecodedVideoFrame) -> Void

    private let decodeQueue = DispatchQueue(label: "dev.jync.videotoolbox", qos: .userInteractive)
    private var codec: VideoCodecKind = .h264
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    // Cached parameter sets (H.264: SPS/PPS; H.265: VPS/SPS/PPS)
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    private var onFrame: FrameCallback?

    public init(onFrame: FrameCallback? = nil) {
        self.onFrame = onFrame
    }

    deinit {
        invalidateSessionLocked()
    }

    public func setFrameHandler(_ handler: @escaping FrameCallback) {
        decodeQueue.async { [weak self] in
            self?.onFrame = handler
        }
    }

    public func reset() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.invalidateSessionLocked()
            self.vps = nil
            self.sps = nil
            self.pps = nil
        }
    }

    /// Consumes a wire frame from `CH_SCREEN_VIDEO` or `CH_CAMERA_VIDEO`.
    public func ingest(frame: WireFrame) {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            guard let opcode = VideoOpcode(rawValue: frame.type) else { return }

            switch opcode {
            case .configH264:
                self.codec = .h264
                self.consumeParameterSetsLocked(annexB: frame.payload, codec: .h264)
            case .configH265:
                self.codec = .h265
                self.consumeParameterSetsLocked(annexB: frame.payload, codec: .h265)
            case .frameIDR, .frameDelta:
                guard let packet = VideoPacket.decode(from: frame.payload) else { return }
                self.decodePacketLocked(packet)
            }
        }
    }

    // MARK: - Internal Decoder Logic

    private func consumeParameterSetsLocked(annexB: Data, codec: VideoCodecKind) {
        let units = AnnexBParser.splitNALUnits(annexB)
        var changed = false

        for unit in units {
            switch codec {
            case .h264:
                switch unit.h264Type {
                case 7:
                    if sps != unit.data { sps = unit.data; changed = true }
                case 8:
                    if pps != unit.data { pps = unit.data; changed = true }
                default:
                    break
                }
            case .h265:
                switch unit.h265Type {
                case 32:
                    if vps != unit.data { vps = unit.data; changed = true }
                case 33:
                    if sps != unit.data { sps = unit.data; changed = true }
                case 34:
                    if pps != unit.data { pps = unit.data; changed = true }
                default:
                    break
                }
            }
        }

        if changed || session == nil {
            rebuildSessionLocked()
        }
    }

    private func rebuildSessionLocked() {
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus

        switch codec {
        case .h264:
            guard let sps, let pps else { return }
            status = sps.withUnsafeBytes { spsBuf in
                pps.withUnsafeBytes { ppsBuf in
                    let ptrs: [UnsafePointer<UInt8>] = [
                        spsBuf.bindMemory(to: UInt8.self).baseAddress!,
                        ppsBuf.bindMemory(to: UInt8.self).baseAddress!
                    ]
                    let sizes: [Int] = [sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &newDesc
                    )
                }
            }
        case .h265:
            guard let vps, let sps, let pps else { return }
            status = vps.withUnsafeBytes { vpsBuf in
                sps.withUnsafeBytes { spsBuf in
                    pps.withUnsafeBytes { ppsBuf in
                        let ptrs: [UnsafePointer<UInt8>] = [
                            vpsBuf.bindMemory(to: UInt8.self).baseAddress!,
                            spsBuf.bindMemory(to: UInt8.self).baseAddress!,
                            ppsBuf.bindMemory(to: UInt8.self).baseAddress!
                        ]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: ptrs,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &newDesc
                        )
                    }
                }
            }
        }

        guard status == noErr, let formatDesc = newDesc else { return }

        if let existing = session, VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: formatDesc) {
            self.formatDescription = formatDesc
            return
        }

        invalidateSessionLocked()
        self.formatDescription = formatDesc

        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]

        var createdSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &createdSession
        )
        guard createStatus == noErr, let createdSession else { return }

        VTSessionSetProperty(createdSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.session = createdSession
    }

    private func decodePacketLocked(_ packet: VideoPacket) {
        let units = AnnexBParser.splitNALUnits(packet.annexBData)
        guard !units.isEmpty else { return }

        // Extract inline parameter sets if present in an IDR frame.
        var sliceUnits: [NALUnit] = []
        sliceUnits.reserveCapacity(units.count)
        var paramsUpdated = false

        for unit in units {
            switch codec {
            case .h264:
                if unit.h264Type == 7 {
                    if sps != unit.data { sps = unit.data; paramsUpdated = true }
                } else if unit.h264Type == 8 {
                    if pps != unit.data { pps = unit.data; paramsUpdated = true }
                } else {
                    sliceUnits.append(unit)
                }
            case .h265:
                if unit.h265Type == 32 {
                    if vps != unit.data { vps = unit.data; paramsUpdated = true }
                } else if unit.h265Type == 33 {
                    if sps != unit.data { sps = unit.data; paramsUpdated = true }
                } else if unit.h265Type == 34 {
                    if pps != unit.data { pps = unit.data; paramsUpdated = true }
                } else {
                    sliceUnits.append(unit)
                }
            }
        }

        if paramsUpdated || session == nil {
            rebuildSessionLocked()
        }

        guard let session, let formatDescription, !sliceUnits.isEmpty else { return }

        let avcc = AnnexBParser.packLengthPrefixed(sliceUnits)
        let length = avcc.count
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let blockBuffer else { return }

        let replaceStatus = avcc.withUnsafeBytes { rawBuf in
            CMBlockBufferReplaceDataBytes(
                with: rawBuf.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard replaceStatus == noErr else { return }

        let pts = CMTime(value: Int64(packet.ptsUs), timescale: 1_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = length
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return }

        let ptsUs = packet.ptsUs
        let callback = self.onFrame
        let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        var infoFlags = VTDecodeInfoFlags()

        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: flags,
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else { return }
            callback?(DecodedVideoFrame(pixelBuffer: imageBuffer, presentationTimeUs: ptsUs))
        }
    }

    private func invalidateSessionLocked() {
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        formatDescription = nil
    }
}
