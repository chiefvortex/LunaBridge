import Foundation
import CoreMediaIO
import CoreVideo
import CoreMedia
import os.log

private let logger = Logger(subsystem: "com.lunabridge.daemon.camera", category: "CMIOExtension")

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
    private var nv12Scratch = Data()
    private var standbyBuffer: CVPixelBuffer?
    private let width = 1920
    private let height = 1080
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

    private func buildPixelBufferFromNV12(meta: RingReader.FrameMetadata, data: Data) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            meta.width,
            meta.height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        data.withUnsafeBytes { raw in
            guard let srcBase = raw.baseAddress else { return }
            if let yDst = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
                let dstStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
                let srcStride = meta.stride
                let copyRow = min(dstStride, srcStride)
                for row in 0..<meta.height {
                    memcpy(yDst.advanced(by: row * dstStride), srcBase.advanced(by: row * srcStride), copyRow)
                }
            }
            if let uvDst = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
                let dstStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
                let srcStride = meta.stride
                let copyRow = min(dstStride, srcStride)
                let yBytes = meta.stride * meta.height
                let uvRows = meta.height / 2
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
        if let meta = ringReader.readLatestNV12(into: &nv12Scratch) {
            pixelBuffer = buildPixelBufferFromNV12(meta: meta, data: nv12Scratch)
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
