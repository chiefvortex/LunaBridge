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
    let autoConnect: Bool?
    let lastError: String?
    let cameraIp: String?
    let cropMode: String
    let batteryPct: Int
    let batteryCharging: Bool?
    let remoteBatteryPct: Int?
    let remoteCharging: Bool?
    let remoteConnected: Bool?
    let tempC: Int
    let recording: Bool
    let framesDecoded: Int
    let width: Int
    let height: Int
    let fps: Int
    let zoom: Double
    let isTele: Bool
    let aeMode: Int
    let iso: Int?
    let shutter: Double?
    let wbKelvin: Int
    let ev: Double
    let colorMode: Int?
    let sharpness: Int?
    let afMode: Int?
    let metering: Int?
    let tracking: Bool
    let trackState: Int?
    let trackBox: TrackBox?
}

struct AppBanner: Equatable {
    enum Severity { case info, warning, error }
    enum ActionKind { case restartDaemon, reconnect, sleepToCharge }

    let key: String
    let severity: Severity
    let message: String
    let actionLabel: String?
    let actionKind: ActionKind?
}

@Observable
@MainActor
final class CameraStore: NSObject, OSSystemExtensionRequestDelegate {
    private let baseURL = URL(string: "http://127.0.0.1:8421")!
    private let gradeStorageKey = "lunabridge.pictureGrade"
    private let stationSsidKey = "lunabridge.stationSsid"
    private let stationIpKey = "lunabridge.stationIp"
    private var extensionID: String { (Bundle.main.bundleIdentifier ?? "org.lunabridge.vcam") + ".camera" }
    private var daemonProcess: Process?
    private var pollTask: Task<Void, Never>?
    private var editGraceTask: Task<Void, Never>?
    private var offlinePolls = 0
    private var stallPolls = 0
    private var dismissedKeys: Set<String> = []
    private var healthBanner: AppBanner?
    private var transientBanner: AppBanner?

    var status: CameraStatus?
    var daemonReachable = false
    var isBusy = false
    var isEditingControls = false
    var isPinnedOnTop = false
    var showInspector = false
    var renderedFPS: Double = 0

    var cropMode = "4:3"
    var zoomValue = 1.0
    var isTele = false
    var aeMode = 0
    var afMode = 3 // 3 = AF-C Continuous, 6 = Product Showcase, 1 = AF-S
    var metering = 1 // 1 = Face Priority, 0 = Matrix
    var wbAuto = true
    var wbKelvin = 5200.0
    var evValue = 0.0
    var isoValue = 400
    var shutterDenom = 60
    var cameraColorMode = 1 // 1 = Standard, 2 = I-Log, 5 = Dolby Vision
    var cameraSharpness = 1
    var trackAnchor = 4
    var grade: PictureGrade = .natural { didSet { saveGrade() } }
    var toastMessage: String?
    var vcamStateLabel = "Virtual Camera: Not activated"
    var vcamActive = false
    var useStationMode = false
    var stationSsid = "" { didSet { UserDefaults.standard.set(stationSsid, forKey: stationSsidKey) } }
    var stationPassword = ""
    var stationIp = "" { didSet { UserDefaults.standard.set(stationIp, forKey: stationIpKey) } }
    var isProvisioningStation = false
    var autoWakeNearby = false

    var cameraCharging: Bool { status?.batteryCharging ?? false }
    var remoteCharging: Bool { status?.remoteCharging ?? false }
    var cameraBatteryText: String {
        let pct = status?.batteryPct ?? -1
        let chg = cameraCharging
        if pct >= 0 { return chg ? "\(pct)% · Charging" : "\(pct)%" }
        return chg ? "Charging" : "Unknown"
    }
    var remoteBatteryText: String {
        let pct = status?.remoteBatteryPct ?? -1
        let chg = remoteCharging
        if pct >= 0 { return chg ? "\(pct)% · Charging" : "\(pct)%" }
        return chg ? "Charging" : "Unknown"
    }

    var isConnected: Bool { status?.connected ?? false }
    var isNearby: Bool { status?.nearby ?? false }
    var liveFPS: Int { status?.fps ?? 0 }
    var displayFPS: Double {
        if !isConnected { return 0 }
        return renderedFPS > 0.5 ? renderedFPS : Double(liveFPS)
    }
    var lightingLocked: Bool { aeMode == 3 && !wbAuto }
    var activeBanner: AppBanner? { transientBanner ?? healthBanner }

