import SwiftUI

struct MenuBarPopoverView: View {
    @Bindable var store: CameraStore
    @Environment(\.openWindow) private var openWindow

    private var statusHeadline: String {
        if store.isConnected {
            let fpsStr = String(format: "%.1f FPS", store.displayFPS)
            let bat = store.status?.batteryPct ?? -1
            let chg = store.cameraCharging ? "⚡ " : ""
            return bat >= 0 ? "Live · \(fpsStr) · \(chg)\(bat)%" : (store.cameraCharging ? "Live · \(fpsStr) · ⚡ Charging" : "Live · \(fpsStr)")
        }
        if store.isNearby {
            return "Nearby · \(store.status?.nearbyName ?? "Luna Ultra")"
        }
        return store.daemonReachable ? "Standby" : "Starting daemon..."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(store.isConnected ? LunaTheme.Colors.live : (store.isNearby ? LunaTheme.Colors.accent : .secondary))
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Insta360 Luna Ultra")
                        .font(.headline)
                        .lineLimit(1)
                    Text(statusHeadline)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            Button {
                store.toggleConnection()
            } label: {
                Label(store.isConnected ? "Disconnect" : (store.isNearby ? "Connect Nearby" : "Wake & Connect"),
                      systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(LunaTheme.Colors.accent)
            .controlSize(.large)
            .disabled(store.isBusy)

            HStack(spacing: 8) {
                Button(store.status?.tracking == true ? "Tracking" : "Track", systemImage: "person.crop.rectangle") {
                    store.toggleTracking()
                }
                .buttonStyle(.bordered)
                .tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil)
                .disabled(!store.isConnected)

                Menu {
                    Button("AF-C Continuous") { store.setAfMode(3) }
                    Button("Showcase Close-Up") { store.setAfMode(6) }
                    Button("AF-S Single") { store.setAfMode(1) }
                    Divider()
                    Button("Snap Focus") { store.triggerRefocus() }
                } label: {
                    Label(store.afLabel(), systemImage: "viewfinder")
                }
                .menuStyle(.borderedButton)
                .disabled(!store.isConnected)

                Menu {
                    Button("4:3 · 960p") { store.setCrop("4:3") }
                    Button("16:9 · 720p") { store.setCrop("16:9") }
                    Button("1080p FHD") { store.setCrop("1080p") }
                    Button("1:1 Square") { store.setCrop("1:1") }
                    Button("9:16 Vertical") { store.setCrop("9:16") }
                } label: {
                    Text(store.cropMode).font(.caption.monospaced().bold())
                }
                .menuStyle(.borderedButton)
                .fixedSize()
            }

            if store.isConnected {
                Button("Sleep Camera to Charge", systemImage: "battery.100percent.bolt") {
                    store.sleepCameraToCharge()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            HStack {
                Button("Open Stage", systemImage: "macwindow") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "stage")
                }
                .buttonStyle(.borderless)
                Spacer()
                Button("Quit", role: .destructive) {
                    store.shutdown()
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: LunaTheme.Layout.popoverWidth)
        .onAppear { store.start() }
    }
}
