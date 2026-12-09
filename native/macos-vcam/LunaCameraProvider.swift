import Foundation
import CoreMediaIO
import CoreVideo
import CoreMedia
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.lunabridge.daemon.camera", category: "CMIOExtension")

private final class LoopbackFrameClient {
    struct Frame {
        let width: Int
        let height: Int
        let seq: UInt64
        let nv12: Data
    }

    private let baseURL: String
    private let session: URLSession
    private let lock = NSLock()
    private var latest: Frame?
    private var lastSeq: UInt64 = 0
    private var inFlight = false
    private var pollTimer: DispatchSourceTimer?
    private let pollQueue = DispatchQueue(label: "com.lunabridge.vcam.http", qos: .userInteractive)

    init(urlString: String = "http://127.0.0.1:8421/frame.nv12") {
        self.baseURL = urlString
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.4
        cfg.timeoutIntervalForResource = 0.5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg)
    }

    func start() {
        lock.lock()
        let already = pollTimer != nil
        lock.unlock()
        guard !already else { return }

        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.fetchOnce()
        }
        lock.lock()
        pollTimer = timer
        lock.unlock()
        timer.resume()
    }

    func stop() {
        lock.lock()
        let timer = pollTimer
        pollTimer = nil
        latest = nil
        lastSeq = 0
        lock.unlock()
        timer?.cancel()
    }

    func currentFrame() -> Frame? {
        lock.lock()
        let f = latest
        lock.unlock()
        return f
    }

    private func fetchOnce() {
        lock.lock()
        if inFlight {
            lock.unlock()
            return
        }
        inFlight = true
        let seqSnapshot = lastSeq
        lock.unlock()

        guard let reqURL = URL(string: "\(baseURL)?since=\(seqSnapshot)") else {
            lock.lock()
            inFlight = false
            lock.unlock()
            return
        }

        let task = session.dataTask(with: reqURL) { [weak self] data, resp, _ in
            guard let self = self else { return }
            defer {
                self.lock.lock()
                self.inFlight = false
                self.lock.unlock()
            }
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 304 {
                return
            }
            guard http.statusCode == 200, let data = data, data.count > 16 else {
                return
            }
            let w = Int(Self.readLE32(data, offset: 0))
            let h = Int(Self.readLE32(data, offset: 4))
            let seq = Self.readLE64(data, offset: 8)
            guard w >= 160, h >= 120, w <= 3840, h <= 2160 else { return }
            let expected = w * h * 3 / 2
            guard data.count >= 16 + expected else { return }
            let payload = data.subdata(in: 16..<(16 + expected))
            self.lock.lock()
            self.lastSeq = seq
            self.latest = Frame(width: w, height: h, seq: seq, nv12: payload)
            self.lock.unlock()
        }
        task.resume()
    }

    private static func readLE32(_ d: Data, offset: Int) -> UInt32 {
        UInt32(d[offset]) |
        (UInt32(d[offset + 1]) << 8) |
        (UInt32(d[offset + 2]) << 16) |
        (UInt32(d[offset + 3]) << 24)
    }

    private static func readLE64(_ d: Data, offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(d[offset + i]) << UInt64(i * 8)
        }
        return v
    }
}

final class LunaStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let device: CMIOExtensionDevice
    private let _streamFormat: CMIOExtensionStreamFormat

    init(localizedName: String, streamID: UUID, streamFormat: CMIOExtensionStreamFormat, device: CMIOExtensionDevice) {
        self.device = device
        self._streamFormat = streamFormat
        super.init()
        self.stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: .source,
            clockType: .hostTime,
            source: self
        )
    }

    var formats: [CMIOExtensionStreamFormat] {
        [_streamFormat]
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            props.activeFormatIndex = 0
        }
        if properties.contains(.streamFrameDuration) {
            props.frameDuration = CMTime(value: 1, timescale: 30)
        }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        true
    }

    func startStream() throws {
        if let src = device.source as? LunaDeviceSource {
            src.startStreaming()
        }
    }

    func stopStream() throws {
        if let src = device.source as? LunaDeviceSource {
            src.stopStreaming()
        }
    }
}

