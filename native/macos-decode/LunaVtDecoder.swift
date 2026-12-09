import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

// Native macOS hardware/VideoToolbox H.265 (HEVC) Annex-B -> packed NV12 decoder.
// Zero external dependencies (no ffmpeg / Homebrew required).
//
// Usage:
//   luna-vt-decode --framed <width> <height>   (4-byte BE len in -> 4-byte BE len + NV12 out)
//   luna-vt-decode <width> <height>            (raw Annex-B stdin -> raw packed NV12 stdout)

private func splitAnnexBNals(_ data: Data) -> [Data] {
    var starts: [(offset: Int, startCodeLen: Int)] = []
    let bytes = [UInt8](data)
    let count = bytes.count
    var i = 0
    while i + 3 < count {
        if bytes[i] == 0 && bytes[i + 1] == 0 {
            if bytes[i + 2] == 1 {
                starts.append((i, 3))
                i += 3
                continue
            } else if i + 4 <= count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                starts.append((i, 4))
                i += 4
                continue
            }
        }
        i += 1
    }
    if starts.isEmpty {
        return data.isEmpty ? [] : [data]
    }
    var nals: [Data] = []
    for idx in 0..<starts.count {
        let payloadStart = starts[idx].offset + starts[idx].startCodeLen
        let payloadEnd = (idx + 1 < starts.count) ? starts[idx + 1].offset : count
        if payloadEnd > payloadStart {
            nals.append(data.subdata(in: payloadStart..<payloadEnd))
        }
    }
    return nals
}

private func splitStreamAccessUnits(_ data: Data) -> [Data] {
    let nals = splitAnnexBNals(data)
    var aus: [Data] = []
    var current = Data()
    var hasVcl = false

    for nal in nals {
        guard !nal.isEmpty else { continue }
        let nalType = (nal[0] >> 1) & 0x3F
        let isParamOrPrefix = (nalType == 32 || nalType == 33 || nalType == 34 || nalType == 35 || nalType == 39)
        let isVcl = nalType <= 31
        let firstSlice = isVcl && nal.count >= 3 && (nal[2] & 0x80) != 0

        if hasVcl && (isParamOrPrefix || firstSlice) {
            aus.append(current)
            current = Data()
            hasVcl = false
        }
        var sc = Data([0x00, 0x00, 0x00, 0x01])
        sc.append(nal)
        current.append(sc)
        if isVcl { hasVcl = true }
    }
    if hasVcl && !current.isEmpty {
        aus.append(current)
    }
    return aus
}

final class VtHevcDecoder {
    let targetWidth: Int
    let targetHeight: Int
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var transferSession: VTPixelTransferSession?
    private var scaledBuffer: CVPixelBuffer?
    private var latestOutput: Data?

    init(width: Int, height: Int) {
        self.targetWidth = width
        self.targetHeight = height
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transferSession)
        if let ts = transferSession {
            VTSessionSetProperty(ts, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        }
    }

    deinit {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        if let ts = transferSession { VTPixelTransferSessionInvalidate(ts) }
    }

    private static let outputCallback: VTDecompressionOutputCallback = { refCon, _, status, _, imageBuffer, _, _ in
        guard let refCon = refCon, status == noErr, let pb = imageBuffer else { return }
        let decoder = Unmanaged<VtHevcDecoder>.fromOpaque(refCon).takeUnretainedValue()
        decoder.captureDecodedBuffer(pb)
    }

