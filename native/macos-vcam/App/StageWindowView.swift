import SwiftUI
import AppKit

private enum InspectorTab: String, CaseIterable { case look = "Look", camera = "Camera", rig = "Rig" }

private struct WindowAccessor: NSViewRepresentable {
    @Binding var window: NSWindow?
    func makeNSView(context: Context) -> NSView { let v = NSView(); DispatchQueue.main.async { self.window = v.window }; return v }
    func updateNSView(_ v: NSView, context: Context) { if let w = v.window, w !== window { DispatchQueue.main.async { self.window = w } } }
}

struct StageWindowView: View {
    @Bindable var store: CameraStore
    @State private var hostWindow: NSWindow?
    @State private var inspectorTab: InspectorTab = .look
    @State private var showAnchorPopover = false
    @State private var showZoomPopover = false
    @State private var showSpecDetail = false
    @State private var isHoveringStage = true
    @State private var hudVisible = true
    @State private var hudFadeTask: Task<Void, Never>?

    private let resolutions: [(id: String, short: String, label: String)] = [
        ("4:3", "4:3", "4:3 · 1280×960 Native"), ("16:9", "16:9", "16:9 · 1280×720 HD"),
        ("1080p", "1080p", "16:9 · 1920×1080 FHD"), ("1:1", "1:1", "1:1 · 960×960 Square"), ("9:16", "9:16", "9:16 · 720×1280 Vertical")
    ]
    private var keepHudVisible: Bool { !store.isConnected || store.showInspector || showAnchorPopover || showZoomPopover || store.activeBanner != nil || isHoveringStage }

    var body: some View {
        HStack(spacing: 0) {
            stageCanvas.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            if store.showInspector {
                inspectorPanel.frame(width: 284).background(LunaTheme.Colors.surface)
                    .overlay(alignment: .leading) { Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1) }
            }
        }
        .background(LunaTheme.Colors.ground.ignoresSafeArea()).background(WindowAccessor(window: $hostWindow))
        .frame(minWidth: LunaTheme.Layout.stageMinWidth, minHeight: LunaTheme.Layout.stageMinHeight)
        .onAppear { store.start(); bumpHudFadeTimer(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { resizeWindowForAspect(animate: false) } }
        .onChange(of: store.cropMode) { _, newCrop in store.applyCrop(newCrop); resizeWindowForAspect(animate: true) }
        .onChange(of: store.streamWidth) { _, _ in resizeWindowForAspect(animate: true) }
        .onChange(of: store.streamHeight) { _, _ in resizeWindowForAspect(animate: true) }
        .onChange(of: store.showInspector) { _, _ in resizeWindowForAspect(animate: true) }
    }

    private var stageCanvas: some View {
        ZStack {
            LunaTheme.Colors.ground
            if store.isConnected {
                MetalNV12View(grade: store.grade, onTapNormalized: { store.clickToTrack(nx: $0, ny: $1) }, onRenderedFPS: { store.renderedFPS = $0 })
                trackingOverlay.allowsHitTesting(false)
            } else {
                ContentUnavailableView {
                    Label("Insta360 Luna Ultra", systemImage: store.isNearby ? "video.badge.waveform" : "video.slash")
                } description: {
                    Text(store.isNearby ? "Detected \(store.status?.nearbyName ?? "Luna Ultra") nearby via Bluetooth." : "Turn on your Luna Ultra camera to stream wireless video.").lineLimit(2)
                } actions: {
                    Button(store.isNearby ? "Connect Nearby Camera" : "Wake & Connect Camera") { store.toggleConnection() }
                        .buttonStyle(.borderedProminent).tint(LunaTheme.Colors.accent).controlSize(.large).disabled(store.isBusy)
                }
            }
            VStack(spacing: 10) {
                topStatusOverlay.padding(.top, 24).opacity(hudVisible || keepHudVisible ? 1 : 0)
                if let banner = store.activeBanner { notificationBanner(banner) }
                Spacer()
                floatingControlDock.opacity(hudVisible || keepHudVisible ? 1 : 0)
            }
            .padding(.horizontal, 14).padding(.bottom, 14)
            .animation(.easeInOut(duration: 0.2), value: hudVisible).animation(.easeOut(duration: 0.2), value: store.activeBanner)
            if let toast = store.toastMessage {
                VStack { Text(toast).font(.callout.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 8).background(.ultraThinMaterial, in: Capsule()); Spacer() }
                    .padding(.top, store.activeBanner == nil ? 76 : 118)
            }
        }
        .onContinuousHover { isHoveringStage = ($0 != .ended); bumpHudFadeTimer() }
    }

