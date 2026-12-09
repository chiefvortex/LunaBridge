import SwiftUI
import MetalKit

struct MetalNV12View: NSViewRepresentable {
    let grade: PictureGrade
    let onTapNormalized: (Double, Double) -> Void
    let onRenderedFPS: (Double) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(grade: grade, onTapNormalized: onTapNormalized, onRenderedFPS: onRenderedFPS)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = ClickableMTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.preferredFramesPerSecond = 30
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

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.grade = grade
    }

    final class ClickableMTKView: MTKView {
        var onClick: ((CGPoint, CGSize) -> Void)?
        override func mouseDown(with event: NSEvent) {
            let loc = convert(event.locationInWindow, from: nil)
            onClick?(loc, bounds.size)
        }
    }

    private struct GradeUniforms {
        var smoothGain: Float
        var exposure: Float
        var contrast: Float
        var saturation: Float
        var warmth: Float
        var tint: Float
        var sharpness: Float
        var mirror: Float
        var texelSize: SIMD2<Float>
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private let reader = RingReader(shmName: "LunaBridgeFrames")
        private var nv12Scratch = Data()
        private let onTapNormalized: (Double, Double) -> Void
        private let onRenderedFPS: (Double) -> Void
        var grade: PictureGrade
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var texY: MTLTexture?
        private var texUV: MTLTexture?
        private var texW = 0, texH = 0
        private var lastWrittenSeq: Int64 = -1
        private var fpsWindowStart: CFTimeInterval = CACurrentMediaTime()
        private var fpsFrameCount = 0
        private var smoothedGain: Float = 1.0

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct GradeUniforms {
            float smoothGain;
            float exposure;
            float contrast;
            float saturation;
            float warmth;
            float tint;
            float sharpness;
            float mirror;
            float2 texelSize;
        };
        struct VOut { float4 pos [[position]]; float2 uv; };
        vertex VOut vsMain(uint vid [[vertex_id]], constant float2 &scale [[buffer(0)]], constant GradeUniforms &u [[buffer(1)]]) {
            const float2 pos[4] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} };
            const float2 uv[4]  = { {0,1}, {1,1}, {0,0}, {1,0} };
            VOut o;
            o.pos = float4(pos[vid] * scale, 0.0, 1.0);
            float ux = u.mirror > 0.5 ? (1.0 - uv[vid].x) : uv[vid].x;
            o.uv = float2(ux, uv[vid].y);
            return o;
        }
        fragment float4 fsMain(VOut in [[stage_in]], texture2d<float> yT [[texture(0)]], texture2d<float> uvT [[texture(1)]], constant GradeUniforms &u [[buffer(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float yRaw = yT.sample(s, in.uv).r;
            if (u.sharpness > 0.005) {
                float2 d = u.texelSize;
                float yAvg = 0.25 * (
                    yT.sample(s, in.uv + float2(d.x, 0.0)).r +
                    yT.sample(s, in.uv - float2(d.x, 0.0)).r +
                    yT.sample(s, in.uv + float2(0.0, d.y)).r +
                    yT.sample(s, in.uv - float2(0.0, d.y)).r
                );
                yRaw = clamp(yRaw + (yRaw - yAvg) * (u.sharpness * 1.4), 0.0, 1.0);
            }
            float y = (yRaw - 0.062745) * 1.164383;
            float2 uv = uvT.sample(s, in.uv).rg - float2(0.501961);
            float3 rgb = float3(y + 1.79274 * uv.y, y - 0.21325 * uv.x - 0.53291 * uv.y, y + 2.11240 * uv.x);
            rgb *= u.smoothGain * exp2(u.exposure);
            rgb.r *= (1.0 + u.warmth * 0.28 + u.tint * 0.10);
            rgb.g *= (1.0 - u.tint * 0.18);
            rgb.b *= (1.0 - u.warmth * 0.28 + u.tint * 0.10);
            rgb = (rgb - 0.5) * u.contrast + 0.5;
            float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
            rgb = mix(float3(luma), rgb, u.saturation);
            return float4(saturate(rgb), 1.0);
        }
        """

        init(grade: PictureGrade, onTapNormalized: @escaping (Double, Double) -> Void, onRenderedFPS: @escaping (Double) -> Void) {
            self.grade = grade
            self.onTapNormalized = onTapNormalized
            self.onRenderedFPS = onRenderedFPS
        }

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
            var nx = min(max(Double((point.x - originX) / renderedW), 0.0), 1.0)
            if grade.mirrorHorizontal { nx = 1.0 - nx }
            let ny = min(max(Double(1.0 - (point.y - originY) / renderedH), 0.0), 1.0)
            onTapNormalized(nx, ny)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        private func updateSmoothGain(w: Int, h: Int, stride: Int) {
            guard grade.smoothLighting, w >= 16, h >= 12 else {
                smoothedGain = 1.0
                return
            }
            let stepX = max(w / 16, 1)
            let stepY = max(h / 12, 1)
            var sum = 0
            var count = 0
            nv12Scratch.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var y = stepY / 2
                while y < h {
                    let row = ptr.advanced(by: y * stride)
                    var x = stepX / 2
                    while x < w {
                        sum += Int(row[x])
                        count += 1
                        x += stepX
                    }
                    y += stepY
                }
            }
            guard count > 0 else { return }
            let avgY = Float(sum) / (Float(count) * 255.0)
            let desired = min(max(0.48 / max(avgY, 0.16), 0.80), 1.25)
            smoothedGain = smoothedGain * 0.96 + desired * 0.04
        }

        func draw(in view: MTKView) {
            guard let device = view.device, let queue, let pipeline else { return }

            if let meta = reader.readPacedNV12(into: &nv12Scratch), meta.writeSeq != lastWrittenSeq {
                lastWrittenSeq = meta.writeSeq
                fpsFrameCount += 1
                let now = CACurrentMediaTime()
                let elapsed = now - fpsWindowStart
                if elapsed >= 0.9 {
                    let measured = Double(fpsFrameCount) / elapsed
                    fpsWindowStart = now
                    fpsFrameCount = 0
                    let report = onRenderedFPS
                    DispatchQueue.main.async { report(measured) }
                }
                if texW != meta.width || texH != meta.height || texY == nil {
                    texW = meta.width; texH = meta.height
                    let yDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: texW, height: texH, mipmapped: false)
                    let uvDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: texW / 2, height: texH / 2, mipmapped: false)
                    yDesc.usage = .shaderRead; uvDesc.usage = .shaderRead
                    texY = device.makeTexture(descriptor: yDesc)
                    texUV = device.makeTexture(descriptor: uvDesc)
                }
                let w = texW, h = texH, stride = meta.stride, yBytes = stride * h
                updateSmoothGain(w: w, h: h, stride: stride)
                nv12Scratch.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    texY?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: stride)
                    texUV?.replace(region: MTLRegionMake2D(0, 0, w / 2, h / 2), mipmapLevel: 0, withBytes: base.advanced(by: yBytes), bytesPerRow: stride)
                }
                MjpegStreamServer.shared.publishNV12(
                    nv12Scratch,
                    width: w,
                    height: h,
                    stride: stride,
                    mirror: grade.mirrorHorizontal,
                    device: device
                )
            }

            guard let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
            if let texY, let texUV {
                var sc = aspectScale(viewSize: view.drawableSize)
                var u = GradeUniforms(
                    smoothGain: grade.smoothLighting ? smoothedGain : 1.0,
                    exposure: grade.exposure,
                    contrast: grade.contrast,
                    saturation: grade.saturation,
                    warmth: grade.warmth,
                    tint: grade.tint,
                    sharpness: grade.sharpness,
                    mirror: grade.mirrorHorizontal ? 1.0 : 0.0,
                    texelSize: SIMD2<Float>(1.0 / Float(max(texW, 1)), 1.0 / Float(max(texH, 1)))
                )
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBytes(&sc, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<GradeUniforms>.size, index: 1)
                enc.setFragmentTexture(texY, index: 0)
                enc.setFragmentTexture(texUV, index: 1)
                enc.setFragmentBytes(&u, length: MemoryLayout<GradeUniforms>.size, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
