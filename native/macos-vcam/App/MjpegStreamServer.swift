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
    private var ciContext: CIContext?
    private var pool: CVPixelBufferPool?
    private var poolW = 0
    private var poolH = 0
    private var isEncoding = false
    private var latestFrame: (data: Data, width: Int, height: Int, stride: Int, mirror: Bool)?
    private var latestJpeg: (data: Data, at: CFTimeInterval)?

    var hasStreamClients: Bool {
        lock.lock(); defer { lock.unlock() }
        return !streamClients.isEmpty
    }

    func startIfNeeded() {
        lock.lock()
        let already = listener != nil
        lock.unlock()
        guard !already else { return }

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        lock.lock(); listener = l; lock.unlock()
        l.start(queue: queue)
    }

    func publishNV12(_ nv12: Data, width: Int, height: Int, stride: Int, mirror: Bool, device: MTLDevice?) {
        guard width > 0, height > 0, stride >= width, nv12.count >= stride * height * 3 / 2 else { return }
        lock.lock()
        latestFrame = (nv12, width, height, stride, mirror)
        let active = !streamClients.isEmpty
        let busy = isEncoding
        if active && !busy { isEncoding = true }
        lock.unlock()

        guard active && !busy else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.lock.lock(); self.isEncoding = false; self.lock.unlock() }
            guard let jpeg = self.encodeJpeg(nv12, width: width, height: height, stride: stride, mirror: mirror, device: device) else { return }
            self.broadcast(jpeg)
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, err in
            guard let self, err == nil, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel(); return
            }
            let firstLine = req.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            if firstLine.contains("GET /stream.mjpg") {
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=lunabridgeframe\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(hdr.utf8), completion: .contentProcessed { [weak self] sendErr in
                    guard let self, sendErr == nil else { conn.cancel(); return }
                    let id = ObjectIdentifier(conn)
                    conn.stateUpdateHandler = { [weak self] st in
                        if case .failed = st { self?.removeClient(id) }
                        else if case .cancelled = st { self?.removeClient(id) }
                    }
                    self.lock.lock()
                    self.streamClients[id] = conn
                    let snap = self.latestJpeg?.data
                    self.lock.unlock()
                    if let snap { self.sendFrame(snap, to: conn, id: id) }
                })
            } else if firstLine.contains("GET /snapshot.jpg") {
                self.serveSnapshot(on: conn)
            } else {
                let nf = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(nf.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private func serveSnapshot(on conn: NWConnection) {
        lock.lock()
        let cached = latestJpeg
        let frame = latestFrame
        lock.unlock()

        let jpeg: Data?
        if let cached, CFAbsoluteTimeGetCurrent() - cached.at < 0.15 {
            jpeg = cached.data
        } else if let f = frame {
            jpeg = encodeJpeg(f.data, width: f.width, height: f.height, stride: f.stride, mirror: f.mirror, device: nil)
        } else {
            jpeg = nil
        }

        if let jpeg {
            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            var pkt = Data(hdr.utf8)
            pkt.append(jpeg)
            conn.send(content: pkt, completion: .contentProcessed { _ in conn.cancel() })
        } else {
            let unavail = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(unavail.utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    private func removeClient(_ id: ObjectIdentifier) {
        lock.lock()
        let conn = streamClients.removeValue(forKey: id)
        lock.unlock()
        conn?.cancel()
    }

    private func broadcast(_ jpeg: Data) {
        lock.lock()
        latestJpeg = (jpeg, CFAbsoluteTimeGetCurrent())
        let targets = streamClients
        lock.unlock()
        for (id, conn) in targets {
            sendFrame(jpeg, to: conn, id: id)
        }
    }

    private func sendFrame(_ jpeg: Data, to conn: NWConnection, id: ObjectIdentifier) {
        let partHdr = "--lunabridgeframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n"
        var pkt = Data(partHdr.utf8)
        pkt.append(jpeg)
        pkt.append(Data("\r\n".utf8))
        conn.send(content: pkt, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.removeClient(id) }
        })
    }

    private func encodeJpeg(_ nv12: Data, width w: Int, height h: Int, stride s: Int, mirror: Bool, device: MTLDevice?) -> Data? {
        if ciContext == nil {
            if let dev = device ?? MTLCreateSystemDefaultDevice() {
                ciContext = CIContext(mtlDevice: dev)
            } else {
                ciContext = CIContext()
            }
        }
        if pool == nil || poolW != w || poolH != h {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            pool = nil
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess {
                poolW = w; poolH = h
            }
        }
        var pb: CVPixelBuffer?
        if let p = pool { CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, p, &pb) }
        guard let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        nv12.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            if let yDst = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
                let copyW = min(dStride, s)
                for r in 0..<h { memcpy(yDst.advanced(by: r * dStride), src.advanced(by: r * s), copyW) }
            }
            if let uvDst = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
                let copyW = min(dStride, s), yB = s * h
                for r in 0..<(h / 2) where yB + r * s + copyW <= nv12.count {
                    memcpy(uvDst.advanced(by: r * dStride), src.advanced(by: yB + r * s), copyW)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])

        var img = CIImage(cvPixelBuffer: buf)
        if mirror {
            img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -CGFloat(w), y: 0))
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        return ciContext?.jpegRepresentation(of: img, colorSpace: cs, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.86])
    }
}
