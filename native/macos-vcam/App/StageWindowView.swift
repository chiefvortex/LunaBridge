import SwiftUI
import AppKit

struct StageWindowView: View {
    @Bindable var store: CameraStore

    var body: some View {
        ZStack {
            LunaTheme.Colors.ground.ignoresSafeArea()

            if store.isConnected {
                MetalNV12View { nx, ny in
                    store.clickToTrack(nx: nx, ny: ny)
                }
                .ignoresSafeArea()
                trackingOverlay
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            } else {
                ContentUnavailableView {
                    Label("Insta360 Luna Ultra", systemImage: store.isNearby ? "video.badge.waveform" : "video.slash")
                } description: {
                    Text(store.isNearby
                        ? "Detected \(store.status?.nearbyName ?? "Luna Ultra") nearby via Bluetooth."
                        : "Turn on your Luna Ultra camera to stream wireless 30 FPS video.")
                } actions: {
                    Button(store.isNearby ? "Connect Nearby Camera" : "Wake & Connect Camera") {
                        store.toggleConnection()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LunaTheme.Colors.accent)
                    .controlSize(.large)
                    .disabled(store.isBusy)
                }
            }

            VStack {
                topStatusOverlay
                Spacer()
                floatingControlDock
            }
            .padding(16)

            if let toast = store.toastMessage {
                VStack {
                    Text(toast)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, 52)
            }
        }
        .frame(minWidth: LunaTheme.Layout.stageMinWidth, minHeight: LunaTheme.Layout.stageMinHeight)
        .inspector(isPresented: $store.showInspector) {
            inspectorPanel
                .inspectorColumnWidth(min: 260, ideal: 290, max: 340)
        }
        .onAppear { store.start() }
        .onChange(of: store.cropMode) { _, newCrop in
            store.applyCrop(newCrop)
        }
        .onChange(of: store.isPinnedOnTop) { _, pinned in
            for w in NSApp.windows where w.title == "LunaBridge" {
                w.level = pinned ? .floating : .normal
            }
        }
    }

    @ViewBuilder
    private var trackingOverlay: some View {
        if store.status?.tracking == true {
            GeometryReader { geo in
                let vw = max(Double(store.streamWidth), 1.0)
                let vh = max(Double(store.streamHeight), 1.0)
                let camAspect = vw / vh
                let viewAspect = Double(geo.size.width / max(geo.size.height, 1.0))
                let fittedW = camAspect > viewAspect ? Double(geo.size.width) : Double(geo.size.height) * camAspect
                let fittedH = camAspect > viewAspect ? Double(geo.size.width) / camAspect : Double(geo.size.height)
                let ox = (Double(geo.size.width) - fittedW) / 2.0
                let oy = (Double(geo.size.height) - fittedH) / 2.0

                if let box = store.status?.trackBox, box.w > 0.01, box.h > 0.01 {
                    let rx = ox + box.x * fittedW
                    let ry = oy + box.y * fittedH
                    let rw = box.w * fittedW
                    let rh = box.h * fittedH
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(LunaTheme.Colors.live, lineWidth: 2)
                        .background(RoundedRectangle(cornerRadius: 6).fill(LunaTheme.Colors.live.opacity(0.08)))
                        .frame(width: rw, height: rh)
                        .overlay(alignment: .topLeading) {
                            Text("TRACK")
                                .font(.caption2.monospaced().bold())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(LunaTheme.Colors.live)
                                .foregroundStyle(.black)
                                .offset(y: -18)
                        }
                        .position(x: rx + rw / 2.0, y: ry + rh / 2.0)
                }
            }
        }
    }

