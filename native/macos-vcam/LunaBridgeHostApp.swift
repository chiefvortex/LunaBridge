import AppKit
import SystemExtensions

final class HostAppDelegate: NSObject, NSApplicationDelegate, OSSystemExtensionRequestDelegate {
    private let extensionID: String = {
        let base = Bundle.main.bundleIdentifier ?? "com.lunabridge.daemon"
        return "\(base).camera"
    }()
    private let daemonURL = URL(string: "http://127.0.0.1:8421")!
    private let statusLabel = NSTextField(labelWithString: "Ready. Install or uninstall the LunaBridge CoreMediaIO Camera Extension.")
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private var menuStateItem: NSMenuItem!
    private var connectMenuItem: NSMenuItem!
    private var pollTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()
        setupSettingsWindow()

        if CommandLine.arguments.contains("--activate") {
            activateExt()
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshDaemonStatus()
        }
        refreshDaemonStatus()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon(connected: false, nearby: false)

        let menu = NSMenu()
        menuStateItem = NSMenuItem(title: "Luna Ultra: Checking daemon...", action: nil, keyEquivalent: "")
        menu.addItem(menuStateItem)
        menu.addItem(.separator())

        connectMenuItem = NSMenuItem(title: "Connect Luna Ultra", action: #selector(connectCamera), keyEquivalent: "")
        connectMenuItem.target = self
        menu.addItem(connectMenuItem)

        let discItem = NSMenuItem(title: "Disconnect", action: #selector(disconnectCamera), keyEquivalent: "")
        discItem.target = self
        menu.addItem(discItem)

        let centerItem = NSMenuItem(title: "Center Gimbal", action: #selector(centerGimbal), keyEquivalent: "")
        centerItem.target = self
        menu.addItem(centerItem)

        menu.addItem(.separator())

        let cockpitItem = NSMenuItem(title: "Open Cockpit", action: #selector(openCockpit), keyEquivalent: "")
        cockpitItem.target = self
        menu.addItem(cockpitItem)

        let settingsItem = NSMenuItem(title: "Virtual Camera Settings...", action: #selector(showSettingsWindow), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func setupSettingsWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 190),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "LunaBridge Virtual Camera"
        window.isReleasedWhenClosed = false
        window.center()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

        let title = NSTextField(labelWithString: "LunaBridge macOS Camera Extension")
        title.font = .boldSystemFont(ofSize: 14)

        let idLabel = NSTextField(labelWithString: "Extension ID: \(extensionID)")
        idLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        idLabel.textColor = .secondaryLabelColor

        let installBtn = NSButton(title: "Activate Camera Extension", target: self, action: #selector(activateExt))
        let removeBtn = NSButton(title: "Deactivate", target: self, action: #selector(deactivateExt))
        let btnRow = NSStackView(views: [installBtn, removeBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 12

        statusLabel.lineBreakMode = .byWordWrapping
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(idLabel)
        stack.addArrangedSubview(btnRow)
        stack.addArrangedSubview(statusLabel)

        window.contentView = stack
        window.makeKeyAndOrderFront(nil)
    }

    private func updateStatusIcon(connected: Bool, nearby: Bool) {
        guard let btn = statusItem.button else { return }
        let symbol = connected ? "video.fill" : (nearby ? "video.badge.waveform" : "video")
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "LunaBridge") {
            img.isTemplate = true
            btn.image = img
        } else {
            btn.title = connected ? "Luna" : "Luna~"
        }
    }

    private func refreshDaemonStatus() {
        let url = daemonURL.appendingPathComponent("api/status")
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.menuStateItem.title = "Luna Ultra: Daemon offline"
                    self.updateStatusIcon(connected: false, nearby: false)
                    return
                }
                let connected = (obj["connected"] as? Bool) ?? false
                let nearby = (obj["nearby"] as? Bool) ?? false
                let nearbyName = (obj["nearbyName"] as? String) ?? "Insta360 Luna Ultra"
                let fps = (obj["fps"] as? Int) ?? 0
                if connected {
                    self.menuStateItem.title = "Luna Ultra: Live (\(fps) FPS)"
                    self.connectMenuItem.title = "Connected"
                } else if nearby {
                    self.menuStateItem.title = "Luna Ultra: Nearby (\(nearbyName))"
                    self.connectMenuItem.title = "Connect Luna Ultra"
                } else {
                    self.menuStateItem.title = "Luna Ultra: Standby"
                    self.connectMenuItem.title = "Connect Luna Ultra"
                }
                self.updateStatusIcon(connected: connected, nearby: nearby)
            }
        }.resume()
    }

    private func postAction(_ path: String, body: String = "{}") {
        var req = URLRequest(url: daemonURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.data(using: .utf8)
        URLSession.shared.dataTask(with: req) { [weak self] _, _, _ in
            DispatchQueue.main.async {
                self?.refreshDaemonStatus()
            }
        }.resume()
    }

    @objc func connectCamera() { postAction("api/connect") }
    @objc func disconnectCamera() { postAction("api/disconnect") }
    @objc func centerGimbal() { postAction("api/gimbal", body: "{\"action\":\"center\"}") }
    @objc func openCockpit() { NSWorkspace.shared.open(daemonURL) }
    @objc func showSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc func activateExt() {
        statusLabel.stringValue = "Requesting system extension activation..."
        let req = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    @objc func deactivateExt() {
        statusLabel.stringValue = "Requesting system extension deactivation..."
        let req = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        statusLabel.stringValue = "Approve the Camera Extension in System Settings > Privacy & Security."
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        statusLabel.stringValue = result == .willCompleteAfterReboot
            ? "Completed (reboot may be required)."
            : "Camera extension active. OBS/Zoom/Meet can now select LunaBridge Virtual Camera."
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        statusLabel.stringValue = "Failed: \(error.localizedDescription)"
    }
}

@main
enum LunaBridgeHostMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = HostAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        app.run()
    }
}
