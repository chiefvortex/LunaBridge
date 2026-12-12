import Foundation
import CoreMediaIO
import CoreVideo
import CoreMedia
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "org.lunabridge.vcam.camera", category: "CMIOExtension")

private final class LoopbackFrameClient {
    struct Frame { let width: Int; let height: Int; let seq: UInt64; let nv12: Data }
    private let baseURL = "http://127.0.0.1:8421/frame.nv12"
    private let session: URLSession
    private let lock = NSLock()
    private var latest: Frame?
    private var lastSeq: UInt64 = 0
    private var inFlight = false
    private var generation: UInt64 = 0
    private var pollTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "org.lunabridge.vcam.http", qos: .userInteractive)

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }

    func start() {
        lock.lock()
        let active = pollTimer != nil
        lock.unlock()
        guard !active else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.poll() }
        lock.lock(); pollTimer = t; lock.unlock()
        t.resume()
    }

    func stop() {
        lock.lock()
        let t = pollTimer; pollTimer = nil; latest = nil; lastSeq = 0; generation &+= 1
        lock.unlock()
        t?.cancel()
    }

    func current() -> Frame? { lock.lock(); defer { lock.unlock() }; return latest }

    private func poll() {
        lock.lock()
        if inFlight { lock.unlock(); return }
        inFlight = true
        let since = lastSeq
        let gen = generation
        lock.unlock()
        guard let url = URL(string: "\(baseURL)?since=\(since)") else { lock.lock(); inFlight = false; lock.unlock(); return }
        session.dataTask(with: url) { [weak self] data, resp, _ in
            guard let self else { return }
            defer { self.lock.lock(); self.inFlight = false; self.lock.unlock() }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data, data.count > 16 else { return }
            let w = Int(Self.u32(data, 0)), h = Int(Self.u32(data, 4)), seq = Self.u64(data, 8)
            guard w >= 160, h >= 120, h % 2 == 0, w <= 4096, h <= 4096 else { return }
            let need = w * h * 3 / 2
            guard data.count >= 16 + need else { return }
            let nv12 = data.subdata(in: 16..<(16 + need))
            self.lock.lock()
            if self.generation == gen {
                self.lastSeq = seq
                self.latest = Frame(width: w, height: h, seq: seq, nv12: nv12)
            }
            self.lock.unlock()
        }.resume()
    }

    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o+1]) << 8) | (UInt32(d[o+2]) << 16) | (UInt32(d[o+3]) << 24)
    }
    private static func u64(_ d: Data, _ o: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | (UInt64(d[o+$1]) << UInt64($1 * 8)) }
    }
}

final class LunaStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let device: CMIOExtensionDevice
    private let streamFormats: [CMIOExtensionStreamFormat]

    init(name: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], device: CMIOExtensionDevice) {
        self.device = device
        self.streamFormats = formats
        super.init()
        self.stream = CMIOExtensionStream(localizedName: name, streamID: streamID, direction: .source, clockType: .hostTime, source: self)
    }

    var activeFormatIndex: Int = 0
    var formats: [CMIOExtensionStreamFormat] { streamFormats }
    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }
    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = activeFormatIndex }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: 30) }
        return p
    }
    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let idx = streamProperties.activeFormatIndex, idx >= 0, idx < streamFormats.count {
            activeFormatIndex = idx
        }
    }
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { (device.source as? LunaDeviceSource)?.startStreaming() }
    func stopStream() throws { (device.source as? LunaDeviceSource)?.stopStreaming() }
}

