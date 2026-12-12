import Foundation
import Network
import CoreImage
import CoreVideo
import ImageIO
import Metal

final class MjpegStreamServer: @unchecked Sendable {
    static let shared = MjpegStreamServer()

    private let port: NWEndpoint.Port = 8422
    private let queue = DispatchQueue(label: "org.lunabridge.mjpeg", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var streamClients: [ObjectIdentifier: NWConnection] = [:]
    private var inFlightClients: Set<ObjectIdentifier> = []
    private var ciContext: CIContext?
    private var pool: CVPixelBufferPool?
    private var poolW = 0, poolH = 0
    private var isEncoding = false
    private let snapshotReader = RingReader(shmName: "LunaBridgeFrames")
    private var snapshotBuf = Data()
    private let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
    private var latestFrame: (data: Data, width: Int, height: Int, stride: Int, mirror: Bool, at: CFTimeInterval)?
    private var latestJpeg: (data: Data, at: CFTimeInterval)?

    private func synced<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var hasStreamClients: Bool { synced { !streamClients.isEmpty } }

    func startIfNeeded() {
        guard synced({ listener == nil }) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] conn in self?.handleConnection(conn) }
        synced { listener = l }
        l.start(queue: queue)
    }

    func publishNV12(_ nv12: Data, width: Int, height: Int, stride: Int, mirror: Bool, device: MTLDevice?) {
        guard width > 0, height > 0, stride >= width, nv12.count >= stride * height * 3 / 2 else { return }
        let shouldEncode = synced { () -> Bool in
            latestFrame = (nv12, width, height, stride, mirror, CFAbsoluteTimeGetCurrent())
            guard !streamClients.isEmpty && !isEncoding else { return false }
            isEncoding = true
            return true
        }
        guard shouldEncode else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.synced { self.isEncoding = false } }
            guard let jpeg = self.encodeJpeg(nv12, width: width, height: height, stride: stride, mirror: mirror, device: device) else { return }
            self.broadcast(jpeg)
        }
    }

    private func isLoopbackRequest(_ req: String) -> Bool {
        for rawLine in req.components(separatedBy: "\r\n").dropFirst() {
            if rawLine.isEmpty { break }
            let lower = rawLine.lowercased()
            if lower.hasPrefix("host:") {
                let h = lower.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !(h == "127.0.0.1" || h == "localhost" || h.hasPrefix("127.0.0.1:") || h.hasPrefix("localhost:")) { return false }
            } else if lower.hasPrefix("origin:") {
                let o = lower.dropFirst(7).trimmingCharacters(in: .whitespaces)
                if !(o == "null" || o == "http://127.0.0.1" || o == "http://localhost" || o.hasPrefix("http://127.0.0.1:") || o.hasPrefix("http://localhost:")) { return false }
            }
        }
        return true
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, err in
            guard let self, err == nil, let data, let req = String(data: data, encoding: .utf8) else { conn.cancel(); return }
            if !self.isLoopbackRequest(req) {
                self.sendAndClose(conn, header: "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            }
            let firstLine = req.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            if firstLine.contains("GET /stream.mjpg") {
                if self.synced({ self.streamClients.count >= 8 }) {
                    self.sendAndClose(conn, header: "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                    return
                }
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=lunabridgeframe\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(hdr.utf8), completion: .contentProcessed { [weak self] sendErr in
                    guard let self, sendErr == nil else { conn.cancel(); return }
                    let id = ObjectIdentifier(conn)
                    conn.stateUpdateHandler = { [weak self] st in
                        if case .failed = st { self?.removeClient(id) }
                        else if case .cancelled = st { self?.removeClient(id) }
                    }
                    let snap = self.synced { self.streamClients[id] = conn; return self.latestJpeg?.data }
                    if let snap { self.sendFrame(snap, to: conn, id: id) }
                })
            } else if firstLine.contains("GET /snapshot.jpg") {
                self.serveSnapshot(on: conn)
            } else {
                self.sendAndClose(conn, header: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            }
        }
    }

    private func sendAndClose(_ conn: NWConnection, header: String, body: Data? = nil) {
        var pkt = Data(header.utf8)
        if let body { pkt.append(body) }
        conn.send(content: pkt, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func serveSnapshot(on conn: NWConnection) {
        let (cached, frame) = synced { (latestJpeg, latestFrame) }
        let jpeg: Data?
        if let cached, CFAbsoluteTimeGetCurrent() - cached.at < 0.15 {
            jpeg = cached.data
        } else if let f = frame, CFAbsoluteTimeGetCurrent() - f.at < 0.25 {
            jpeg = encodeJpeg(f.data, width: f.width, height: f.height, stride: f.stride, mirror: f.mirror, device: nil)
        } else if let meta = snapshotReader.readLatestNV12(into: &snapshotBuf) {
            jpeg = encodeJpeg(snapshotBuf, width: meta.width, height: meta.height, stride: meta.stride, mirror: false, device: nil)
        } else {
            jpeg = nil
        }
        if let jpeg {
            sendAndClose(conn, header: "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", body: jpeg)
        } else {
            sendAndClose(conn, header: "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
    }

    private func removeClient(_ id: ObjectIdentifier) { synced { inFlightClients.remove(id); return streamClients.removeValue(forKey: id) }?.cancel() }

    private func broadcast(_ jpeg: Data) {
        let targets = synced { latestJpeg = (jpeg, CFAbsoluteTimeGetCurrent()); return streamClients }
        for (id, conn) in targets { sendFrame(jpeg, to: conn, id: id) }
    }

    private func sendFrame(_ jpeg: Data, to conn: NWConnection, id: ObjectIdentifier) {
        let canSend = synced { () -> Bool in
            guard streamClients[id] != nil, !inFlightClients.contains(id) else { return false }
            inFlightClients.insert(id)
            return true
        }
        guard canSend else { return }
        var pkt = Data("--lunabridgeframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
        pkt.append(jpeg); pkt.append(Data("\r\n".utf8))
        conn.send(content: pkt, completion: .contentProcessed { [weak self] err in
            self?.synced { _ = self?.inFlightClients.remove(id) }
            if err != nil { self?.removeClient(id) }
        })
    }

    private func encodeJpeg(_ nv12: Data, width w: Int, height h: Int, stride s: Int, mirror: Bool, device: MTLDevice?) -> Data? {
        guard w >= 2, h >= 2, h % 2 == 0, s >= w, w <= 4096, h <= 4096, nv12.count >= s * h + s * (h / 2) else { return nil }
        if ciContext == nil { ciContext = (device ?? MTLCreateSystemDefaultDevice()).map { CIContext(mtlDevice: $0) } ?? CIContext() }
        if pool == nil || poolW != w || poolH != h {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            pool = nil
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess { poolW = w; poolH = h }
        }
        var pb: CVPixelBuffer?
        if let p = pool { CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, p, &pb) }
        guard let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        nv12.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            if let yDst = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0), copyW = min(dStride, s)
                for r in 0..<h where r * s + copyW <= nv12.count { memcpy(yDst.advanced(by: r * dStride), src.advanced(by: r * s), copyW) }
            }
            if let uvDst = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1), copyW = min(dStride, s), yB = s * h
                for r in 0..<(h / 2) where yB + r * s + copyW <= nv12.count {
                    memcpy(uvDst.advanced(by: r * dStride), src.advanced(by: yB + r * s), copyW)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        var img = CIImage(cvPixelBuffer: buf)
        if mirror { img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -CGFloat(w), y: 0)) }
        return ciContext?.jpegRepresentation(of: img, colorSpace: rgbColorSpace, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.86])
    }
}
