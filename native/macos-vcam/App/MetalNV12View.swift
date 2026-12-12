import SwiftUI
import MetalKit

struct MetalNV12View: NSViewRepresentable {
    let grade: PictureGrade
    let onTapNormalized: (Double, Double) -> Void
    let onRenderedFPS: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(grade: grade, onTapNormalized: onTapNormalized, onRenderedFPS: onRenderedFPS) }

    func makeNSView(context: Context) -> MTKView {
        let view = ClickableMTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.preferredFramesPerSecond = 30
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.039, green: 0.039, blue: 0.047, alpha: 1.0)
        view.delegate = context.coordinator
        view.onClick = { pt, size in context.coordinator.handleClick(point: pt, viewSize: size) }
        context.coordinator.configure(device: view.device)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) { context.coordinator.grade = grade }

    final class ClickableMTKView: MTKView {
        var onClick: ((CGPoint, CGSize) -> Void)?
        override func mouseDown(with event: NSEvent) { onClick?(convert(event.locationInWindow, from: nil), bounds.size) }
    }

    private struct GradeUniforms {
        var smoothGain, exposure, contrast, saturation, warmth, tint, sharpness, mirror: Float
        var texelSize: SIMD2<Float>
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private let reader = RingReader(shmName: "LunaBridgeFrames")
        private let onTapNormalized: (Double, Double) -> Void
        private let onRenderedFPS: (Double) -> Void
        var grade: PictureGrade
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var texY: [MTLTexture?] = [nil, nil]
        private var texUV: [MTLTexture?] = [nil, nil]
        private var texSlot = 0
        private var activeSlot = 0
        private let frameSem = DispatchSemaphore(value: 2)
        private var stagingBuf = Data()
        private var texW = 0, texH = 0, fpsFrameCount = 0
        private var lastWrittenSeq: Int64 = -1
        private var fpsWindowStart: CFTimeInterval = CACurrentMediaTime()
        private var smoothedGain: Float = 1.0

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct GradeUniforms { float smoothGain, exposure, contrast, saturation, warmth, tint, sharpness, mirror; float2 texelSize; };
        struct VOut { float4 pos [[position]]; float2 uv; };
        vertex VOut vsMain(uint vid [[vertex_id]], constant float2 &scale [[buffer(0)]], constant GradeUniforms &u [[buffer(1)]]) {
            const float2 pos[4] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} }, uv[4] = { {0,1}, {1,1}, {0,0}, {1,0} };
            VOut o; o.pos = float4(pos[vid] * scale, 0.0, 1.0);
            o.uv = float2(u.mirror > 0.5 ? (1.0 - uv[vid].x) : uv[vid].x, uv[vid].y);
            return o;
        }
        fragment float4 fsMain(VOut in [[stage_in]], texture2d<float> yT [[texture(0)]], texture2d<float> uvT [[texture(1)]], constant GradeUniforms &u [[buffer(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float yRaw = yT.sample(s, in.uv).r;
            if (u.sharpness > 0.005) {
                float2 d = u.texelSize;
                float yAvg = 0.25 * (yT.sample(s, in.uv + float2(d.x, 0)).r + yT.sample(s, in.uv - float2(d.x, 0)).r +
                                     yT.sample(s, in.uv + float2(0, d.y)).r + yT.sample(s, in.uv - float2(0, d.y)).r);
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
            return float4(saturate(mix(float3(dot(rgb, float3(0.2126, 0.7152, 0.0722))), rgb, u.saturation)), 1.0);
        }
        """

        init(grade: PictureGrade, onTapNormalized: @escaping (Double, Double) -> Void, onRenderedFPS: @escaping (Double) -> Void) {
            self.grade = grade; self.onTapNormalized = onTapNormalized; self.onRenderedFPS = onRenderedFPS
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
            let cam = Float(texW) / Float(texH), view = Float(viewSize.width) / Float(viewSize.height)
            return cam > view ? SIMD2<Float>(1.0, view / cam) : SIMD2<Float>(cam / view, 1.0)
        }

        func handleClick(point: CGPoint, viewSize: CGSize) {
            guard viewSize.width > 0, viewSize.height > 0 else { return }
            let s = aspectScale(viewSize: viewSize)
            let rw = viewSize.width * CGFloat(s.x), rh = viewSize.height * CGFloat(s.y)
            let ox = (viewSize.width - rw) / 2.0, oy = (viewSize.height - rh) / 2.0
            var nx = min(max(Double((point.x - ox) / rw), 0.0), 1.0)
            if grade.mirrorHorizontal { nx = 1.0 - nx }
            onTapNormalized(nx, min(max(Double(1.0 - (point.y - oy) / rh), 0.0), 1.0))
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        private func updateSmoothGain(base: UnsafeRawPointer, w: Int, h: Int, stride: Int) {
            guard grade.smoothLighting, w >= 16, h >= 12 else { smoothedGain = 1.0; return }
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let stepX = max(w / 16, 1), stepY = max(h / 12, 1)
            var sum = 0, count = 0, y = stepY / 2
            while y < h {
                let row = ptr.advanced(by: y * stride)
                var x = stepX / 2
                while x < w { sum += Int(row[x]); count += 1; x += stepX }
                y += stepY
            }
            guard count > 0 else { return }
            let avgY = Float(sum) / (Float(count) * 255.0)
            smoothedGain = smoothedGain * 0.96 + min(max(0.48 / max(avgY, 0.16), 0.80), 1.25) * 0.04
        }

        func draw(in view: MTKView) {
            guard let device = view.device, let queue, pipeline != nil else { return }
            var stagedMeta: RingReader.FrameMetadata?
            if reader.readPacedPointer(lastKnownSeq: lastWrittenSeq, { meta, base in
                guard meta.width >= 2, meta.height >= 2, meta.height % 2 == 0,
                      meta.stride >= meta.width,
                      meta.stride * meta.height + meta.stride * (meta.height / 2) <= meta.frameBytes else { return }
                if stagingBuf.count != meta.frameBytes { stagingBuf = Data(count: meta.frameBytes) }
                stagingBuf.withUnsafeMutableBytes { if let dst = $0.baseAddress { memcpy(dst, base, meta.frameBytes) } }
                stagedMeta = meta
            }) != nil, let meta = stagedMeta, stagingBuf.count >= meta.frameBytes {
                let wantMjpeg = MjpegStreamServer.shared.hasStreamClients
                let acquireOk = frameSem.wait(timeout: .now() + .milliseconds(16)) == .success
                let slot = acquireOk ? texSlot : activeSlot
                if acquireOk { texSlot = (texSlot + 1) % 2; activeSlot = slot }

                let w = meta.width, h = meta.height, stride = meta.stride
                if texW != w || texH != h || texY[slot] == nil {
                    texW = w; texH = h
                    let yDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
                    let uvDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: w / 2, height: h / 2, mipmapped: false)
                    yDesc.usage = .shaderRead; uvDesc.usage = .shaderRead
                    for s in 0..<2 {
                        texY[s] = device.makeTexture(descriptor: yDesc)
                        texUV[s] = device.makeTexture(descriptor: uvDesc)
                    }
                }
                let copyForMjpeg = wantMjpeg ? Data(stagingBuf.prefix(meta.frameBytes)) : nil
                stagingBuf.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    updateSmoothGain(base: base, w: w, h: h, stride: stride)
                    texY[slot]?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: stride)
                    texUV[slot]?.replace(region: MTLRegionMake2D(0, 0, w / 2, h / 2), mipmapLevel: 0, withBytes: base.advanced(by: stride * h), bytesPerRow: stride)
                }
                lastWrittenSeq = meta.writeSeq
                fpsFrameCount += 1
                let now = CACurrentMediaTime(), elapsed = now - fpsWindowStart
                if elapsed >= 0.9 {
                    let measured = Double(fpsFrameCount) / elapsed
                    fpsWindowStart = now; fpsFrameCount = 0
                    let report = onRenderedFPS
                    DispatchQueue.main.async { report(measured) }
                }
                if let copy = copyForMjpeg {
                    MjpegStreamServer.shared.publishNV12(copy, width: w, height: h, stride: stride, mirror: grade.mirrorHorizontal, device: device)
                }

                guard let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                      let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
                    if acquireOk { frameSem.signal() }
                    return
                }
                drawTextures(yTex: texY[slot], uvTex: texUV[slot], view: view, enc: enc, cmd: cmd, drawable: drawable, releaseSem: acquireOk ? frameSem : nil)
                return
            }

            guard let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
            let slot = activeSlot
            drawTextures(yTex: texY[slot], uvTex: texUV[slot], view: view, enc: enc, cmd: cmd, drawable: drawable, releaseSem: nil)
        }

        private func drawTextures(yTex: MTLTexture?, uvTex: MTLTexture?, view: MTKView, enc: MTLRenderCommandEncoder, cmd: MTLCommandBuffer, drawable: CAMetalDrawable, releaseSem: DispatchSemaphore?) {
            if let pipeline, let yTex, let uvTex {
                var sc = aspectScale(viewSize: view.drawableSize)
                var u = GradeUniforms(
                    smoothGain: grade.smoothLighting ? smoothedGain : 1.0, exposure: grade.exposure, contrast: grade.contrast,
                    saturation: grade.saturation, warmth: grade.warmth, tint: grade.tint, sharpness: grade.sharpness,
                    mirror: grade.mirrorHorizontal ? 1.0 : 0.0, texelSize: SIMD2<Float>(1.0 / Float(max(texW, 1)), 1.0 / Float(max(texH, 1)))
                )
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBytes(&sc, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<GradeUniforms>.size, index: 1)
                enc.setFragmentTexture(yTex, index: 0)
                enc.setFragmentTexture(uvTex, index: 1)
                enc.setFragmentBytes(&u, length: MemoryLayout<GradeUniforms>.size, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            enc.endEncoding()
            if let sem = releaseSem { cmd.addCompletedHandler { _ in sem.signal() } }
            cmd.present(drawable); cmd.commit()
        }
    }
}
