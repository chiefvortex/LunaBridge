import SwiftUI
import AppKit

private enum InspectorTab: String, CaseIterable {
    case look = "Look"
    case camera = "Camera"
    case rig = "Rig"
}

struct StageWindowView: View {
    @Bindable var store: CameraStore
    @State private var inspectorTab: InspectorTab = .look
    @State private var showAnchorPopover = false
    @State private var showZoomPopover = false
    @State private var showSpecDetail = false
    @State private var isHoveringStage = true
    @State private var hudVisible = true
    @State private var hudFadeTask: Task<Void, Never>?

    private let resolutions: [(id: String, short: String, label: String)] = [
        ("4:3", "4:3", "4:3 · 1280×960 Native"),
        ("16:9", "16:9", "16:9 · 1280×720 HD"),
        ("1080p", "1080p", "16:9 · 1920×1080 FHD"),
        ("1:1", "1:1", "1:1 · 960×960 Square"),
        ("9:16", "9:16", "9:16 · 720×1280 Vertical")
    ]

    private var keepHudVisible: Bool {
        !store.isConnected || store.showInspector || showAnchorPopover || showZoomPopover || store.activeBanner != nil || isHoveringStage
    }

    var body: some View {
        ZStack {
            LunaTheme.Colors.ground.ignoresSafeArea()

            if store.isConnected {
                MetalNV12View(
                    grade: store.grade,
                    onTapNormalized: { nx, ny in store.clickToTrack(nx: nx, ny: ny) },
                    onRenderedFPS: { fps in store.renderedFPS = fps }
                )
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
                        : "Turn on your Luna Ultra camera to stream wireless video.")
                        .lineLimit(2)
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

            VStack(spacing: 10) {
                topStatusOverlay
                    .opacity(hudVisible || keepHudVisible ? 1 : 0)
                if let banner = store.activeBanner {
                    notificationBanner(banner)
                }
                Spacer()
                floatingControlDock
                    .opacity(hudVisible || keepHudVisible ? 1 : 0)
            }
            .padding(14)
            .animation(.easeInOut(duration: 0.2), value: hudVisible)
            .animation(.easeOut(duration: 0.2), value: store.activeBanner)

            if let toast = store.toastMessage {
                VStack {
                    Text(toast)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, store.activeBanner == nil ? 54 : 96)
            }
        }
        .frame(minWidth: LunaTheme.Layout.stageMinWidth, minHeight: LunaTheme.Layout.stageMinHeight)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                isHoveringStage = true
                bumpHudFadeTimer()
            case .ended:
                isHoveringStage = false
                bumpHudFadeTimer()
            }
        }
        .inspector(isPresented: $store.showInspector) {
            inspectorPanel
                .inspectorColumnWidth(min: 270, ideal: 292, max: 330)
        }
        .onAppear {
            store.start()
            bumpHudFadeTimer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { resizeWindowForAspect(animate: false) }
        }
        .onChange(of: store.cropMode) { _, newCrop in
            store.applyCrop(newCrop)
            resizeWindowForAspect(animate: true)
        }
        .onChange(of: store.streamWidth) { _, _ in resizeWindowForAspect(animate: true) }
        .onChange(of: store.streamHeight) { _, _ in resizeWindowForAspect(animate: true) }
        .onChange(of: store.showInspector) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { resizeWindowForAspect(animate: true) }
        }
        .onChange(of: store.isPinnedOnTop) { _, pinned in
            for w in NSApp.windows where w.title == "LunaBridge" {
                w.level = pinned ? .floating : .normal
            }
        }
    }

    private func bumpHudFadeTimer() {
        hudVisible = true
        hudFadeTask?.cancel()
        hudFadeTask = Task {
            try? await Task.sleep(for: .seconds(3.0))
            if !Task.isCancelled && !keepHudVisible { hudVisible = false }
        }
    }

    private func resizeWindowForAspect(animate: Bool) {
        guard let window = NSApp.windows.first(where: { $0.title == "LunaBridge" }) else { return }
        let camW = CGFloat(max(store.streamWidth, 1))
        let camH = CGFloat(max(store.streamHeight, 1))
        let aspect = camW / camH
        let extraW: CGFloat = store.showInspector ? 292 : 0

        window.contentAspectRatio = store.showInspector ? .zero : NSSize(width: camW, height: camH)

        let cs = window.contentLayoutRect.size
        var targetH = max(cs.height, LunaTheme.Layout.stageMinHeight)
        var targetW = max(round(targetH * aspect), LunaTheme.Layout.stageMinWidth - extraW) + extraW

        let chromeH = max(window.frame.height - cs.height, 0)
        let chromeW = max(window.frame.width - cs.width, 0)
        var frameW = targetW + chromeW
        var frameH = targetH + chromeH

        guard let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let maxW = visible.width * 0.94, maxH = visible.height * 0.92
        if frameW > maxW {
            let vw = max(maxW - chromeW - extraW, LunaTheme.Layout.stageMinWidth - extraW)
            targetH = max(round(vw / aspect), LunaTheme.Layout.stageMinHeight)
            frameW = min(vw + extraW + chromeW, maxW)
            frameH = min(targetH + chromeH, maxH)
        }
        if frameH > maxH {
            targetH = max(maxH - chromeH, LunaTheme.Layout.stageMinHeight)
            targetW = max(round(targetH * aspect), LunaTheme.Layout.stageMinWidth - extraW) + extraW
            frameW = min(targetW + chromeW, maxW)
            frameH = min(targetH + chromeH, maxH)
        }
        let ox = min(max(window.frame.midX - frameW / 2, visible.minX), visible.maxX - frameW)
        let oy = min(max(window.frame.midY - frameH / 2, visible.minY), visible.maxY - frameH)
        let next = NSRect(x: ox, y: oy, width: frameW, height: frameH)
        if abs(next.width - window.frame.width) > 2 || abs(next.height - window.frame.height) > 2 {
            window.setFrame(next, display: true, animate: animate)
        }
    }

    @ViewBuilder
    private var trackingOverlay: some View {
        if store.status?.tracking == true,
           let box = store.status?.trackBox,
           let r = store.displayRectFromSensor(box: box) {
            GeometryReader { geo in
                let vw = max(Double(store.streamWidth), 1.0)
                let vh = max(Double(store.streamHeight), 1.0)
                let camAspect = vw / vh
                let viewAspect = Double(geo.size.width / max(geo.size.height, 1.0))
                let fittedW = camAspect > viewAspect ? Double(geo.size.width) : Double(geo.size.height) * camAspect
                let fittedH = camAspect > viewAspect ? Double(geo.size.width) / camAspect : Double(geo.size.height)
                let ox = (Double(geo.size.width) - fittedW) / 2.0 + r.minX * fittedW
                let oy = (Double(geo.size.height) - fittedH) / 2.0 + r.minY * fittedH
                let rw = r.width * fittedW
                let rh = r.height * fittedH

                RoundedRectangle(cornerRadius: 6)
                    .fill(LunaTheme.Colors.live.opacity(0.06))
                    .overlay(CornerBracketShape(width: rw, height: rh).stroke(LunaTheme.Colors.live, lineWidth: 2.2))
                    .frame(width: rw, height: rh)
                    .overlay(alignment: .topLeading) {
                        Text(store.status?.trackState == 2 ? "LOCKED" : "TRACK")
                            .font(.caption2.monospaced().bold())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(LunaTheme.Colors.live, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.black)
                            .offset(y: -18)
                    }
                    .position(x: ox + rw / 2.0, y: oy + rh / 2.0)
            }
        }
    }

    private var topStatusOverlay: some View {
        HStack(spacing: 8) {
            Button {
                showSpecDetail.toggle()
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(store.isConnected ? LunaTheme.Colors.live : (store.isNearby ? LunaTheme.Colors.accent : .secondary))
                        .frame(width: 8, height: 8)
                    if store.isConnected {
                        let fpsStr = String(format: "%.1f FPS", store.displayFPS)
                        let bat = store.status?.batteryPct ?? -1
                        let chg = store.cameraCharging
                        let pod = store.status?.remoteBatteryPct ?? -1
                        let podChg = store.remoteCharging
                        if showSpecDetail {
                            let camPart = bat >= 0 ? (chg ? "Cam ⚡\(bat)%" : "Cam \(bat)%") : (chg ? "Cam ⚡" : "")
                            let podPart = pod >= 0 ? (podChg ? " · Pod ⚡\(pod)%" : " · Pod \(pod)%") : (podChg ? " · Pod ⚡" : "")
                            let powerSuffix = (camPart + podPart).isEmpty ? "" : " · \(camPart)\(podPart)"
                            Text("\(store.streamWidth)×\(store.streamHeight) · \(fpsStr)\(powerSuffix)")
                                .font(.footnote.monospacedDigit().bold())
                        } else {
                            let batSuffix = bat >= 0 ? (chg ? " · ⚡ \(bat)%" : " · \(bat)%") : (chg ? " · ⚡ CHG" : "")
                            Text("LIVE · \(fpsStr)\(batSuffix)")
                                .font(.footnote.monospacedDigit().bold())
                        }
                    } else {
                        let bat = store.status?.batteryPct ?? -1
                        let batHint = bat >= 0 ? " · \(store.cameraCharging ? "⚡ " : "")\(bat)%" : ""
                        Text((store.isNearby ? "NEARBY" : "STANDBY") + batHint)
                            .font(.footnote.monospaced().bold())
                    }
                }
                .lineLimit(1)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer(minLength: 4)

            if store.isConnected && (store.status?.tracking == true || store.lightingLocked) {
                HStack(spacing: 8) {
                    if store.status?.tracking == true {
                        Button { store.toggleTracking() } label: {
                            HStack(spacing: 5) {
                                Circle().fill(LunaTheme.Colors.live).frame(width: 7, height: 7)
                                Text(store.status?.trackState == 2 ? "LOCKED" : "SCANNING")
                                    .font(.caption2.monospaced().bold())
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if store.lightingLocked {
                        Button { store.setLightingLocked(false) } label: {
                            Label("FIXED", systemImage: "lock.fill")
                                .font(.caption2.monospaced().bold())
                                .foregroundStyle(LunaTheme.Colors.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
            }
        }
    }

    @ViewBuilder
    private func notificationBanner(_ banner: AppBanner) -> some View {
        let tint: Color = banner.severity == .error ? LunaTheme.Colors.danger : (banner.severity == .warning ? LunaTheme.Colors.warning : LunaTheme.Colors.accent)
        let icon = banner.severity == .error ? "xmark.octagon.fill" : (banner.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).font(.caption.weight(.semibold))
            Text(banner.message).font(.caption.weight(.medium)).lineLimit(2)
            if let label = banner.actionLabel, let kind = banner.actionKind {
                Button(label) { store.performBannerAction(kind) }
                    .buttonStyle(.borderedProminent).tint(tint).controlSize(.mini)
            }
            Button { store.dismissBanner() } label: {
                Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.4), lineWidth: 1))
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var resolutionMenu: some View {
        Menu {
            ForEach(resolutions, id: \.id) { opt in
                Button { store.setCrop(opt.id) } label: {
                    if store.cropMode == opt.id { Label(opt.label, systemImage: "checkmark") } else { Text(opt.label) }
                }
            }
        } label: {
            Text(resolutions.first(where: { $0.id == store.cropMode })?.short ?? store.cropMode)
                .font(.caption.monospaced().bold())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Resolution & Aspect Ratio")
    }

    private var focusMenu: some View {
        Menu {
            Button { store.setAfMode(3) } label: {
                if store.afMode == 3 { Label("AF-C · Continuous", systemImage: "checkmark") } else { Text("AF-C · Continuous") }
            }
            Button { store.setAfMode(6) } label: {
                if store.afMode == 6 { Label("Showcase · Close-Up", systemImage: "checkmark") } else { Text("Showcase · Close-Up") }
            }
            Button { store.setAfMode(1) } label: {
                if store.afMode == 1 { Label("AF-S · Single", systemImage: "checkmark") } else { Text("AF-S · Single") }
            }
            Divider()
            Button("Snap Focus Now", systemImage: "camera.metering.spot") { store.triggerRefocus(hard: false) }
            Button("Reset Camera 3A / Focus", systemImage: "arrow.trianglehead.2.clockwise") { store.triggerRefocus(hard: true) }
        } label: {
            Label(store.afLabel(), systemImage: "viewfinder")
                .font(.caption.monospaced().bold())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!store.isConnected)
        .help("Autofocus Mode & Snap Refocus")
    }

    private var floatingControlDock: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Button(store.isConnected ? "Disconnect" : "Connect", systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal") {
                    store.toggleConnection()
                }
                .buttonStyle(.borderedProminent)
                .tint(store.isConnected ? .secondary : LunaTheme.Colors.accent)
                .disabled(store.isBusy)

                Divider().frame(height: 18)

                focusMenu

                HStack(spacing: 3) {
                    Button("DeepTrack", systemImage: "person.crop.rectangle") { store.toggleTracking() }
                        .labelStyle(.iconOnly)
                        .tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil)
                        .help("Toggle Subject DeepTrack")
                    Button { showAnchorPopover.toggle() } label: {
                        Image(systemName: "square.grid.3x3").font(.caption2).foregroundStyle(.secondary)
                    }
                    .help("Subject Composition Anchor")
                    .popover(isPresented: $showAnchorPopover, arrowEdge: .top) { anchorGridPopover }
                }
                .disabled(!store.isConnected)

                Button { showZoomPopover.toggle() } label: {
                    Text(String(format: "%@ %.1fx", store.isTele ? "T" : "W", store.zoomValue))
                        .font(.caption.monospacedDigit().bold())
                }
                .disabled(!store.isConnected)
                .help("Lens & Live Zoom")
                .popover(isPresented: $showZoomPopover, arrowEdge: .top) { zoomPopover }

                resolutionMenu

                Button("Record", systemImage: store.status?.recording == true ? "stop.circle.fill" : "record.circle") {
                    store.toggleRecording()
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(store.status?.recording == true ? .red : LunaTheme.Colors.accent)
                .disabled(!store.isConnected)

                Button("Controls", systemImage: "slider.horizontal.3") { store.showInspector.toggle() }
                    .labelStyle(.iconOnly)
                    .tint(store.showInspector ? LunaTheme.Colors.accent : nil)
                    .help("Look, Camera Lighting & Rig Controls")
            }

            HStack(spacing: 8) {
                Button("Connect", systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal") {
                    store.toggleConnection()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderedProminent)
                .tint(store.isConnected ? .secondary : LunaTheme.Colors.accent)
                .disabled(store.isBusy)

                Button("Focus", systemImage: "viewfinder") { store.triggerRefocus() }
                    .labelStyle(.iconOnly)
                    .disabled(!store.isConnected)

                Button("Track", systemImage: "person.crop.rectangle") { store.toggleTracking() }
                    .labelStyle(.iconOnly)
                    .tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil)
                    .disabled(!store.isConnected)

                resolutionMenu

                Button("Controls", systemImage: "slider.horizontal.3") { store.showInspector.toggle() }
                    .labelStyle(.iconOnly)
                    .tint(store.showInspector ? LunaTheme.Colors.accent : nil)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var zoomPopover: some View {
        HStack(spacing: 10) {
            Picker("Lens", selection: Binding(get: { store.isTele }, set: { store.setIsTele($0) })) {
                Text("Wide").tag(false)
                Text("Tele").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 104)

            Slider(value: $store.zoomValue, in: 1.0...5.0, step: 0.1) { editing in
                if editing { store.beginEditingControls() } else { store.applyZoom(); store.endEditingControls() }
            }
            .frame(width: 110)
            Text(String(format: "%.1fx", store.zoomValue))
                .font(.caption.monospacedDigit())
                .frame(width: 34, alignment: .trailing)
        }
        .padding(12)
    }

    private var anchorGridPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("COMPOSITION ANCHOR")
                .font(.caption2.monospaced().bold())
                .foregroundStyle(.secondary)
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(0..<3, id: \.self) { r in
                    GridRow {
                        ForEach(0..<3, id: \.self) { c in
                            let a = r * 3 + c
                            Button {
                                store.applyTrackAnchor(a)
                                showAnchorPopover = false
                            } label: {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(store.trackAnchor == a ? LunaTheme.Colors.live : Color.white.opacity(0.16))
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(12)
    }

    private var inspectorPanel: some View {
        VStack(spacing: 0) {
            Picker("Tab", selection: $inspectorTab) {
                ForEach(InspectorTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(12)

            Form {
                switch inspectorTab {
                case .look: lookSection
                case .camera: cameraSection
                case .rig: rigSection
                }
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder
    private var lookSection: some View {
        Section("Color Presets") {
            HStack(spacing: 6) {
                Button("Natural") { store.applyPresetGrade(.natural) }
                Button("Studio") { store.applyPresetGrade(.studio) }
                Button("Cinema") { store.applyPresetGrade(.cinema) }
                Button("Flat") { store.applyPresetGrade(.flat) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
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
            Picker("Autofocus", selection: Binding(get: { store.afMode }, set: { store.setAfMode($0) })) {
                Text("AF-C").tag(3)
                Text("Showcase").tag(6)
                Text("AF-S").tag(1)
            }
            .pickerStyle(.segmented)
            Picker("Metering", selection: Binding(get: { store.metering }, set: { store.setMetering($0) })) {
                Text("Face").tag(1)
                Text("Matrix").tag(0)
            }
            .pickerStyle(.segmented)
            Button("Snap Focus Now", systemImage: "viewfinder") { store.triggerRefocus(hard: false) }
            Button("Reset Camera 3A / Focus", systemImage: "arrow.trianglehead.2.clockwise") { store.triggerRefocus(hard: true) }
        }
        Section("Lighting & Exposure") {
            Picker("Lighting", selection: Binding(get: { store.lightingLocked }, set: { store.setLightingLocked($0) })) {
                Text("Auto").tag(false)
                Text("Fixed Manual").tag(true)
            }
            .pickerStyle(.segmented)

            Toggle("Smooth Damping", isOn: $store.grade.smoothLighting)

            if !store.lightingLocked {
                LabeledContent("EV Bias") {
                    Slider(value: $store.evValue, in: -2.0...2.0, step: 0.5) { e in
                        if e { store.beginEditingControls() } else { store.applyImage(); store.endEditingControls() }
                    }
                }
            } else {
                Picker("ISO", selection: Binding(get: { store.isoValue }, set: { store.setIsoValue($0) })) {
                    ForEach([100, 200, 400, 800, 1600, 3200], id: \.self) { Text("ISO \($0)").tag($0) }
                }
                Picker("Shutter", selection: Binding(get: { store.shutterDenom }, set: { store.setShutterDenom($0) })) {
                    ForEach([30, 50, 60, 100, 120, 250, 500], id: \.self) { Text("1/\($0)s").tag($0) }
                }
            }

            Toggle("Auto White Balance", isOn: Binding(get: { store.wbAuto }, set: { store.setWbAuto($0) }))
            if !store.wbAuto {
                LabeledContent("Kelvin (\(Int(store.wbKelvin))K)") {
                    Slider(value: $store.wbKelvin, in: 2500...7500, step: 100) { e in
                        if e { store.beginEditingControls() } else { store.applyImage(); store.endEditingControls() }
                    }
                }
            }
        }
        Section("In-Camera Picture") {
            Picker("Profile", selection: Binding(get: { store.cameraColorMode }, set: { store.setCameraColorMode($0) })) {
                Text("Standard").tag(1)
                Text("I-Log").tag(2)
                Text("Dolby").tag(5)
            }
            .pickerStyle(.segmented)

            Picker("Sharpness", selection: Binding(get: { store.cameraSharpness }, set: { store.setCameraSharpness($0) })) {
                Text("Low").tag(0)
                Text("Med").tag(1)
                Text("High").tag(2)
            }
            .pickerStyle(.segmented)
        }
    }

    @ViewBuilder
    private var rigSection: some View {
        Section("Power & Charging") {
            LabeledContent("Camera Body") {
                HStack(spacing: 4) {
                    if store.cameraCharging {
                        Image(systemName: "bolt.fill").foregroundStyle(LunaTheme.Colors.live).font(.caption)
                    }
                    Text(store.cameraBatteryText).monospacedDigit()
                }
            }
            if (store.status?.remoteBatteryPct ?? -1) >= 0 || store.remoteCharging {
                LabeledContent("Remote Pod") {
                    HStack(spacing: 4) {
                        if store.remoteCharging {
                            Image(systemName: "bolt.fill").foregroundStyle(LunaTheme.Colors.live).font(.caption)
                        }
                        Text(store.remoteBatteryText).monospacedDigit()
                    }
                }
            }
            Button("Sleep Camera to Charge", systemImage: "battery.100percent.bolt") {
                store.sleepCameraToCharge()
            }
            .disabled(!store.isConnected && !store.autoWakeNearby)

            Toggle("Auto-Wake Nearby Camera", isOn: Binding(get: { store.autoWakeNearby }, set: { store.setAutoWakeNearby($0) }))
        }
        Section("Wi-Fi Mode") {
            Picker("Link", selection: Binding(get: { store.useStationMode }, set: { store.setNetworkMode(station: $0) })) {
                Text("Direct AP").tag(false)
                Text("Same Wi-Fi").tag(true)
            }
            .pickerStyle(.segmented)

            if store.useStationMode {
                HStack(spacing: 6) {
                    TextField("Router SSID", text: $store.stationSsid)
                    Button("Current") { store.fillCurrentMacWifi() }
                        .controlSize(.small)
                }
                SecureField("Router Password", text: $store.stationPassword)
                TextField("Camera LAN IP (auto or manual)", text: $store.stationIp)
                HStack {
                    Button(store.isProvisioningStation ? "Joining..." : "Join via BLE") {
                        store.provisionStationOverBle()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LunaTheme.Colors.accent)
                    .disabled(store.isProvisioningStation)

                    Button("Connect IP") { store.connectStationIp() }
                        .disabled(store.isProvisioningStation || store.stationIp.isEmpty)
                }
            } else {
                LabeledContent("Target", value: store.status?.cameraIp ?? "192.168.42.1")
            }
        }
        Section("Framing & Capture") {
            Picker("Format", selection: $store.cropMode) {
                ForEach(resolutions, id: \.id) { Text($0.label).tag($0.id) }
            }
            HStack {
                Button("Center Gimbal", systemImage: "scope") { store.centerGimbal() }
                Button("Wake Gimbal", systemImage: "bolt") { store.wakeGimbal() }
            }
            HStack {
                Button("Left", systemImage: "arrow.left") { store.nudgeGimbal(lr: -20, ud: 0) }
                Button("Up", systemImage: "arrow.up") { store.nudgeGimbal(lr: 0, ud: 20) }
                Button("Down", systemImage: "arrow.down") { store.nudgeGimbal(lr: 0, ud: -20) }
                Button("Right", systemImage: "arrow.right") { store.nudgeGimbal(lr: 20, ud: 0) }
            }
            .labelStyle(.iconOnly)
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
                    Text(":8422/stream.mjpg")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Button("Copy URL") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("http://127.0.0.1:8422/stream.mjpg", forType: .string)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            Toggle("Pin Window on Top", isOn: $store.isPinnedOnTop)
        }
    }

    private func gradeSlider(_ label: String, value: Binding<Float>, range: ClosedRange<Float>, fmt: String) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                Slider(value: value, in: range)
                Text(String(format: fmt, value.wrappedValue))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .trailing)
            }
        } label: {
            Text(label)
        }
    }
}

private struct CornerBracketShape: Shape {
    let width: Double
    let height: Double

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let len = min(width, height) * 0.24
        let l = rect.minX, r = rect.maxX, t = rect.minY, b = rect.maxY
        p.move(to: CGPoint(x: l, y: t + len)); p.addLine(to: CGPoint(x: l, y: t)); p.addLine(to: CGPoint(x: l + len, y: t))
        p.move(to: CGPoint(x: r - len, y: t)); p.addLine(to: CGPoint(x: r, y: t)); p.addLine(to: CGPoint(x: r, y: t + len))
        p.move(to: CGPoint(x: l, y: b - len)); p.addLine(to: CGPoint(x: l, y: b)); p.addLine(to: CGPoint(x: l + len, y: b))
        p.move(to: CGPoint(x: r - len, y: b)); p.addLine(to: CGPoint(x: r, y: b)); p.addLine(to: CGPoint(x: r, y: b - len))
        return p
    }
}
