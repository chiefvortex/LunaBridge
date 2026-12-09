import SwiftUI
import AppKit

struct StageWindowView: View {
    @Bindable var store: CameraStore
    @State private var showPicturePopover = false
    @State private var showAnchorPopover = false
    @State private var showCompactZoomPopover = false

    private let resolutionOptions: [(id: String, short: String, label: String)] = [
        ("4:3", "4:3", "4:3 · 1280×960 Native"),
        ("16:9", "16:9", "16:9 · 1280×720 HD"),
        ("1080p", "1080p", "16:9 · 1920×1080 FHD"),
        ("1:1", "1:1", "1:1 · 960×960 Square"),
        ("9:16", "9:16", "9:16 · 720×1280 Vertical")
    ]

    var body: some View {
        ZStack {
            LunaTheme.Colors.ground.ignoresSafeArea()

            if store.isConnected {
                MetalNV12View(grade: store.grade) { nx, ny in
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
                if let banner = store.activeBanner {
                    notificationBanner(banner)
                }
                Spacer()
                floatingControlDock
            }
            .padding(14)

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
        .animation(.easeOut(duration: 0.2), value: store.activeBanner)
        .frame(minWidth: LunaTheme.Layout.stageMinWidth, minHeight: LunaTheme.Layout.stageMinHeight)
        .inspector(isPresented: $store.showInspector) {
            inspectorPanel
                .inspectorColumnWidth(min: 270, ideal: 296, max: 340)
        }
        .onAppear {
            store.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                resizeWindowForAspect(animate: false)
            }
        }
        .onChange(of: store.cropMode) { _, newCrop in
            store.applyCrop(newCrop)
            resizeWindowForAspect(animate: true)
        }
        .onChange(of: store.streamWidth) { _, _ in
            resizeWindowForAspect(animate: true)
        }
        .onChange(of: store.streamHeight) { _, _ in
            resizeWindowForAspect(animate: true)
        }
        .onChange(of: store.showInspector) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                resizeWindowForAspect(animate: true)
            }
        }
        .onChange(of: store.isPinnedOnTop) { _, pinned in
            for w in NSApp.windows where w.title == "LunaBridge" {
                w.level = pinned ? .floating : .normal
            }
        }
    }

    private func resizeWindowForAspect(animate: Bool) {
        guard let window = NSApp.windows.first(where: { $0.title == "LunaBridge" }) else { return }
        let camW = CGFloat(max(store.streamWidth, 1))
        let camH = CGFloat(max(store.streamHeight, 1))
        let aspect = camW / camH
        let inspectorExtra: CGFloat = store.showInspector ? 296 : 0

        if !store.showInspector {
            window.contentAspectRatio = NSSize(width: camW, height: camH)
        } else {
            window.contentAspectRatio = NSSize.zero
        }

        let contentSize = window.contentLayoutRect.size
        var targetH = max(contentSize.height, LunaTheme.Layout.stageMinHeight)
        var targetW = max(round(targetH * aspect), LunaTheme.Layout.stageMinWidth - inspectorExtra) + inspectorExtra

        let chromeH = max(window.frame.height - contentSize.height, 0)
        let chromeW = max(window.frame.width - contentSize.width, 0)
        var frameW = targetW + chromeW
        var frameH = targetH + chromeH

        if let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            let maxW = visible.width * 0.94
            let maxH = visible.height * 0.92
            if frameW > maxW {
                let availVideoW = max(maxW - chromeW - inspectorExtra, LunaTheme.Layout.stageMinWidth - inspectorExtra)
                targetH = max(round(availVideoW / aspect), LunaTheme.Layout.stageMinHeight)
                targetW = availVideoW + inspectorExtra
                frameW = min(targetW + chromeW, maxW)
                frameH = min(targetH + chromeH, maxH)
            }
            if frameH > maxH {
                targetH = max(maxH - chromeH, LunaTheme.Layout.stageMinHeight)
                targetW = max(round(targetH * aspect), LunaTheme.Layout.stageMinWidth - inspectorExtra) + inspectorExtra
                frameW = min(targetW + chromeW, maxW)
                frameH = min(targetH + chromeH, maxH)
            }
            var originX = window.frame.midX - frameW / 2.0
            var originY = window.frame.midY - frameH / 2.0
            originX = min(max(originX, visible.minX), visible.maxX - frameW)
            originY = min(max(originY, visible.minY), visible.maxY - frameH)
            let newFrame = NSRect(x: originX, y: originY, width: frameW, height: frameH)
            if abs(newFrame.width - window.frame.width) > 2 || abs(newFrame.height - window.frame.height) > 2 {
                window.setFrame(newFrame, display: true, animate: animate)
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
                    let normX = store.grade.mirrorHorizontal ? (1.0 - box.x - box.w) : box.x
                    let rx = ox + normX * fittedW
                    let ry = oy + box.y * fittedH
                    let rw = box.w * fittedW
                    let rh = box.h * fittedH
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LunaTheme.Colors.live.opacity(0.06))
                        .overlay(CornerBracketReticle(width: rw, height: rh).stroke(LunaTheme.Colors.live, lineWidth: 2.2))
                        .frame(width: rw, height: rh)
                        .overlay(alignment: .topLeading) {
                            Text("DEEPTRACK")
                                .font(.caption2.monospaced().bold())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(LunaTheme.Colors.live, in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(.black)
                                .offset(y: -18)
                        }
                        .position(x: rx + rw / 2.0, y: ry + rh / 2.0)
                }
            }
        }
    }

    private var trackPillText: String {
        guard store.status?.tracking == true else { return "TRACK OFF" }
        switch store.status?.trackState ?? 2 {
        case 2: return "DEEPTRACK · LOCKED"
        case 3: return "DEEPTRACK · RECOVER"
        case 1, 5: return "DEEPTRACK · SCAN"
        default: return "DEEPTRACK · ON"
        }
    }

    private var topStatusOverlay: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(store.isConnected ? LunaTheme.Colors.live : (store.isNearby ? LunaTheme.Colors.accent : .secondary))
                    .frame(width: 8, height: 8)
                Text(store.isConnected
                    ? "LIVE · \(store.streamWidth)×\(store.streamHeight) · \(store.liveFPS) FPS"
                    : (store.isNearby ? "NEARBY" : "STANDBY"))
                    .font(.footnote.monospacedDigit().bold())
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())

            if store.isConnected {
                HStack(spacing: 6) {
                    Button {
                        store.toggleTracking()
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(store.status?.tracking == true ? LunaTheme.Colors.live : .secondary)
                                .frame(width: 7, height: 7)
                            Text(trackPillText)
                                .font(.caption2.monospaced().bold())
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)

                    Button {
                        showAnchorPopover.toggle()
                    } label: {
                        Image(systemName: "square.grid.3x3")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("DeepTrack Composition Anchor")
                    .popover(isPresented: $showAnchorPopover, arrowEdge: .bottom) {
                        anchorGridPopover
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            }

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                if let bat = store.status?.batteryPct, bat >= 0 {
                    Label("\(bat)%", systemImage: bat <= 20 ? "battery.25" : "battery.75")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(bat <= 15 ? LunaTheme.Colors.warning : .primary)
                        .lineLimit(1)
                }
                if store.isConnected {
                    Button {
                        store.setLightingLocked(!store.lightingLocked)
                    } label: {
                        Label(store.lightingLocked ? "FIXED" : "AUTO", systemImage: store.lightingLocked ? "lock.fill" : "sparkles")
                            .font(.caption2.monospaced().bold())
                            .foregroundStyle(store.lightingLocked ? LunaTheme.Colors.accent : .primary)
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Auto Smooth Lighting vs Fixed Manual Exposure & White Balance")
                }
                Circle()
                    .fill(store.vcamActive ? LunaTheme.Colors.live : .secondary.opacity(0.6))
                    .frame(width: 7, height: 7)
                    .help(store.vcamActive ? "Virtual Camera Active" : "Virtual Camera Inactive")
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
    }

    @ViewBuilder
    private func notificationBanner(_ banner: AppBanner) -> some View {
        let tintColor: Color = {
            switch banner.severity {
            case .error: return LunaTheme.Colors.danger
            case .warning: return LunaTheme.Colors.warning
            case .info: return LunaTheme.Colors.accent
            }
        }()
        let iconName: String = {
            switch banner.severity {
            case .error: return "xmark.octagon.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .info: return "info.circle.fill"
            }
        }()

        HStack(spacing: 8) {
            Image(systemName: iconName)
                .foregroundStyle(tintColor)
                .font(.caption.weight(.semibold))
            Text(banner.message)
                .font(.caption.weight(.medium))
                .lineLimit(2)
            if let actionLabel = banner.actionLabel, let kind = banner.actionKind {
                Button(actionLabel) {
                    store.performBannerAction(kind)
                }
                .buttonStyle(.borderedProminent)
                .tint(tintColor)
                .controlSize(.mini)
            }
            Button {
                store.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(tintColor.opacity(0.4), lineWidth: 1))
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var anchorGridPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TRACK COMPOSITION")
                .font(.caption2.monospaced().bold())
                .foregroundStyle(.secondary)
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow {
                        ForEach(0..<3, id: \.self) { col in
                            let anchor = row * 3 + col
                            Button {
                                store.applyTrackAnchor(anchor)
                                showAnchorPopover = false
                            } label: {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(store.trackAnchor == anchor ? LunaTheme.Colors.live : Color.white.opacity(0.14))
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

    private var resolutionMenu: some View {
        Menu {
            ForEach(resolutionOptions, id: \.id) { opt in
                Button {
                    store.setCrop(opt.id)
                } label: {
                    if store.cropMode == opt.id {
                        Label(opt.label, systemImage: "checkmark")
                    } else {
                        Text(opt.label)
                    }
                }
            }
        } label: {
            Text(resolutionOptions.first(where: { $0.id == store.cropMode })?.short ?? store.cropMode)
                .font(.caption.monospaced().bold())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Select Resolution & Aspect Ratio")
    }

    private var picturePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Picture & Color")
                    .font(.headline)
                Spacer()
                Button("Reset") { store.resetGrade() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }

            HStack(spacing: 6) {
                presetButton("Natural", preset: .natural)
                presetButton("Studio", preset: .studio)
                presetButton("Cinema", preset: .cinema)
                presetButton("Vivid", preset: .vivid)
                presetButton("Flat", preset: .flat)
            }

            gradeSliderRow("Exposure", value: $store.grade.exposure, range: -1.0...1.0, format: "%+.2f")
            gradeSliderRow("Contrast", value: $store.grade.contrast, range: 0.65...1.50, format: "%.2f")
            gradeSliderRow("Saturation", value: $store.grade.saturation, range: 0.0...1.60, format: "%.2f")
            gradeSliderRow("Warmth", value: $store.grade.warmth, range: -0.5...0.5, format: "%+.2f")
            gradeSliderRow("Tint", value: $store.grade.tint, range: -0.5...0.5, format: "%+.2f")
            gradeSliderRow("Crispness", value: $store.grade.sharpness, range: 0.0...1.0, format: "%.2f")

            Toggle("Mirror Preview Horizontally", isOn: $store.grade.mirrorHorizontal)
                .font(.callout)
            Toggle("Smooth Auto Lighting Damping", isOn: $store.grade.smoothLighting)
                .font(.callout)
        }
        .padding(14)
        .frame(width: 290)
    }

    private func presetButton(_ title: String, preset: PictureGrade) -> some View {
        Button(title) {
            store.applyPresetGrade(preset)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func gradeSliderRow(_ label: String, value: Binding<Float>, range: ClosedRange<Float>, format: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }

    private var floatingControlDock: some View {
        ViewThatFits(in: .horizontal) {
            wideControlDock
            compactControlDock
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var wideControlDock: some View {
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
                .tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil)
                .help("Toggle DeepTrack")
                .disabled(!store.isConnected)

            Button(store.isTele ? "Tele" : "Wide") {
                store.isTele.toggle()
                store.applyZoom()
            }
            .font(.caption.weight(.semibold))
            .disabled(!store.isConnected)

            HStack(spacing: 4) {
                Slider(value: $store.zoomValue, in: 1.0...5.0, step: 0.1) { editing in
                    if editing { store.beginEditingControls() } else { store.applyZoom(); store.endEditingControls() }
                }
                .frame(width: 78)
                .disabled(!store.isConnected)
                .help("Live Zoom")
                Text(String(format: "%.1fx", store.zoomValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }

            resolutionMenu

            Button("Picture", systemImage: "slider.horizontal.3") {
                showPicturePopover.toggle()
            }
            .labelStyle(.iconOnly)
            .tint(store.grade != .natural ? LunaTheme.Colors.accent : nil)
            .help("Picture & Color Adjustments")
            .popover(isPresented: $showPicturePopover, arrowEdge: .top) {
                picturePopover
            }

            Button("Mirror", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                store.grade.mirrorHorizontal.toggle()
            }
            .labelStyle(.iconOnly)
            .tint(store.grade.mirrorHorizontal ? LunaTheme.Colors.accent : nil)
            .help("Mirror Preview")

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
            .help("Camera Controls, Lighting, Picture & Virtual Camera")
        }
    }

    private var compactControlDock: some View {
        HStack(spacing: 8) {
            Button("Connect", systemImage: store.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal") {
                store.toggleConnection()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderedProminent)
            .tint(store.isConnected ? .secondary : LunaTheme.Colors.accent)
            .disabled(store.isBusy)

            Button("Center", systemImage: "scope") { store.centerGimbal() }
                .labelStyle(.iconOnly)
                .disabled(!store.isConnected)

            Button("Track", systemImage: "person.crop.rectangle") { store.toggleTracking() }
                .labelStyle(.iconOnly)
                .tint(store.status?.tracking == true ? LunaTheme.Colors.live : nil)
                .disabled(!store.isConnected)

            Button("Zoom", systemImage: "plus.magnifyingglass") {
                showCompactZoomPopover.toggle()
            }
            .labelStyle(.iconOnly)
            .disabled(!store.isConnected)
            .popover(isPresented: $showCompactZoomPopover, arrowEdge: .top) {
                HStack(spacing: 8) {
                    Button(store.isTele ? "Tele" : "Wide") {
                        store.isTele.toggle()
                        store.applyZoom()
                    }
                    .buttonStyle(.bordered)
                    Slider(value: $store.zoomValue, in: 1.0...5.0, step: 0.1) { editing in
                        if editing { store.beginEditingControls() } else { store.applyZoom(); store.endEditingControls() }
                    }
                    .frame(width: 110)
                    Text(String(format: "%.1fx", store.zoomValue))
                        .font(.caption.monospacedDigit())
                        .frame(width: 34)
                }
                .padding(10)
            }

            resolutionMenu

            Button("Picture", systemImage: "slider.horizontal.3") {
                showPicturePopover.toggle()
            }
            .labelStyle(.iconOnly)
            .popover(isPresented: $showPicturePopover, arrowEdge: .top) {
                picturePopover
            }

            Button("Record", systemImage: store.status?.recording == true ? "stop.circle.fill" : "record.circle") {
                store.toggleRecording()
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(store.status?.recording == true ? .red : LunaTheme.Colors.accent)
            .disabled(!store.isConnected)

            Button("Inspector", systemImage: "sidebar.right") {
                store.showInspector.toggle()
            }
            .labelStyle(.iconOnly)
        }
    }

    private var inspectorPanel: some View {
        Form {
            Section("Resolution & Framing") {
                Picker("Format", selection: $store.cropMode) {
                    ForEach(resolutionOptions, id: \.id) { opt in
                        Text(opt.label).tag(opt.id)
                    }
                }
                LabeledContent("Lens") {
                    Picker("Lens", selection: $store.isTele) {
                        Text("Wide").tag(false)
                        Text("Tele").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: store.isTele) { _, _ in store.applyZoom() }
                }
                LabeledContent("Zoom") {
                    Slider(value: $store.zoomValue, in: 1.0...5.0, step: 0.1) { editing in
                        if editing { store.beginEditingControls() } else { store.applyZoom(); store.endEditingControls() }
                    }
                }
                Button("Save 15s Replay Clip", systemImage: "clock.arrow.circlepath") {
                    store.saveReplay()
                }
            }

            Section("Lighting & Camera Exposure") {
                Picker("Mode", selection: Binding(
                    get: { store.lightingLocked },
                    set: { store.setLightingLocked($0) }
                )) {
                    Text("Auto Smooth").tag(false)
                    Text("Fixed Manual").tag(true)
                }
                .pickerStyle(.segmented)

                Toggle("Smooth Lighting Damping", isOn: $store.grade.smoothLighting)

                if !store.lightingLocked {
                    LabeledContent("EV Bias") {
                        Slider(value: $store.evValue, in: -2.0...2.0, step: 0.5) { editing in
                            if editing { store.beginEditingControls() } else { store.applyImage(); store.endEditingControls() }
                        }
                    }
                } else {
                    Picker("ISO", selection: $store.isoValue) {
                        ForEach([100, 200, 400, 800, 1600, 3200], id: \.self) { v in
                            Text("ISO \(v)").tag(v)
                        }
                    }
                    .onChange(of: store.isoValue) { _, _ in store.applyImage() }

                    Picker("Shutter", selection: $store.shutterDenom) {
                        ForEach([30, 50, 60, 100, 120, 250, 500], id: \.self) { d in
                            Text("1/\(d)s").tag(d)
                        }
                    }
                    .onChange(of: store.shutterDenom) { _, _ in store.applyImage() }
                }

                Toggle("Auto White Balance", isOn: $store.wbAuto)
                    .onChange(of: store.wbAuto) { _, _ in store.applyImage() }
                if !store.wbAuto {
                    LabeledContent("Kelvin (\(Int(store.wbKelvin))K)") {
                        Slider(value: $store.wbKelvin, in: 2500...7500, step: 100) { editing in
                            if editing { store.beginEditingControls() } else { store.applyImage(); store.endEditingControls() }
                        }
                    }
                }

                Picker("Camera Color", selection: $store.cameraColorMode) {
                    Text("Standard").tag(1)
                    Text("Vivid").tag(2)
                    Text("Flat").tag(3)
                }
                .pickerStyle(.segmented)
                .onChange(of: store.cameraColorMode) { _, _ in store.applyImage() }

                Picker("Camera Sharpness", selection: $store.cameraSharpness) {
                    Text("Soft").tag(0)
                    Text("Std").tag(1)
                    Text("High").tag(2)
                }
                .pickerStyle(.segmented)
                .onChange(of: store.cameraSharpness) { _, _ in store.applyImage() }
            }

            Section("Picture & Color (Metal GPU)") {
                HStack(spacing: 6) {
                    presetButton("Natural", preset: .natural)
                    presetButton("Studio", preset: .studio)
                    presetButton("Cinema", preset: .cinema)
                    presetButton("Vivid", preset: .vivid)
                }
                gradeSliderRow("Exposure", value: $store.grade.exposure, range: -1.0...1.0, format: "%+.2f")
                gradeSliderRow("Contrast", value: $store.grade.contrast, range: 0.65...1.50, format: "%.2f")
                gradeSliderRow("Saturation", value: $store.grade.saturation, range: 0.0...1.60, format: "%.2f")
                gradeSliderRow("Warmth", value: $store.grade.warmth, range: -0.5...0.5, format: "%+.2f")
                gradeSliderRow("Tint", value: $store.grade.tint, range: -0.5...0.5, format: "%+.2f")
                gradeSliderRow("Crispness", value: $store.grade.sharpness, range: 0.0...1.0, format: "%.2f")
                Toggle("Mirror Horizontal", isOn: $store.grade.mirrorHorizontal)
                Button("Reset Picture Look") { store.resetGrade() }
            }

            Section("DeepTrack & Gimbal") {
                Toggle("Subject Tracking", isOn: Binding(
                    get: { store.status?.tracking ?? false },
                    set: { _ in store.toggleTracking() }
                ))
                .disabled(!store.isConnected)
                LabeledContent("Anchor") {
                    Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                        ForEach(0..<3, id: \.self) { row in
                            GridRow {
                                ForEach(0..<3, id: \.self) { col in
                                    let idx = row * 3 + col
                                    Button {
                                        store.applyTrackAnchor(idx)
                                    } label: {
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(store.trackAnchor == idx ? LunaTheme.Colors.live : Color.white.opacity(0.16))
                                            .frame(width: 18, height: 18)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                HStack {
                    Button("Left", systemImage: "arrow.left") { store.nudgeGimbal(lr: -20, ud: 0) }
                    Button("Up", systemImage: "arrow.up") { store.nudgeGimbal(lr: 0, ud: 20) }
                    Button("Down", systemImage: "arrow.down") { store.nudgeGimbal(lr: 0, ud: -20) }
                    Button("Right", systemImage: "arrow.right") { store.nudgeGimbal(lr: 20, ud: 0) }
                }
                .labelStyle(.iconOnly)
                HStack {
                    Button("Center", systemImage: "scope") { store.centerGimbal() }
                    Button("Wake Gimbal", systemImage: "bolt") { store.wakeGimbal() }
                }
            }

            Section("Engine & Virtual Camera") {
                LabeledContent("Media Engine", value: "VideoToolbox + Metal")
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
        }
        .formStyle(.grouped)
    }
}

private struct CornerBracketReticle: Shape {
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
