import AppKit
import SystemExtensions

final class HostAppDelegate: NSObject, NSApplicationDelegate, OSSystemExtensionRequestDelegate {
    private let extensionID: String = {
        let base = Bundle.main.bundleIdentifier ?? "com.lunabridge.daemon"
        return "\(base).camera"
    }()
    private let statusLabel = NSTextField(labelWithString: "Ready. Install or uninstall the LunaBridge CoreMediaIO Camera Extension.")
    private var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 190),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "LunaBridge Virtual Camera"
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

        if CommandLine.arguments.contains("--activate") {
            activateExt()
        }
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
