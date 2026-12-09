import Foundation
import Observation
import AppKit
import SystemExtensions

struct TrackBox: Decodable, Equatable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct CameraStatus: Decodable {
    let ok: Bool
    let connected: Bool
    let nearby: Bool
    let nearbyName: String
    let nearbyAddr: String
    let autoConnect: Bool
    let cropMode: String
    let batteryPct: Int
    let tempC: Int
    let recording: Bool
    let recordingSec: Int
    let framesDecoded: Int
    let shmWriteSeq: Int
    let width: Int
    let height: Int
    let fps: Int
    let yaw: Double
    let pitch: Double
    let roll: Double
    let zoom: Double
    let isTele: Bool
    let aeMode: Int
    let wbKelvin: Int
    let ev: Double
    let tracking: Bool
    let trackBox: TrackBox?
}

@Observable
@MainActor
final class CameraStore: NSObject, OSSystemExtensionRequestDelegate {
    private let baseURL = URL(string: "http://127.0.0.1:8421")!
    private var extensionID: String { (Bundle.main.bundleIdentifier ?? "org.lunabridge.vcam") + ".camera" }
    private var daemonProcess: Process?
    private var pollTask: Task<Void, Never>?

    var status: CameraStatus?
    var daemonReachable = false
    var isBusy = false
    var isPinnedOnTop = false
    var showInspector = false
    var cropMode = "4:3"
    var zoomValue = 1.0
    var isTele = false
    var aeMode = 0
    var wbKelvin = 5200.0
    var evValue = 0.0
    var toastMessage: String?
    var vcamStateLabel = "Virtual Camera: Not activated"
    var vcamActive = false

    var isConnected: Bool { status?.connected ?? false }
    var isNearby: Bool { status?.nearby ?? false }
    var liveFPS: Int { status?.fps ?? 0 }
    var streamWidth: Int { status?.width ?? (cropMode == "4:3" ? 1280 : 1280) }
    var streamHeight: Int { status?.height ?? (cropMode == "4:3" ? 960 : 720) }

    func start() {
        guard pollTask == nil else { return }
        ensureDaemonRunning()
        refreshExtensionState()
        if CommandLine.arguments.contains("--activate") && !vcamActive {
            activateVirtualCamera()
        }
        pollTask = Task {
            while !Task.isCancelled {
                await fetchStatus()
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    func shutdown() {
        pollTask?.cancel()
        pollTask = nil
        if let proc = daemonProcess, proc.isRunning {
            Task { _ = try? await postJSON("api/shutdown", body: "{}") }
        }
    }

    private func ensureDaemonRunning() {
        Task {
            do {
                let (_, resp) = try await URLSession.shared.data(from: baseURL.appendingPathComponent("api/status"))
                if (resp as? HTTPURLResponse)?.statusCode == 200 { return }
            } catch {}

            guard let binURL = resolveHelperBinary("lunabridge-daemon") else {
                vcamStateLabel = "Daemon binary not bundled"
                return
            }
            let p = Process()
            p.executableURL = binURL
            var args = ["--auto-connect", "--crop", "4:3", "--http-port", "8421", "--decoder=auto", "--shm", "LunaBridgeFrames"]
            if let ble = resolveHelperBinary("luna-ble-macos") {
                args.append(contentsOf: ["--ble-helper", ble.path])
            }
            p.arguments = args
            p.currentDirectoryURL = binURL.deletingLastPathComponent()
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binURL.deletingLastPathComponent().path):\(env["PATH"] ?? "/usr/local/bin:/usr/bin:/bin")"
            p.environment = env
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            do {
                try p.run()
                daemonProcess = p
            } catch {
                toast("Failed to start daemon: \(error.localizedDescription)")
            }
        }
    }

    private func resolveHelperBinary(_ name: String) -> URL? {
        if let helperDir = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)").path as String?,
           FileManager.default.isExecutableFile(atPath: helperDir) {
            return URL(fileURLWithPath: helperDir)
        }
        let devFallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/\(name)")
        if FileManager.default.isExecutableFile(atPath: devFallback.path) {
            return devFallback
        }
        return nil
    }

    func fetchStatus() async {
        do {
            let (data, resp) = try await URLSession.shared.data(from: baseURL.appendingPathComponent("api/status"))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { daemonReachable = false; return }
            let decoded = try JSONDecoder().decode(CameraStatus.self, from: data)
            daemonReachable = true
            status = decoded
            if !isBusy {
                cropMode = decoded.cropMode
                zoomValue = decoded.zoom
                isTele = decoded.isTele
                aeMode = decoded.aeMode
                wbKelvin = Double(decoded.wbKelvin)
                evValue = decoded.ev
            }
        } catch {
            daemonReachable = false
        }
    }

    @discardableResult
    private func postJSON(_ path: String, body: String = "{}") async throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(body.utf8)
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }

