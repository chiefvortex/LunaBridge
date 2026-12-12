import Foundation
import Darwin

/// Lock-free POSIX shared-memory reader for LunaBridge's `LBR1` FrameRing.
public final class RingReader {
    public static let magicValue: Int32 = 0x3142_524C // "LBR1"
    public static let headerSize: Int = 4096

    public struct FrameMetadata {
        public let width: Int
        public let height: Int
        public let stride: Int
        public let frameBytes: Int
        public let writeSeq: Int64
    }

    private let shmName: String
    private var fd: Int32 = -1
    private var base: UnsafeMutableRawPointer?
    private var mappedBytes = 0
    private var lastSeq: Int64 = 0
    private var lastWriterStart: Int64 = 0
    private var idlePolls = 0

    public init(shmName: String = "LunaBridgeFrames") {
        self.shmName = shmName.hasPrefix("/") ? shmName : "/" + shmName
    }

    deinit { closeMapping() }

    public func closeMapping() {
        if let ptr = base { munmap(ptr, mappedBytes); base = nil; mappedBytes = 0 }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    private func openShmReadOnly(_ name: String) -> Int32 {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "shm_open") else { return -1 }
        typealias Fn = @convention(c) (UnsafePointer<CChar>, Int32, mode_t) -> Int32
        return name.withCString { unsafeBitCast(sym, to: Fn.self)($0, O_RDONLY, 0) }
    }

    private func ensureMapped() -> Bool {
        if base != nil { return true }
        let opened = openShmReadOnly(shmName)
        guard opened >= 0 else { return false }
        var st = Darwin.stat()
        guard fstat(opened, &st) == 0, st.st_size >= off_t(Self.headerSize) else {
            Darwin.close(opened); return false
        }
        guard let hdr = mmap(nil, Self.headerSize, PROT_READ, MAP_SHARED, opened, 0), hdr != MAP_FAILED else {
            Darwin.close(opened); return false
        }
        let magic = hdr.load(fromByteOffset: 0, as: Int32.self)
        let version = hdr.load(fromByteOffset: 4, as: Int32.self)
        let width = Int(hdr.load(fromByteOffset: 8, as: Int32.self))
        let height = Int(hdr.load(fromByteOffset: 12, as: Int32.self))
        let stride = Int(hdr.load(fromByteOffset: 16, as: Int32.self))
        let frameBytes = Int(hdr.load(fromByteOffset: 20, as: Int32.self))
        let slots = Int(hdr.load(fromByteOffset: 24, as: Int32.self))
        munmap(hdr, Self.headerSize)

        guard magic == Self.magicValue, version == 2,
              width >= 2, height >= 2, height % 2 == 0, width <= 16384, height <= 16384,
              stride >= width, stride <= 16384, frameBytes > 0, slots >= 2, slots <= 64 else {
            Darwin.close(opened); return false
        }
        let (uvReq, ov1) = stride.multipliedReportingOverflow(by: height / 2)
        let (yReq, ov2) = stride.multipliedReportingOverflow(by: height)
        let (reqBytes, ov3) = yReq.addingReportingOverflow(uvReq)
        guard !ov1, !ov2, !ov3, reqBytes <= frameBytes else {
            Darwin.close(opened); return false
        }
        let (ringBytes, ov4) = frameBytes.multipliedReportingOverflow(by: slots)
        let (total, ov5) = Self.headerSize.addingReportingOverflow(ringBytes)
        guard !ov4, !ov5, total <= 512 * 1024 * 1024, off_t(total) <= st.st_size,
              let fullPtr = mmap(nil, total, PROT_READ, MAP_SHARED, opened, 0), fullPtr != MAP_FAILED else {
            Darwin.close(opened); return false
        }
        fd = opened; base = fullPtr; mappedBytes = total
        return true
    }

    public func readLatestNV12(into buffer: inout Data) -> FrameMetadata? {
        accessFrame(paced: false, targetBuffer: 0, maxLag: 0) { _, slotPtr, fb in
            if buffer.count != fb { buffer = Data(count: fb) }
            buffer.withUnsafeMutableBytes { if let dst = $0.baseAddress { memcpy(dst, slotPtr, fb) } }
        }
    }

    public func readPacedNV12(into buffer: inout Data, targetBuffer: Int = 2, maxLag: Int = 5) -> FrameMetadata? {
        accessFrame(paced: true, targetBuffer: targetBuffer, maxLag: maxLag) { _, slotPtr, fb in
            if buffer.count != fb { buffer = Data(count: fb) }
            buffer.withUnsafeMutableBytes { if let dst = $0.baseAddress { memcpy(dst, slotPtr, fb) } }
        }
    }

