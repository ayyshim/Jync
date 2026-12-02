import Foundation
import AppKit
import CoreVideo
import Metal
import MetalKit
import SwiftUI

/// Zero-copy Metal view rendering BGRA `CVPixelBuffer` frames from `VideoToolboxDecoder`.
public final class MetalVideoView: MTKView, MTKViewDelegate {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex VertexOut jync_vertex(uint vid [[vertex_id]], constant float2 *scale [[buffer(0)]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 texCoords[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vid] * scale[0], 0.0, 1.0);
        out.texCoord = texCoords[vid];
        return out;
    }

    fragment float4 jync_fragment(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        return tex.sample(s, in.texCoord);
    }
    """

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    public private(set) var videoAspectRatio: CGFloat = 9.0 / 20.0

    public init(frame: CGRect = .zero) {
        let mtlDevice = MTLCreateSystemDefaultDevice()
        super.init(frame: frame, device: mtlDevice)
        setupMetal()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        self.device = MTLCreateSystemDefaultDevice()
        setupMetal()
    }

    private func setupMetal() {
        guard let device else { return }
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0)
        framebufferOnly = true
        enableSetNeedsDisplay = true
        isPaused = true
        delegate = self

        commandQueue = device.makeCommandQueue()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "jync_vertex")
            desc.fragmentFunction = library.makeFunction(name: "jync_fragment")
            desc.colorAttachments[0].pixelFormat = colorPixelFormat
            pipelineState = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            pipelineState = nil
        }
    }

    /// Thread-safe update of the current decoded frame.
    public func submit(frame: DecodedVideoFrame) {
        frameLock.lock()
        latestPixelBuffer = frame.pixelBuffer
        if frame.height > 0 {
            videoAspectRatio = CGFloat(frame.width) / CGFloat(frame.height)
        }
        frameLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsDisplay = true
            self.draw()
        }
    }

    /// Converts a point in this view's coordinate space into normalized Android `[0..1, 0..1]` display coordinates,
    /// accounting for aspect-fit letterboxing.
    public func normalizedVideoPoint(for viewPoint: CGPoint) -> CGPoint? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let contentRect = renderedVideoRect()
        guard contentRect.contains(viewPoint) else { return nil }
        let nx = (viewPoint.x - contentRect.minX) / contentRect.width
        // Flip Y: AppKit origin is bottom-left; Android screen origin is top-left.
        let ny = 1.0 - ((viewPoint.y - contentRect.minY) / contentRect.height)
        return CGPoint(x: max(0, min(1, nx)), y: max(0, min(1, ny)))
    }

    public func renderedVideoRect() -> CGRect {
        let viewAspect = bounds.width / max(bounds.height, 1)
        let targetAspect = videoAspectRatio
        if viewAspect > targetAspect {
            let width = bounds.height * targetAspect
            let x = (bounds.width - width) * 0.5
            return CGRect(x: x, y: 0, width: width, height: bounds.height)
        } else {
            let height = bounds.width / max(targetAspect, 0.01)
            let y = (bounds.height - height) * 0.5
            return CGRect(x: 0, y: y, width: bounds.width, height: height)
        }
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        frameLock.lock()
        let pixelBuffer = latestPixelBuffer
        frameLock.unlock()

        guard let pixelBuffer,
              let textureCache,
              let commandQueue,
              let pipelineState,
              let drawable = currentDrawable,
              let passDesc = currentRenderPassDescriptor else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess,
              let cvTexture,
              let metalTexture = CVMetalTextureGetTexture(cvTexture),
              let cmdBuffer = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        let viewAspect = Float(drawableSize.width / max(drawableSize.height, 1))
        let texAspect = Float(width) / Float(max(height, 1))
        var scale = SIMD2<Float>(1.0, 1.0)
        if viewAspect > texAspect {
            scale.x = texAspect / viewAspect
        } else {
            scale.y = viewAspect / texAspect
        }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        encoder.setFragmentTexture(metalTexture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        cmdBuffer.present(drawable)
        cmdBuffer.commit()
    }
}

/// SwiftUI bridge for embedding `MetalVideoView`.
public struct MetalVideoSurface: NSViewRepresentable {
    public let videoView: MetalVideoView

    public init(videoView: MetalVideoView) {
        self.videoView = videoView
    }

    public func makeNSView(context: Context) -> MetalVideoView {
        videoView
    }

    public func updateNSView(_ nsView: MetalVideoView, context: Context) {}
}
