import Foundation
import Darwin

/// Lock-free POSIX shared-memory reader for LunaBridge's `LBR1` FrameRing.
/// Must match `luna_ring_hdr_t` in `native/shim/luna_os_shim.c` bit-for-bit.
public final class RingReader {
    public static let magicValue: Int32 = 0x3142_524C // "LBR1"
    public static let headerSize: Int = 4096

    public struct FrameMetadata {
        public let width: Int
        public let height: Int
        public let stride: Int
        public let frameBytes: Int
        public let slots: Int
        public let writeSeq: Int64
        public let timestampMs: Int64
        public let frameIndex: Int64
    }

    private let shmName: String
    private var fd: Int32 = -1
    private var base: UnsafeMutableRawPointer?
    private var mappedBytes: Int = 0
    private var lastSeq: Int64 = 0

    public init(shmName: String = "LunaBridgeFrames") {
        self.shmName = shmName.hasPrefix("/") ? shmName : "/" + shmName
    }

    deinit {
        closeMapping()
    }

    public func closeMapping() {
        if let ptr = base {
            munmap(ptr, mappedBytes)
            base = nil
            mappedBytes = 0
        }
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private func openShmReadOnly(_ name: String) -> Int32 {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "shm_open") else {
            return -1
        }
        typealias ShmOpenFn = @convention(c) (UnsafePointer<CChar>, Int32, mode_t) -> Int32
        let fn = unsafeBitCast(sym, to: ShmOpenFn.self)
        return name.withCString { fn($0, O_RDONLY, 0) }
    }

    private func ensureMapped() -> Bool {
        if base != nil { return true }
        let opened = openShmReadOnly(shmName)
        if opened < 0 { return false }

        // First map header to discover slots and frameBytes
        guard let hdrPtr = mmap(nil, Self.headerSize, PROT_READ, MAP_SHARED, opened, 0),
              hdrPtr != MAP_FAILED else {
            Darwin.close(opened)
            return false
        }

        let magic = hdrPtr.load(fromByteOffset: 0, as: Int32.self)
        let version = hdrPtr.load(fromByteOffset: 4, as: Int32.self)
        let frameBytes = Int(hdrPtr.load(fromByteOffset: 20, as: Int32.self))
        let slots = Int(hdrPtr.load(fromByteOffset: 24, as: Int32.self))
        munmap(hdrPtr, Self.headerSize)

        guard magic == Self.magicValue, version == 2, frameBytes > 0, slots > 0 else {
            Darwin.close(opened)
            return false
        }

        let total = Self.headerSize + frameBytes * slots
        guard total <= 512 * 1024 * 1024,
              let fullPtr = mmap(nil, total, PROT_READ, MAP_SHARED, opened, 0),
              fullPtr != MAP_FAILED else {
            Darwin.close(opened)
            return false
        }

        self.fd = opened
        self.base = fullPtr
        self.mappedBytes = total
        return true
    }

    public func readLatestNV12(into buffer: inout Data) -> FrameMetadata? {
        guard ensureMapped(), let ptr = base else { return nil }

        let writerStart = ptr.load(fromByteOffset: 64, as: Int64.self)
        _ = writerStart // reserved for writer restart detection

        for _ in 0..<3 {
            let seq1 = ptr.load(fromByteOffset: 32, as: Int64.self)
            OSMemoryBarrier()
            let magic = ptr.load(fromByteOffset: 0, as: Int32.self)
            let width = Int(ptr.load(fromByteOffset: 8, as: Int32.self))
            let height = Int(ptr.load(fromByteOffset: 12, as: Int32.self))
            let stride = Int(ptr.load(fromByteOffset: 16, as: Int32.self))
            let frameBytes = Int(ptr.load(fromByteOffset: 20, as: Int32.self))
            let slots = Int(ptr.load(fromByteOffset: 24, as: Int32.self))
            let tsMs = ptr.load(fromByteOffset: 40, as: Int64.self)
            let fIdx = ptr.load(fromByteOffset: 48, as: Int64.self)

            guard magic == Self.magicValue, seq1 > 0, slots > 0, frameBytes > 0 else {
                return nil
            }
            if seq1 == lastSeq {
                return nil
            }
            let expectedTotal = Self.headerSize + frameBytes * slots
            if expectedTotal != mappedBytes {
                closeMapping()
                return nil
            }

            let slot = Int((seq1 - 1) % Int64(slots))
            let slotPtr = ptr.advanced(by: Self.headerSize + slot * frameBytes)
            if buffer.count != frameBytes {
                buffer = Data(count: frameBytes)
            }
            buffer.withUnsafeMutableBytes { dst in
                if let baseAddr = dst.baseAddress {
                    memcpy(baseAddr, slotPtr, frameBytes)
                }
            }
            OSMemoryBarrier()
            let seq2 = ptr.load(fromByteOffset: 32, as: Int64.self)
            if seq1 == seq2 {
                lastSeq = seq1
                return FrameMetadata(
                    width: width,
                    height: height,
                    stride: stride,
                    frameBytes: frameBytes,
                    slots: slots,
                    writeSeq: seq1,
                    timestampMs: tsMs,
                    frameIndex: fIdx
                )
            }
        }
        return nil
    }
}