final class LunaDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var streamSource: LunaStreamSource!
    private var timer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "com.lunabridge.vcam.timer", qos: .userInteractive)
    private var streamingClients = 0
    private let lock = NSLock()
    private let ringReader = RingReader(shmName: "LunaBridgeFrames")
    private let loopbackClient = LoopbackFrameClient()
    private var nv12Scratch = Data()
    private var standbyBuffer: CVPixelBuffer?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var cachedPixelBuffer: CVPixelBuffer?
    private var cachedSeq: UInt64 = 0
    private let width = 1280
    private let height = 720
    private var formatDescription: CMVideoFormatDescription!

    init(localizedName: String) {
        super.init()
        let deviceID = UUID(uuidString: "7B10B4A1-8E4E-42B7-A61A-4F0F2B901101")!
        self.device = CMIOExtensionDevice(localizedName: localizedName, deviceID: deviceID, legacyDeviceID: nil, source: self)

        var desc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: Int32(width),
            height: Int32(height),
            extensions: nil,
            formatDescriptionOut: &desc
        )
        self.formatDescription = desc!

        let format = CMIOExtensionStreamFormat(
            formatDescription: formatDescription,
            maxFrameDuration: CMTime(value: 1, timescale: 30),
            minFrameDuration: CMTime(value: 1, timescale: 60),
            validFrameDurations: nil
        )
        let streamID = UUID(uuidString: "7B10B4A1-8E4E-42B7-A61A-4F0F2B901102")!
        self.streamSource = LunaStreamSource(
            localizedName: "LunaBridge Video",
            streamID: streamID,
            streamFormat: format,
            device: device
        )
        do {
            try device.addStream(streamSource.stream)
        } catch {
            logger.error("Failed adding CMIO stream: \(error.localizedDescription)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let props = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            props.transportType = 0x76697274 // kIOAudioDeviceTransportTypeVirtual ('virt')
        }
        if properties.contains(.deviceModel) {
            props.model = "LunaBridge Virtual Camera"
        }
        return props
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    func startStreaming() {
        lock.lock()
        streamingClients += 1
        let shouldStart = (streamingClients == 1)
        lock.unlock()
        guard shouldStart else { return }

        loopbackClient.start()
        let src = DispatchSource.makeTimerSource(queue: timerQueue)
        src.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        src.setEventHandler { [weak self] in
            self?.emitFrame()
        }
        timer = src
        src.resume()
    }

    func stopStreaming() {
        lock.lock()
        streamingClients = max(0, streamingClients - 1)
        let shouldStop = (streamingClients == 0)
        lock.unlock()
        if shouldStop {
            timer?.cancel()
            timer = nil
            loopbackClient.stop()
        }
    }

    private func ensureStandbyPixelBuffer() -> CVPixelBuffer? {
        if let existing = standbyBuffer { return existing }
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        guard let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        if let yPlane = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
            memset(yPlane, 24, yStride * height)
        }
        if let uvPlane = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
            memset(uvPlane, 128, uvStride * (height / 2))
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        standbyBuffer = buf
        return buf
    }

    private func ensurePool(width frameWidth: Int, height frameHeight: Int) -> CVPixelBufferPool? {
        if let existing = pixelBufferPool, poolWidth == frameWidth, poolHeight == frameHeight {
            return existing
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: frameWidth,
            kCVPixelBufferHeightKey as String: frameHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let validPool = pool else { return nil }
        pixelBufferPool = validPool
        poolWidth = frameWidth
        poolHeight = frameHeight
        return validPool
    }

    private func buildPixelBufferFromNV12(width frameWidth: Int, height frameHeight: Int, stride srcStride: Int, data: Data) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        if let pool = ensurePool(width: frameWidth, height: frameHeight) {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        }
        if pb == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                frameWidth,
                frameHeight,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                attrs as CFDictionary,
                &pb
            )
            guard status == kCVReturnSuccess else { return nil }
        }
        guard let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        data.withUnsafeBytes { raw in
            guard let srcBase = raw.baseAddress else { return }
            if let yDst = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
                let dstStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
                let copyRow = min(dstStride, srcStride)
                for row in 0..<frameHeight {
                    memcpy(yDst.advanced(by: row * dstStride), srcBase.advanced(by: row * srcStride), copyRow)
                }
            }
            if let uvDst = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
                let dstStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
                let copyRow = min(dstStride, srcStride)
                let yBytes = srcStride * frameHeight
                let uvRows = frameHeight / 2
                for row in 0..<uvRows {
                    if yBytes + row * srcStride + copyRow <= data.count {
                        memcpy(uvDst.advanced(by: row * dstStride), srcBase.advanced(by: yBytes + row * srcStride), copyRow)
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    private func emitFrame() {
        var pixelBuffer: CVPixelBuffer?
        if let frame = loopbackClient.currentFrame() {
            if frame.seq != 0, frame.seq == cachedSeq, let existing = cachedPixelBuffer {
                pixelBuffer = existing
            } else if let built = buildPixelBufferFromNV12(
                width: frame.width,
                height: frame.height,
                stride: frame.width,
                data: frame.nv12
            ) {
                cachedSeq = frame.seq
                cachedPixelBuffer = built
                pixelBuffer = built
            }
        } else if let meta = ringReader.readLatestNV12(into: &nv12Scratch) {
            let seqU = UInt64(bitPattern: meta.writeSeq)
            if seqU != 0, seqU == cachedSeq, let existing = cachedPixelBuffer {
                pixelBuffer = existing
            } else if let built = buildPixelBufferFromNV12(
                width: meta.width,
                height: meta.height,
                stride: meta.stride,
                data: nv12Scratch
            ) {
                cachedSeq = seqU
                cachedPixelBuffer = built
                pixelBuffer = built
            }
        }
        if pixelBuffer == nil {
            pixelBuffer = ensureStandbyPixelBuffer()
        }
        guard let pb = pixelBuffer else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        var desc = formatDescription
        if CVPixelBufferGetWidth(pb) != width || CVPixelBufferGetHeight(pb) != height {
            var dynamicDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &dynamicDesc)
            if let d = dynamicDesc { desc = d }
        }
        guard let validDesc = desc else { return }
        let err = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: validDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        if err == noErr, let sbuf = sample {
            streamSource.stream.send(
                sbuf,
                discontinuity: [],
                hostTimeInNanoseconds: UInt64(timing.presentationTimeStamp.seconds * 1_000_000_000)
            )
        }
    }
}

final class LunaProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: LunaDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        self.provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        self.deviceSource = LunaDeviceSource(localizedName: "LunaBridge Virtual Camera")
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            logger.error("Failed adding CMIO device: \(error.localizedDescription)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> {
        [.providerManufacturer]
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let props = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            props.manufacturer = "LunaBridge Open Source"
        }
        return props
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