    /// Zero-copy lock-free paced access directly against the mmap'd SHM slot pointer.
    public func readPacedPointer(targetBuffer: Int = 2, maxLag: Int = 5, lastKnownSeq: Int64 = -1, _ body: (FrameMetadata, UnsafeRawPointer) -> Void) -> FrameMetadata? {
        accessFrame(paced: true, targetBuffer: targetBuffer, maxLag: maxLag, lastKnownSeq: lastKnownSeq) { meta, slotPtr, _ in
            body(meta, slotPtr)
        }
    }

    private func accessFrame(paced: Bool, targetBuffer: Int, maxLag: Int, lastKnownSeq: Int64 = -1, _ body: (FrameMetadata, UnsafeRawPointer, Int) -> Void) -> FrameMetadata? {
        guard ensureMapped(), let ptr = base else { return nil }
        for _ in 0..<3 {
            let seq1 = ptr.load(fromByteOffset: 32, as: Int64.self)
            OSMemoryBarrier()
            let magic = ptr.load(fromByteOffset: 0, as: Int32.self)
            let width = Int(ptr.load(fromByteOffset: 8, as: Int32.self))
            let height = Int(ptr.load(fromByteOffset: 12, as: Int32.self))
            let stride = Int(ptr.load(fromByteOffset: 16, as: Int32.self))
            let frameBytes = Int(ptr.load(fromByteOffset: 20, as: Int32.self))
            let slots = Int(ptr.load(fromByteOffset: 24, as: Int32.self))
            let writerStart = ptr.load(fromByteOffset: 64, as: Int64.self)

            if writerStart != lastWriterStart && writerStart > 0 {
                lastWriterStart = writerStart
                lastSeq = 0
            }
            guard magic == Self.magicValue, seq1 > 0, slots >= 2, frameBytes > 0,
                  width >= 2, height >= 2, height % 2 == 0, stride >= width else {
                idlePolls += 1; if idlePolls > 15 { idlePolls = 0; closeMapping() }
                return nil
            }
            let (ringBytes, ovR) = frameBytes.multipliedReportingOverflow(by: slots)
            let (totalBytes, ovT) = Self.headerSize.addingReportingOverflow(ringBytes)
            let needY = stride * height, needTotal = needY + stride * (height / 2)
            guard !ovR, !ovT, totalBytes == mappedBytes, needTotal <= frameBytes else {
                closeMapping(); return nil
            }

            let targetSeq: Int64
            if paced && slots >= 4 {
                let safeLag = min(maxLag, slots - 2)
                let safeBuf = min(targetBuffer, max(1, safeLag - 1))
                if lastSeq == 0 {
                    lastSeq = max(0, seq1 - Int64(safeBuf) - 1)
                } else if seq1 - lastSeq >= Int64(slots - 1) {
                    lastSeq = seq1 - Int64(safeBuf) - 1
                } else if seq1 - lastSeq > Int64(safeLag) {
                    lastSeq += 1
                }
                if seq1 <= lastSeq {
                    idlePolls += 1; if idlePolls > 15 { idlePolls = 0; closeMapping() }
                    return nil
                }
                targetSeq = lastSeq + 1
            } else {
                if seq1 == lastSeq {
                    idlePolls += 1; if idlePolls > 15 { idlePolls = 0; closeMapping() }
                    return nil
                }
                targetSeq = seq1
            }

            if lastKnownSeq >= 0 && targetSeq == lastKnownSeq { return nil }
            let meta = FrameMetadata(width: width, height: height, stride: stride, frameBytes: frameBytes, writeSeq: targetSeq)
            let slot = Int((targetSeq - 1) % Int64(slots))
            let slotPtr = UnsafeRawPointer(ptr.advanced(by: Self.headerSize + slot * frameBytes))
            body(meta, slotPtr, frameBytes)
            OSMemoryBarrier()
            let seq2 = ptr.load(fromByteOffset: 32, as: Int64.self)
            let validWindow = paced ? (seq2 >= targetSeq && (seq2 - targetSeq) < Int64(slots - 1)) : (seq1 == seq2)
            if validWindow {
                lastSeq = targetSeq
                idlePolls = 0
                return meta
            }
        }
        return nil
    }
}
