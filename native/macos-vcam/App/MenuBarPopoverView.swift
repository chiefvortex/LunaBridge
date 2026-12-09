import SwiftUI

struct MenuBarPopoverView: View {
    @Bindable var store: CameraStore
    @Environment(\.openWindow) private var openWindow

    private var statusHeadline: String {
        if store.isConnected {
            let bat = store.status?.batteryPct ?? -1
            return bat >= 0 ? "Live · \(store.liveFPS) FPS · \(bat)%" : "Live · \(store.liveFPS) FPS"
        }
        if store.isNearby {
            return "Nearby · \(store.status?.nearbyName ?? "Luna Ultra")"
        }
        return store.daemonReachable ? "Standby" : "Starting daemon..."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Circle()
                    .fill(store.isConnected ? LunaTheme.Colors.live : (store.isNearby ? LunaTheme.Colors.accent : .secondary))
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Insta360 Luna Ultra")
                        .font(.headline)
                        .lineLimit(1)
                    Text(statusHeadline)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            Button {
                store.toggleConnection()
            } label: {
                Label(store.isConnected ? "Disconnect Camera" : (store.isNearby ? "Connect Nearby Camera" : "Connect Camera"), systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(LunaTheme.Colors.accent)
            .controlSize(.large)
            .disabled(store.isBusy)

            HStack(spacing: 8) {
                Button("Center", systemImage: "scope") { store.centerGimbal() }
                    .buttonStyle(.bordered)
                    .disabled(!store.isConnected)
                Button(store.status?.tracking == true ? "Tracking" : "Track", systemImage: "person.crop.rectangle") { store.toggleTracking() }
                    .buttonStyle(.bordered)
                    .tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil)
                    .disabled(!store.isConnected)
                Menu {
                    Button("4:3 · 960p Native") { store.setCrop("4:3") }
                    Button("16:9 · 720p HD") { store.setCrop("16:9") }
                    Button("16:9 · 1080p FHD") { store.setCrop("1080p") }
                    Button("1:1 · Square") { store.setCrop("1:1") }
                    Button("9:16 · Vertical") { store.setCrop("9:16") }
                } label: {
                    Label(store.cropMode, systemImage: "aspectratio")
                }
                .menuStyle(.borderedButton)
                .fixedSize()
            }
            .labelStyle(.titleAndIcon)

            HStack(spacing: 8) {
                Button(store.lightingLocked ? "Fixed Light" : "Auto Light", systemImage: store.lightingLocked ? "lock.fill" : "sparkles") {
                    store.setLightingLocked(!store.lightingLocked)
                }
                .buttonStyle(.bordered)
                .tint(store.lightingLocked ? LunaTheme.Colors.accent : nil)
                .disabled(!store.isConnected)

                Button(store.grade.mirrorHorizontal ? "Mirrored" : "Mirror", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                    store.grade.mirrorHorizontal.toggle()
                }
                .buttonStyle(.bordered)
                .tint(store.grade.mirrorHorizontal ? LunaTheme.Colors.accent : nil)
            }

            if !store.vcamActive {
                Button {
                    store.activateVirtualCamera()
                } label: {
                    Label("Enable macOS Virtual Camera", systemImage: "video.badge.checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Label(store.vcamStateLabel, systemImage: "checkmark.seal.fill")
                    .font(.footnote)
                    .foregroundStyle(LunaTheme.Colors.live)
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
