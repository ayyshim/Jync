import Foundation
import AppKit
import CoreVideo
import Metal
import MetalKit
import SwiftUI

private struct VideoRenderUniforms {
    var scale: SIMD2<Float>
    var quarterTurns: Int32 // 0, 1 (90 CW), 2 (180), 3 (270 CW)
    var mirrored: Int32     // 0 or 1
    var grayscale: Int32    // 0 = full color, 1 = dimmed greyscale (inactive frame)
    var padding: Int32 = 0
}

/// Zero-copy Metal view rendering BGRA `CVPixelBuffer` frames from `VideoToolboxDecoder`
/// with GPU-side rotation, mirroring, and responsive aspect-fit scaling on resize.
public final class MetalVideoView: MTKView, MTKViewDelegate {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 scale;
        int quarterTurns;
        int mirrored;
        int grayscale;
        int padding;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex VertexOut jync_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 baseUV[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };

        float2 uv = baseUV[vid];
        if (u.mirrored != 0) {
            uv.x = 1.0 - uv.x;
        }
        // Rotate UV coordinates clockwise by quarterTurns * 90 deg so the image renders upright.
        int turns = ((u.quarterTurns % 4) + 4) % 4;
        float2 rotUV = uv;
        if (turns == 1) {
            rotUV = float2(uv.y, 1.0 - uv.x);
        } else if (turns == 2) {
            rotUV = float2(1.0 - uv.x, 1.0 - uv.y);
        } else if (turns == 3) {
            rotUV = float2(1.0 - uv.y, uv.x);
        }

        VertexOut out;
        out.position = float4(positions[vid] * u.scale, 0.0, 1.0);
        out.texCoord = rotUV;
        return out;
    }

    fragment float4 jync_fragment(
        VertexOut in [[stage_in]],
        texture2d<float> tex [[texture(0)]],
        constant Uniforms &u [[buffer(0)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        float4 color = tex.sample(s, in.texCoord);
        if (u.grayscale != 0) {
            float luma = dot(color.rgb, float3(0.299, 0.587, 0.114));
            color = float4(float3(luma * 0.78), color.a);
        }
        return color;
    }
    """

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var rawFrameWidth: CGFloat = 1080
    private var rawFrameHeight: CGFloat = 1920

    public var rotationDegrees: Int = 0 {
        didSet {
            DispatchQueue.main.async { [weak self] in
                self?.needsDisplay = true
                self?.draw()
            }
        }
    }

    public var isMirrored: Bool = false {
        didSet {
            DispatchQueue.main.async { [weak self] in
                self?.needsDisplay = true
                self?.draw()
            }
        }
    }

    public var isGrayscale: Bool = false {
        didSet {
            guard oldValue != isGrayscale else { return }
            DispatchQueue.main.async { [weak self] in
                self?.needsDisplay = true
                self?.draw()
            }
        }
    }

    public var videoAspectRatio: CGFloat {
        frameLock.lock()
        let w = rawFrameWidth
        let h = rawFrameHeight
        frameLock.unlock()
        let swapped = ((rotationDegrees % 180) + 180) % 180 != 0
        return swapped ? (h / max(w, 1)) : (w / max(h, 1))
    }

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
        clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1.0)
        framebufferOnly = true
        enableSetNeedsDisplay = true
        isPaused = true
        autoResizeDrawable = true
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

    public func submit(frame: DecodedVideoFrame) {
        frameLock.lock()
        latestPixelBuffer = frame.pixelBuffer
        if frame.width > 0 && frame.height > 0 {
            rawFrameWidth = CGFloat(frame.width)
            rawFrameHeight = CGFloat(frame.height)
        }
        frameLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsDisplay = true
            self.draw()
        }
    }

    public func clearFrame() {
        frameLock.lock()
        latestPixelBuffer = nil
        frameLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsDisplay = true
            self.draw()
        }
    }

    public func normalizedVideoPoint(for viewPoint: CGPoint) -> CGPoint? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let contentRect = renderedVideoRect()
        guard contentRect.contains(viewPoint) else { return nil }
        let nx = (viewPoint.x - contentRect.minX) / contentRect.width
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

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Immediately re-render on window resize so the video stays responsive.
        view.draw()
    }

    public func draw(in view: MTKView) {
        frameLock.lock()
        let pixelBuffer = latestPixelBuffer
        frameLock.unlock()

        guard let commandQueue,
              let drawable = currentDrawable,
              let passDesc = currentRenderPassDescriptor,
              let cmdBuffer = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        if let pixelBuffer,
           let textureCache,
           let pipelineState {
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
            if status == kCVReturnSuccess,
               let cvTexture,
               let metalTexture = CVMetalTextureGetTexture(cvTexture) {
                let turns = ((rotationDegrees / 90) % 4 + 4) % 4
                let swapped = (turns % 2) != 0
                let effectiveW = Float(swapped ? height : width)
                let effectiveH = Float(swapped ? width : height)

                let viewAspect = Float(drawableSize.width / max(drawableSize.height, 1))
                let texAspect = effectiveW / max(effectiveH, 1)
                var scale = SIMD2<Float>(1.0, 1.0)
                if viewAspect > texAspect {
                    scale.x = texAspect / viewAspect
                } else {
                    scale.y = viewAspect / texAspect
                }

                var uniforms = VideoRenderUniforms(
                    scale: scale,
                    quarterTurns: Int32(turns),
                    mirrored: isMirrored ? 1 : 0,
                    grayscale: isGrayscale ? 1 : 0
                )

                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.stride, index: 0)
                encoder.setFragmentTexture(metalTexture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        cmdBuffer.present(drawable)
        cmdBuffer.commit()
    }
}

public struct MetalVideoSurface: NSViewRepresentable {
    public let videoView: MetalVideoView

    public init(videoView: MetalVideoView) {
        self.videoView = videoView
    }

    public func makeNSView(context: Context) -> MetalVideoView {
        videoView
    }

    public func updateNSView(_ nsView: MetalVideoView, context: Context) {
        nsView.needsDisplay = true
        nsView.draw()
    }
}