final class LunaDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var streamSource: LunaStreamSource!
    private var timer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "org.lunabridge.vcam.timer", qos: .userInteractive)
    private var clients = 0
    private let lock = NSLock()
    private let ringReader = RingReader(shmName: "LunaBridgeFrames")
    private let loopback = LoopbackFrameClient()
    private var standbyBuffer: CVPixelBuffer?
    private var pool: CVPixelBufferPool?
    private var poolW = 0, poolH = 0
    private var cachedPB: CVPixelBuffer?
    private let dims: [(Int32, Int32)] = [(1280, 960), (1280, 720), (1920, 1080), (960, 960), (720, 1280)]
    private var stagingBuf = Data()
    private var cachedKey: (seq: UInt64, w: Int, h: Int) = (0, 0, 0)
    private var width = 1280, height = 960
    private var formatDesc: CMVideoFormatDescription!

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: UUID(uuidString: "7B10B4A1-8E4E-42B7-A61A-4F0F2B901101")!, legacyDeviceID: nil, source: self)
        var allFormats: [CMIOExtensionStreamFormat] = []
        for (dw, dh) in dims {
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: dw, height: dh, extensions: nil, formatDescriptionOut: &fd)
            if let fd {
                if formatDesc == nil { formatDesc = fd }
                allFormats.append(CMIOExtensionStreamFormat(formatDescription: fd, maxFrameDuration: CMTime(value: 1, timescale: 30), minFrameDuration: CMTime(value: 1, timescale: 60), validFrameDurations: nil))
            }
        }
        streamSource = LunaStreamSource(name: "LunaBridge Video", streamID: UUID(uuidString: "7B10B4A1-8E4E-42B7-A61A-4F0F2B901102")!, formats: allFormats, device: device)
        try? device.addStream(streamSource.stream)
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = 0x76697274 }
        if properties.contains(.deviceModel) { p.model = "LunaBridge Virtual Camera" }
        return p
    }
    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    func startStreaming() {
        lock.lock(); clients += 1; let start = (clients == 1); lock.unlock()
        guard start else { return }
        loopback.start()
        let src = DispatchSource.makeTimerSource(queue: timerQueue)
        src.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        src.setEventHandler { [weak self] in self?.emitFrame() }
        timer = src; src.resume()
    }

    func stopStreaming() {
        lock.lock(); clients = max(0, clients - 1); let stop = (clients == 0); lock.unlock()
        if stop { timer?.cancel(); timer = nil; loopback.stop() }
    }

    private func makePixelBuffer(width w: Int, height h: Int, stride s: Int, src: UnsafeRawPointer, byteCount: Int) -> CVPixelBuffer? {
        guard w >= 2, h >= 2, h % 2 == 0, s >= w, w <= 4096, h <= 4096,
              s * h + s * (h / 2) <= byteCount else { return nil }
        if pool == nil || poolW != w || poolH != h {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h, kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            pool = nil
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess { poolW = w; poolH = h }
        }
        var pb: CVPixelBuffer?
        if let p = pool { CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, p, &pb) }
        guard let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        if let yDst = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
            let dStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0), copyW = min(dStride, s)
            for r in 0..<h where r * s + copyW <= byteCount { memcpy(yDst.advanced(by: r * dStride), src.advanced(by: r * s), copyW) }
        }
        if let uvDst = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
            let dStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1), copyW = min(dStride, s), yB = s * h
            for r in 0..<(h / 2) where yB + r * s + copyW <= byteCount { memcpy(uvDst.advanced(by: r * dStride), src.advanced(by: yB + r * s), copyW) }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    private func standby(w: Int, h: Int) -> CVPixelBuffer? {
        if let ex = standbyBuffer, CVPixelBufferGetWidth(ex) == w, CVPixelBufferGetHeight(ex) == h { return ex }
        standbyBuffer = nil
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb)
        if let buf = pb {
            CVPixelBufferLockBaseAddress(buf, [])
            if let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0) { memset(y, 20, CVPixelBufferGetBytesPerRowOfPlane(buf, 0) * h) }
            if let uv = CVPixelBufferGetBaseAddressOfPlane(buf, 1) { memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * (h / 2)) }
            CVPixelBufferUnlockBaseAddress(buf, [])
            standbyBuffer = buf
        }
        return standbyBuffer
    }

    private func syncActiveFormat(width w: Int, height h: Int) {
        if width == w && height == h { return }
        width = w; height = h
        if let idx = dims.firstIndex(where: { Int($0.0) == w && Int($0.1) == h }) {
            streamSource.activeFormatIndex = idx
            let p = CMIOExtensionStreamProperties(dictionary: [:])
            p.activeFormatIndex = idx
            streamSource.stream.notifyPropertiesChanged(p.propertiesDictionary)
        }
    }

    private func emitFrame() {
        var pb: CVPixelBuffer?
        var stagedShm: RingReader.FrameMetadata?
        if ringReader.readPacedPointer({ meta, ptr in
            guard meta.width >= 2, meta.height >= 2, meta.height % 2 == 0,
                  meta.stride >= meta.width,
                  meta.stride * meta.height + meta.stride * (meta.height / 2) <= meta.frameBytes else { return }
            if stagingBuf.count != meta.frameBytes { stagingBuf = Data(count: meta.frameBytes) }
            stagingBuf.withUnsafeMutableBytes { if let dst = $0.baseAddress { memcpy(dst, ptr, meta.frameBytes) } }
            stagedShm = meta
        }) != nil, let meta = stagedShm, stagingBuf.count >= meta.frameBytes {
            let seq = UInt64(bitPattern: meta.writeSeq)
            if seq != 0 && cachedKey == (seq, meta.width, meta.height), let ex = cachedPB {
                pb = ex
            } else {
                stagingBuf.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    if let built = makePixelBuffer(width: meta.width, height: meta.height, stride: meta.stride, src: base, byteCount: meta.frameBytes) {
                        cachedKey = (seq, meta.width, meta.height); cachedPB = built; pb = built
                        syncActiveFormat(width: meta.width, height: meta.height)
                    }
                }
            }
        }
        if pb == nil, let f = loopback.current() {
            if f.seq != 0 && cachedKey == (f.seq, f.width, f.height), let ex = cachedPB { pb = ex }
            else {
                f.nv12.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    if let built = makePixelBuffer(width: f.width, height: f.height, stride: f.width, src: base, byteCount: raw.count) {
                        cachedKey = (f.seq, f.width, f.height); cachedPB = built; pb = built
                        syncActiveFormat(width: f.width, height: f.height)
                    }
                }
            }
        }
        if pb == nil {
            pb = cachedPB ?? standby(w: width, h: height)
        }
        guard let buf = pb else { return }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var desc = formatDesc
        if CVPixelBufferGetWidth(buf) != width || CVPixelBufferGetHeight(buf) != height {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buf, formatDescriptionOut: &desc)
        }
        var sample: CMSampleBuffer?
        if let d = desc, CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buf, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: d, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sbuf = sample {
            let ns = UInt64(max(0, CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default).value))
            streamSource.stream.send(sbuf, discontinuity: [], hostTimeInNanoseconds: ns)
        }
    }
}

final class LunaProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: LunaDeviceSource!
    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = LunaDeviceSource(localizedName: "LunaBridge Virtual Camera")
        try? provider.addDevice(deviceSource.device)
    }
    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = "LunaBridge Open Source" }
        return p
    }
    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

@main
enum LunaCameraExtensionMain {
    static func main() {
        let providerSource = LunaProviderSource(clientQueue: nil)
        CMIOExtensionProvider.startService(provider: providerSource.provider)
        CFRunLoopRun()
    }
}
