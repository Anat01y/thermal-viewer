import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showCalibrationSheet = false
    @State private var hover: PixelPoint?
    @State private var spot: PixelPoint?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            detail
        }
        .sheet(isPresented: $showCalibrationSheet) { CalibrationSheet(isPresented: $showCalibrationSheet) }
        .toolbar { toolbar }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: $model.selectedDeviceID) {
            Section("Cameras") {
                if model.devices.isEmpty {
                    Text("No P09 connected").foregroundStyle(.secondary)
                }
                ForEach(model.devices) { dev in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dev.displayName).font(.body.weight(.medium))
                        Text("S/N \(dev.serial)").font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(Optional(dev.id))
                }
            }
            Section("Image") {
                Picker("Palette", selection: $model.settings.palette) {
                    ForEach(Palette.allCases) { p in
                        HStack { PaletteSwatch(palette: p); Text(p.rawValue) }.tag(p)
                    }
                }
                Picker("Noise reduction", selection: $model.settings.noiseReduction) {
                    Text("Off").tag(0.0); Text("Low").tag(1.5); Text("Medium").tag(2.5); Text("High").tag(3.5)
                }
                Picker("Upscaling", selection: $model.settings.upscale) {
                    Text("Off").tag(1); Text("×2").tag(2); Text("×4").tag(4); Text("×8").tag(8); Text("×16").tag(16)
                }
                Toggle("AI upscaling", isOn: $model.settings.aiUpscale)
                    .disabled(!AIUpscaler.isAvailable || model.settings.upscale == 1)
                    .help("On-device super-resolution model (macOS / iOS 26+). Display only; readings are unchanged.")
                Picker("Colours", selection: $model.settings.equalize) {
                    Text("Linear").tag(false); Text("Equalised").tag(true)
                }
                Picker("Highlight", selection: $model.settings.highlight) {
                    ForEach(HighlightMode.allCases) { Text($0.rawValue).tag($0) }
                }
                if model.settings.highlight != .off {
                    LabeledContent("Band °C") {
                        TextField("", value: $model.settings.highlightLow, format: .number).frame(width: 44)
                        Text("–")
                        TextField("", value: $model.settings.highlightHigh, format: .number).frame(width: 44)
                    }
                }
                Picker("Rotation", selection: $model.settings.rotation) {
                    ForEach(Rotation.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Mirror", isOn: $model.settings.mirror)
                Toggle("Motion-aware frame filter", isOn: $model.settings.temporalFilter)
                if !model.settings.temporalFilter {
                    VStack(alignment: .leading) {
                        Text("Frame averaging")
                        Slider(value: $model.settings.temporalSmoothing, in: 0...0.9)
                    }
                }
                Toggle("Remove stripes", isOn: $model.settings.destripe)
                Toggle("Remove fixed pattern", isOn: $model.settings.removePattern)
                    .help("Learns the camera's remaining pixel pattern while you move it, and subtracts it.")
                Stepper(String(format: "Min. auto range %.1f °C", model.settings.minimumSpan / 25),
                        value: $model.settings.minimumSpan, in: 12...250, step: 12.5)
                Toggle("Repair bad pixels", isOn: $model.settings.repairBadPixels)
            }
            Section("Range") {
                Toggle("Automatic low", isOn: $model.settings.autoLow)
                if !model.settings.autoLow { rangeLimit("Low", \.manualLowC, counts: \.manualLow) }
                Toggle("Automatic high", isOn: $model.settings.autoHigh)
                if !model.settings.autoHigh { rangeLimit("High", \.manualHighC, counts: \.manualHigh) }
                if !model.settings.autoLow || !model.settings.autoHigh {
                    Button("Use current range") {
                        if let f = model.frame {
                            model.settings.manualLow = Double(f.displayLow.rounded())
                            model.settings.manualHigh = Double(f.displayHigh.rounded())
                            if let c = f.celsius, c(f.displayLow).isFinite, c(f.displayHigh).isFinite {
                                model.settings.manualLowC = (Double(c(f.displayLow)) * 2).rounded() / 2
                                model.settings.manualHighC = (Double(c(f.displayHigh)) * 2).rounded() / 2
                                model.settings.manualInCounts = false
                            }
                        }
                    }
                }
            }
            Section("Measurement") {
                Picker("Temperature range", selection: $model.settings.temperatureRange) {
                    ForEach(TemperatureRange.allCases) { Text($0.label).tag($0) }
                }
                .help("Automatic switches to the high range above 150 °C and back below 130 °C, like the HIKMICRO app.")
                .disabled(!model.settings.vendorSensorSetup)
                Picker("Material", selection: Binding(
                    get: { MeasurementSettings.materials.first { abs($0.1 - model.measurement.emissivity) < 0.001 }?.0 ?? "Custom" },
                    set: { name in if let m = MeasurementSettings.materials.first(where: { $0.0 == name }) { model.measurement.emissivity = m.1 } })) {
                    ForEach(MeasurementSettings.materials, id: \.0) { Text("\($0.0) (\(String(format: "%.2f", $0.1)))").tag($0.0) }
                    Text("Custom").tag("Custom")
                }
                LabeledContent("Emissivity") {
                    TextField("", value: $model.measurement.emissivity, format: .number.precision(.fractionLength(2))).frame(width: 60)
                }
                LabeledContent("Reflected °C") {
                    TextField("", value: $model.measurement.reflectedTemp, format: .number).frame(width: 60)
                }
                LabeledContent("Distance m") {
                    TextField("", value: $model.measurement.distance, format: .number).frame(width: 60)
                }
                LabeledContent("Humidity %") {
                    TextField("", value: $model.measurement.humidity, format: .number).frame(width: 60)
                }
                Toggle("Automatic ambient", isOn: $model.measurement.ambientAuto)
                    .help("Use the sensor's own estimate of the air temperature (usually too warm).")
                if !model.measurement.ambientAuto {
                    LabeledContent("Ambient °C") {
                        TextField("", value: $model.measurement.ambient, format: .number).frame(width: 60)
                    }
                }
                LabeledContent("Correction °C") {
                    TextField("", value: $model.measurement.offset, format: .number).frame(width: 60)
                }
                .help("Added to every reading, e.g. to match a reference thermometer.")
                Toggle("Fahrenheit", isOn: $model.measurement.fahrenheit)
            }
            Section("Readings & alarms") {
                Toggle("Hottest point", isOn: $model.measurement.showMax)
                Toggle("Coldest point", isOn: $model.measurement.showMin)
                Toggle("Centre", isOn: $model.measurement.showCenter)
                Picker("Rule labels", selection: $model.measurement.labelsAtRules) {
                    Text("At rule").tag(true); Text("Top-left").tag(false)
                }
                Toggle("High alarm", isOn: $model.measurement.alarmHighOn)
                if model.measurement.alarmHighOn {
                    LabeledContent("Above °C") { TextField("", value: $model.measurement.alarmHigh, format: .number).frame(width: 60) }
                }
                Toggle("Low alarm", isOn: $model.measurement.alarmLowOn)
                if model.measurement.alarmLowOn {
                    LabeledContent("Below °C") { TextField("", value: $model.measurement.alarmLow, format: .number).frame(width: 60) }
                }
            }
            Section("Calibration") {
                Text(model.factoryStatus).font(.caption).foregroundStyle(.secondary)
                if let p = model.backgroundProgress {
                    ProgressView(value: p) { Text("Reading tables from the camera…").font(.caption) }
                }
                Text(model.calibrationInfo).font(.caption).foregroundStyle(.secondary)
                if model.hasLensCalibration {
                    Toggle("Use lens-cover calibration", isOn: $model.settings.useLensCalibration)
                }
                Button("Calibrate with lens cover…") { showCalibrationSheet = true }
                    .disabled(model.selectedDeviceID == nil)
                    .help("Optional. Gives a cleaner image than the factory tables until the camera warms up a lot.")
                if model.hasLensCalibration {
                    Button("Clear lens-cover calibration", role: .destructive) { model.clearCalibration() }
                }
            }
        }
    }

    // MARK: Detail

    private var detail: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let f = model.frame {
                    ThermalCanvas(frame: f, measurement: model.measurement, rules: $model.rules, spot: $spot,
                                  tool: model.tool, hover: $hover)
                        .padding(8)
                    if model.alarm != nil {
                        RoundedRectangle(cornerRadius: 4).stroke(.red, lineWidth: 6).allowsHitTesting(false)
                        VStack {
                            Label(model.alarm == "high" ? "High temperature alarm" : "Low temperature alarm",
                                  systemImage: "exclamationmark.triangle.fill")
                                .padding(6).background(.red, in: Capsule()).foregroundStyle(.white)
                            Spacer()
                        }.padding(.top, 12)
                    }
                } else if model.cameraAccessDenied {
                    messageView("Camera access is turned off",
                                "Allow ThermalViewer in System Settings › Privacy & Security › Camera.")
                } else {
                    messageView(model.devices.isEmpty ? "Connect a HIKMICRO P09" : "Waiting for frames…",
                                model.status)
                }
                if model.backgroundProgress != nil {
                    VStack(spacing: 10) {
                        ProgressView(value: model.backgroundProgress ?? 0).frame(width: 260)
                        Text("Reading factory calibration from the camera (first use only)…")
                    }
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                } else if let f = model.frame, !f.calibrated {
                    VStack {
                        Label("Uncorrected – factory calibration unavailable; cover the lens and click Calibrate",
                              systemImage: "exclamationmark.triangle.fill")
                            .padding(8)
                            .background(.yellow.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(.black)
                            .padding()
                        Spacer()
                    }
                }
            }
            statusBar
        }
    }

    /// A °C setting shown and edited in the user's temperature unit.
    private func unitBinding(_ key: WritableKeyPath<ProcessingSettings, Double>) -> Binding<Double> {
        Binding(get: { model.measurement.toUnit(model.settings[keyPath: key]) },
                set: { if $0.isFinite { model.settings[keyPath: key] = model.measurement.fromUnit($0) } })
    }

    /// A fixed end of the colour range: °C (in the user's unit), or sensor counts without a temperature model.
    @ViewBuilder
    private func rangeLimit(_ label: String, _ celsius: WritableKeyPath<ProcessingSettings, Double>,
                            counts: WritableKeyPath<ProcessingSettings, Double>) -> some View {
        if let f = model.frame, f.celsius == nil || model.settings.manualInCounts {
            LabeledContent("\(label) (counts)") {
                TextField("", value: Binding(get: { model.settings[keyPath: counts] },
                                             set: { if $0.isFinite { model.settings[keyPath: counts] = $0 } }), format: .number)
                    .frame(width: 70)
            }
        } else {
            LabeledContent("\(label) \(model.measurement.unit)") {
                TextField("", value: unitBinding(celsius), format: .number.precision(.fractionLength(0...1)))
                    .frame(width: 70)
            }
            .help("Temperatures beyond this get the palette's end colour.")
        }
    }

    private func messageView(_ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "thermometer.medium").font(.system(size: 48))
            Text(title).font(.title2)
            if !subtitle.isEmpty { Text(subtitle).foregroundStyle(.secondary) }
        }
        .foregroundStyle(.white)
    }

    private var statusBar: some View {
        HStack(spacing: 16) {
            if let f = model.frame {
                if model.measurement.showMax { readout("Max", f.maxValue, color: .red) }
                if model.measurement.showMin { readout("Min", f.minValue, color: .blue) }
                if model.measurement.showCenter { readout("Center", f.centerValue, color: .white) }
                if let s = spot, let v = f.value(at: s) { readout("Spot", v, color: .green) }
                if let h = hover, let v = f.value(at: h) {
                    readout("Cursor (\(h.x),\(h.y))", v, color: .green)
                }
                Spacer()
                if let since = model.recordingSince {
                    Label { Text(since, style: .timer).monospacedDigit() } icon: { Circle().fill(.red).frame(width: 8) }
                        .foregroundStyle(.red)
                }
                Text(f.mode.rawValue).foregroundStyle(.secondary)
                if f.highRange { Text("High range").foregroundStyle(.orange) }
                Text(String(format: "Sensor %.1f °C", f.fpaTemp)).monospacedDigit().foregroundStyle(.secondary)
                Text("Range \(model.measurement.format(f.displayLow, f))–\(model.measurement.format(f.displayHigh, f))")
                    .monospacedDigit()
                Text(String(format: "%.0f fps", model.fps)).monospacedDigit()
            } else {
                Spacer()
            }
            if !model.status.isEmpty { Text(model.status).lineLimit(1) }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func readout(_ label: String, _ value: Float, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label).foregroundStyle(.secondary)
            if let f = model.frame { Text(model.measurement.format(value, f)).monospacedDigit() }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Picker("Tool", selection: $model.tool) {
                ForEach(RuleTool.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("Click to place the spot, or drag to add a point, line or box measurement.")
            Button { model.rules.removeAll(); spot = nil } label: { Label("Clear measurements", systemImage: "trash") }
                .disabled(model.rules.isEmpty && spot == nil)
            Toggle(isOn: Binding(
                get: { model.measurement.showMax || model.measurement.showMin },
                set: { model.measurement.showMax = $0; model.measurement.showMin = $0 })) {
                Text("Min/Max")
            }
            .toggleStyle(.button)
            .help("Show or hide the hottest and coldest points and their readings.")
            Picker("Palette", selection: $model.settings.palette) {
                ForEach(Palette.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            .frame(width: 130)
            Button {
                let all = Rotation.allCases
                let i = all.firstIndex(of: model.settings.rotation)!
                model.settings.rotation = all[(i + 1) % all.count]
            } label: { Label("Rotate", systemImage: "rotate.right") }
            Button { showCalibrationSheet = true } label: { Label("Lens-cover calibration", systemImage: "scope") }
                .disabled(model.selectedDeviceID == nil)
            Button { model.snapshot() } label: { Label("Snapshot", systemImage: "camera") }
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(model.frame == nil)
            Button { model.toggleRecording() } label: {
                Label(model.recordingSince == nil ? "Record" : "Stop recording",
                      systemImage: model.recordingSince == nil ? "record.circle" : "stop.circle.fill")
            }
            .foregroundStyle(model.recordingSince == nil ? Color.primary : Color.red)
            .disabled(model.frame == nil && model.recordingSince == nil)
            Button { openWindow(id: "gallery") } label: { Label("Gallery", systemImage: "photo.on.rectangle") }
        }
    }
}

/// Draws the thermal image with hot/cold/centre markers and reports the hovered pixel.
struct ThermalImageView: View {
    let frame: ProcessedFrame
    @Binding var hover: PixelPoint?

    var body: some View {
        GeometryReader { geo in
            let aspect = CGFloat(frame.width) / CGFloat(frame.height)
            let size = fit(aspect: aspect, in: geo.size)
            let origin = CGPoint(x: (geo.size.width - size.width) / 2, y: (geo.size.height - size.height) / 2)
            let sx = size.width / CGFloat(frame.width), sy = size.height / CGFloat(frame.height)
            ZStack(alignment: .topLeading) {
                Image(decorative: frame.image, scale: 1)
                    .resizable()
                    // Upscaling off: show the sensor's pixels (smooth resizing here made Off look like x16).
                    .interpolation(frame.image.width > frame.width ? .high : .none)
                    .frame(width: size.width, height: size.height)
                marker(at: frame.maxPoint, sx: sx, sy: sy, color: .red, symbol: "triangle.fill")
                marker(at: frame.minPoint, sx: sx, sy: sy, color: .blue, symbol: "triangle.fill", flipped: true)
                crosshair(at: CGPoint(x: size.width / 2, y: size.height / 2))
            }
            .frame(width: size.width, height: size.height)
            .offset(x: origin.x, y: origin.y)
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    let x = Int((p.x - origin.x) / sx), y = Int((p.y - origin.y) / sy)
                    hover = (x >= 0 && y >= 0 && x < frame.width && y < frame.height) ? PixelPoint(x: x, y: y) : nil
                case .ended:
                    hover = nil
                }
            }
        }
    }

    private func fit(aspect: CGFloat, in s: CGSize) -> CGSize {
        s.width / s.height > aspect ? CGSize(width: s.height * aspect, height: s.height)
                                   : CGSize(width: s.width, height: s.width / aspect)
    }

    private func marker(at p: PixelPoint, sx: CGFloat, sy: CGFloat, color: Color, symbol: String,
                        flipped: Bool = false) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12))
            .rotationEffect(.degrees(flipped ? 180 : 0))
            .foregroundStyle(color)
            .shadow(color: .black, radius: 1)
            .position(x: (CGFloat(p.x) + 0.5) * sx, y: (CGFloat(p.y) + 0.5) * sy)
    }

    private func crosshair(at c: CGPoint) -> some View {
        Path { p in
            p.move(to: CGPoint(x: c.x - 10, y: c.y)); p.addLine(to: CGPoint(x: c.x - 3, y: c.y))
            p.move(to: CGPoint(x: c.x + 3, y: c.y)); p.addLine(to: CGPoint(x: c.x + 10, y: c.y))
            p.move(to: CGPoint(x: c.x, y: c.y - 10)); p.addLine(to: CGPoint(x: c.x, y: c.y - 3))
            p.move(to: CGPoint(x: c.x, y: c.y + 3)); p.addLine(to: CGPoint(x: c.x, y: c.y + 10))
        }
        .stroke(.white, lineWidth: 1.5)
        .shadow(color: .black, radius: 1)
    }
}