    private func bumpHudFadeTimer() {
        hudVisible = true; hudFadeTask?.cancel()
        hudFadeTask = Task { @MainActor in try? await Task.sleep(for: .seconds(2.8)); if !Task.isCancelled && !keepHudVisible { hudVisible = false } }
    }

    private func resizeWindowForAspect(animate: Bool) {
        guard let window = hostWindow ?? NSApp.windows.first(where: { $0.isVisible && !$0.className.contains("StatusBar") }),
              let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let camW = CGFloat(max(store.streamWidth, 1)), camH = CGFloat(max(store.streamHeight, 1)), aspect = camW / camH
        let extraW: CGFloat = store.showInspector ? 284 : 0
        window.contentAspectRatio = store.showInspector ? .zero : NSSize(width: camW, height: camH)
        let cs = window.contentLayoutRect.size, minStageW = max(LunaTheme.Layout.stageMinWidth - extraW, 360)
        var targetH = max(cs.height, LunaTheme.Layout.stageMinHeight), stageW = max(round(targetH * aspect), minStageW)
        let chromeH = max(window.frame.height - cs.height, 0), chromeW = max(window.frame.width - cs.width, 0)
        let maxW = visible.width * 0.94, maxH = visible.height * 0.92
        var frameW = stageW + extraW + chromeW, frameH = targetH + chromeH
        if frameW > maxW { stageW = max(maxW - chromeW - extraW, minStageW); targetH = max(round(stageW / aspect), LunaTheme.Layout.stageMinHeight); frameW = min(stageW + extraW + chromeW, maxW); frameH = min(targetH + chromeH, maxH) }
        if frameH > maxH { targetH = max(maxH - chromeH, LunaTheme.Layout.stageMinHeight); stageW = max(round(targetH * aspect), minStageW); frameW = min(stageW + extraW + chromeW, maxW); frameH = min(targetH + chromeH, maxH) }
        let ox = min(max(window.frame.midX - frameW / 2, visible.minX), visible.maxX - frameW), oy = min(max(window.frame.midY - frameH / 2, visible.minY), visible.maxY - frameH)
        let next = NSRect(x: ox, y: oy, width: frameW, height: frameH)
        if abs(next.width - window.frame.width) > 2 || abs(next.height - window.frame.height) > 2 { window.setFrame(next, display: true, animate: animate) }
    }

    @ViewBuilder
    private var trackingOverlay: some View {
        if store.status?.tracking == true, let box = store.status?.trackBox, let r = store.displayRectFromSensor(box: box) {
            GeometryReader { geo in
                let vw = max(Double(store.streamWidth), 1.0), vh = max(Double(store.streamHeight), 1.0)
                let camA = vw / vh, viewA = Double(geo.size.width / max(geo.size.height, 1.0))
                let fw = camA > viewA ? Double(geo.size.width) : Double(geo.size.height) * camA, fh = camA > viewA ? Double(geo.size.width) / camA : Double(geo.size.height)
                let ox = (Double(geo.size.width) - fw) / 2.0 + r.minX * fw, oy = (Double(geo.size.height) - fh) / 2.0 + r.minY * fh, rw = r.width * fw, rh = r.height * fh
                RoundedRectangle(cornerRadius: 6).fill(LunaTheme.Colors.live.opacity(0.06))
                    .overlay(CornerBracketShape(width: rw, height: rh).stroke(LunaTheme.Colors.live, lineWidth: 2.2)).frame(width: rw, height: rh)
                    .overlay(alignment: .topLeading) {
                        Text(store.status?.trackState == 2 ? "LOCKED" : "TRACK").font(.caption2.monospaced().bold())
                            .padding(.horizontal, 5).padding(.vertical, 2).background(LunaTheme.Colors.live, in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.black).offset(y: -18)
                    }.position(x: ox + rw / 2.0, y: oy + rh / 2.0)
            }
        }
    }

