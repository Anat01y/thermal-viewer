import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: ThermalModel
    @Environment(\.dismiss) private var dismiss
    @Binding var showFusionCalibration: Bool
    @State private var confirmCalibration = false

    /// A °C setting shown and edited in the user's temperature unit.
    private func unitBinding(_ key: WritableKeyPath<ProcessingSettings, Double>) -> Binding<Double> {
        Binding(get: { model.measurement.toUnit(model.settings[keyPath: key]) },
                set: { if $0.isFinite { model.settings[keyPath: key] = model.measurement.fromUnit($0) } })
    }

    /// A fixed end of the colour range: type a value (negative allowed) or step by one degree. Sensor counts
    /// when there is no temperature model.
    @ViewBuilder
    private func rangeLimit(_ label: String, _ celsius: WritableKeyPath<ProcessingSettings, Double>,
                            counts: WritableKeyPath<ProcessingSettings, Double>) -> some View {
        if let f = model.frame, f.celsius == nil || model.settings.manualInCounts {
            Stepper("\(label): \(Int(model.settings[keyPath: counts])) counts",
                    value: Binding(get: { model.settings[keyPath: counts] }, set: { if $0.isFinite { model.settings[keyPath: counts] = $0 } }),
                    step: 10)
        } else {
            let value = unitBinding(celsius)
            Stepper(value: value, step: 1) {
                HStack {
                    Text(label)
                    Spacer()
                    TextField("", value: value, format: .number.precision(.fractionLength(0...1)))
                        .keyboardType(.numbersAndPunctuation)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                    Text(model.measurement.unit).foregroundStyle(.secondary)
                }
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                measurementSection
                Section("Image") {
                    Picker("Noise reduction", selection: $model.settings.noiseReduction) {
                        Text("Off").tag(0.0); Text("Low").tag(1.5); Text("Medium").tag(2.5); Text("High").tag(3.5)
                    }
                    Picker("Upscaling", selection: $model.settings.upscale) {
                        Text("Off").tag(1); Text("×2").tag(2); Text("×4").tag(4); Text("×8").tag(8); Text("×16").tag(16)
                    }
                    Toggle("AI upscaling", isOn: $model.settings.aiUpscale)
                        .disabled(!AIUpscaler.isAvailable || model.settings.upscale == 1)
                        .help("On-device super-resolution model (macOS / iOS 26+). Display only; readings are unchanged.")
                    Picker("Colour distribution", selection: $model.settings.equalize) {
                        Text("Linear").tag(false); Text("Equalised (more detail)").tag(true)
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
                    Toggle("Repair bad pixels", isOn: $model.settings.repairBadPixels)
                }
                Section {
                    Picker("Highlight", selection: $model.settings.highlight) {
                        ForEach(HighlightMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if model.settings.highlight != .off {
                        if model.settings.highlight != .above {
                            Stepper(String(format: "Lower %.0f °C", model.settings.highlightLow),
                                    value: $model.settings.highlightLow, in: -40...180, step: 1)
                        }
                        if model.settings.highlight != .below {
                            Stepper(String(format: "Upper %.0f °C", model.settings.highlightHigh),
                                    value: $model.settings.highlightHigh, in: -40...180, step: 1)
                        }
                    }
                } header: { Text("Highlight") } footer: { Text("Colours only the temperatures in the chosen band; the rest is grey.") }
                Section {
                    Toggle("Automatic low", isOn: $model.settings.autoLow)
                    if !model.settings.autoLow { rangeLimit("Low", \.manualLowC, counts: \.manualLow) }
                    Toggle("Automatic high", isOn: $model.settings.autoHigh)
                    if !model.settings.autoHigh { rangeLimit("High", \.manualHighC, counts: \.manualHigh) }
                    if model.settings.autoLow || model.settings.autoHigh {
                        Stepper(String(format: "Min. auto range %.1f °C", model.settings.minimumSpan / 25),
                                value: $model.settings.minimumSpan, in: 12...250, step: 12.5)
                    }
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
                } header: { Text("Range") } footer: {
                    Text("Fix one or both ends of the colour scale, e.g. low 0 °C with an automatic high to bring out the ground under a cold sky. Temperatures beyond a fixed end get the palette's end colour.")
                }
                if ThermalPiP.isSupported {
                    Section {
                        Toggle("Open when leaving the app", isOn: $model.pipAuto)
                    } header: { Text("Floating window (Picture in Picture)") } footer: {
                        Text("Keeps the live thermal image with its readings on screen over other apps. Open it any time with the button next to the view menu.")
                    }
                }
                MCPSettingsSection(mcp: model.mcp, enabled: $model.mcpEnabled)
                Section("On-screen readings") {
                    Toggle("Hottest point", isOn: $model.measurement.showMax)
                    Toggle("Coldest point", isOn: $model.measurement.showMin)
                    Toggle("Centre", isOn: $model.measurement.showCenter)
                    Picker("Rule readings", selection: $model.measurement.labelsAtRules) {
                        Text("Next to the rule").tag(true); Text("Top-left corner").tag(false)
                    }
                }
                Section("Alarms") {
                    Toggle("High temperature alarm", isOn: $model.measurement.alarmHighOn)
                    if model.measurement.alarmHighOn {
                        Stepper(String(format: "Above %.0f °C", model.measurement.alarmHigh), value: $model.measurement.alarmHigh, in: -20...180)
                    }
                    Toggle("Low temperature alarm", isOn: $model.measurement.alarmLowOn)
                    if model.measurement.alarmLowOn {
                        Stepper(String(format: "Below %.0f °C", model.measurement.alarmLow), value: $model.measurement.alarmLow, in: -40...100)
                    }
                }
                Section {
                    Picker("View", selection: $model.fusion.mode) {
                        ForEach(ViewMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    VStack(alignment: .leading) {
                        Text("Thermal opacity \(Int(model.fusion.opacity * 100))%")
                        Slider(value: $model.fusion.opacity, in: 0.1...1)
                    }
                    Button(model.fusion.calibrated ? "Recalibrate alignment…" : "Calibrate alignment…") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showFusionCalibration = true }
                    }
                } header: { Text("Phone camera") } footer: {
                    Text("Picture in picture shows the phone camera in a corner (tap it to swap). Fusion blends the thermal image over the photo; Edges draws the photo's outlines over the thermal image. Calibrate the alignment once, then set the distance slider to the object's distance.")
                }
                calibrationSection
                Section("Camera") {
                    LabeledContent("Model", value: model.cameraName ?? "Not connected")
                    LabeledContent("Serial", value: model.serial ?? "–")
                    Text("Snapshots and recordings are in the gallery (and in Files › On My iPhone › ThermalViewer › Media). Snapshots are also copied to Photos.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert("Cover the lens", isPresented: $confirmCalibration) {
                Button("Start") { model.startCalibration(); dismiss() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Cover the lens with something uniform (a lens cap or a piece of plastic) and keep it still for about 2 seconds.")
            }
        }
        .modifier(MCPApprovalAlert(mcp: model.mcp))
    }

    private var measurementSection: some View {
        Section {
            Picker("Temperature range", selection: $model.settings.temperatureRange) {
                ForEach(TemperatureRange.allCases) { Text($0.label).tag($0) }
            }
            .disabled(!model.settings.vendorSensorSetup)
            Picker("Material", selection: Binding(
                get: { MeasurementSettings.materials.first { abs($0.1 - model.measurement.emissivity) < 0.001 }?.0 ?? "Custom" },
                set: { n in if let m = MeasurementSettings.materials.first(where: { $0.0 == n }) { model.measurement.emissivity = m.1 } })) {
                ForEach(MeasurementSettings.materials, id: \.0) { Text($0.0).tag($0.0) }
                Text("Custom").tag("Custom")
            }
            Stepper(String(format: "Emissivity %.2f", model.measurement.emissivity),
                    value: $model.measurement.emissivity, in: 0.05...1, step: 0.01)
            Stepper(String(format: "Reflected %.0f °C", model.measurement.reflectedTemp),
                    value: $model.measurement.reflectedTemp, in: -40...200, step: 1)
            Stepper(String(format: "Distance %.1f m", model.measurement.distance),
                    value: $model.measurement.distance, in: 0.1...50, step: 0.1)
            Stepper(String(format: "Humidity %.0f %%", model.measurement.humidity),
                    value: $model.measurement.humidity, in: 0...100, step: 5)
            Toggle("Automatic ambient", isOn: $model.measurement.ambientAuto)
            if !model.measurement.ambientAuto {
                Stepper(String(format: "Ambient %.0f °C", model.measurement.ambient),
                        value: $model.measurement.ambient, in: -40...60, step: 1)
            }
            Stepper(String(format: "Correction %+.1f °C", model.measurement.offset),
                    value: $model.measurement.offset, in: -10...10, step: 0.5)
            Toggle("Fahrenheit", isOn: $model.measurement.fahrenheit)
        } header: { Text("Measurement") } footer: {
            Text("Automatic range switches to high temperature above 150 °C and back below 130 °C, like the HIKMICRO app. Set ambient to the room or outdoor air temperature. Use Correction to match a reference thermometer.")
        }
    }

    private var calibrationSection: some View {
        Section {
            Text(model.factoryStatus)
            Text(model.calibrationInfo)
            if model.hasLensCalibration {
                Toggle("Use lens-cover calibration", isOn: $model.settings.useLensCalibration)
            }
            if model.calibrating {
                ProgressView(value: model.calibrationProgress) { Text("Calibrating – keep the lens covered") }
            } else {
                Button("Calibrate with lens cover…") { confirmCalibration = true }
                    .disabled(model.serial == nil)
            }
            if model.hasLensCalibration {
                Button("Clear lens-cover calibration", role: .destructive) { model.clearCalibration() }
            }
        } header: { Text("Calibration") } footer: {
            Text("Optional. The factory tables work without it. A lens-cover calibration gives a cleaner image at the current sensor temperature.")
        }
    }
}

/// Settings for the MCP server: AI assistants on the local network read temperatures and set warnings.
struct MCPSettingsSection: View {
    @ObservedObject var mcp: ThermalMCPServer
    @Binding var enabled: Bool
    @State private var copied: String?

    var body: some View {
        Section {
            Toggle("Allow AI assistants on this network", isOn: $enabled)
            if enabled {
                let addresses = ThermalMCPServer.localAddresses()
                if let e = mcp.listenError {
                    Text("Server error: \(e)").font(.footnote).foregroundStyle(.red)
                } else if addresses.isEmpty {
                    Text("No Wi-Fi address: connect this device to the same network as the computer running the assistant.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(addresses, id: \.self) { a in
                    LabeledContent("Address") { Text(url(a)).font(.caption.monospaced()).textSelection(.enabled) }
                }
                if let a = addresses.first {
                    Button(copied == "cmd" ? "Copied" : "Copy Claude Code command") {
                        UIPasteboard.general.string = "claude mcp add --transport http thermal \(url(a))"
                        copied = "cmd"
                    }
                    Button(copied == "url" ? "Copied" : "Copy address") { UIPasteboard.general.string = url(a); copied = "url" }
                }
                LabeledContent("Activity", value: activity)
                Button("Disconnect all assistants", role: .destructive) { mcp.disconnectAll() }
            }
        } header: { Text("AI assistants (MCP)") } footer: {
            Text("An AI assistant on the same Wi-Fi (an MCP client such as Claude Code) can read temperatures and the thermal image, and set up warnings that notify you here and the assistant. Each new assistant needs your approval on this device. Monitoring runs while the app is open or in its floating window.")
        }
        if enabled, !mcp.trusted.isEmpty {
            Section {
                ForEach(mcp.trusted) { t in
                    LabeledContent(t.client, value: t.address)
                }
                .onDelete { offsets in
                    let ids = offsets.map { mcp.trusted[$0].id }
                    for id in ids { mcp.removeTrusted(id) }
                }
            } header: { Text("Always allowed") } footer: {
                Text("These connect without asking. Swipe left to remove. Approval goes by the computer's network address and the assistant's name, so only trust computers on a network you control.")
            }
        }
        if enabled, !mcp.warnings.isEmpty {
            Section {
                ForEach(mcp.warnings) { w in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            if mcp.triggered.contains(w.id) { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                            Text(w.name)
                            if !w.enabled { Text("off").font(.caption).foregroundStyle(.secondary) }
                        }
                        Text(w.summary).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    let ids = offsets.map { mcp.warnings[$0].id }
                    for id in ids { mcp.deleteWarning(id) }
                }
            } header: { Text("Warnings set by AI") } footer: { Text("Swipe left to delete.") }
        }
        if enabled, !mcp.webhooks.isEmpty {
            Section {
                ForEach(mcp.webhooks) { h in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(h.url).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        Text(h.lastResult ?? "Nothing sent yet").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    let ids = offsets.map { mcp.webhooks[$0].id }
                    for id in ids { mcp.deleteWebhook(id) }
                }
            } header: { Text("Webhooks set by AI") } footer: {
                Text("Every warning event is sent to these addresses while monitoring runs. Swipe left to delete.")
            }
        }
    }

    private func url(_ address: String) -> String { "http://\(address):\(ThermalMCPServer.port)/mcp" }

    private var activity: String {
        guard let t = mcp.lastRequest else { return mcp.running ? "Waiting for a connection" : "Starting…" }
        var s = (mcp.lastClient ?? "Client") + ", " + t.formatted(.relative(presentation: .named))
        if mcp.listeners > 0 { s += " · listening" }
        return s
    }
}
