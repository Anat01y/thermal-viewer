import AppKit
import ImageIO
import AVFoundation
import Combine
import Foundation
import P09USB

@MainActor
final class AppModel: ObservableObject {
    @Published var devices: [ThermalDevice] = []
    @Published var selectedDeviceID: String? {
        didSet { if selectedDeviceID != oldValue { startSelected() } }
    }
    @Published var frame: ProcessedFrame?
    @Published var settings = ProcessingSettings() {
        didSet {
            let s = settings
            capture.queue.async { [processor] in processor.settings = s }
            saveSettings()
        }
    }
    @Published var status: String = ""
    @Published var fps: Double = 0
    @Published var calibrating = false
    @Published var calibrationProgress: Double = 0
    @Published var calibrationInfo: String = "Not calibrated"
    @Published var cameraAccessDenied = false
    @Published var lastSnapshotURL: URL?
    @Published var factoryGainLoaded = false
    @Published var factoryStatus = "Factory calibration: not loaded"
    @Published var backgroundProgress: Double?
    @Published var hasLensCalibration = false
    @Published var measurement = MeasurementSettings() {
        didSet {
            let m = measurement
            capture.queue.async { [processor] in processor.measurement = m }
            if let d = try? JSONEncoder().encode(measurement) { UserDefaults.standard.set(d, forKey: "measurementSettings") }
        }
    }
    @Published var recordingSince: Date?
    @Published var rules: [MeasureRule] = []
    @Published var tool: RuleTool = .spot
    @Published var alarm: String?
    private var lastAlarmBeep = Date.distantPast
    private nonisolated(unsafe) var recorder: RecordingWriter?
    private var recordingBase: URL?

    // Accessed only on capture.queue.
    private nonisolated let processor = FrameProcessor()
    private nonisolated(unsafe) var calibrationFrames: [RawFrame] = []
    private nonisolated(unsafe) var calibrationTarget = 0
    private nonisolated(unsafe) var frameTimes: [TimeInterval] = []
    private nonisolated let assembler = FilePacketAssembler()
    /// Set while we expect the camera to send its background file (capture queue only).
    private nonisolated(unsafe) var wantBackground = false
    private nonisolated(unsafe) var restartPending = false
    /// Image frames seen while waiting for the table file without any file packet (give up after 150).
    private nonisolated(unsafe) var framesWithoutFile = 0
    /// Incremented on every device start; a start-up task whose generation is stale must not touch state.
    private var startGeneration = 0
    private var startingDeviceID: String?

    let capture = CaptureController()
    private var observers: [NSObjectProtocol] = []

    var selectedDevice: ThermalDevice? { devices.first { $0.id == selectedDeviceID } }

    static let snapshotDirectory: URL = {
        let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        return pics.appendingPathComponent("ThermalViewer", isDirectory: true)
    }()