    func toggleConnection() {
        Task {
            isBusy = true
            defer { isBusy = false }
            let endpoint = isConnected ? "api/disconnect" : "api/connect"
            _ = try? await postJSON(endpoint)
            await fetchStatus()
        }
    }

    func centerGimbal() { Task { _ = try? await postJSON("api/gimbal", body: "{\"action\":\"center\"}") } }
    func nudgeGimbal(lr: Double, ud: Double) {
        Task {
            _ = try? await postJSON("api/gimbal", body: "{\"action\":\"stick\",\"leftRight\":\(lr),\"upDown\":\(ud)}")
            try? await Task.sleep(for: .milliseconds(250))
            _ = try? await postJSON("api/gimbal", body: "{\"action\":\"stick\",\"leftRight\":0,\"upDown\":0}")
        }
    }

    func setCrop(_ mode: String) {
        cropMode = mode
    }

    func applyCrop(_ mode: String) {
        guard status?.cropMode != mode else { return }
        Task {
            isBusy = true
            defer { isBusy = false }
            _ = try? await postJSON("api/crop", body: "{\"mode\":\"\(mode)\"}")
            await fetchStatus()
        }
    }

    func applyZoom() {
        let z = zoomValue, tele = isTele
        Task { _ = try? await postJSON("api/zoom", body: "{\"zoom\":\(z),\"isTele\":\(tele)}") }
    }

    func toggleTracking() {
        Task {
            _ = try? await postJSON("api/tracking/toggle")
            await fetchStatus()
        }
    }

    func clickToTrack(nx: Double, ny: Double) {
        Task {
            _ = try? await postJSON("api/tracking", body: "{\"enabled\":true,\"clickX\":\(nx),\"clickY\":\(ny)}")
            await fetchStatus()
        }
    }

    func toggleRecording() {
        let next = !(status?.recording ?? false)
        Task {
            _ = try? await postJSON("api/record", body: "{\"active\":\(next)}")
            await fetchStatus()
        }
    }

    func saveReplay() {
        Task {
            if let data = try? await postJSON("api/replay/save", body: "{\"seconds\":15}"),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let saved = obj["saved"] as? Bool {
                toast(saved ? "Saved 15s HEVC clip" : "No replay buffer frames yet")
            }
        }
    }

    func applyImage() {
        let ae = aeMode, wb = Int(wbKelvin), ev = evValue
        Task { _ = try? await postJSON("api/image", body: "{\"aeMode\":\(ae),\"wbKelvin\":\(wb),\"ev\":\(ev)}") }
    }

    func activateVirtualCamera() {
        vcamStateLabel = "Activating camera extension..."
        let req = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func deactivateVirtualCamera() {
        vcamStateLabel = "Removing camera extension..."
        let req = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func refreshExtensionState() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/systemextensionsctl")
        p.arguments = ["list"]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        p.waitUntilExit()
        let txt = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if txt.contains(extensionID) && txt.contains("[activated enabled]") {
            vcamActive = true
            vcamStateLabel = "Active · Select in FaceTime / Zoom / OBS"
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in self.vcamStateLabel = "Approve in System Settings -> Privacy & Security" }
    }
    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            self.vcamActive = true
            self.vcamStateLabel = result == .willCompleteAfterReboot ? "Restart macOS to complete" : "Active · FaceTime / Zoom / OBS ready"
        }
    }
    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Task { @MainActor in
            self.vcamActive = false
            self.vcamStateLabel = error.localizedDescription
        }
    }

    private func toast(_ msg: String) {
        toastMessage = msg
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if toastMessage == msg { toastMessage = nil }
        }
    }
}