    private var topStatusOverlay: some View {
        HStack {
            HStack(spacing: 8) {
                Circle()
                    .fill(store.isConnected ? LunaTheme.Colors.live : (store.isNearby ? LunaTheme.Colors.accent : .secondary))
                    .frame(width: 8, height: 8)
                Text(store.isConnected
                    ? "LIVE · \(store.streamWidth)×\(store.streamHeight) · \(store.liveFPS) FPS"
                    : (store.isNearby ? "NEARBY" : "STANDBY"))
                    .font(.footnote.monospaced().bold())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer()

            HStack(spacing: 10) {
                if let bat = store.status?.batteryPct, bat >= 0 {
                    Label("\(bat)%", systemImage: "battery.75")
                        .font(.footnote.monospaced())
                }
                Text(store.vcamActive ? "VCam On" : "VCam Off")
                    .font(.footnote.monospaced())
                    .foregroundStyle(store.vcamActive ? LunaTheme.Colors.live : .secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
    }

    private var floatingControlDock: some View {
        HStack(spacing: 10) {
            Button(store.isConnected ? "Disconnect" : "Connect", systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal") {
                store.toggleConnection()
            }
            .buttonStyle(.borderedProminent)
            .tint(store.isConnected ? .secondary : LunaTheme.Colors.accent)
            .disabled(store.isBusy)

            Divider().frame(height: 18)

            Button("Center", systemImage: "scope") { store.centerGimbal() }
                .labelStyle(.iconOnly)
                .help("Center Gimbal")
                .disabled(!store.isConnected)

            Button("DeepTrack", systemImage: "person.crop.rectangle") { store.toggleTracking() }
                .labelStyle(.iconOnly)
                .tint(store.status?.tracking == true ? LunaTheme.Colors.accent : nil)
                .help("Toggle DeepTrack")
                .disabled(!store.isConnected)

            Button(store.isTele ? "Tele" : "Wide") {
                store.isTele.toggle()
                store.applyZoom()
            }
            .disabled(!store.isConnected)

            HStack(spacing: 4) {
                Slider(value: $store.zoomValue, in: 1.0...5.0, step: 0.1) { editing in
                    if !editing { store.applyZoom() }
                }
                .frame(width: 82)
                .disabled(!store.isConnected)
                .help("Live Zoom")
                Text(String(format: "%.1fx", store.zoomValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }

            Button(store.cropMode) {
                store.setCrop(store.cropMode == "16:9" ? "4:3" : "16:9")
            }
            .help("Switch 16:9 Fill vs 4:3 Native")

            Button("Record", systemImage: store.status?.recording == true ? "stop.circle.fill" : "record.circle") {
                store.toggleRecording()
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(store.status?.recording == true ? .red : LunaTheme.Colors.accent)
            .help("Start / Stop Camera Recording")
            .disabled(!store.isConnected)

            Divider().frame(height: 18)

            Button("Pin on Top", systemImage: store.isPinnedOnTop ? "pin.fill" : "pin") {
                store.isPinnedOnTop.toggle()
            }
            .labelStyle(.iconOnly)
            .tint(store.isPinnedOnTop ? LunaTheme.Colors.accent : nil)
            .help("Keep Preview Window Floating on Top")

            Button("Inspector", systemImage: "sidebar.right") {
                store.showInspector.toggle()
            }
            .labelStyle(.iconOnly)
            .help("Gimbal, Zoom, Exposure & Virtual Camera")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var inspectorPanel: some View {
        Form {
            Section("Virtual Camera") {
                LabeledContent("Status", value: store.vcamActive ? "Active" : "Needs Activation")
                Text(store.vcamStateLabel)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Activate") { store.activateVirtualCamera() }
                        .buttonStyle(.borderedProminent)
                        .tint(LunaTheme.Colors.accent)
                    Button("Remove") { store.deactivateVirtualCamera() }
                        .buttonStyle(.bordered)
                }
            }

            Section("Lens & Framing") {
                LabeledContent("Aspect Ratio") {
                    Picker("Aspect", selection: $store.cropMode) {
                        Text("16:9 Trim").tag("16:9")
                        Text("4:3 Native").tag("4:3")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                LabeledContent("Zoom") {
                    Slider(value: $store.zoomValue, in: 1.0...5.0, step: 0.1) { _ in store.applyZoom() }
                }
                Button("Save 15s Replay Clip", systemImage: "clock.arrow.circlepath") {
                    store.saveReplay()
                }
            }

            Section("Gimbal") {
                HStack {
                    Button("Left", systemImage: "arrow.left") { store.nudgeGimbal(lr: -20, ud: 0) }
                    Button("Up", systemImage: "arrow.up") { store.nudgeGimbal(lr: 0, ud: 20) }
                    Button("Down", systemImage: "arrow.down") { store.nudgeGimbal(lr: 0, ud: -20) }
                    Button("Right", systemImage: "arrow.right") { store.nudgeGimbal(lr: 20, ud: 0) }
                }
                .labelStyle(.iconOnly)
                Button("Center Gimbal", systemImage: "scope") { store.centerGimbal() }
            }

            Section("Exposure") {
                LabeledContent("EV Bias") {
                    Slider(value: $store.evValue, in: -2.0...2.0, step: 0.5) { _ in store.applyImage() }
                }
                LabeledContent("White Balance") {
                    Slider(value: $store.wbKelvin, in: 2500...7500, step: 100) { _ in store.applyImage() }
                }
            }
        }
        .formStyle(.grouped)
    }
}