    init() {
        loadSettings()
        OfflineProcessor.radiometry = { FactoryTables.radiometry(serial: $0) { nil } }
        let s = settings, m = measurement
        capture.queue.async { [processor] in processor.settings = s; processor.measurement = m }
        capture.onFrame = { [weak self] raw in self?.handle(raw) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            // Finish an open recording so it gets its metadata and shows up in the gallery.
            MainActor.assumeIsolated {
                self?.stopRecording(synchronously: true)
                if let self { self.capture.queue.sync { [processor = self.processor] in processor.flushPattern() } }
            }
        }
        capture.onFilePacket = { [weak self] words in self?.handleFilePacket(words) }
        capture.onError = { [weak self] msg in Task { @MainActor in self?.status = msg } }

        let nc = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshDevices() }
            })
        }
        requestAccessAndStart()
    }

    /// Vendor sensor setup (blocking USB I/O; call off the main and capture queues).
    nonisolated static func configureSensor(locationID loc: UInt32, processor: FrameProcessor, queue: DispatchQueue) {
        var p = [Float](repeating: 0, count: 10)
        var n = -1
        for attempt in 0..<3 where n != 10 {
            if attempt > 0 { usleep(300_000) }
            n = p09_read_nuc_param(loc, 1, &p)
        }
        let k: Float? = n == 10 ? p[0] : nil
        if let k, let regs = SensorSetup.registers(responsivity: k) {
            let failed = regs.filter { p09_set_register(loc, Int32($0.reg), Int32($0.value)) != 0 }
            NSLog("ThermalViewer: sensor setup k=%.4f IT=%d, %d write(s) failed", k, regs[1].value, failed.count)
        } else {
            NSLog("ThermalViewer: NUC_PARAM read failed (%ld); sensor left at defaults", n)
        }
        // Register writes the processor asks for (platform byte on base changes, the set on a range switch), in order.
        let writes = DispatchQueue(label: "thermal.sensor-registers", qos: .userInitiated)
        queue.async {
            processor.responsivity = k
            processor.onSensorRegisters = { regs in
                writes.async {
                    let failed = regs.filter { p09_set_register(loc, Int32($0.reg), Int32($0.value)) != 0 }
                    if regs.count > 1 { NSLog("ThermalViewer: wrote %d sensor registers (IC %d), %d failed", regs.count, regs[0].value, failed.count) }
                }
            }
            processor.forceBaseReselect()
        }
    }
    nonisolated(unsafe) private var lastSetupRequest: Double = 0
    nonisolated(unsafe) private var setupLocation: UInt32?
    nonisolated(unsafe) private var setupQueue: DispatchQueue?

    private func requestAccessAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            refreshDevices()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    self.cameraAccessDenied = !granted
                    if granted { self.refreshDevices() }
                }
            }
        default:
            cameraAccessDenied = true
        }
    }

    func refreshDevices() {
        devices = P09.discover()
        if let sel = selectedDeviceID, devices.contains(where: { $0.id == sel }) {
            // Device notifications also arrive while a start-up is still downloading tables: don't start twice.
            if capture.deviceID == nil && startingDeviceID != sel { startSelected() }
        } else {
            selectedDeviceID = devices.first?.id
            if devices.isEmpty {
                capture.stop()
                frame = nil
                status = "Connect a HIKMICRO P09 camera"
            }
        }
    }

    private func startSelected() {
        guard let dev = selectedDevice else { capture.stop(); return }
        startGeneration += 1
        let generation = startGeneration
        startingDeviceID = dev.id
        let cal = CalibrationStore.load(serial: dev.serial)
        updateCalibrationInfo(cal)
        capture.queue.async { [processor] in
            processor.calibration = cal
            processor.patternSerial = dev.serial
        }
        frame = nil
        status = "Starting \(dev.displayName)…"
        factoryGainLoaded = false
        backgroundProgress = nil
        factoryStatus = "Factory calibration: loading…"
        capture.queue.async { [processor, assembler] in
            processor.gain = nil
            processor.factoryBases = nil
            processor.factoryBases2 = nil
            assembler.reset()
        }
        Task.detached(priority: .userInitiated) { [processor = self.processor, capture = self.capture] in
            let k = FactoryTables.gain(serial: dev.serial) {
                var buf = [UInt8](repeating: 0, count: 65536)
                let n = p09_read_file(dev.locationID, FactoryTables.gainFileType, &buf, buf.count)
                return n > 0 ? Data(buf[0..<n]) : nil
            }
            let radiometry = FactoryTables.radiometry(serial: dev.serial) {
                var buf = [UInt8](repeating: 0, count: 65536)
                let n = p09_read_thermometry(dev.locationID, &buf, buf.count)
                if n <= 0 { NSLog("ThermalViewer: thermometry download failed (%ld)", n) }
                return n > 0 ? Data(buf[0..<n]) : nil
            }
            let nonStat = FactoryTables.nonStationary(serial: dev.serial) {
                var buf = [UInt8](repeating: 0, count: 65536)
                let n = p09_read_file(dev.locationID, FactoryTables.nonStationaryFileType, &buf, buf.count)
                return n > 0 ? Data(buf[0..<n]) : nil
            }
            capture.queue.async { processor.nonStationary = nonStat }
            let wantSetup = capture.queue.sync { processor.settings.vendorSensorSetup }
            await MainActor.run { let q = self.capture.queue; q.async { self.setupLocation = dev.locationID; self.setupQueue = q } }
            if wantSetup {
                Self.configureSensor(locationID: dev.locationID, processor: processor, queue: capture.queue)
            } else {
                capture.queue.async { processor.onSensorRegisters = nil }
            }
            let cachedFile = FactoryTables.cachedBackground(serial: dev.serial)
            let cached = cachedFile.flatMap { FactoryTables.parseBackground($0) }
            let cached2 = cachedFile.flatMap { FactoryTables.parseBackground($0, gear: 2) }
            NSLog("ThermalViewer: start %@ gain=%d cachedBases=%d", dev.serial, k == nil ? 0 : 1, cached?.count ?? -1)
            var wantTables = cached == nil && k != nil
            if wantTables {
                // Ask the camera to send its offset tables in-band at the next stream start (Stream22).
                let r = p09_set_stream_type(dev.locationID, FactoryTables.streamTypeWithBackground)
                if r != 0 {
                    // The camera will not send them: don't wait for a file that never comes.
                    NSLog("ThermalViewer: switching to stream type 0x16 failed (%ld)", r)
                    wantTables = false
                }
            }
            let want = wantTables
            await MainActor.run {
                guard generation == self.startGeneration else { return }   // superseded by a newer start
                self.capture.queue.async {
                    processor.gain = k
                    processor.factoryBases = cached
                    processor.factoryBases2 = cached2
                    processor.radiometry = radiometry
                    self.framesWithoutFile = 0
                    self.wantBackground = want
                }
            }
            await MainActor.run {
                guard generation == self.startGeneration else { return }
                self.startingDeviceID = nil
                self.factoryGainLoaded = k != nil
                if k == nil { self.status = "Could not read factory gain table" }
                self.updateFactoryStatus(gain: k != nil, bases: cached?.count)
                if want {
                    self.backgroundProgress = 0
                    self.factoryStatus = "Downloading factory calibration…"
                }
                // Start (or restart) the stream now that the stream type is settled.
                if self.selectedDeviceID == dev.id { self.capture.start(deviceID: dev.id) }
            }
        }
    }

    private func updateFactoryStatus(gain: Bool, bases: Int?) {
        if gain, let bases {
            factoryStatus = "Factory calibration: \(bases) temperature points"
        } else if gain {
            factoryStatus = "Factory calibration: gain only"
        } else {
            factoryStatus = "Factory calibration: not available"
        }
    }

    // MARK: - Background file (capture queue)

    private nonisolated func handleFilePacket(_ words: [UInt16]) {
        if words.count > 5 && words[4] == 1 { NSLog("ThermalViewer: file packet seq 1, want=%d", wantBackground ? 1 : 0) }
        guard wantBackground else { return }   // already cached: just skip resent packets
        if let file = assembler.add(words) {
            wantBackground = false
            Task { @MainActor in if let s = self.selectedDevice?.serial { self.finishBackground(file, serial: s) } }
        } else {
            let p = assembler.progress
            Task { @MainActor in self.backgroundProgress = p }
        }
    }

    private func finishBackground(_ file: Data, serial: String) {
        guard let dev = selectedDevice, dev.serial == serial else { return }   // camera switched meanwhile
        backgroundProgress = nil
        NSLog("ThermalViewer: background file complete, %d bytes", file.count)
        guard let bases = FactoryTables.parseBackground(file) else {
            factoryStatus = "Factory calibration: could not parse camera data"
            return
        }
        FactoryTables.saveBackground(file, serial: dev.serial)
        let bases2 = FactoryTables.parseBackground(file, gear: 2)
        capture.queue.async { [processor] in processor.factoryBases = bases; processor.factoryBases2 = bases2 }
        updateFactoryStatus(gain: factoryGainLoaded, bases: bases.count)
        // Back to the normal stream, so the camera stops resending the file at every start.
        let loc = dev.locationID
        Task.detached {
            let r = p09_set_stream_type(loc, FactoryTables.streamTypeNormal)
            if r != 0 { NSLog("ThermalViewer: switching to stream type 0x15 failed (%ld)", r) }
        }
    }

    private func updateCalibrationInfo(_ cal: Calibration?) {
        hasLensCalibration = cal != nil
        if let cal {
            let df = DateFormatter()
            df.dateStyle = .short; df.timeStyle = .short
            calibrationInfo = "Lens-cover calibration \(df.string(from: cal.createdAt))"
        } else {
            calibrationInfo = "No lens-cover calibration (optional)"
        }
    }

    // MARK: - Frame path (capture queue)

    private nonisolated func handle(_ raw: RawFrame) {
        if wantBackground && assembler.hasPartial && !restartPending {
            // The file pass ended with gaps: restart the stream so the camera sends it again.
            restartPending = true
            NSLog("ThermalViewer: background incomplete (%d missing), restarting stream", assembler.missingCount)
            Task { @MainActor in
                if let id = self.selectedDeviceID { self.capture.start(deviceID: id) }
                self.capture.queue.asyncAfter(deadline: .now() + 2) { self.restartPending = false }
            }
            return
        }
        if wantBackground {
            // Image frames before the file arrives are not usable yet. If no file packet shows up at all
            // (firmware ignores the request), carry on with the gain table after ~6 s.
            framesWithoutFile = assembler.hasPartial ? 0 : framesWithoutFile + 1
            if framesWithoutFile > 150 {
                wantBackground = false
                NSLog("ThermalViewer: no table file received, continuing without it")
                Task { @MainActor in
                    self.backgroundProgress = nil
                    self.factoryStatus = "Factory calibration: tables not received (gain only)"
                }
            }
            return
        }
        recorder?.append(raw)
        let now = ProcessInfo.processInfo.systemUptime
        frameTimes.append(now)
        frameTimes.removeAll { now - $0 > 1 }
        let currentFPS = Double(frameTimes.count)

        processor.rangeSwitchingPaused = calibrationTarget > 0
        if calibrationTarget > 0 {
            // All frames must share one sensor setup (a range switch mid-capture would give a reference that fits neither).
            if let first = calibrationFrames.first, !FrameProcessor.sameSensorWords(first, raw) { calibrationFrames = [] }
            calibrationFrames.append(raw)
            let progress = Double(calibrationFrames.count) / Double(calibrationTarget)
            if calibrationFrames.count >= calibrationTarget {
                let frames = calibrationFrames
                calibrationFrames = []
                calibrationTarget = 0
                Task { @MainActor in self.finishCalibration(frames) }
            } else {
                Task { @MainActor in self.calibrationProgress = progress }
            }
        }

        guard let processed = processor.process(raw) else { return }
        // The camera lost or never got the vendor sensor setup (frames show power-on defaults): redo it.
        if processed.mode == .factory, !processor.sensorConfigured, processor.settings.vendorSensorSetup,
           let loc = setupLocation, let q = setupQueue, raw.timestamp - lastSetupRequest > 10 || raw.timestamp < lastSetupRequest {
            lastSetupRequest = raw.timestamp
            let p = processor
            DispatchQueue.global(qos: .userInitiated).async { Self.configureSensor(locationID: loc, processor: p, queue: q) }
        }
        if let path = ProcessInfo.processInfo.environment["THERMALVIEWER_DEBUG_PNG"], Int(raw.frameCounter) % 250 == 0,
           let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, processed.image, nil)
            CGImageDestinationFinalize(dest)
        }
        if Int(raw.frameCounter) % 250 == 0 {
            NSLog("ThermalViewer: frame mode=%@ fpa=%.2f range=%.0f-%.0f °C min %.1f max %.1f centre %.1f pix %.2f learned %d", processed.mode.rawValue,
                  processed.fpaTemp, processed.minValue, processed.maxValue, processed.celsius?(processed.minValue) ?? .nan,
                  processed.celsius?(processed.maxValue) ?? .nan, processed.celsius?(processed.centerValue) ?? .nan,
                  processor.lastPixelNoise, processor.residualLearnedFrames)
        }
        Task { @MainActor in
            self.frame = processed
            self.alarm = self.measurement.alarm(processed)
            if self.alarm != nil, Date().timeIntervalSince(self.lastAlarmBeep) > 1.5 {
                self.lastAlarmBeep = Date(); NSSound.beep()
            }
            self.fps = currentFPS
            if self.status.hasPrefix("Starting") { self.status = "" }
        }
    }

    // MARK: - Calibration

    func startCalibration() {
        guard selectedDevice != nil, !calibrating else { return }
        calibrating = true
        calibrationProgress = 0
        capture.queue.async { [self] in
            calibrationFrames = []
            calibrationTarget = 50
        }
    }

    private func finishCalibration(_ frames: [RawFrame]) {
        guard let dev = selectedDevice else { calibrating = false; return }
        let serial = dev.serial
        Task.detached(priority: .userInitiated) {
            let cal = Calibration.build(serial: serial, frames: frames)
            await MainActor.run {
                self.calibrating = false
                guard let cal else { self.status = "Calibration failed"; return }
                do { try CalibrationStore.save(cal) } catch { self.status = "Could not save calibration: \(error.localizedDescription)" }
                self.updateCalibrationInfo(cal)
                self.capture.queue.async { [processor = self.processor] in processor.calibration = cal }
            }
        }
    }

    func clearCalibration() {
        guard let dev = selectedDevice else { return }
        CalibrationStore.delete(serial: dev.serial)
        updateCalibrationInfo(nil)
        capture.queue.async { [processor] in processor.calibration = nil }
    }

    // MARK: - Snapshot

    func snapshot() {
        guard let f = frame else { return }
        do {
            let item = try MediaLibrary.saveSnapshot(f, serial: selectedDevice?.serial ?? "P09",
                                                     model: selectedDevice?.displayName ?? "HIKMICRO P09",
                                                     settings: settings, measurement: measurement, in: Self.snapshotDirectory)
            lastSnapshotURL = item.image
            if let d = try? JSONEncoder().encode(rules) { try? d.write(to: item.base.appendingPathExtension("rules")) }
            status = "Saved \(item.name)"
        } catch {
            status = "Snapshot failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Recording

    func toggleRecording() {
        if recordingSince != nil { stopRecording() } else { startRecording() }
    }

    func startRecording() {
        guard selectedDevice != nil, recordingSince == nil else { return }
        let base = MediaLibrary.newBase(in: Self.snapshotDirectory)
        do {
            let w = try RecordingWriter(url: base.appendingPathExtension("p09rec"),
                                        startTime: ProcessInfo.processInfo.systemUptime)
            recordingBase = base
            recordingSince = Date()
            // Preliminary metadata, so a recording cut short by a crash still has its camera and settings.
            try? MediaLibrary.writeMetadata(base: base, kind: .recording, serial: selectedDevice?.serial ?? "P09",
                                            model: selectedDevice?.displayName ?? "HIKMICRO P09", frame: nil,
                                            settings: settings, measurement: measurement, extra: ["in_progress": true])
            capture.queue.async { self.recorder = w }
        } catch { status = "Could not start recording: \(error.localizedDescription)" }
    }

    func stopRecording(synchronously: Bool = false) {
        guard let base = recordingBase else { return }
        recordingSince = nil
        recordingBase = nil
        let f = frame, s = settings, m = measurement
        let serial = selectedDevice?.serial ?? "P09", name = selectedDevice?.displayName ?? "HIKMICRO P09"
        let finish = {
            guard let w = self.recorder else { return }
            self.recorder = nil
            w.close()
            let frames = w.frameCount, duration = w.duration
            if let f { try? MediaLibrary.writePNG(f.image, to: base.appendingPathExtension("png"), scale: max(1, 384 / max(f.image.width, 1))) }
            try? MediaLibrary.writeMetadata(base: base, kind: .recording, serial: serial, model: name, frame: f,
                                            settings: s, measurement: m,
                                            extra: ["frames": frames, "duration_s": duration])
            Task { @MainActor in self.status = String(format: "Recorded %.1f s", duration) }
        }
        // At quit, wait for the file to be finished before the process exits.
        if synchronously { capture.queue.sync(execute: finish) } else { capture.queue.async(execute: finish) }
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss_SSS"
        return f
    }()

    // MARK: - Settings persistence

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "processingSettings")
        }
    }

    private func loadSettings() {
        if let d = UserDefaults.standard.data(forKey: "measurementSettings"),
           let m = try? JSONDecoder().decode(MeasurementSettings.self, from: d) { measurement = m }
        if let data = UserDefaults.standard.data(forKey: "processingSettings"),
           let s = try? JSONDecoder().decode(ProcessingSettings.self, from: data) {
            settings = s
        }
    }
}
