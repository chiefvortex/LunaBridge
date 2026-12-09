import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

// Native macOS VideoToolbox H.265 Annex-B -> packed NV12 decoder.
// Usage: luna-vt-decode [--framed] [--crop trim|letterbox|native] <width> <height>

private func splitAnnexBNals(_ data: Data) -> [Data] {
    let bytes = [UInt8](data)
    let count = bytes.count
    var starts: [(Int, Int)] = []
    var i = 0
    while i + 3 < count {
        if bytes[i] == 0 && bytes[i + 1] == 0 {
            if bytes[i + 2] == 1 { starts.append((i, 3)); i += 3; continue }
            if i + 4 <= count && bytes[i + 2] == 0 && bytes[i + 3] == 1 { starts.append((i, 4)); i += 4; continue }
        }
        i += 1
    }
    if starts.isEmpty { return data.isEmpty ? [] : [data] }
    return (0..<starts.count).compactMap { idx in
        let s = starts[idx].0 + starts[idx].1
        let e = (idx + 1 < starts.count) ? starts[idx + 1].0 : count
        return e > s ? data.subdata(in: s..<e) : nil
    }
}

final class VtHevcDecoder {
    let targetWidth: Int
    let targetHeight: Int
    let cropMode: String
    private var vps: Data?, sps: Data?, pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var transferSession: VTPixelTransferSession?
    private var scaledBuffer: CVPixelBuffer?
    private var latestOutput: Data?

    init(width: Int, height: Int, cropMode: String) {
        self.targetWidth = width
        self.targetHeight = height
        self.cropMode = cropMode
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transferSession)
        if let ts = transferSession {
            let mode = (cropMode == "letterbox") ? kVTScalingMode_Letterbox : kVTScalingMode_Trim
            VTSessionSetProperty(ts, key: kVTPixelTransferPropertyKey_ScalingMode, value: mode)
        }
    }

    deinit {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        if let ts = transferSession { VTPixelTransferSessionInvalidate(ts) }
    }

    private static let outputCallback: VTDecompressionOutputCallback = { refCon, _, status, _, imageBuffer, _, _ in
        guard let refCon, status == noErr, let pb = imageBuffer else { return }
        Unmanaged<VtHevcDecoder>.fromOpaque(refCon).takeUnretainedValue().capture(pb)
    }

    private func rebuildSessionIfNeeded() -> Bool {
        guard let v = vps, let s = sps, let p = pps else { return session != nil }
        var newDesc: CMVideoFormatDescription?
        let st: OSStatus = v.withUnsafeBytes { vp in s.withUnsafeBytes { sp in p.withUnsafeBytes { pp in
            var ptrs = [vp.bindMemory(to: UInt8.self).baseAddress!, sp.bindMemory(to: UInt8.self).baseAddress!, pp.bindMemory(to: UInt8.self).baseAddress!]
            var sz = [v.count, s.count, p.count]
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 3, parameterSetPointers: &ptrs, parameterSetSizes: &sz, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &newDesc)
        }}}
        guard st == noErr, let validDesc = newDesc else { return false }
        if let ex = formatDesc, CMFormatDescriptionEqual(ex, otherFormatDescription: validDesc), session != nil { return true }
        if let old = session { VTDecompressionSessionWaitForAsynchronousFrames(old); VTDecompressionSessionInvalidate(old); session = nil }
        formatDesc = validDesc

        var record = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: Self.outputCallback, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        let spec: [String: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: kCFBooleanTrue as Any]
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: validDesc, decoderSpecification: spec as CFDictionary, imageBufferAttributes: attrs as CFDictionary, outputCallback: &record, decompressionSessionOut: &session) == noErr,
              let created = session else {
            return false
        }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return true
    }

    private func ensureScaledBuffer() -> CVPixelBuffer? {
        if let existing = scaledBuffer { return existing }
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        _ = CVPixelBufferCreate(kCFAllocatorDefault, targetWidth, targetHeight, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &scaledBuffer)
        return scaledBuffer
    }

    private func capture(_ src: CVPixelBuffer) {
        let srcW = CVPixelBufferGetWidth(src), srcH = CVPixelBufferGetHeight(src)
        var useBuf = src
        if cropMode != "native", (srcW != targetWidth || srcH != targetHeight),
           let ts = transferSession, let dst = ensureScaledBuffer(),
           VTPixelTransferSessionTransferImage(ts, from: src, to: dst) == noErr {
            useBuf = dst
        }

        let w = CVPixelBufferGetWidth(useBuf), h = CVPixelBufferGetHeight(useBuf)
        guard w == targetWidth, h == targetHeight else { return }
        CVPixelBufferLockBaseAddress(useBuf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(useBuf, .readOnly) }

        let yBytes = w * h, uvH = h / 2
        var packed = Data(count: yBytes + w * uvH)
        packed.withUnsafeMutableBytes { raw in
            guard let dst = raw.baseAddress else { return }
            if let yp = CVPixelBufferGetBaseAddressOfPlane(useBuf, 0) {
                let ss = CVPixelBufferGetBytesPerRowOfPlane(useBuf, 0)
                for r in 0..<h { memcpy(dst.advanced(by: r * w), yp.advanced(by: r * ss), w) }
            }
            if let uvp = CVPixelBufferGetBaseAddressOfPlane(useBuf, 1) {
                let ss = CVPixelBufferGetBytesPerRowOfPlane(useBuf, 1)
                for r in 0..<uvH { memcpy(dst.advanced(by: yBytes + r * w), uvp.advanced(by: r * ss), w) }
            }
        }
        latestOutput = packed
    }

    func decodeAccessUnit(_ annexB: Data) -> Data? {
        var vclHvcc = Data()
        var paramsUpdated = false
        for nal in splitAnnexBNals(annexB) where !nal.isEmpty {
            let t = (nal[0] >> 1) & 0x3F
            if t == 32 { if vps != nal { vps = nal; paramsUpdated = true } }
            else if t == 33 { if sps != nal { sps = nal; paramsUpdated = true } }
            else if t == 34 { if pps != nal { pps = nal; paramsUpdated = true } }
            else if t <= 31 {
                var lenBE = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &lenBE) { vclHvcc.append(contentsOf: $0) }
                vclHvcc.append(nal)
            }
        }
        if paramsUpdated || session == nil { _ = rebuildSessionIfNeeded() }
        guard let vt = session, let desc = formatDesc, !vclHvcc.isEmpty else { return nil }

        var blockBuf: CMBlockBuffer?
        let count = vclHvcc.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: count, flags: 0, blockBufferOut: &blockBuf) == kCMBlockBufferNoErr,
              let validBlock = blockBuf,
              vclHvcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: validBlock, offsetIntoDestination: 0, dataLength: count) }) == kCMBlockBufferNoErr else { return nil }

        var sampleBuf: CMSampleBuffer?
        var sampleSize = count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: validBlock, formatDescription: desc, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuf) == noErr,
              let sbuf = sampleBuf else { return nil }

        latestOutput = nil
        var infoFlags = VTDecodeInfoFlags()
        if VTDecompressionSessionDecodeFrame(vt, sampleBuffer: sbuf, flags: [], frameRefcon: nil, infoFlagsOut: &infoFlags) == kVTInvalidSessionErr {
            VTDecompressionSessionInvalidate(vt); session = nil; formatDesc = nil
            if rebuildSessionIfNeeded(), let rvt = session, let rdesc = formatDesc {
                var rs: CMSampleBuffer?
                if CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: validBlock, formatDescription: rdesc, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &rs) == noErr, let rs {
                    _ = VTDecompressionSessionDecodeFrame(rvt, sampleBuffer: rs, flags: [], frameRefcon: nil, infoFlagsOut: &infoFlags)
                }
            }
        }
        if let cur = session { VTDecompressionSessionWaitForAsynchronousFrames(cur) }
        return latestOutput
    }
}

