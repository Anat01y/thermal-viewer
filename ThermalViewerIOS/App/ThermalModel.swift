import Combine
import ExternalAccessory
import Foundation
import Photos
import AudioToolbox
import UIKit
import UserNotifications

@MainActor
final class ThermalModel: ObservableObject {
    @Published var frame: ProcessedFrame?
    @Published var cameraName: String?
    @Published var serial: String?
    @Published var status = "Connect the P09 through the Lightning to USB adapter"
    @Published var fps: Double = 0
    @Published var factoryStatus = "Factory calibration: not loaded"
    @Published var backgroundProgress: Double?
    @Published var calibrating = false
    @Published var calibrationProgress: Double = 0
    @Published var calibrationInfo = "No lens-cover calibration (optional)"
    @Published var hasLensCalibration = false
    @Published var toast: String?
    @Published var measurement = MeasurementSettings() {
        didSet {
            let m = measurement
            queue.async { [processor] in processor.measurement = m }
            if let d = try? JSONEncoder().encode(measurement) { UserDefaults.standard.set(d, forKey: "measurementSettings") }
        }
    }
    @Published var recordingSince: Date?
    @Published var fusion = FusionSettings() {
        didSet {
            if let d = try? JSONEncoder().encode(fusion) { UserDefaults.standard.set(d, forKey: "fusionSettings") }
            camera.wantEdges = fusion.mode == .edges
            if fusion.mode.usesCamera != oldValue.mode.usesCamera || camera.image == nil {
                if fusion.mode.usesCamera { camera.start() } else { camera.stop() }
            }
        }
    }
    @Published var rules: [MeasureRule] = []
    @Published var tool: RuleTool = .spot
    @Published var alarm: String?
    let camera = VisibleCamera()
    /// Floating thermal window over other apps (system Picture in Picture).
    let pip = ThermalPiP()
    private var lastPipPush = Date.distantPast
    @Published var pipAuto = UserDefaults.standard.bool(forKey: "pipAuto") {
        didSet { pip.startsAutomatically = pipAuto; UserDefaults.standard.set(pipAuto, forKey: "pipAuto") }
    }
    private var lastAlarmFeedback = Date.distantPast
    /// MCP server for AI assistants on the local network (off unless enabled in settings).
    let mcp = ThermalMCPServer()
    @Published var mcpEnabled = UserDefaults.standard.bool(forKey: "mcpEnabled") {
        didSet {
            UserDefaults.standard.set(mcpEnabled, forKey: "mcpEnabled")
            if mcpEnabled {
                mcp.start()
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            } else { mcp.stop() }
        }
    }
    /// Names of AI-set warnings that are currently triggered.
    @Published var aiAlert: String?
    private let notificationPresenter = NotificationPresenter()
    private nonisolated(unsafe) var recorder: RecordingWriter?
    private var recordingBase: URL?
    @Published var settings = ProcessingSettings() {
        didSet {
            let s = settings
            queue.async { [processor] in processor.settings = s }
            if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: "processingSettings") }
        }
    }

    let accessory = P09Accessory()
    /// Register writes requested by the processor, written strictly in order (a range switch is 8 writes; the platform
    /// write that follows must not land among them).
    private let registerWrites = AsyncStream.makeStream(of: [(reg: Int, value: Int)].self)
    private let queue = DispatchQueue(label: "thermal.processing", qos: .userInteractive)

    // Processing-queue state.
    private nonisolated let processor = FrameProcessor()
    private nonisolated let assembler = FilePacketAssembler()
    private nonisolated(unsafe) var wantBackground = false
    private nonisolated(unsafe) var busy = false
    private nonisolated(unsafe) var framesWithoutFile = 0
    private nonisolated(unsafe) var debugFrames = 0
    private nonisolated(unsafe) var frameTimes: [TimeInterval] = []
    private nonisolated(unsafe) var calibrationFrames: [RawFrame] = []
    private nonisolated(unsafe) var processTime: TimeInterval = 0
    private nonisolated(unsafe) var dumpSerial = "camera"
    private nonisolated(unsafe) var calibrationTarget = 0
    private var streaming = false
    private var backgroundRetries = 0
    /// Bumped on every connect and disconnect: a start-up task from an older connection stops at its next step.
    private var connectionGeneration = 0
    /// False while the app is in the background (the stream must not be started then).
    private var appActive = true
    private var calibrationGeneration = 0

    init() {
        pip.startsAutomatically = pipAuto
        pip.onStopInBackground = { [weak self] in self?.stopForBackground() }
        pip.onWillStart = { [weak self] in
            guard let self, let f = self.frame else { return }
            self.lastPipPush = Date()
            self.pip.push(f, measurement: self.measurement, alarm: self.alarm != nil)
        }
        UNUserNotificationCenter.current().delegate = notificationPresenter
        mcp.statusProvider = { [weak self] in self?.mcpStatus() ?? [:] }
        mcp.onEvent = { [weak self] e, w in self?.mcpEvent(e, w) }
        // Connection requests while the app is not on screen (floating window): a notification with the answers.
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([UNNotificationCategory(identifier: "mcp-approval", actions: [
            UNNotificationAction(identifier: "allow", title: "Allow"),
            UNNotificationAction(identifier: "always", title: "Always allow"),
            UNNotificationAction(identifier: "deny", title: "Deny", options: .destructive),
        ], intentIdentifiers: [])])
        mcp.onApprovalRequest = { a in
            guard UIApplication.shared.applicationState != .active else { return }
            let content = UNMutableNotificationContent()
            content.title = "Allow AI assistant?"
            content.body = "\(a.client) on \(a.address) wants to read temperatures and set up warnings. Press and hold to answer."
            content.categoryIdentifier = "mcp-approval"
            content.userInfo = ["approval": a.id.uuidString]
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            center.add(UNNotificationRequest(identifier: "mcp-approval-\(a.id.uuidString)", content: content, trigger: nil))
        }
        mcp.onApprovalDecided = { a in
            center.removeDeliveredNotifications(withIdentifiers: ["mcp-approval-\(a.id.uuidString)"])
            center.removePendingNotificationRequests(withIdentifiers: ["mcp-approval-\(a.id.uuidString)"])
        }
        notificationPresenter.onAction = { [weak self] action, info in
            guard let self, let s = info["approval"] as? String, let id = UUID(uuidString: s) else { return }
            switch action {
            case "allow": self.mcp.decide(id, allow: true)
            case "always": self.mcp.decide(id, allow: true, always: true)
            case "deny": self.mcp.decide(id, allow: false)
            default: break   // opened the app: the dialog asks there
            }
        }
        mcp.$triggered.combineLatest(mcp.$warnings)
            .map { t, ws in let n = ws.filter { t.contains($0.id) }.map(\.name); return n.isEmpty ? nil : n.joined(separator: ", ") }
            .removeDuplicates()
            .assign(to: &$aiAlert)
        if mcpEnabled { mcp.start() }
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.mcpEnabled else { return }
                self.mcp.announce("app_terminating", message: "The thermal camera app is quitting: monitoring stops until it is opened again.",
                                  stopsMonitoring: true)
                // Give the notification streams and webhooks a moment to go out.
                RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            }
        }
        let (writes, acc) = (registerWrites.stream, accessory)
        Task { @MainActor in
            for await regs in writes {
                var failed = 0
                for r in regs where !(await acc.setRegister(r.reg, r.value)) { failed += 1 }
                if regs.count > 1 { NSLog("ThermalViewer: wrote %d sensor registers (IC %d), %d failed", regs.count, regs[0].value, failed) }
            }
        }
        if let d = UserDefaults.standard.data(forKey: "processingSettings"),
           let s = try? JSONDecoder().decode(ProcessingSettings.self, from: d) { settings = s }
        OfflineProcessor.radiometry = { FactoryTables.radiometry(serial: $0) { nil } }
        if let d = UserDefaults.standard.data(forKey: "measurementSettings"),
           let m = try? JSONDecoder().decode(MeasurementSettings.self, from: d) { measurement = m }
        if let d = UserDefaults.standard.data(forKey: "fusionSettings"),
           let f = try? JSONDecoder().decode(FusionSettings.self, from: d) { fusion = f }
        let m0 = measurement
        queue.async { [processor] in processor.measurement = m0 }
        if ProcessInfo.processInfo.environment["THERMALVIEWER_FACTORY"] != nil { settings.useLensCalibration = false }
        let s = settings
        queue.async { [processor] in processor.settings = s }
        accessory.onConnect = { [weak self] a in self?.connected(a) }
        accessory.onDisconnect = { [weak self] in self?.disconnected() }
        accessory.onFrame = { [weak self] data in self?.received(data) }
        accessory.connectIfPresent()
    }

    // MARK: Connection

    private func connected(_ a: EAAccessory) {
        NSLog("ThermalViewer: connected %@ %@", a.modelNumber, a.serialNumber)
        cameraName = "HIKMICRO \(a.modelNumber)"
        serial = a.serialNumber
        mcp.announce("camera_connected", message: "Thermal camera \(a.modelNumber) connected; monitoring starts when frames arrive.",
                     stopsMonitoring: false)
        status = "Starting \(a.modelNumber)…"
        let cal = CalibrationStore.load(serial: a.serialNumber)
        updateCalibrationInfo(cal)
        let sn = a.serialNumber
        connectionGeneration += 1
        backgroundRetries = 0
        queue.async { [self] in
            processor.patternSerial = sn
            debugFrames = 0; dumpSerial = sn
            processor.calibration = cal
            processor.gain = nil
            processor.factoryBases = nil
            processor.factoryBases2 = nil
            assembler.reset()
        }
        let generation = connectionGeneration
        Task { await prepareAndStart(serial: a.serialNumber, generation: generation) }
    }

    /// Vendor sensor setup: read the responsivity factor, write the registers, keep register 8 in step with the
    /// selected base. Re-run automatically if frames show the camera at its power-on defaults.
    private var sensorSetupRunning = false
    nonisolated(unsafe) private var lastSetupRequest: Double = 0
    func configureSensor() async {
        guard settings.vendorSensorSetup else {
            queue.async { [processor] in processor.onSensorRegisters = nil }
            return
        }
        guard !sensorSetupRunning else { return }
        sensorSetupRunning = true
        defer { sensorSetupRunning = false }
        var params: [Float]?
        for attempt in 0..<3 where params == nil {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            params = await accessory.readNucParam(1)
        }
        let k = params?[0]
        if let k, let regs = SensorSetup.registers(responsivity: k) {
            var failed = 0
            for r in regs where !(await accessory.setRegister(r.reg, r.value)) { failed += 1 }
            NSLog("ThermalViewer: sensor setup k=%.4f IT=%d, %d write(s) failed", k, regs[1].value, failed)
        } else {
            NSLog("ThermalViewer: NUC_PARAM read failed; sensor left at defaults")
        }
        // Register writes the processor asks for (platform byte on base changes, the set on a range switch), in order.
        let writes = registerWrites.continuation
        queue.async { [processor] in
            processor.responsivity = k
            processor.onSensorRegisters = { regs in writes.yield(regs) }
            processor.forceBaseReselect()
        }
    }

    private func disconnected() {
        mcp.announce("camera_disconnected", message: "The thermal camera was disconnected from the device: warnings are not evaluated until it is connected again.",
                     stopsMonitoring: true)
        if recordingSince != nil { stopRecording() }
        queue.async { [processor] in processor.flushPattern() }
        connectionGeneration += 1
        backgroundRetries = 0
        if calibrating {
            calibrating = false
            queue.async { [self] in calibrationFrames = []; calibrationTarget = 0 }
            toast = "Calibration cancelled: camera disconnected"
        }
        streaming = false
        cameraName = nil
        serial = nil
        frame = nil
        if ThermalPiP.isSupported { pip.showMessage("Camera disconnected") }
        lastPipPush = .distantPast
        backgroundProgress = nil
        status = "Connect the P09 through the Lightning to USB adapter"
    }

    private func prepareAndStart(serial: String, generation: Int) async {
        // Still the same connection? Checked after every step that waits on the camera.
        func current() -> Bool { generation == connectionGeneration && accessory.isConnected }
        // Right after plugging in, the camera ignores commands for a moment: wait until it answers.
        let ready = await accessory.waitUntilReady()
        NSLog("ThermalViewer: camera ready=%d", ready ? 1 : 0)
        guard current() else { return }
        await accessory.stopStream()
        factoryStatus = "Factory calibration: loading…"
        var gain = FactoryTables.gain(serial: serial) { nil }   // cached?
        for attempt in 0..<3 where gain == nil {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            guard current() else { return }
            if let data = await accessory.readFile(FactoryTables.gainFileType) {
                gain = FactoryTables.gain(serial: serial) { data }
            }
        }
        NSLog("ThermalViewer: gain %@", gain == nil ? "missing" : "ok")
        var radiometry = FactoryTables.radiometry(serial: serial) { nil }
        for attempt in 0..<3 where radiometry == nil {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            guard current() else { return }
            if let data = await accessory.readThermometry() {
                radiometry = FactoryTables.radiometry(serial: serial) { data }
            }
        }
        NSLog("ThermalViewer: radiometry %@", radiometry == nil ? "missing" : radiometry!.model)
        guard current() else { return }
        let rm = radiometry
        queue.async { [processor] in processor.radiometry = rm }
        var nsData: Data?
        if FactoryTables.nonStationary(serial: serial, download: { nil }) == nil {
            nsData = await accessory.readFile(FactoryTables.nonStationaryFileType)
        }
        let nonStat = FactoryTables.nonStationary(serial: serial) { nsData }
        NSLog("ThermalViewer: non-stationary file %@", nonStat == nil ? "missing" : "ok")
        queue.async { [processor] in processor.nonStationary = nonStat }
        await configureSensor()
        guard current() else { return }
        let backgroundFile = FactoryTables.cachedBackground(serial: serial)
        let bases = backgroundFile.flatMap { FactoryTables.parseBackground($0) }
        let bases2 = backgroundFile.flatMap { FactoryTables.parseBackground($0, gear: 2) }
        var needBackground = bases == nil && gain != nil
        if needBackground, !(await accessory.setStreamType(FactoryTables.streamTypeWithBackground)) {
            needBackground = false
            factoryStatus = "Factory calibration: camera refused table download"
        }
        guard current() else { return }
        let k = gain, b = bases, b2 = bases2, want = needBackground
        queue.async { [self] in
            processor.gain = k
            processor.factoryBases = b
            processor.factoryBases2 = b2
            wantBackground = want
        }
        if want {
            backgroundProgress = 0
            factoryStatus = "Reading factory calibration…"
        } else if !factoryStatus.contains("refused") {
            updateFactoryStatus(gain: k != nil, bases: b?.count)
        }
        // In the background: leave the stream off; resume() starts it when the app comes back.
        guard appActive else { NSLog("ThermalViewer: start-up finished in background, stream deferred"); return }
        await accessory.startStream()
        guard current() else { return }
        streaming = true
        watchStream()
    }

    /// Restarts the stream if no frames arrive (the first start after plugging in is sometimes ignored).
    private var lastDataTime = Date.distantPast
    private func watchStream() {
        Task {
            for attempt in 1...6 {
                try? await Task.sleep(for: .seconds(3))
                guard accessory.isConnected, streaming else { return }
                if Date().timeIntervalSince(lastDataTime) < 2 { return }
                NSLog("ThermalViewer: no frames, restarting stream (attempt %d)", attempt)
                await accessory.stopStream()
                try? await Task.sleep(for: .milliseconds(300))
                await accessory.startStream()
            }
            status = "The camera is not sending images. Unplug it and plug it in again."
        }
    }

    private func updateFactoryStatus(gain: Bool, bases: Int?) {
        if gain, let bases { factoryStatus = "Factory calibration: \(bases) temperature points" }
        else if gain { factoryStatus = "Factory calibration: gain only" }
        else { factoryStatus = "Factory calibration: not available" }
    }

    func pause() {
        queue.async { [processor] in processor.flushPattern() }
        // Keep streaming for the floating window. When it starts automatically it may only report so just after
        // the app went to the background: decide a moment later.
        if pip.isActive { return }
        if pipAuto && pip.isPossible {
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if !pip.isActive && UIApplication.shared.applicationState == .background { stopForBackground() }
            }
            return
        }
        stopForBackground()
    }

    private func stopForBackground() {
        announceWithTime("app_paused", "The thermal camera app left the screen: monitoring, events and tool calls pause until it is opened again.")
        appActive = false
        if fusion.mode.usesCamera { camera.stop() }
        guard streaming else { return }
        streaming = false
        Task { await accessory.stopStream() }
    }

    func resume() {
        appActive = true
        if mcpEnabled { mcp.restartIfNeeded() }
        if fusion.mode.usesCamera { camera.start() }
        if !accessory.isConnected { accessory.connectIfPresent(); return }
        guard !streaming else { return }
        streaming = true
        Task { await accessory.startStream(); watchStream() }
    }

    // MARK: Frames

    private func received(_ data: Data) {
        lastDataTime = Date()
        guard data.count == FrameLayout.wordCount * 2 else { return }
        queue.async { [self] in
            let words = data.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
            if FilePacketAssembler.isFilePacket(words) { handleFilePacket(words); return }
            if words[0] == 0x5555 && words[1] == 0x5555 { return }   // filler frame at stream start
            handle(RawFrame(words: words, timestamp: ProcessInfo.processInfo.systemUptime))
        }
    }

    private nonisolated func handleFilePacket(_ words: [UInt16]) {
        guard wantBackground else { return }
        if let file = assembler.add(words) {
            wantBackground = false
            Task { @MainActor in self.finishBackground(file) }
        } else {
            let p = assembler.progress
            Task { @MainActor in self.backgroundProgress = p }
        }
    }

    private func finishBackground(_ file: Data) {
        backgroundProgress = nil
        guard let serial, let bases = FactoryTables.parseBackground(file) else {
            factoryStatus = "Factory calibration: could not parse camera data"
            return
        }
        FactoryTables.saveBackground(file, serial: serial)
        let bases2 = FactoryTables.parseBackground(file, gear: 2)
        queue.async { [processor] in processor.factoryBases = bases; processor.factoryBases2 = bases2 }
        updateFactoryStatus(gain: true, bases: bases.count)
        Task { _ = await accessory.setStreamType(FactoryTables.streamTypeNormal) }
    }

    private nonisolated func handle(_ raw: RawFrame) {
        if wantBackground {
            framesWithoutFile = assembler.hasPartial ? 0 : framesWithoutFile + 1
            if framesWithoutFile > 150 {
                // The camera did not send its tables: carry on with what we have.
                wantBackground = false
                Task { @MainActor in
                    self.backgroundProgress = nil
                    self.factoryStatus = "Factory calibration: tables not received"
                    // Back to the normal stream so the camera stops sending table packets at every start.
                    _ = await self.accessory.setStreamType(FactoryTables.streamTypeNormal)
                }
                return
            }
            if assembler.hasPartial {
                // The file pass ended with gaps: restart the stream so the camera sends it again.
                assembler.reset()
                Task { @MainActor in self.restartForBackground() }
            }
            return
        }
        recorder?.append(raw)
        let now = raw.timestamp
        frameTimes.append(now)
        frameTimes.removeAll { now - $0 > 1 }
        let fps = Double(frameTimes.count)
        debugFrames += 1

        if ProcessInfo.processInfo.environment["THERMALVIEWER_DUMP"] != nil, debugFrames >= 100, debugFrames < 150 {
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dump_\(dumpSerial).raw")
            if debugFrames == 100 { try? Data().write(to: url) }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(raw.words.withUnsafeBufferPointer { Data(buffer: $0) }); try? h.close()
            }
        }
        processor.rangeSwitchingPaused = calibrationTarget > 0
        if calibrationTarget > 0 {
            // All frames must share one sensor setup (a range switch mid-capture would give a reference that fits neither).
            if let first = calibrationFrames.first, !FrameProcessor.sameSensorWords(first, raw) { calibrationFrames = [] }
            calibrationFrames.append(raw)
            let progress = Double(calibrationFrames.count) / Double(calibrationTarget)
            if calibrationFrames.count >= calibrationTarget {
                let frames = calibrationFrames
                calibrationFrames = []; calibrationTarget = 0
                Task { @MainActor in self.finishCalibration(frames) }
            } else {
                Task { @MainActor in self.calibrationProgress = progress }
            }
        }
        if busy { return }   // drop display frames if the UI is behind
        let t0 = ProcessInfo.processInfo.systemUptime
        guard let processed = processor.process(raw) else { return }
        if processed.mode == .factory, !processor.sensorConfigured, processor.settings.vendorSensorSetup,
           raw.timestamp - lastSetupRequest > 10 || raw.timestamp < lastSetupRequest {
            lastSetupRequest = raw.timestamp
            Task { @MainActor in await self.configureSensor() }
        }
        processTime += ProcessInfo.processInfo.systemUptime - t0
        if debugFrames % 125 == 0 {
            NSLog("ThermalViewer: processing %.1f ms/frame (upscale x%d, %dx%d)", processTime / 125 * 1000,
                  processor.settings.upscale, processed.image.width, processed.image.height)
            processTime = 0
            let v = processed.values
            let mean = v.reduce(0, +) / Float(v.count)
            let sd = (v.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(v.count)).squareRoot()
            NSLog("ThermalViewer: frame mode=%@ fpa=%.2f range=%.0f-%.0f sd=%.2f display=%.0f-%.0f  °C min %.1f max %.1f centre %.1f",
                  processed.mode.rawValue, processed.fpaTemp, processed.minValue, processed.maxValue, sd,
                  processed.displayLow, processed.displayHigh, processed.celsius?(processed.minValue) ?? .nan,
                  processed.celsius?(processed.maxValue) ?? .nan, processed.celsius?(processed.centerValue) ?? .nan)
            if ProcessInfo.processInfo.environment["THERMALVIEWER_DEBUG_PNG"] != nil,
               let png = UIImage(cgImage: processed.image).pngData() {
                let name = processed.mode == .lensCover ? "debug_lens.png" : "debug_factory.png"
                try? png.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(name))
            }
            if debugFrames == 250, ProcessInfo.processInfo.environment["THERMALVIEWER_AUTOCAL"] != nil {
                Task { @MainActor in self.startCalibration() }
            }
        }
        busy = true
        Task { @MainActor in
            // A frame still in flight when the camera was unplugged must not bring back its image.
            guard self.accessory.isConnected else { self.queue.async { self.busy = false }; return }
            self.frame = processed
            self.fps = fps
            self.checkAlarm(processed)
            self.mcp.update(frame: processed, rules: self.rules)
            // Drawn for the floating window only while it is open; when closed, a frame now and then keeps the layer
            // ready to open (it gets the newest frame as it opens).
            if ThermalPiP.isSupported, self.pip.isActive || Date().timeIntervalSince(self.lastPipPush) > 5 {
                self.lastPipPush = Date()
                self.pip.push(processed, measurement: self.measurement, alarm: self.alarm != nil)
            }
            if self.status.hasPrefix("Starting") { self.status = "" }
            self.queue.async { self.busy = false }
        }
    }

    // MARK: AI assistants (MCP)

    private func mcpStatus() -> [String: Any] {
        let m = measurement
        var d: [String: Any] = [
            "camera_connected": accessory.isConnected,
            "camera": cameraName ?? "none",
            "streaming": streaming,
            "app_state": UIApplication.shared.applicationState == .active ? "foreground"
                : pip.isActive ? "background, floating window open" : "background (camera stream stopped)",
            "fps": (fps * 10).rounded() / 10,
            "temperature_range_setting": settings.temperatureRange.label,
            "factory_calibration": factoryStatus,
            "measurement": [
                "emissivity": m.emissivity, "reflected_temperature_c": m.reflectedTemp, "distance_m": m.distance,
                "humidity_percent": m.humidity, "ambient_c": m.ambientAuto ? "automatic" as Any : m.ambient as Any,
                "offset_c": m.offset,
            ] as [String: Any],
            "display_unit": m.unit,
        ]
        var alarms: [String: Any] = [:]
        if m.alarmHighOn { alarms["high_c"] = m.alarmHigh }
        if m.alarmLowOn { alarms["low_c"] = m.alarmLow }
        if !alarms.isEmpty { d["app_alarms"] = alarms }
        if let alarm { d["app_alarm_active"] = alarm }
        return d
    }

    /// Sends an event that the app is about to stop monitoring, with a few seconds of background time so the
    /// notification streams and webhooks deliver it before iOS suspends the app.
    private func announceWithTime(_ type: String, _ message: String) {
        guard mcpEnabled else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "thermal-mcp-event")
        mcp.announce(type, message: message, stopsMonitoring: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    private func mcpEvent(_ e: ThermalEvent, _ w: ThermalWarning?) {
        guard let w, w.notifyDevice, e.type == "warning_triggered" || e.type == "warning_cleared" else { return }
        let triggered = e.type == "warning_triggered"
        if triggered, UIApplication.shared.applicationState == .active {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        let content = UNMutableNotificationContent()
        content.title = triggered ? "⚠️ \(w.name)" : "\(w.name): back to normal"
        content.body = e.message
        if triggered { content.sound = .default; content.interruptionLevel = .timeSensitive }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "thermal-warning-\(e.seq)", content: content, trigger: nil))
    }

    private func checkAlarm(_ f: ProcessedFrame) {
        alarm = measurement.alarm(f)
        guard alarm != nil, Date().timeIntervalSince(lastAlarmFeedback) > 1.5 else { return }
        lastAlarmFeedback = Date()
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        AudioServicesPlaySystemSound(1005)
    }

    private func restartForBackground() {
        backgroundRetries += 1
        guard backgroundRetries <= 3 else {
            backgroundProgress = nil
            factoryStatus = "Factory calibration: table download incomplete"
            queue.async { self.wantBackground = false }
            Task { _ = await accessory.setStreamType(FactoryTables.streamTypeNormal) }
            return
        }
        Task {
            await accessory.stopStream()
            try? await Task.sleep(for: .milliseconds(300))
            await accessory.startStream()
        }
    }

    // MARK: Lens-cover calibration

    func startCalibration() {
        NSLog("ThermalViewer: startCalibration serial=%@ calibrating=%d", serial ?? "nil", calibrating ? 1 : 0)
        guard serial != nil, !calibrating else { return }
        calibrating = true
        calibrationProgress = 0
        calibrationGeneration += 1
        let generation = calibrationGeneration
        queue.async { [self] in calibrationFrames = []; calibrationTarget = 50 }
        if !streaming { resume() }
        Task {
            try? await Task.sleep(for: .seconds(6))
            // Only time out this calibration, not a newer one started within the 6 s.
            if generation == calibrationGeneration && calibrating && calibrationProgress == 0 {
                calibrating = false
                queue.async { [self] in calibrationFrames = []; calibrationTarget = 0 }
                toast = "Calibration failed: no image from the camera. Reconnect it and try again."
            }
        }
    }

    private func finishCalibration(_ frames: [RawFrame]) {
        guard let serial else { calibrating = false; return }
        Task.detached(priority: .userInitiated) {
            let cal = Calibration.build(serial: serial, frames: frames)
            await MainActor.run {
                self.calibrating = false
                guard let cal else { NSLog("ThermalViewer: calibration build failed"); self.toast = "Calibration failed"; return }
                do { try CalibrationStore.save(cal); NSLog("ThermalViewer: calibration saved, %d bad pixels", cal.badPixelCount) }
                catch {
                    NSLog("ThermalViewer: calibration save failed: %@", "\(error)")
                    self.toast = "Could not save calibration: \(error.localizedDescription)"
                    return
                }
                self.toast = "Calibration done – remove the cover"
                self.updateCalibrationInfo(cal)
                self.settings.useLensCalibration = true
                self.queue.async { [processor = self.processor] in processor.calibration = cal }
            }
        }
    }

    func clearCalibration() {
        guard let serial else { return }
        CalibrationStore.delete(serial: serial)
        updateCalibrationInfo(nil)
        queue.async { [processor] in processor.calibration = nil }
    }

    private func updateCalibrationInfo(_ cal: Calibration?) {
        hasLensCalibration = cal != nil
        if let cal {
            calibrationInfo = "Lens-cover calibration \(cal.createdAt.formatted(date: .abbreviated, time: .shortened))"
        } else {
            calibrationInfo = "No lens-cover calibration (optional)"
        }
    }

    // MARK: Snapshot and recording

    static var mediaDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Media")
    }

    func snapshot() {
        guard let f = frame else { return }
        do {
            let item = try MediaLibrary.saveSnapshot(f, serial: serial ?? "P09", model: cameraName ?? "HIKMICRO P09",
                                                     settings: settings, measurement: measurement, in: Self.mediaDirectory)
            if let rulesData = try? JSONEncoder().encode(rules) {
                try? rulesData.write(to: item.base.appendingPathExtension("rules"))
            }
            if fusion.mode.usesCamera, let v = camera.image, let ui = UIImage(cgImage: v).jpegData(compressionQuality: 0.9) {
                try? ui.write(to: item.base.appendingPathExtension("jpg"))
            }
        } catch { toast = "Could not save: \(error.localizedDescription)"; return }
        guard let img = MediaLibrary.loadImage(MediaLibrary.items(in: Self.mediaDirectory).first?.image ?? URL(fileURLWithPath: "/")) else {
            toast = "Saved to gallery"; return
        }
        let image = UIImage(cgImage: img)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
            Task { @MainActor in
                guard st == .authorized || st == .limited else { self.toast = "Saved to gallery"; return }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetCreationRequest.creationRequestForAsset(from: image)
                }) { ok, _ in Task { @MainActor in self.toast = ok ? "Saved to gallery and Photos" : "Saved to gallery" } }
            }
        }
    }

    func toggleRecording() {
        if recordingSince != nil { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard serial != nil, frame != nil else { return }
        let base = MediaLibrary.newBase(in: Self.mediaDirectory)
        do {
            let w = try RecordingWriter(url: base.appendingPathExtension("p09rec"), startTime: ProcessInfo.processInfo.systemUptime)
            recordingBase = base
            recordingSince = Date()
            // Preliminary metadata, so a recording cut short by a crash still has its camera and settings.
            try? MediaLibrary.writeMetadata(base: base, kind: .recording, serial: serial ?? "P09",
                                            model: cameraName ?? "HIKMICRO P09", frame: nil,
                                            settings: settings, measurement: measurement, extra: ["in_progress": true])
            queue.async { self.recorder = w }
        } catch { toast = "Could not start recording" }
    }

    private func stopRecording() {
        guard let base = recordingBase else { return }
        recordingSince = nil
        recordingBase = nil
        let f = frame, s = settings, m = measurement, sn = serial ?? "P09", name = cameraName ?? "HIKMICRO P09"
        queue.async {
            guard let w = self.recorder else { return }
            self.recorder = nil
            w.close()
            if let f { try? MediaLibrary.writePNG(f.image, to: base.appendingPathExtension("png"), scale: max(1, 384 / max(f.image.width, 1))) }
            try? MediaLibrary.writeMetadata(base: base, kind: .recording, serial: sn, model: name, frame: f, settings: s,
                                            measurement: m, extra: ["frames": w.frameCount, "duration_s": w.duration])
            let d = w.duration
            Task { @MainActor in self.toast = String(format: "Recorded %.1f s", d) }
        }
    }
}

/// Shows warning notifications as banners while the app is on screen too, and passes on notification answers.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    @MainActor var onAction: ((String, [AnyHashable: Any]) -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let info = response.notification.request.content.userInfo
        Task { @MainActor in
            self.onAction?(action, info)
            completionHandler()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
