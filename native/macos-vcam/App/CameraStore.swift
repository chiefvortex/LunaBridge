import Foundation
import Observation
import AppKit
import SystemExtensions

struct TrackBox: Decodable, Equatable { let x: Double, y: Double, w: Double, h: Double }
struct CameraStatus: Decodable {
    let ok: Bool, connected: Bool, nearby: Bool, nearbyName: String, nearbyAddr: String
    let autoConnect: Bool?, armedWaiting: Bool?, lastError: String?, cameraIp: String?, cropMode: String
    let batteryPct: Int, batteryCharging: Bool?, remoteBatteryPct: Int?, remoteCharging: Bool?, remoteConnected: Bool?
    let tempC: Int, recording: Bool, framesDecoded: Int, width: Int, height: Int, fps: Int
    let zoom: Double, isTele: Bool, aeMode: Int, iso: Int?, shutter: Double?, wbKelvin: Int, ev: Double
    let colorMode: Int?, sharpness: Int?, afMode: Int?, metering: Int?, tracking: Bool, trackState: Int?, trackBox: TrackBox?
}
struct AppBanner: Equatable {
    enum Severity { case info, warning, error }
    enum ActionKind { case restartDaemon, reconnect, sleepToCharge, cancelArmedWait }
    let key: String, severity: Severity, message: String, actionLabel: String?, actionKind: ActionKind?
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
    var afMode = 3
    var metering = 1
    var wbAuto = true
    var wbKelvin = 5200.0
    var evValue = 0.0
    var isoValue = 400
    var shutterDenom = 60
    var cameraColorMode = 1
    var cameraSharpness = 1
    var trackAnchor = 4
    var grade: PictureGrade = .natural { didSet { if let d = try? JSONEncoder().encode(grade) { UserDefaults.standard.set(d, forKey: gradeStorageKey) } } }
    var toastMessage: String?
    var vcamStateLabel = "Virtual Camera: Not activated"
    var vcamActive = false
    var useStationMode = false
    var stationPassword = ""
    var isProvisioningStation = false
    var autoWakeNearby = false
    var stationSsid = "" { didSet { UserDefaults.standard.set(stationSsid, forKey: stationSsidKey) } }
    var stationIp = "" { didSet { UserDefaults.standard.set(stationIp, forKey: stationIpKey) } }

    var cameraCharging: Bool { status?.batteryCharging ?? false }
    var remoteCharging: Bool { status?.remoteCharging ?? false }
    var cameraBatteryText: String { formatBattery(status?.batteryPct ?? -1, charging: cameraCharging) }
    var remoteBatteryText: String { formatBattery(status?.remoteBatteryPct ?? -1, charging: remoteCharging) }
    var isConnected: Bool { status?.connected ?? false }
    var isNearby: Bool { status?.nearby ?? false }
    var liveFPS: Int { status?.fps ?? 0 }
    var displayFPS: Double { isConnected ? (renderedFPS > 0.5 ? renderedFPS : Double(liveFPS)) : 0 }
    var lightingLocked: Bool { aeMode == 3 && !wbAuto }
    var activeBanner: AppBanner? { transientBanner ?? healthBanner }
    var streamWidth: Int { (status?.width ?? 0) > 0 ? status!.width : (["1080p": 1920, "1:1": 960, "9:16": 720][cropMode] ?? 1280) }
    var streamHeight: Int { (status?.height ?? 0) > 0 ? status!.height : (["16:9": 720, "1080p": 1080, "1:1": 960, "9:16": 1280][cropMode] ?? 960) }

    private func formatBattery(_ pct: Int, charging: Bool) -> String { pct >= 0 ? (charging ? "\(pct)% · Charging" : "\(pct)%") : (charging ? "Charging" : "Unknown") }

    override init() {
        super.init()
        if let d = UserDefaults.standard.data(forKey: gradeStorageKey), let g = try? JSONDecoder().decode(PictureGrade.self, from: d) { grade = g }
        stationSsid = UserDefaults.standard.string(forKey: stationSsidKey) ?? ""
        stationIp = UserDefaults.standard.string(forKey: stationIpKey) ?? ""
    }

