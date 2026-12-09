import SwiftUI
import MetalKit

struct MetalNV12View: NSViewRepresentable {
    let onTapNormalized: (Double, Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTapNormalized: onTapNormalized) }

    func makeNSView(context: Context) -> MTKView {
        let view = ClickableMTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.039, green: 0.039, blue: 0.047, alpha: 1.0)
        view.delegate = context.coordinator
        view.onClick = { pt, size in
            context.coordinator.handleClick(point: pt, viewSize: size)
        }
        context.coordinator.configure(device: view.device)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {}

    final class ClickableMTKView: MTKView {
        var onClick: ((CGPoint, CGSize) -> Void)?
        override func mouseDown(with event: NSEvent) {
            let loc = convert(event.locationInWindow, from: nil)
            onClick?(loc, bounds.size)
        }
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private let reader = RingReader(shmName: "LunaBridgeFrames")
        private var nv12Scratch = Data()
        private let onTapNormalized: (Double, Double) -> Void
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var texY: MTLTexture?
        private var texUV: MTLTexture?
        private var texW = 0, texH = 0
        private var lastWrittenSeq: Int64 = -1
        private var lastPacedStepTime: CFTimeInterval = 0

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 pos [[position]]; float2 uv; };
        vertex VOut vsMain(uint vid [[vertex_id]], constant float2 &scale [[buffer(0)]]) {
            const float2 pos[4] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} };
            const float2 uv[4]  = { {0,1}, {1,1}, {0,0}, {1,0} };
            VOut o; o.pos = float4(pos[vid] * scale, 0.0, 1.0); o.uv = uv[vid]; return o;
        }
        fragment float4 fsMain(VOut in [[stage_in]], texture2d<float> yT [[texture(0)]], texture2d<float> uvT [[texture(1)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float y = (yT.sample(s, in.uv).r - 0.062745) * 1.164383;
            float2 uv = uvT.sample(s, in.uv).rg - float2(0.501961);
            float3 rgb = float3(y + 1.79274 * uv.y, y - 0.21325 * uv.x - 0.53291 * uv.y, y + 2.11240 * uv.x);
            return float4(saturate(rgb), 1.0);
        }
        """

        init(onTapNormalized: @escaping (Double, Double) -> Void) { self.onTapNormalized = onTapNormalized }

        func configure(device: MTLDevice?) {
            guard let device, let lib = try? device.makeLibrary(source: Self.shaderSource, options: nil) else { return }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vsMain")
            desc.fragmentFunction = lib.makeFunction(name: "fsMain")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? device.makeRenderPipelineState(descriptor: desc)
            queue = device.makeCommandQueue()
        }

        private func aspectScale(viewSize: CGSize) -> SIMD2<Float> {
            guard texW > 0, texH > 0, viewSize.width > 0, viewSize.height > 0 else { return SIMD2<Float>(1, 1) }
            let camAspect = Float(texW) / Float(texH)
            let viewAspect = Float(viewSize.width) / Float(viewSize.height)
            return camAspect > viewAspect
                ? SIMD2<Float>(1.0, viewAspect / camAspect)
                : SIMD2<Float>(camAspect / viewAspect, 1.0)
        }

        func handleClick(point: CGPoint, viewSize: CGSize) {
            guard viewSize.width > 0, viewSize.height > 0 else { return }
            let s = aspectScale(viewSize: viewSize)
            let renderedW = viewSize.width * CGFloat(s.x), renderedH = viewSize.height * CGFloat(s.y)
            let originX = (viewSize.width - renderedW) / 2.0, originY = (viewSize.height - renderedH) / 2.0
            let nx = min(max(Double((point.x - originX) / renderedW), 0.0), 1.0)
            let ny = min(max(Double(1.0 - (point.y - originY) / renderedH), 0.0), 1.0)
            onTapNormalized(nx, ny)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let device = view.device, let queue, let pipeline else { return }

            let now = CACurrentMediaTime()
            let stepDue = (lastPacedStepTime == 0) || (now - lastPacedStepTime >= (1.0 / 30.0) - 0.002)
            if stepDue, let meta = reader.readPacedNV12(into: &nv12Scratch), meta.writeSeq != lastWrittenSeq {
                lastPacedStepTime = now
                lastWrittenSeq = meta.writeSeq
                if texW != meta.width || texH != meta.height || texY == nil {
                    texW = meta.width; texH = meta.height
                    let yDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: texW, height: texH, mipmapped: false)
                    let uvDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: texW / 2, height: texH / 2, mipmapped: false)
                    yDesc.usage = .shaderRead; uvDesc.usage = .shaderRead
                    texY = device.makeTexture(descriptor: yDesc)
                    texUV = device.makeTexture(descriptor: uvDesc)
                }
                let w = texW, h = texH, stride = meta.stride, yBytes = stride * h
                nv12Scratch.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    texY?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: stride)
                    texUV?.replace(region: MTLRegionMake2D(0, 0, w / 2, h / 2), mipmapLevel: 0, withBytes: base.advanced(by: yBytes), bytesPerRow: stride)
                }
            }

            guard let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
            if let texY, let texUV {
                var sc = aspectScale(viewSize: view.drawableSize)
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBytes(&sc, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
                enc.setFragmentTexture(texY, index: 0)
                enc.setFragmentTexture(texUV, index: 1)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