struct PaletteSwatch: View {
    let palette: Palette
    var body: some View {
        let lut = palette.lut
        let colors = stride(from: 0, to: 256, by: 32).map { i -> Color in
            let v = lut[i]
            return Color(red: Double(v & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255,
                         blue: Double((v >> 16) & 0xff) / 255)
        }
        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
            .frame(width: 36, height: 10)
            .clipShape(RoundedRectangle(cornerRadius: 2))
    }
}

struct CalibrationSheet: View {
    @EnvironmentObject var model: AppModel
    @Binding var isPresented: Bool
    @State private var started = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Lens-cover calibration (optional)").font(.title2.weight(.semibold))
            Text("The app already corrects the image with the camera's factory calibration. For an even cleaner picture, cover the lens with something of one even temperature that fills the whole view (a piece of plastic or cardboard, or your palm held right against the lens). Keep it still, then click Calibrate. It takes about 2 seconds.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Recalibrate if the image gets streaky after the camera warms up.")
                .foregroundStyle(.secondary)
            if model.calibrating {
                ProgressView(value: model.calibrationProgress)
            }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.calibrating)
                Button(started && !model.calibrating ? "Done" : "Calibrate") {
                    if started && !model.calibrating { isPresented = false; return }
                    started = true
                    model.startCalibration()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.calibrating)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}