    private func rebuildSessionIfNeeded() -> Bool {
        guard let v = vps, let s = sps, let p = pps else { return session != nil }
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus = v.withUnsafeBytes { vPtr in
            s.withUnsafeBytes { sPtr in
                p.withUnsafeBytes { pPtr in
                    var pointers: [UnsafePointer<UInt8>] = [
                        vPtr.bindMemory(to: UInt8.self).baseAddress!,
                        sPtr.bindMemory(to: UInt8.self).baseAddress!,
                        pPtr.bindMemory(to: UInt8.self).baseAddress!
                    ]
                    var sizes: [Int] = [v.count, s.count, p.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: &pointers,
                        parameterSetSizes: &sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &newDesc
                    )
                }
            }
        }
        guard status == noErr, let validDesc = newDesc else { return false }
        if let existingDesc = formatDesc, CMFormatDescriptionEqual(existingDesc, otherFormatDescription: validDesc), session != nil {
            return true
        }
        if let old = session {
            VTDecompressionSessionWaitForAsynchronousFrames(old)
            VTDecompressionSessionInvalidate(old)
            session = nil
        }
        formatDesc = validDesc

        let dstAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.outputCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?
        let err = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: validDesc,
            decoderSpecification: nil,
            imageBufferAttributes: dstAttrs as CFDictionary,
            outputCallback: &record,
            decompressionSessionOut: &newSession
        )
        if err == noErr {
            session = newSession
            return true
        }
        return false
    }

    private func ensureScaledBuffer() -> CVPixelBuffer? {
        if let existing = scaledBuffer { return existing }
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let st = CVPixelBufferCreate(
            kCFAllocatorDefault,
            targetWidth,
            targetHeight,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        if st == kCVReturnSuccess {
            scaledBuffer = pb
        }
        return scaledBuffer
    }

    private func captureDecodedBuffer(_ src: CVPixelBuffer) {
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)
        var useBuf: CVPixelBuffer = src

        if srcW != targetWidth || srcH != targetHeight {
            if let ts = transferSession, let dst = ensureScaledBuffer() {
                if VTPixelTransferSessionTransferImage(ts, from: src, to: dst) == noErr {
                    useBuf = dst
                }
            }
        }

        let w = CVPixelBufferGetWidth(useBuf)
        let h = CVPixelBufferGetHeight(useBuf)
        guard w == targetWidth, h == targetHeight else { return }

        CVPixelBufferLockBaseAddress(useBuf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(useBuf, .readOnly) }

        let yBytes = targetWidth * targetHeight
        let uvHeight = targetHeight / 2
        let uvBytes = targetWidth * uvHeight
        var packed = Data(count: yBytes + uvBytes)

        packed.withUnsafeMutableBytes { rawOut in
            guard let dstBase = rawOut.baseAddress else { return }
            if let yPlane = CVPixelBufferGetBaseAddressOfPlane(useBuf, 0) {
                let srcStride = CVPixelBufferGetBytesPerRowOfPlane(useBuf, 0)
                for row in 0..<targetHeight {
                    memcpy(dstBase.advanced(by: row * targetWidth), yPlane.advanced(by: row * srcStride), targetWidth)
                }
            }
            if let uvPlane = CVPixelBufferGetBaseAddressOfPlane(useBuf, 1) {
                let srcStride = CVPixelBufferGetBytesPerRowOfPlane(useBuf, 1)
                for row in 0..<uvHeight {
                    memcpy(dstBase.advanced(by: yBytes + row * targetWidth), uvPlane.advanced(by: row * srcStride), targetWidth)
                }
            }
        }
        latestOutput = packed
    }

    func decodeAccessUnit(_ annexB: Data) -> Data? {
        let nals = splitAnnexBNals(annexB)
        var vclHvcc = Data()
        var paramsUpdated = false

        for nal in nals {
            guard !nal.isEmpty else { continue }
            let nalType = (nal[0] >> 1) & 0x3F
            if nalType == 32 {
                if vps != nal { vps = nal; paramsUpdated = true }
            } else if nalType == 33 {
                if sps != nal { sps = nal; paramsUpdated = true }
            } else if nalType == 34 {
                if pps != nal { pps = nal; paramsUpdated = true }
            } else if nalType <= 31 {
                var lenBE = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &lenBE) { vclHvcc.append(contentsOf: $0) }
                vclHvcc.append(nal)
            }
        }

        if paramsUpdated || session == nil {
            _ = rebuildSessionIfNeeded()
        }
        guard let vtSession = session, let desc = formatDesc, !vclHvcc.isEmpty else {
            return nil
        }

        var blockBuf: CMBlockBuffer?
        let count = vclHvcc.count
        var st = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuf
        )
        guard st == kCMBlockBufferNoErr, let validBlock = blockBuf else { return nil }

        st = vclHvcc.withUnsafeBytes { rawPtr in
            CMBlockBufferReplaceDataBytes(with: rawPtr.baseAddress!, blockBuffer: validBlock, offsetIntoDestination: 0, dataLength: count)
        }
        guard st == kCMBlockBufferNoErr else { return nil }

        var sampleBuf: CMSampleBuffer?
        var sampleSize = count
        st = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: validBlock,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        )
        guard st == noErr, let sbuf = sampleBuf else { return nil }

        latestOutput = nil
        var infoFlags = VTDecodeInfoFlags()
        let decStatus = VTDecompressionSessionDecodeFrame(
            vtSession,
            sampleBuffer: sbuf,
            flags: [],
            frameRefcon: nil,
            infoFlagsOut: &infoFlags
        )
        if decStatus == kVTInvalidSessionErr {
            if let old = session { VTDecompressionSessionInvalidate(old) }
            session = nil
            formatDesc = nil
            if rebuildSessionIfNeeded(), let retrySess = session, let retryDesc = formatDesc {
                var retrySample: CMSampleBuffer?
                CMSampleBufferCreateReady(
                    allocator: kCFAllocatorDefault,
                    dataBuffer: validBlock,
                    formatDescription: retryDesc,
                    sampleCount: 1,
                    sampleTimingEntryCount: 0,
                    sampleTimingArray: nil,
                    sampleSizeEntryCount: 1,
                    sampleSizeArray: &sampleSize,
                    sampleBufferOut: &retrySample
                )
                if let rs = retrySample {
                    _ = VTDecompressionSessionDecodeFrame(retrySess, sampleBuffer: rs, flags: [], frameRefcon: nil, infoFlagsOut: &infoFlags)
                }
            }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(vtSession)
        return latestOutput
    }
}

