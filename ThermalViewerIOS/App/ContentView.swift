import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: ThermalModel
    @State private var showSettings = false
    @State private var spot: PixelPoint?
    @State private var showCalibrate = false
    @State private var showGallery = false
    @State private var showFusionCalibration = false
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ZStack {
                Color.black
                // Content source of the floating window; must be in the view hierarchy, covered by the live view.
                if ThermalPiP.isSupported {
                    PiPLayerHost(layer: model.pip.displayLayer)
                    // Without a live image nothing covers it: hide its last frame.
                    if model.frame == nil { Color.black }
                }
                if let f = model.frame {
                    FusionView(mode: model.fusion.mode, settings: model.fusion, camera: model.camera, thermalImage: f.image,
                               thermal: {
                                   ThermalCanvas(frame: f, measurement: model.measurement, rules: $model.rules, spot: $spot,
                                                 tool: model.tool)
                                       .scaleEffect(zoom)
                               },
                               onSwapPiP: { model.fusion.pipSwapped.toggle() })
                        .clipped()
                        .simultaneousGesture(MagnificationGesture()
                            .onChanged { m in zoom = min(max(zoomBase * m, 1), 4) }
                            .onEnded { _ in zoomBase = zoom })
                        // Simultaneous: the canvas's own drag gesture would otherwise swallow the double-tap.
                        .simultaneousGesture(TapGesture(count: 2).onEnded { zoom = 1; zoomBase = 1 })
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: model.cameraName == nil ? "cable.connector" : "hourglass")
                            .font(.system(size: 44)).foregroundStyle(.secondary)
                        Text(model.cameraName == nil ? "No camera" : "Waiting for image…").font(.headline)
                        Text(model.status).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(32)
                }
                if model.alarm != nil {
                    RoundedRectangle(cornerRadius: 4).stroke(.red, lineWidth: 6).allowsHitTesting(false)
                    VStack {
                        Label(model.alarm == "high" ? "High temperature" : "Low temperature", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.bold()).padding(6).background(.red, in: Capsule()).foregroundStyle(.white)
                        Spacer()
                    }.padding(.top, 8)
                }
                if let p = model.backgroundProgress {
                    VStack(spacing: 10) {
                        ProgressView(value: p).frame(width: 220)
                        Text("Reading factory calibration from the camera\n(first connection only)…")
                            .font(.footnote).multilineTextAlignment(.center)
                    }
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if model.calibrating {
                    VStack(spacing: 10) {
                        ProgressView(value: model.calibrationProgress).frame(width: 220)
                        Text("Calibrating – keep the lens covered…").font(.footnote)
                    }
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if let t = model.toast {
                    VStack { Spacer(); Text(t).font(.footnote).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule()).padding(.bottom, 16) }
                        .task(id: t) { try? await Task.sleep(for: .seconds(2)); model.toast = nil }
                }
            }
            if model.fusion.mode.usesCamera && model.fusion.mode != .pip { fusionControls }
            if let f = model.frame { readouts(f) }
            toolBar
            PaletteBar(selection: $model.settings.palette)
            bottomBar
        }
        .background(Color.black)
        .sheet(isPresented: $showSettings) { SettingsView(showFusionCalibration: $showFusionCalibration).environmentObject(model) }
        .sheet(isPresented: $showGallery) {
            GalleryView(directory: ThermalModel.mediaDirectory, settings: model.settings, measurement: model.measurement)
                .modifier(MCPApprovalAlert(mcp: model.mcp))
        }
        .fullScreenCover(isPresented: $showFusionCalibration) {
            FusionCalibrationView(settings: $model.fusion, camera: model.camera, thermalImage: model.frame?.image)
                .modifier(MCPApprovalAlert(mcp: model.mcp))
        }
        .modifier(MCPApprovalAlert(mcp: model.mcp))
        .alert("Lens-cover calibration", isPresented: $showCalibrate) {
            Button("Start") { model.startCalibration() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Cover the lens with something uniform (a lens cap or a piece of plastic), wait a few seconds, then tap Start and keep it still for about 2 seconds.")
        }
        .onChange(of: model.fusion.mode) { _, mode in
            if mode.usesCamera && mode != .pip && !model.fusion.calibrated { showFusionCalibration = true }
        }
    }

    private var topBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.cameraName ?? "ThermalViewer").font(.headline)
                if let f = model.frame {
                    if let since = model.recordingSince {
                        HStack(spacing: 4) { Circle().fill(.red).frame(width: 7); Text(since, style: .timer).monospacedDigit() }
                            .font(.caption).foregroundStyle(.red)
                    }
                    HStack(spacing: 4) {
                        Text("\(f.mode.rawValue) · sensor \(f.fpaTemp, specifier: "%.1f") °C · \(Int(model.fps)) fps")
                            .foregroundStyle(.secondary)
                        if f.highRange { Text("· high range").foregroundStyle(.orange) }
                    }
                    .font(.caption2)
                }
            }
            Spacer()
            if ThermalPiP.isSupported { PiPButton(pip: model.pip) }
            Menu {
                Picker("View", selection: $model.fusion.mode) {
                    ForEach(ViewMode.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                }
            } label: {
                Image(systemName: model.fusion.mode.icon).font(.title3).padding(6)
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
    }

    private var fusionControls: some View {
        VStack(spacing: 2) {
            HStack {
                Image(systemName: "circle.lefthalf.filled").font(.caption)
                Slider(value: $model.fusion.opacity, in: 0.1...1)
                Text("\(Int(model.fusion.opacity * 100))%").font(.caption.monospacedDigit()).frame(width: 40)
            }
            HStack {
                Image(systemName: "ruler").font(.caption)
                Slider(value: $model.fusion.distance, in: 0.3...10)
                Text(String(format: "%.1f m", model.fusion.distance)).font(.caption.monospacedDigit()).frame(width: 40)
            }
        }
        .padding(.horizontal).padding(.top, 4)
    }

    private func readouts(_ f: ProcessedFrame) -> some View {
        HStack(spacing: 16) {
            if model.measurement.showMax { reading("Max", f.maxValue, .red) }
            if model.measurement.showCenter { reading("Centre", f.centerValue, .white) }
            if model.measurement.showMin { reading("Min", f.minValue, .cyan) }
            if let s = spot, let v = f.value(at: s) { reading("Spot", v, .green) }
        }
        .padding(.vertical, 6)
    }

    private func reading(_ label: String, _ v: Float, _ c: Color) -> some View {
        VStack(spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(model.frame.map { model.measurement.format(v, $0) } ?? "–").font(.system(.body, design: .monospaced)).foregroundStyle(c)
        }
    }

    private var toolBar: some View {
        HStack(spacing: 18) {
            ForEach(RuleTool.allCases) { t in
                Button { model.tool = t } label: {
                    Image(systemName: t.icon).padding(6)
                        .background(model.tool == t ? Color.accentColor.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            Button { model.rules.removeAll(); spot = nil } label: { Image(systemName: "trash").padding(6) }
                .disabled(model.rules.isEmpty && spot == nil)
            // Hottest / coldest point on or off (markers and readings together).
            Button {
                let on = !(model.measurement.showMax || model.measurement.showMin)
                model.measurement.showMax = on; model.measurement.showMin = on
            } label: {
                Text("Min/Max").font(.caption.bold()).padding(6)
                    .background(model.measurement.showMax || model.measurement.showMin ? Color.accentColor.opacity(0.35) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
            }
            if zoom > 1 {
                Text(String(format: "%.1f×", zoom)).font(.caption.monospacedDigit())
                    .onTapGesture { zoom = 1; zoomBase = 1 }
            }
        }
        .font(.body)
    }

    private var bottomBar: some View {
        HStack {
            Button { showGallery = true } label: { Image(systemName: "photo.on.rectangle") }
            Spacer()
            Button { showCalibrate = true } label: { Image(systemName: "camera.metering.center.weighted") }
                .disabled(model.serial == nil || model.calibrating)
            Spacer()
            Button { model.snapshot() } label: {
                ZStack { Circle().stroke(.white, lineWidth: 3).frame(width: 62, height: 62)
                    Circle().fill(.white).frame(width: 50, height: 50) }
            }
            .disabled(model.frame == nil)
            Spacer()
            Button { model.toggleRecording() } label: {
                Image(systemName: model.recordingSince == nil ? "record.circle" : "stop.circle.fill")
                    .foregroundStyle(model.recordingSince == nil ? Color.accentColor : Color.red)
            }
            .disabled(model.frame == nil && model.recordingSince == nil)
            Spacer()
            Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
        }
        .font(.title2)
        .padding(.horizontal, 24).padding(.vertical, 10)
    }
}

struct PaletteBar: View {
    @Binding var selection: Palette
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(Palette.allCases) { p in
                    Button { selection = p } label: {
                        VStack(spacing: 3) {
                            PaletteSwatch(palette: p).frame(width: 56, height: 14)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(selection == p ? .white : .clear, lineWidth: 2))
                            Text(p.rawValue).font(.caption2).foregroundStyle(selection == p ? .white : .secondary)
                        }
                    }
                }
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 6)
    }
}

struct PaletteSwatch: View {
    let palette: Palette
    var body: some View {
        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
            .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    private var colors: [Color] {
        let lut = palette.lut
        return [0, 32, 64, 96, 128, 160, 192, 224, 255].map { i in
            let v = lut[i]
            return Color(red: Double(v & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double((v >> 16) & 0xff) / 255)
        }
    }
}

/// Opens or closes the floating thermal window.
struct PiPButton: View {
    @ObservedObject var pip: ThermalPiP
    var body: some View {
        Button { pip.isActive ? pip.stop() : pip.start() } label: {
            Image(systemName: pip.isActive ? "pip.exit" : "pip.enter").font(.title3).padding(6)
        }
        .disabled(!pip.isActive && !pip.isPossible)
        .accessibilityLabel(pip.isActive ? "Close floating window" : "Open floating window")
    }
}

/// Asks the user whether an AI assistant (MCP client) on the network may connect. Attached to every presented screen,
/// since an alert cannot show from under a sheet.
struct MCPApprovalAlert: ViewModifier {
    @ObservedObject var mcp: ThermalMCPServer

    func body(content: Content) -> some View {
        let request = mcp.pendingApprovals.first
        content.alert("Allow AI assistant?", isPresented: Binding(get: { request != nil }, set: { _ in }), presenting: request) { a in
            Button("Allow") { mcp.decide(a.id, allow: true) }
            Button("Always allow") { mcp.decide(a.id, allow: true, always: true) }
            Button("Deny", role: .cancel) { mcp.decide(a.id, allow: false) }
        } message: { a in
            Text("\(a.client) on \(a.address) wants to read temperatures and the thermal image, and to set up warnings.")
        }
    }
}