private func readExact(_ fd: Int32, _ count: Int) -> Data? {
    var buf = Data(count: count), got = 0
    while got < count {
        let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: got), count - got) }
        if n == 0 { return nil }
        if n < 0 { if errno == EINTR { continue }; return nil }
        got += n
    }
    return buf
}

private func writeExact(_ fd: Int32, _ data: Data) -> Bool {
    var sent = 0
    while sent < data.count {
        let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: sent), data.count - sent) }
        if n < 0 { if errno == EINTR { continue }; return false }
        sent += n
    }
    return true
}

private func writeU32BE(_ fd: Int32, _ val: UInt32) -> Bool {
    var be = val.bigEndian
    return withUnsafeBytes(of: &be) { writeExact(fd, Data($0)) }
}

var framed = false, cropMode = "trim", nums: [Int] = []
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    if a == "--framed" { framed = true }
    else if a == "--crop", let m = it.next() { cropMode = m }
    else if let v = Int(a), v > 0 { nums.append(v) }
}
let decoder = VtHevcDecoder(width: nums.first ?? 1280, height: nums.count > 1 ? nums[1] : 720, cropMode: cropMode)

if framed {
    while let hdr = readExact(STDIN_FILENO, 4) {
        let auLen = hdr.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        if auLen == 0 { if !writeU32BE(STDOUT_FILENO, 0) { break }; continue }
        guard let au = readExact(STDIN_FILENO, Int(auLen)) else { break }
        if let nv12 = decoder.decodeAccessUnit(au) {
            if !writeU32BE(STDOUT_FILENO, UInt32(nv12.count)) || !writeExact(STDOUT_FILENO, nv12) { break }
        } else if !writeU32BE(STDOUT_FILENO, 0) { break }
    }
} else {
    var all = Data(), chunk = [UInt8](repeating: 0, count: 65536)
    while case let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count), n > 0 { all.append(contentsOf: chunk[0..<n]) }
    for nal in splitAnnexBNals(all) where !nal.isEmpty {
        var au = Data([0, 0, 0, 1]); au.append(nal)
        if let nv12 = decoder.decodeAccessUnit(au) { _ = writeExact(STDOUT_FILENO, nv12) }
    }
}