private func readExactFd(_ fd: Int32, count: Int) -> Data? {
    if count == 0 { return Data() }
    var buf = Data(count: count)
    var got = 0
    while got < count {
        let n = buf.withUnsafeMutableBytes { raw -> Int in
            guard let p = raw.baseAddress else { return -1 }
            return Darwin.read(fd, p.advanced(by: got), count - got)
        }
        if n == 0 { return nil }
        if n < 0 {
            if errno == EINTR { continue }
            return nil
        }
        got += n
    }
    return buf
}

private func writeExactFd(_ fd: Int32, data: Data) -> Bool {
    var sent = 0
    let total = data.count
    while sent < total {
        let n = data.withUnsafeBytes { raw -> Int in
            guard let p = raw.baseAddress else { return -1 }
            return Darwin.write(fd, p.advanced(by: sent), total - sent)
        }
        if n < 0 {
            if errno == EINTR { continue }
            return false
        }
        sent += n
    }
    return true
}

private func writeU32BE(_ fd: Int32, val: UInt32) -> Bool {
    var be = val.bigEndian
    return writeExactFd(fd, data: withUnsafeBytes(of: &be) { Data($0) })
}

let args = CommandLine.arguments
var framed = false
var nums: [Int] = []
for a in args.dropFirst() {
    if a == "--framed" { framed = true }
    else if let v = Int(a), v > 0 { nums.append(v) }
}
let targetW = nums.count >= 1 ? nums[0] : 1280
let targetH = nums.count >= 2 ? nums[1] : 720
let decoder = VtHevcDecoder(width: targetW, height: targetH)

let inFd = STDIN_FILENO
let outFd = STDOUT_FILENO

if framed {
    while let hdr = readExactFd(inFd, count: 4) {
        let auLen = hdr.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        if auLen == 0 {
            if !writeU32BE(outFd, val: 0) { break }
            continue
        }
        guard let au = readExactFd(inFd, count: Int(auLen)) else { break }
        if let nv12 = decoder.decodeAccessUnit(au) {
            if !writeU32BE(outFd, val: UInt32(nv12.count)) { break }
            if !writeExactFd(outFd, data: nv12) { break }
        } else {
            if !writeU32BE(outFd, val: 0) { break }
        }
    }
} else {
    var all = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = Darwin.read(inFd, &chunk, chunk.count)
        if n <= 0 { break }
        all.append(contentsOf: chunk[0..<n])
    }
    let aus = splitStreamAccessUnits(all)
    for au in aus {
        if let nv12 = decoder.decodeAccessUnit(au) {
            _ = writeExactFd(outFd, data: nv12)
        }
    }
}