    private var topStatusOverlay: some View {
        HStack(spacing: 8) {
            Button { showSpecDetail.toggle() } label: {
                HStack(spacing: 7) {
                    Circle().fill(store.isConnected ? LunaTheme.Colors.live : (store.isNearby ? LunaTheme.Colors.accent : .secondary)).frame(width: 8, height: 8)
                    Text(statusBadgeText).font(store.isConnected ? .footnote.monospacedDigit().bold() : .footnote.monospaced().bold())
                }.lineLimit(1)
            }.buttonStyle(.plain).padding(.horizontal, 11).padding(.vertical, 6).background(.ultraThinMaterial, in: Capsule())
            Spacer(minLength: 4)
            if store.isConnected && (store.status?.tracking == true || store.lightingLocked) {
                HStack(spacing: 8) {
                    if store.status?.tracking == true {
                        Button { store.toggleTracking() } label: {
                            HStack(spacing: 5) { Circle().fill(LunaTheme.Colors.live).frame(width: 7, height: 7); Text(store.status?.trackState == 2 ? "LOCKED" : "SCANNING").font(.caption2.monospaced().bold()) }
                        }.buttonStyle(.plain)
                    }
                    if store.lightingLocked {
                        Button { store.setLightingLocked(false) } label: { Label("FIXED", systemImage: "lock.fill").font(.caption2.monospaced().bold()).foregroundStyle(LunaTheme.Colors.accent) }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 11).padding(.vertical, 6).background(.ultraThinMaterial, in: Capsule())
            }
        }
    }

    private var statusBadgeText: String {
        let bat = store.status?.batteryPct ?? -1, chg = store.cameraCharging
        guard store.isConnected else { return (store.isNearby ? "NEARBY" : "STANDBY") + (bat >= 0 ? " · \(chg ? "⚡ " : "")\(bat)%" : "") }
        let fps = String(format: "%.1f FPS", store.displayFPS)
        if showSpecDetail {
            let pod = store.status?.remoteBatteryPct ?? -1, podChg = store.remoteCharging
            let camP = bat >= 0 ? (chg ? "Cam ⚡\(bat)%" : "Cam \(bat)%") : (chg ? "Cam ⚡" : "")
            let podP = pod >= 0 ? (podChg ? " · Pod ⚡\(pod)%" : " · Pod \(pod)%") : (podChg ? " · Pod ⚡" : "")
            return "\(store.streamWidth)×\(store.streamHeight) · \(fps)" + ((camP + podP).isEmpty ? "" : " · \(camP)\(podP)")
        }
        return "LIVE · \(fps)" + (bat >= 0 ? (chg ? " · ⚡ \(bat)%" : " · \(bat)%") : (chg ? " · ⚡ CHG" : ""))
    }

    @ViewBuilder
    private func notificationBanner(_ banner: AppBanner) -> some View {
        let tint: Color = banner.severity == .error ? LunaTheme.Colors.danger : (banner.severity == .warning ? LunaTheme.Colors.warning : LunaTheme.Colors.accent)
        let icon = banner.severity == .error ? "xmark.octagon.fill" : (banner.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).font(.caption.weight(.semibold))
            Text(banner.message).font(.caption.weight(.medium)).lineLimit(2)
            if let label = banner.actionLabel, let kind = banner.actionKind { Button(label) { store.performBannerAction(kind) }.buttonStyle(.borderedProminent).tint(tint).controlSize(.mini) }
            Button { store.dismissBanner() } label: { Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.secondary) }.buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 7).background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.4), lineWidth: 1)).transition(.move(edge: .top).combined(with: .opacity))
    }

    private var resolutionMenu: some View {
        Menu {
            ForEach(resolutions, id: \.id) { opt in Button { store.setCrop(opt.id) } label: { if store.cropMode == opt.id { Label(opt.label, systemImage: "checkmark") } else { Text(opt.label) } } }
        } label: { Text(resolutions.first(where: { $0.id == store.cropMode })?.short ?? store.cropMode).font(.caption.monospaced().bold()) }
        .menuStyle(.borderlessButton).fixedSize().help("Resolution & Aspect Ratio")
    }

    private var focusMenu: some View {
        Menu {
            ForEach([(3, "AF-C · Continuous"), (6, "Showcase · Close-Up"), (1, "AF-S · Single")], id: \.0) { code, title in
                Button { store.setAfMode(code) } label: { if store.afMode == code { Label(title, systemImage: "checkmark") } else { Text(title) } }
            }
            Divider()
            Button("Snap Focus Now", systemImage: "camera.metering.spot") { store.triggerRefocus(hard: false) }
            Button("Reset Camera 3A / Focus", systemImage: "arrow.trianglehead.2.clockwise") { store.triggerRefocus(hard: true) }
        } label: { Label(store.afLabel(), systemImage: "viewfinder").font(.caption.monospaced().bold()) }
        .menuStyle(.borderlessButton).fixedSize().disabled(!store.isConnected).help("Autofocus Mode & Snap Refocus")
    }

    private var floatingControlDock: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Button(store.isConnected ? "Disconnect" : "Connect", systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal") { store.toggleConnection() }
                    .buttonStyle(.borderedProminent).tint(store.isConnected ? .secondary : LunaTheme.Colors.accent).disabled(store.isBusy)
                Divider().frame(height: 18); focusMenu
                HStack(spacing: 3) {
                    Button("DeepTrack", systemImage: "person.crop.rectangle") { store.toggleTracking() }.labelStyle(.iconOnly).tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil)
                    Button { showAnchorPopover.toggle() } label: { Image(systemName: "square.grid.3x3").font(.caption2).foregroundStyle(.secondary) }
                        .popover(isPresented: $showAnchorPopover, arrowEdge: .top) { anchorGridPopover }
                }.disabled(!store.isConnected)
                Button { showZoomPopover.toggle() } label: { Text(String(format: "%@ %.1fx", store.isTele ? "T" : "W", store.zoomValue)).font(.caption.monospacedDigit().bold()) }
                    .disabled(!store.isConnected).popover(isPresented: $showZoomPopover, arrowEdge: .top) { zoomPopover }
                resolutionMenu
                Button("Record", systemImage: store.status?.recording == true ? "stop.circle.fill" : "record.circle") { store.toggleRecording() }
                    .labelStyle(.iconOnly).foregroundStyle(store.status?.recording == true ? .red : LunaTheme.Colors.accent).disabled(!store.isConnected)
                Button("Controls", systemImage: "slider.horizontal.3") { store.showInspector.toggle() }.labelStyle(.iconOnly).tint(store.showInspector ? LunaTheme.Colors.accent : nil)
            }
            HStack(spacing: 8) {
                Button("Connect", systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal") { store.toggleConnection() }
                    .labelStyle(.iconOnly).buttonStyle(.borderedProminent).tint(store.isConnected ? .secondary : LunaTheme.Colors.accent).disabled(store.isBusy)
                Button("Focus", systemImage: "viewfinder") { store.triggerRefocus() }.labelStyle(.iconOnly).disabled(!store.isConnected)
                Button("Track", systemImage: "person.crop.rectangle") { store.toggleTracking() }.labelStyle(.iconOnly).tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil).disabled(!store.isConnected)
                resolutionMenu
                Button("Controls", systemImage: "slider.horizontal.3") { store.showInspector.toggle() }.labelStyle(.iconOnly).tint(store.showInspector ? LunaTheme.Colors.accent : nil)
            }
        }.buttonStyle(.borderless).padding(.horizontal, 12).padding(.vertical, 8).background(.ultraThinMaterial, in: Capsule())
    }

    private var zoomPopover: some View {
        HStack(spacing: 10) {
            segPicker("Lens", sel: bind({ store.isTele }, { store.setIsTele($0) }), [(false, "Wide"), (true, "Tele")]).labelsHidden().frame(width: 104)
            Slider(value: $store.zoomValue, in: 1.0...5.0, step: 0.1) { e in if e { store.beginEditingControls() } else { store.applyZoom(); store.endEditingControls() } }.frame(width: 110)
            Text(String(format: "%.1fx", store.zoomValue)).font(.caption.monospacedDigit()).frame(width: 34, alignment: .trailing)
        }.padding(12)
    }

    private var anchorGridPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("COMPOSITION ANCHOR").font(.caption2.monospaced().bold()).foregroundStyle(.secondary)
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(0..<3, id: \.self) { r in
                    GridRow {
                        ForEach(0..<3, id: \.self) { c in
                            let a = r * 3 + c
                            Button { store.applyTrackAnchor(a); showAnchorPopover = false } label: {
                                RoundedRectangle(cornerRadius: 4).fill(store.trackAnchor == a ? LunaTheme.Colors.live : Color.white.opacity(0.16)).frame(width: 24, height: 24)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }.padding(12)
    }

    private var inspectorPanel: some View {
        VStack(spacing: 0) {
            Picker("", selection: $inspectorTab) { ForEach(InspectorTab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .labelsHidden().pickerStyle(.segmented).padding(.horizontal, 12).padding(.top, 26).padding(.bottom, 8)
            Form {
                switch inspectorTab { case .look: lookSection; case .camera: cameraSection; case .rig: rigSection }
            }.formStyle(.grouped)
        }
    }

    @ViewBuilder
    private var lookSection: some View {
        Section("Color Presets") {
            HStack(spacing: 6) { ForEach([(PictureGrade.natural, "Natural"), (.studio, "Studio"), (.cinema, "Cinema"), (.flat, "Flat")], id: \.1) { p, t in Button(t) { store.applyPresetGrade(p) } } }
                .buttonStyle(.bordered).controlSize(.small)
        }
        Section("Metal GPU Grade") {
            gradeSlider("Exposure", value: $store.grade.exposure, range: -1.0...1.0, fmt: "%+.2f")
            gradeSlider("Contrast", value: $store.grade.contrast, range: 0.65...1.50, fmt: "%.2f")
            gradeSlider("Saturation", value: $store.grade.saturation, range: 0.0...1.60, fmt: "%.2f")
            gradeSlider("Warmth", value: $store.grade.warmth, range: -0.5...0.5, fmt: "%+.2f")
            gradeSlider("Tint", value: $store.grade.tint, range: -0.5...0.5, fmt: "%+.2f")
            gradeSlider("Crispness", value: $store.grade.sharpness, range: 0.0...1.0, fmt: "%.2f")
            Toggle("Mirror Preview Horizontally", isOn: $store.grade.mirrorHorizontal)
            Button("Reset Look") { store.grade = .natural }
        }
    }

    @ViewBuilder
    private var cameraSection: some View {
        Section("Focus") {
            segPicker("Autofocus", sel: bind({ store.afMode }, { store.setAfMode($0) }), [(3, "AF-C"), (6, "Showcase"), (1, "AF-S")])
            segPicker("Metering", sel: bind({ store.metering }, { store.setMetering($0) }), [(1, "Face"), (0, "Matrix")])
            Button("Snap Focus Now", systemImage: "viewfinder") { store.triggerRefocus(hard: false) }
            Button("Reset Camera 3A / Focus", systemImage: "arrow.trianglehead.2.clockwise") { store.triggerRefocus(hard: true) }
        }
        Section("Lighting & Exposure") {
            segPicker("Lighting", sel: bind({ store.lightingLocked }, { store.setLightingLocked($0) }), [(false, "Auto"), (true, "Fixed Manual")])
            Toggle("Smooth Damping", isOn: $store.grade.smoothLighting)
            if !store.lightingLocked {
                imageSlider("EV Bias", value: $store.evValue, range: -2.0...2.0, step: 0.5)
            } else {
                Picker("ISO", selection: bind({ store.isoValue }, { store.setIsoValue($0) })) { ForEach([100, 200, 400, 800, 1600, 3200], id: \.self) { Text("ISO \($0)").tag($0) } }
                Picker("Shutter", selection: bind({ store.shutterDenom }, { store.setShutterDenom($0) })) { ForEach([30, 50, 60, 100, 120, 250, 500], id: \.self) { Text("1/\($0)s").tag($0) } }
            }
            Toggle("Auto White Balance", isOn: bind({ store.wbAuto }, { store.setWbAuto($0) }))
            if !store.wbAuto { imageSlider("Kelvin (\(Int(store.wbKelvin))K)", value: $store.wbKelvin, range: 2500...7500, step: 100) }
        }
        Section("In-Camera Picture") {
            segPicker("Profile", sel: bind({ store.cameraColorMode }, { store.setCameraColorMode($0) }), [(1, "Standard"), (2, "I-Log"), (5, "Dolby")])
            segPicker("Sharpness", sel: bind({ store.cameraSharpness }, { store.setCameraSharpness($0) }), [(0, "Low"), (1, "Med"), (2, "High")])
        }
    }

    @ViewBuilder
    private var rigSection: some View {
        Section("Power & Charging") {
            batteryRow("Camera Body", charging: store.cameraCharging, text: store.cameraBatteryText)
            if (store.status?.remoteBatteryPct ?? -1) >= 0 || store.remoteCharging { batteryRow("Remote Pod", charging: store.remoteCharging, text: store.remoteBatteryText) }
            Button("Sleep Camera to Charge", systemImage: "battery.100percent.bolt") { store.sleepCameraToCharge() }.disabled(!store.isConnected && !store.autoWakeNearby)
            Toggle("Auto-Wake Nearby Camera", isOn: bind({ store.autoWakeNearby }, { store.setAutoWakeNearby($0) }))
        }
        Section("Wi-Fi Mode") {
            segPicker("Link", sel: bind({ store.useStationMode }, { store.setNetworkMode(station: $0) }), [(false, "Direct AP"), (true, "Same Wi-Fi")])
            if store.useStationMode {
                HStack(spacing: 6) { TextField("Router SSID", text: $store.stationSsid); Button("Current") { store.fillCurrentMacWifi() }.controlSize(.small) }
                SecureField("Router Password", text: $store.stationPassword)
                TextField("Camera LAN IP (auto or manual)", text: $store.stationIp)
                HStack {
                    Button(store.isProvisioningStation ? "Joining..." : "Join via BLE") { store.provisionStationOverBle() }
                        .buttonStyle(.borderedProminent).tint(LunaTheme.Colors.accent).disabled(store.isProvisioningStation)
                    Button("Connect IP") { store.connectStationIp() }.disabled(store.isProvisioningStation || store.stationIp.isEmpty)
                }
            } else { LabeledContent("Target", value: store.status?.cameraIp ?? "192.168.42.1") }
        }
        Section("Framing & Capture") {
            Picker("Format", selection: $store.cropMode) { ForEach(resolutions, id: \.id) { Text($0.label).tag($0.id) } }
            HStack { Button("Center Gimbal", systemImage: "scope") { store.centerGimbal() }; Button("Wake Gimbal", systemImage: "bolt") { store.wakeGimbal() } }
            HStack {
                ForEach([("Left", "arrow.left", -20.0, 0.0), ("Up", "arrow.up", 0.0, 20.0), ("Down", "arrow.down", 0.0, -20.0), ("Right", "arrow.right", 20.0, 0.0)], id: \.0) { t, img, lr, ud in
                    Button(t, systemImage: img) { store.nudgeGimbal(lr: lr, ud: ud) }
                }
            }.labelStyle(.iconOnly)
            Button("Save 15s Replay Clip", systemImage: "clock.arrow.circlepath") { store.saveReplay() }
        }
        Section("Engine & Virtual Camera") {
            LabeledContent("Engine", value: "VideoToolbox + Metal")
            LabeledContent("Virtual Cam", value: store.vcamActive ? "Active" : "Needs Paid Team")
            Text(store.vcamStateLabel).font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button("Activate") { store.activateVirtualCamera() }.buttonStyle(.borderedProminent).tint(LunaTheme.Colors.accent)
                Button("Remove") { store.deactivateVirtualCamera() }.buttonStyle(.bordered)
            }
            Divider()
            LabeledContent("OBS / Browser Stream") {
                HStack(spacing: 6) {
                    Text(":8422/stream.mjpg").font(.caption.monospaced()).foregroundStyle(.secondary)
                    Button("Copy URL") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("http://127.0.0.1:8422/stream.mjpg", forType: .string) }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            Toggle("Pin Window on Top", isOn: $store.isPinnedOnTop)
        }
    }

    private func bind<T>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> { Binding(get: get, set: set) }
    private func segPicker<T: Hashable>(_ title: String, sel: Binding<T>, _ opts: [(T, String)]) -> some View {
        Picker(title, selection: sel) { ForEach(opts, id: \.0) { Text($0.1).tag($0.0) } }.pickerStyle(.segmented)
    }
    private func imageSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        LabeledContent(label) { Slider(value: value, in: range, step: step) { e in if e { store.beginEditingControls() } else { store.applyImage(); store.endEditingControls() } } }
    }
    private func batteryRow(_ label: String, charging: Bool, text: String) -> some View {
        LabeledContent(label) { HStack(spacing: 4) { if charging { Image(systemName: "bolt.fill").foregroundStyle(LunaTheme.Colors.live).font(.caption) }; Text(text).monospacedDigit() } }
    }
    private func gradeSlider(_ label: String, value: Binding<Float>, range: ClosedRange<Float>, fmt: String) -> some View {
        LabeledContent(label) { HStack(spacing: 6) { Slider(value: value, in: range); Text(String(format: fmt, value.wrappedValue)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 38, alignment: .trailing) } }
    }
}

private struct CornerBracketShape: Shape {
    let width: Double, height: Double
    func path(in rect: CGRect) -> Path {
        var p = Path(); let len = min(width, height) * 0.24, l = rect.minX, r = rect.maxX, t = rect.minY, b = rect.maxY
        p.move(to: CGPoint(x: l, y: t + len)); p.addLine(to: CGPoint(x: l, y: t)); p.addLine(to: CGPoint(x: l + len, y: t))
        p.move(to: CGPoint(x: r - len, y: t)); p.addLine(to: CGPoint(x: r, y: t)); p.addLine(to: CGPoint(x: r, y: t + len))
        p.move(to: CGPoint(x: l, y: b - len)); p.addLine(to: CGPoint(x: l, y: b)); p.addLine(to: CGPoint(x: l + len, y: b))
        p.move(to: CGPoint(x: r - len, y: b)); p.addLine(to: CGPoint(x: r, y: b)); p.addLine(to: CGPoint(x: r, y: b - len))
        return p
    }
}