    func start() {
        guard pollTask == nil else { return }
        MjpegStreamServer.shared.startIfNeeded(); ensureDaemonRunning(); refreshExtensionState()
        if CommandLine.arguments.contains("--activate") && !vcamActive { activateVirtualCamera() }
        pollTask = Task { while !Task.isCancelled { await fetchStatus(); try? await Task.sleep(for: .milliseconds(750)) } }
    }
    func shutdown() {
        pollTask?.cancel(); pollTask = nil; editGraceTask?.cancel(); editGraceTask = nil
        if let proc = daemonProcess, proc.isRunning {
            proc.terminate()
        }
    }
    func beginEditingControls() { editGraceTask?.cancel(); isEditingControls = true }
    func endEditingControls() {
        editGraceTask?.cancel()
        editGraceTask = Task { try? await Task.sleep(for: .milliseconds(1200)); if !Task.isCancelled { isEditingControls = false } }
    }
    func restartDaemon() { dismissedKeys.remove("daemon_offline"); offlinePolls = 0; daemonProcess?.terminate(); daemonProcess = nil; ensureDaemonRunning() }

    private func ensureDaemonRunning() {
        Task {
            if let (_, r) = try? await URLSession.shared.data(from: baseURL.appendingPathComponent("api/status")), (r as? HTTPURLResponse)?.statusCode == 200 { return }
            guard let binURL = resolveHelperBinary("lunabridge-daemon") else { vcamStateLabel = "Daemon binary not bundled"; return }
            let p = Process(); p.executableURL = binURL; p.currentDirectoryURL = binURL.deletingLastPathComponent()
            let replayDir = (FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent("LunaBridge", isDirectory: true)
            try? FileManager.default.createDirectory(at: replayDir, withIntermediateDirectories: true)
            var args = ["--crop", "4:3", "--http-port", "8421", "--decoder=auto", "--shm", "LunaBridgeFrames", "--replay-dir", replayDir.path]
            if let ble = resolveHelperBinary("luna-ble-macos") { args += ["--ble-helper", ble.path] }
            p.arguments = args; var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binURL.deletingLastPathComponent().path):\(env["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"):/usr/sbin:/sbin:/opt/homebrew/bin"
            p.environment = env; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            do { try p.run(); daemonProcess = p } catch {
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
        if isBusy || isProvisioningStation { offlinePolls = 0; return }
        do {
            let (data, resp) = try await URLSession.shared.data(from: baseURL.appendingPathComponent("api/status"))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { markOffline(); return }
            let st = try JSONDecoder().decode(CameraStatus.self, from: data)
            daemonReachable = true; offlinePolls = 0; dismissedKeys.remove("daemon_offline"); status = st
            if st.connected && transientBanner?.key == "connect_failed" { transientBanner = nil }
            if !st.connected || st.fps == 0 { renderedFPS = 0 }
            if !isBusy && !isEditingControls { syncControls(from: st) }
            stallPolls = (st.connected && st.fps == 0) ? stallPolls + 1 : 0
            if stallPolls == 0 { dismissedKeys.remove("stream_stalled") }
            evaluateHealth(st)
        } catch { markOffline() }
    }

    private func syncControls(from st: CameraStatus) {
        cropMode = st.cropMode; zoomValue = min(max(st.zoom, 1.0), 5.0); isTele = st.isTele; aeMode = st.aeMode
        if st.wbKelvin >= 2500 && st.wbKelvin <= 7500 { wbAuto = false; wbKelvin = Double(st.wbKelvin) } else if st.wbKelvin == 0 { wbAuto = true }
        evValue = min(max(st.ev, -2.0), 2.0)
        if let iso = st.iso, iso > 0 { isoValue = iso }
        if let shut = st.shutter, shut > 0.0005 { shutterDenom = min(max(Int((1.0 / shut).rounded()), 30), 500) }
        if let cm = st.colorMode, [1, 2, 5].contains(cm) { cameraColorMode = cm }
        if let sh = st.sharpness, (0...2).contains(sh) { cameraSharpness = sh }
        if let af = st.afMode, [1, 3, 6].contains(af) { afMode = af }
        if let met = st.metering, (0...1).contains(met) { metering = met }
        if let ac = st.autoConnect { autoWakeNearby = ac }
        if !isProvisioningStation, let ip = st.cameraIp, !ip.isEmpty, ip != "192.168.42.1" { useStationMode = true; stationIp = ip }
    }

    private func markOffline() {
        daemonReachable = false; renderedFPS = 0; offlinePolls += 1
        if offlinePolls >= 4 && !dismissedKeys.contains("daemon_offline") {
            healthBanner = AppBanner(key: "daemon_offline", severity: .error, message: "Bridge daemon is offline.", actionLabel: "Restart", actionKind: .restartDaemon)
        }
    }

    private func evaluateHealth(_ st: CameraStatus) {
        let camChg = st.batteryCharging == true, remChg = st.remoteCharging == true, bleErr = st.lastError ?? ""
        let next: AppBanner? =
            bleErr.contains("bluetooth_3") ? AppBanner(key: "ble_unauthorized", severity: .error, message: "macOS blocked Bluetooth for LunaBridge. Enable LunaBridge in System Settings -> Privacy & Security -> Bluetooth.", actionLabel: "Retry", actionKind: .reconnect) :
            bleErr.contains("bluetooth_4") ? AppBanner(key: "ble_powered_off", severity: .warning, message: "Mac Bluetooth is turned off. Turn on Bluetooth so LunaBridge can wake Luna Ultra.", actionLabel: nil, actionKind: nil) :
            (!st.connected && st.armedWaiting == true) ? AppBanner(key: "armed_waiting", severity: .info, message: "Waiting for Luna Ultra... Tap the camera screen or power button once to wake it and LunaBridge will connect automatically.", actionLabel: "Cancel", actionKind: .cancelArmedWait) :
            (st.connected && stallPolls >= 5) ? AppBanner(key: "stream_stalled", severity: .warning, message: "Video paused. Check camera Wi-Fi link.", actionLabel: "Reconnect", actionKind: .reconnect) :
            (remChg && !camChg) ? AppBanner(key: "remote_only_charging", severity: .warning, message: "Only Remote Pod is charging. Dock camera firmly into pod or plug USB-C into the camera body.", actionLabel: st.connected ? "Sleep Camera" : nil, actionKind: st.connected ? .sleepToCharge : nil) :
            (st.connected && st.tempC >= 55) ? AppBanner(key: "high_temp_\(st.tempC / 5)", severity: .warning, message: "Camera warm (\(st.tempC)°C).", actionLabel: nil, actionKind: nil) :
            (st.batteryPct >= 0 && st.batteryPct <= 15 && !camChg) ? AppBanner(key: "low_bat_\(st.batteryPct <= 5 ? 1 : 2)", severity: .warning, message: "Camera body battery low (\(st.batteryPct)%). Sleep camera so it can charge.", actionLabel: st.connected ? "Sleep to Charge" : nil, actionKind: st.connected ? .sleepToCharge : nil) :
            nil
        healthBanner = (next != nil && !dismissedKeys.contains(next!.key)) ? next : nil
    }

    private func showBanner(_ banner: AppBanner, autoHideSeconds: Double? = nil) {
        transientBanner = banner
        if let secs = autoHideSeconds { Task { try? await Task.sleep(for: .seconds(secs)); if transientBanner?.key == banner.key { transientBanner = nil } } }
    }
    func dismissBanner() {
        if let tb = transientBanner { transientBanner = nil; dismissedKeys.insert(tb.key); return }
        if let hb = healthBanner { dismissedKeys.insert(hb.key); healthBanner = nil }
    }
    func performBannerAction(_ kind: AppBanner.ActionKind) {
        switch kind {
        case .restartDaemon: restartDaemon(); case .reconnect: toggleConnection()
        case .sleepToCharge: sleepCameraToCharge(); case .cancelArmedWait: postAndRefresh("api/disconnect")
        }
    }

    private var trimWindow: (cx: Double, cy: Double, vw: Double, vh: Double) {
        let targetAspect = Double(max(streamWidth, 1)) / Double(max(streamHeight, 1)), sensorAspect = 4.0 / 3.0
        if targetAspect > sensorAspect + 0.01 { let vh = sensorAspect / targetAspect; return (0.0, (1.0 - vh) * 0.5, 1.0, vh) }
        if targetAspect < sensorAspect - 0.01 { let vw = targetAspect / sensorAspect; return ((1.0 - vw) * 0.5, 0.0, vw, 1.0) }
        return (0.0, 0.0, 1.0, 1.0)
    }
    func displayRectFromSensor(box: TrackBox) -> CGRect? {
        let t = trimWindow, dx = (box.x - t.cx) / t.vw, dy = (box.y - t.cy) / t.vh, dw = box.w / t.vw, dh = box.h / t.vh
        let c = CGRect(x: grade.mirrorHorizontal ? (1.0 - dx - dw) : dx, y: dy, width: dw, height: dh).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return c.isNull || c.width < 0.01 || c.height < 0.01 ? nil : c
    }

    @discardableResult
    private func postJSON(_ path: String, body: String = "{}") async throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"; req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = Data(body.utf8)
        return try await URLSession.shared.data(for: req).0
    }
    private func postAndRefresh(_ path: String, body: String = "{}") { Task { _ = try? await postJSON(path, body: body); await fetchStatus() } }
    private func updateImageControl(_ mutate: () -> Void) { beginEditingControls(); mutate(); applyImage(); endEditingControls() }

    func toggleConnection() {
        Task {
            isBusy = true; defer { isBusy = false }
            if isConnected { _ = try? await postJSON("api/disconnect"); await fetchStatus(); return }
            transientBanner = nil
            let data = try? await postJSON("api/connect"); await fetchStatus()
            let parsed = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let nowConn = (parsed?["connected"] as? Bool) ?? isConnected, armedNow = (parsed?["armedWaiting"] as? Bool) ?? (status?.armedWaiting == true)
            if !nowConn && !armedNow {
                let bat = status?.batteryPct ?? -1, err = status?.lastError ?? ""
                let (sev, msg, act): (AppBanner.Severity, String, String) =
                    err.contains("bluetooth_3") ? (.error, "Allow LunaBridge in System Settings -> Privacy & Security -> Bluetooth, then click Connect.", "Retry") :
                    err.contains("approval_required") ? (.info, "Tap the green checkmark on the Luna Ultra screen to approve pairing, then click Connect.", "Connect") :
                    (status?.remoteCharging == true && status?.batteryCharging != true) ? (.warning, "Remote Pod is charged, but Camera Body is not charging or low. Plug USB-C directly into the camera body.", "Retry") :
                    (bat >= 0 && bat <= 5 && status?.batteryCharging != true) ? (.warning, "Camera Body battery depleted (\(bat)%). Charge the camera body directly via USB-C.", "Retry") :
                    (.warning, "Luna Ultra not ready. Ensure camera body is charged and awake.", "Retry")
                showBanner(AppBanner(key: "connect_failed", severity: sev, message: msg, actionLabel: act, actionKind: .reconnect))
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

    func setCrop(_ mode: String) { cropMode = mode; applyCrop(mode) }
    func applyCrop(_ mode: String) { guard status?.cropMode != mode else { return }; Task { isBusy = true; defer { isBusy = false }; _ = try? await postJSON("api/crop", body: "{\"mode\":\"\(mode)\"}"); await fetchStatus() } }
    func applyZoom() { let z = min(max(zoomValue, 1.0), 5.0), tele = isTele; Task { _ = try? await postJSON("api/zoom", body: "{\"zoom\":\(z),\"isTele\":\(tele)}") } }
    func toggleTracking() { postAndRefresh("api/tracking/toggle") }
    func applyTrackAnchor(_ anchor: Int) { trackAnchor = min(max(anchor, 0), 8); postAndRefresh("api/tracking", body: "{\"enabled\":true,\"anchor\":\(trackAnchor)}") }
    func clickToTrack(nx: Double, ny: Double) { let t = trimWindow; postAndRefresh("api/tracking", body: "{\"enabled\":true,\"clickX\":\(min(max(t.cx + nx * t.vw, 0.0), 1.0)),\"clickY\":\(min(max(t.cy + ny * t.vh, 0.0), 1.0))}") }
    func toggleRecording() { postAndRefresh("api/record", body: "{\"active\":\(!(status?.recording ?? false))}") }
    func saveReplay() {
        Task {
            if let d = try? await postJSON("api/replay/save", body: "{\"seconds\":15}"), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let saved = obj["saved"] as? Bool {
                toast(saved ? "Saved 15s HEVC clip" : "No replay buffer frames yet")
            }
        }
    }

    func setAfMode(_ mode: Int) { setAfAndMetering(af: mode, met: metering) }
    func setMetering(_ mode: Int) { setAfAndMetering(af: afMode, met: mode) }
    private func setAfAndMetering(af: Int, met: Int) {
        beginEditingControls(); afMode = af; metering = met
        Task { _ = try? await postJSON("api/af", body: "{\"afMode\":\(af),\"metering\":\(met)}"); await fetchStatus(); endEditingControls() }
    }
    func setIsTele(_ tele: Bool) { beginEditingControls(); isTele = tele; applyZoom(); endEditingControls() }
    func setIsoValue(_ iso: Int) { updateImageControl { isoValue = iso } }
    func setShutterDenom(_ denom: Int) { updateImageControl { shutterDenom = denom } }
    func setWbAuto(_ auto: Bool) { updateImageControl { wbAuto = auto } }
    func setCameraColorMode(_ mode: Int) { updateImageControl { cameraColorMode = mode } }
    func setCameraSharpness(_ level: Int) { updateImageControl { cameraSharpness = level } }

    func triggerRefocus(hard: Bool = false) {
        beginEditingControls(); afMode = 3; metering = 1
        Task {
            _ = try? await postJSON("api/refocus", body: "{\"restartLive\":\(hard)}"); try? await Task.sleep(for: .milliseconds(hard ? 600 : 250))
            await fetchStatus(); endEditingControls(); toast(hard ? "Reset 3A & Autofocus (AF-C)" : "Snap Refocus Sent (AF-C)")
        }
    }
    func afLabel(_ mode: Int? = nil) -> String { switch mode ?? afMode { case 1: return "AF-S"; case 6: return "Showcase"; default: return "AF-C" } }
    func setLightingLocked(_ locked: Bool) {
        updateImageControl {
            if locked { aeMode = 3; wbAuto = false; grade.smoothLighting = false; toast("Fixed Lighting Locked") }
            else { aeMode = 0; wbAuto = true; evValue = 0.0; toast("Auto Exposure Enabled") }
        }
    }
    func applyPresetGrade(_ preset: PictureGrade) { var next = preset; next.mirrorHorizontal = grade.mirrorHorizontal; grade = next }
    func applyImage() {
        let wb = wbAuto ? 0 : Int(min(max(wbKelvin, 2500), 7500)), ev = min(max(evValue, -2.0), 2.0)
        let iso = (aeMode == 3) ? isoValue : 0, shut = (aeMode == 3) ? (1.0 / Double(max(shutterDenom, 1))) : 0.0
        Task { _ = try? await postJSON("api/image", body: "{\"aeMode\":\(aeMode),\"iso\":\(iso),\"shutter\":\(shut),\"wbKelvin\":\(wb),\"ev\":\(ev),\"colorMode\":\(cameraColorMode),\"sharpness\":\(cameraSharpness),\"afMode\":\(afMode),\"metering\":\(metering)}") }
    }

    func setNetworkMode(station: Bool) { useStationMode = station; if station { if stationSsid.isEmpty { fillCurrentMacWifi() } } else { switchToDirectAp(resetBle: false) } }
    func fillCurrentMacWifi() {
        Task {
            guard let (d, r) = try? await URLSession.shared.data(from: baseURL.appendingPathComponent("api/wifi/current")), (r as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let ssid = obj["ssid"] as? String, !ssid.isEmpty else { return }
            stationSsid = ssid
        }
    }
    private func runStation(_ dict: [String: String], preToast: String? = nil, handle: @escaping @MainActor (Data?) -> Void) {
        guard let pd = try? JSONSerialization.data(withJSONObject: dict), let body = String(data: pd, encoding: .utf8) else { return }
        Task { isProvisioningStation = true; defer { isProvisioningStation = false }; if let preToast { toast(preToast) }; let d = try? await postJSON("api/station", body: body); await fetchStatus(); handle(d) }
    }
    func provisionStationOverBle() {
        let ssid = stationSsid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else { toast("Enter your Wi-Fi SSID first"); return }
        runStation(["mode": "sta", "ssid": ssid, "password": stationPassword, "ip": stationIp.trimmingCharacters(in: .whitespacesAndNewlines)], preToast: "Moving Luna Ultra to \(ssid) via BLE...") { data in
            guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { self.toast("Station provisioning failed"); return }
            if (obj["ok"] as? Bool) == true { if let ip = obj["cameraIp"] as? String, !ip.isEmpty { self.stationIp = ip }; self.toast("Camera on LAN (\(self.stationIp))") }
            else { self.toast(((obj["needsApproval"] as? Bool) == true) ? "Approve pairing on camera screen" : "Station join error: \((obj["error"] as? String) ?? "failed")") }
        }
    }
    func connectStationIp() {
        let ip = stationIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { toast("Enter camera LAN IP or join via BLE"); return }
        runStation(["mode": "sta", "ip": ip]) { _ in self.toast(self.isConnected ? "Connected to \(ip)" : "Saved LAN IP \(ip)") }
    }
    func switchToDirectAp(resetBle: Bool) { Task { _ = try? await postJSON("api/station", body: "{\"mode\":\"ap\",\"resetBle\":\(resetBle)}"); await fetchStatus(); toast("Direct Camera AP (192.168.42.1)") } }
    func sleepCameraToCharge() { Task { isBusy = true; defer { isBusy = false }; autoWakeNearby = false; _ = try? await postJSON("api/sleep"); await fetchStatus(); toast("Camera Wi-Fi closed for charging") } }
    func setAutoWakeNearby(_ enabled: Bool) { autoWakeNearby = enabled; postAndRefresh("api/autoconnect", body: "{\"enabled\":\(enabled)}") }

    private func submitExtension(_ req: OSSystemExtensionRequest, status: String) { vcamStateLabel = status; req.delegate = self; OSSystemExtensionManager.shared.submitRequest(req) }
    func activateVirtualCamera() { submitExtension(.activationRequest(forExtensionWithIdentifier: extensionID, queue: .main), status: "Activating camera extension...") }
    func deactivateVirtualCamera() { submitExtension(.deactivationRequest(forExtensionWithIdentifier: extensionID, queue: .main), status: "Removing camera extension...") }
    func refreshExtensionState() {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/systemextensionsctl"); p.arguments = ["list"]
        let pipe = Pipe(); p.standardOutput = pipe; try? p.run(); p.waitUntilExit()
        let txt = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if txt.contains(extensionID) && txt.contains("[activated enabled]") { vcamActive = true; vcamStateLabel = "Active · Select in FaceTime / Zoom / OBS" }
        else if txt.contains(extensionID) && txt.contains("[activated waiting for user]") { vcamActive = false; vcamStateLabel = "Enable in System Settings -> Camera Extensions" }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) { Task { @MainActor in vcamStateLabel = "Approve in System Settings -> Privacy & Security"; showBanner(AppBanner(key: "vcam_approval", severity: .info, message: "Approve LunaBridge Camera in System Settings -> Privacy & Security.", actionLabel: nil, actionKind: nil), autoHideSeconds: 8) } }
    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) { Task { @MainActor in vcamActive = true; vcamStateLabel = result == .willCompleteAfterReboot ? "Restart macOS to complete" : "Active · FaceTime / Zoom / OBS ready" } }
    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) { Task { @MainActor in vcamActive = false; vcamStateLabel = error.localizedDescription; showBanner(AppBanner(key: "vcam_err", severity: .warning, message: "Virtual Camera needs an activated paid Apple Developer Team profile.", actionLabel: nil, actionKind: nil), autoHideSeconds: 6) } }
    private func toast(_ msg: String) { toastMessage = msg; Task { try? await Task.sleep(for: .seconds(2.2)); if toastMessage == msg { toastMessage = nil } } }
}