    var streamWidth: Int {
        if let w = status?.width, w > 0 { return w }
        switch cropMode {
        case "1080p": return 1920
        case "1:1": return 960
        case "9:16": return 720
        default: return 1280
        }
    }

    var streamHeight: Int {
        if let h = status?.height, h > 0 { return h }
        switch cropMode {
        case "16:9": return 720
        case "1080p": return 1080
        case "1:1": return 960
        case "9:16": return 1280
        default: return 960
        }
    }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: gradeStorageKey),
           let saved = try? JSONDecoder().decode(PictureGrade.self, from: data) {
            grade = saved
        }
        stationSsid = UserDefaults.standard.string(forKey: stationSsidKey) ?? ""
        stationIp = UserDefaults.standard.string(forKey: stationIpKey) ?? ""
    }

    private func saveGrade() {
        if let data = try? JSONEncoder().encode(grade) {
            UserDefaults.standard.set(data, forKey: gradeStorageKey)
        }
    }

    func start() {
        guard pollTask == nil else { return }
        MjpegStreamServer.shared.startIfNeeded()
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
        pollTask?.cancel(); pollTask = nil
        editGraceTask?.cancel(); editGraceTask = nil
        if let proc = daemonProcess, proc.isRunning {
            Task { _ = try? await postJSON("api/shutdown", body: "{}") }
        }
    }

    func beginEditingControls() {
        editGraceTask?.cancel()
        isEditingControls = true
    }

    func endEditingControls() {
        editGraceTask?.cancel()
        editGraceTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            if !Task.isCancelled { isEditingControls = false }
        }
    }

    func restartDaemon() {
        dismissedKeys.remove("daemon_offline")
        offlinePolls = 0
        if let proc = daemonProcess, proc.isRunning {
            proc.terminate()
            daemonProcess = nil
        }
        ensureDaemonRunning()
    }

    private func ensureDaemonRunning() {
        Task {
            if let (_, r) = try? await URLSession.shared.data(from: baseURL.appendingPathComponent("api/status")),
               (r as? HTTPURLResponse)?.statusCode == 200 { return }

            guard let binURL = resolveHelperBinary("lunabridge-daemon") else {
                vcamStateLabel = "Daemon binary not bundled"
                return
            }
            let p = Process()
            p.executableURL = binURL
            let replayDir = (FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser)
                .appendingPathComponent("LunaBridge", isDirectory: true)
            try? FileManager.default.createDirectory(at: replayDir, withIntermediateDirectories: true)
            var args = ["--crop", "4:3", "--http-port", "8421", "--decoder=auto", "--shm", "LunaBridgeFrames", "--replay-dir", replayDir.path]
            if let ble = resolveHelperBinary("luna-ble-macos") {
                args.append(contentsOf: ["--ble-helper", ble.path])
            }
            p.arguments = args
            p.currentDirectoryURL = binURL.deletingLastPathComponent()
            var env = ProcessInfo.processInfo.environment
            let basePath = env["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = "\(binURL.deletingLastPathComponent().path):\(basePath):/usr/sbin:/sbin:/opt/homebrew/bin"
            p.environment = env
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            do {
                try p.run()
                daemonProcess = p
            } catch {
                showBanner(AppBanner(key: "daemon_spawn", severity: .error, message: "Failed to start daemon: \(error.localizedDescription)", actionLabel: "Retry", actionKind: .restartDaemon))
            }
        }
    }

    private func resolveHelperBinary(_ name: String) -> URL? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        let dev = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/\(name)")
        return FileManager.default.isExecutableFile(atPath: dev.path) ? dev : nil
    }

    func fetchStatus() async {
        do {
            let (data, resp) = try await URLSession.shared.data(from: baseURL.appendingPathComponent("api/status"))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { markOffline(); return }
            let st = try JSONDecoder().decode(CameraStatus.self, from: data)
            daemonReachable = true
            offlinePolls = 0
            dismissedKeys.remove("daemon_offline")
            status = st
            if st.connected && transientBanner?.key == "connect_failed" { transientBanner = nil }
            if !st.connected || st.fps == 0 { renderedFPS = 0 }

            if !isBusy && !isEditingControls {
                cropMode = st.cropMode
                zoomValue = min(max(st.zoom, 1.0), 5.0)
                isTele = st.isTele
                aeMode = st.aeMode
                if st.wbKelvin >= 2500 && st.wbKelvin <= 7500 {
                    wbAuto = false; wbKelvin = Double(st.wbKelvin)
                } else if st.wbKelvin == 0 {
                    wbAuto = true
                }
                evValue = min(max(st.ev, -2.0), 2.0)
                if let iso = st.iso, iso > 0 { isoValue = iso }
                if let shut = st.shutter, shut > 0.0005 {
                    shutterDenom = min(max(Int((1.0 / shut).rounded()), 30), 500)
                }
                if let cm = st.colorMode, [1, 2, 5].contains(cm) { cameraColorMode = cm }
                if let sh = st.sharpness, (0...2).contains(sh) { cameraSharpness = sh }
                if let af = st.afMode, [1, 3, 6].contains(af) { afMode = af }
                if let met = st.metering, (0...1).contains(met) { metering = met }
                if let ac = st.autoConnect { autoWakeNearby = ac }
                if !isProvisioningStation, let ip = st.cameraIp, !ip.isEmpty, ip != "192.168.42.1" {
                    useStationMode = true
                    stationIp = ip
                }
            }

            stallPolls = (st.connected && st.fps == 0) ? stallPolls + 1 : 0
            if stallPolls == 0 { dismissedKeys.remove("stream_stalled") }
            evaluateHealth(st)
        } catch {
            markOffline()
        }
    }

    private func markOffline() {
        daemonReachable = false
        renderedFPS = 0
        offlinePolls += 1
        if offlinePolls >= 4 && !dismissedKeys.contains("daemon_offline") {
            healthBanner = AppBanner(key: "daemon_offline", severity: .error, message: "Bridge daemon is offline.", actionLabel: "Restart", actionKind: .restartDaemon)
        }
    }

    private func evaluateHealth(_ st: CameraStatus) {
        var next: AppBanner?
        let camChg = st.batteryCharging == true
        let remChg = st.remoteCharging == true
        let bleErr = st.lastError ?? ""
        if bleErr.contains("bluetooth_3") {
            next = AppBanner(
                key: "ble_unauthorized",
                severity: .error,
                message: "macOS blocked Bluetooth for LunaBridge. Enable LunaBridge in System Settings -> Privacy & Security -> Bluetooth.",
                actionLabel: "Retry",
                actionKind: .reconnect
            )
        } else if bleErr.contains("bluetooth_4") {
            next = AppBanner(
                key: "ble_powered_off",
                severity: .warning,
                message: "Mac Bluetooth is turned off. Turn on Bluetooth so LunaBridge can wake Luna Ultra.",
                actionLabel: nil,
                actionKind: nil
            )
        } else if st.connected && stallPolls >= 5 {
            next = AppBanner(key: "stream_stalled", severity: .warning, message: "Video paused. Check camera Wi-Fi link.", actionLabel: "Reconnect", actionKind: .reconnect)
        } else if remChg && !camChg {
            next = AppBanner(
                key: "remote_only_charging",
                severity: .warning,
                message: "Only Remote Pod is charging. Dock camera firmly into pod or plug USB-C into the camera body.",
                actionLabel: st.connected ? "Sleep Camera" : nil,
                actionKind: st.connected ? .sleepToCharge : nil
            )
        } else if st.connected && st.tempC >= 55 {
            next = AppBanner(key: "high_temp_\(st.tempC / 5)", severity: .warning, message: "Camera warm (\(st.tempC)°C).", actionLabel: nil, actionKind: nil)
        } else if st.batteryPct >= 0 && st.batteryPct <= 15 && !camChg {
            next = AppBanner(
                key: "low_bat_\(st.batteryPct <= 5 ? 1 : 2)",
                severity: .warning,
                message: "Camera body battery low (\(st.batteryPct)%). Sleep camera so it can charge.",
                actionLabel: st.connected ? "Sleep to Charge" : nil,
                actionKind: st.connected ? .sleepToCharge : nil
            )
        }
        healthBanner = (next != nil && !dismissedKeys.contains(next!.key)) ? next : nil
    }

    private func showBanner(_ banner: AppBanner, autoHideSeconds: Double? = nil) {
        transientBanner = banner
        if let secs = autoHideSeconds {
            Task {
                try? await Task.sleep(for: .seconds(secs))
                if transientBanner?.key == banner.key { transientBanner = nil }
            }
        }
    }

    func dismissBanner() {
        if let tb = transientBanner { transientBanner = nil; dismissedKeys.insert(tb.key); return }
        if let hb = healthBanner { dismissedKeys.insert(hb.key); healthBanner = nil }
    }

    func performBannerAction(_ kind: AppBanner.ActionKind) {
        switch kind {
        case .restartDaemon: restartDaemon()
        case .reconnect: toggleConnection()
        case .sleepToCharge: sleepCameraToCharge()
        }
    }

    // Sensor (4:3 native) <-> Trim output mapping for aligned click-to-track & DeepTrack reticle.
    private var trimWindow: (cx: Double, cy: Double, vw: Double, vh: Double) {
        let targetAspect = Double(max(streamWidth, 1)) / Double(max(streamHeight, 1))
        let sensorAspect = 4.0 / 3.0
        if targetAspect > sensorAspect + 0.01 {
            let vh = sensorAspect / targetAspect
            return (0.0, (1.0 - vh) * 0.5, 1.0, vh)
        } else if targetAspect < sensorAspect - 0.01 {
            let vw = targetAspect / sensorAspect
            return ((1.0 - vw) * 0.5, 0.0, vw, 1.0)
        }
        return (0.0, 0.0, 1.0, 1.0)
    }

    func displayRectFromSensor(box: TrackBox) -> CGRect? {
        let t = trimWindow
        let dx = (box.x - t.cx) / t.vw
        let dy = (box.y - t.cy) / t.vh
        let dw = box.w / t.vw
        let dh = box.h / t.vh
        let xMirrored = grade.mirrorHorizontal ? (1.0 - dx - dw) : dx
        let clipped = CGRect(x: xMirrored, y: dy, width: dw, height: dh)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return clipped.isNull || clipped.width < 0.01 || clipped.height < 0.01 ? nil : clipped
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
            if isConnected {
                _ = try? await postJSON("api/disconnect")
                await fetchStatus()
                return
            }
            transientBanner = nil
            let data = try? await postJSON("api/connect")
            await fetchStatus()
            let nowConnected = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["connected"] as? Bool) ?? isConnected
            if !nowConnected {
                let bat = status?.batteryPct ?? -1
                let err = status?.lastError ?? ""
                if err.contains("bluetooth_3") {
                    showBanner(AppBanner(key: "connect_failed", severity: .error, message: "Allow LunaBridge in System Settings -> Privacy & Security -> Bluetooth, then click Connect.", actionLabel: "Retry", actionKind: .reconnect))
                } else if err.contains("approval_required") {
                    showBanner(AppBanner(key: "connect_failed", severity: .info, message: "Tap the green checkmark on the Luna Ultra screen to approve pairing, then click Connect.", actionLabel: "Connect", actionKind: .reconnect))
                } else if status?.remoteCharging == true && status?.batteryCharging != true {
                    showBanner(AppBanner(key: "connect_failed", severity: .warning, message: "Remote Pod is charged, but Camera Body is not charging or low. Plug USB-C directly into the camera body.", actionLabel: "Retry", actionKind: .reconnect))
                } else if bat >= 0 && bat <= 5 && status?.batteryCharging != true {
                    showBanner(AppBanner(key: "connect_failed", severity: .warning, message: "Camera Body battery depleted (\(bat)%). Charge the camera body directly via USB-C.", actionLabel: "Retry", actionKind: .reconnect))
                } else {
                    showBanner(AppBanner(key: "connect_failed", severity: .warning, message: "Luna Ultra not ready. Ensure camera body is charged and awake.", actionLabel: "Retry", actionKind: .reconnect))
                }
            }
        }
    }

    func centerGimbal() { Task { _ = try? await postJSON("api/gimbal", body: "{\"action\":\"center\"}") } }
    func wakeGimbal() { Task { _ = try? await postJSON("api/gimbal", body: "{\"action\":\"wake\"}") } }
    func nudgeGimbal(lr: Double, ud: Double) {
        Task {
            _ = try? await postJSON("api/gimbal", body: "{\"action\":\"stick\",\"leftRight\":\(lr),\"upDown\":\(ud)}")
            try? await Task.sleep(for: .milliseconds(250))
            _ = try? await postJSON("api/gimbal", body: "{\"action\":\"stick\",\"leftRight\":0,\"upDown\":0}")
        }
    }

    func setCrop(_ mode: String) { cropMode = mode }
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
        let z = min(max(zoomValue, 1.0), 5.0), tele = isTele
        Task { _ = try? await postJSON("api/zoom", body: "{\"zoom\":\(z),\"isTele\":\(tele)}") }
    }

    func toggleTracking() {
        Task {
            _ = try? await postJSON("api/tracking/toggle")
            await fetchStatus()
        }
    }

    func applyTrackAnchor(_ anchor: Int) {
        trackAnchor = min(max(anchor, 0), 8)
        Task {
            _ = try? await postJSON("api/tracking", body: "{\"enabled\":true,\"anchor\":\(trackAnchor)}")
            await fetchStatus()
        }
    }

    func clickToTrack(nx: Double, ny: Double) {
        let t = trimWindow
        let sx = min(max(t.cx + nx * t.vw, 0.0), 1.0)
        let sy = min(max(t.cy + ny * t.vh, 0.0), 1.0)
        Task {
            _ = try? await postJSON("api/tracking", body: "{\"enabled\":true,\"clickX\":\(sx),\"clickY\":\(sy)}")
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

    func setAfMode(_ mode: Int) {
        beginEditingControls()
        afMode = mode
        let m = metering
        Task {
            _ = try? await postJSON("api/af", body: "{\"afMode\":\(mode),\"metering\":\(m)}")
            await fetchStatus()
            endEditingControls()
        }
    }

    func setMetering(_ mode: Int) {
        beginEditingControls()
        metering = mode
        let af = afMode
        Task {
            _ = try? await postJSON("api/af", body: "{\"afMode\":\(af),\"metering\":\(mode)}")
            await fetchStatus()
            endEditingControls()
        }
    }

    func setIsTele(_ tele: Bool) {
        beginEditingControls()
        isTele = tele
        applyZoom()
        endEditingControls()
    }

    func setIsoValue(_ iso: Int) {
        beginEditingControls()
        isoValue = iso
        applyImage()
        endEditingControls()
    }

    func setShutterDenom(_ denom: Int) {
        beginEditingControls()
        shutterDenom = denom
        applyImage()
        endEditingControls()
    }

    func setWbAuto(_ auto: Bool) {
        beginEditingControls()
        wbAuto = auto
        applyImage()
        endEditingControls()
    }

    func setCameraColorMode(_ mode: Int) {
        beginEditingControls()
        cameraColorMode = mode
        applyImage()
        endEditingControls()
    }

    func setCameraSharpness(_ level: Int) {
        beginEditingControls()
        cameraSharpness = level
        applyImage()
        endEditingControls()
    }

    func triggerRefocus(hard: Bool = false) {
        beginEditingControls()
        afMode = 3
        metering = 1
        Task {
            _ = try? await postJSON("api/refocus", body: "{\"restartLive\":\(hard)}")
            try? await Task.sleep(for: .milliseconds(hard ? 600 : 250))
            await fetchStatus()
            endEditingControls()
            toast(hard ? "Reset 3A & Autofocus (AF-C)" : "Snap Refocus Sent (AF-C)")
        }
    }

    func afLabel(_ mode: Int? = nil) -> String {
        switch mode ?? afMode {
        case 1: return "AF-S"
        case 6: return "Showcase"
        default: return "AF-C"
        }
    }

    func setLightingLocked(_ locked: Bool) {
        beginEditingControls()
        if locked {
            aeMode = 3; wbAuto = false; grade.smoothLighting = false
            toast("Fixed Lighting Locked")
        } else {
            aeMode = 0; wbAuto = true; evValue = 0.0
            toast("Auto Exposure Enabled")
        }
        applyImage()
        endEditingControls()
    }

    func applyPresetGrade(_ preset: PictureGrade) {
        var next = preset
        next.mirrorHorizontal = grade.mirrorHorizontal
        grade = next
    }

    func applyImage() {
        let wb = wbAuto ? 0 : Int(min(max(wbKelvin, 2500), 7500))
        let ev = min(max(evValue, -2.0), 2.0)
        let iso = (aeMode == 3) ? isoValue : 0
        let shut = (aeMode == 3) ? (1.0 / Double(max(shutterDenom, 1))) : 0.0
        let body = "{\"aeMode\":\(aeMode),\"iso\":\(iso),\"shutter\":\(shut),\"wbKelvin\":\(wb),\"ev\":\(ev),\"colorMode\":\(cameraColorMode),\"sharpness\":\(cameraSharpness),\"afMode\":\(afMode),\"metering\":\(metering)}"
        Task { _ = try? await postJSON("api/image", body: body) }
    }

    func setNetworkMode(station: Bool) {
        useStationMode = station
        if station {
            if stationSsid.isEmpty { fillCurrentMacWifi() }
        } else {
            switchToDirectAp(resetBle: false)
        }
    }

    func fillCurrentMacWifi() {
        Task {
            guard let (data, resp) = try? await URLSession.shared.data(from: baseURL.appendingPathComponent("api/wifi/current")),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ssid = obj["ssid"] as? String, !ssid.isEmpty else { return }
            stationSsid = ssid
        }
    }

    func provisionStationOverBle() {
        let ssid = stationSsid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else { toast("Enter your Wi-Fi SSID first"); return }
        let pw = stationPassword
        let fallbackIp = stationIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let payloadData = try? JSONSerialization.data(withJSONObject: [
            "mode": "sta",
            "ssid": ssid,
            "password": pw,
            "ip": fallbackIp
        ]), let body = String(data: payloadData, encoding: .utf8) else { return }

        Task {
            isProvisioningStation = true
            defer { isProvisioningStation = false }
            toast("Moving Luna Ultra to \(ssid) via BLE...")
            guard let data = try? await postJSON("api/station", body: body),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                toast("Station provisioning failed")
                return
            }
            if (obj["ok"] as? Bool) == true {
                if let ip = obj["cameraIp"] as? String, !ip.isEmpty { stationIp = ip }
                await fetchStatus()
                toast("Camera on LAN (\(stationIp))")
            } else {
                let err = (obj["error"] as? String) ?? "failed"
                let needsTap = (obj["needsApproval"] as? Bool) == true
                toast(needsTap ? "Approve pairing on camera screen" : "Station join error: \(err)")
            }
        }
    }

    func connectStationIp() {
        let ip = stationIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { toast("Enter camera LAN IP or join via BLE"); return }
        guard let payloadData = try? JSONSerialization.data(withJSONObject: ["mode": "sta", "ip": ip]),
              let body = String(data: payloadData, encoding: .utf8) else { return }
        Task {
            isProvisioningStation = true
            defer { isProvisioningStation = false }
            _ = try? await postJSON("api/station", body: body)
            await fetchStatus()
            toast(isConnected ? "Connected to \(ip)" : "Saved LAN IP \(ip)")
        }
    }

    func switchToDirectAp(resetBle: Bool) {
        Task {
            _ = try? await postJSON("api/station", body: "{\"mode\":\"ap\",\"resetBle\":\(resetBle)}")
            await fetchStatus()
            toast("Direct Camera AP (192.168.42.1)")
        }
    }

    func sleepCameraToCharge() {
        Task {
            isBusy = true
            defer { isBusy = false }
            autoWakeNearby = false
            _ = try? await postJSON("api/sleep")
            await fetchStatus()
            toast("Camera Wi-Fi closed for charging")
        }
    }

    func setAutoWakeNearby(_ enabled: Bool) {
        autoWakeNearby = enabled
        Task {
            _ = try? await postJSON("api/autoconnect", body: "{\"enabled\":\(enabled)}")
            await fetchStatus()
        }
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
        let pipe = Pipe(); p.standardOutput = pipe
        try? p.run(); p.waitUntilExit()
        let txt = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if txt.contains(extensionID) && txt.contains("[activated enabled]") {
            vcamActive = true
            vcamStateLabel = "Active · Select in FaceTime / Zoom / OBS"
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            self.vcamStateLabel = "Approve in System Settings -> Privacy & Security"
            self.showBanner(AppBanner(key: "vcam_approval", severity: .info, message: "Approve LunaBridge Camera in System Settings -> Privacy & Security.", actionLabel: nil, actionKind: nil), autoHideSeconds: 8)
        }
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
            self.showBanner(AppBanner(key: "vcam_err", severity: .warning, message: "Virtual Camera needs an activated paid Apple Developer Team profile.", actionLabel: nil, actionKind: nil), autoHideSeconds: 6)
        }
    }

    private func toast(_ msg: String) {
        toastMessage = msg
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if toastMessage == msg { toastMessage = nil }
        }
    }
}
