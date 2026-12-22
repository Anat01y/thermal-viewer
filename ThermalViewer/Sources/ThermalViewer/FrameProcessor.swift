import Accelerate
import CoreGraphics
import Foundation

enum Rotation: Int, CaseIterable, Identifiable, Codable {
    case r0 = 0, r90 = 90, r180 = 180, r270 = 270
    var id: Int { rawValue }
    var label: String { "\(rawValue)°" }
}

struct ProcessingSettings: Equatable, Codable {
    var palette: Palette = .ironbow
    /// 0 = off, up to 0.9 = strong temporal smoothing.
    var temporalSmoothing: Double = 0.5
    var destripe: Bool = true
    var repairBadPixels: Bool = true
    /// Each end of the colour range is automatic (follows the scene) or fixed (the manual value below).
    var autoLow: Bool = true
    var autoHigh: Bool = true
    /// Manual display range in °C (used for the fixed ends when temperatures are available).
    var manualLowC: Double = 0
    var manualHighC: Double = 20
    /// Manual display range in raw counts (used for the fixed ends when there is no temperature model).
    var manualLow: Double = 3800
    var manualHigh: Double = 4400
    /// Fixed ends use the count values even with a temperature model: settings and captures from versions
    /// that only had count limits keep their range until the user enters temperatures.
    var manualInCounts: Bool = false
    var rotation: Rotation = .r0
    var mirror: Bool = false
    /// Prefer the lens-cover calibration over the factory tables when one exists.
    var useLensCalibration: Bool = false
    /// Learn and remove the remaining static pixel pattern while the camera moves.
    var removePattern: Bool = true
    /// Use the vendor's SSN (small corrections, learns big ones only while the camera turns) instead of
    /// our learner. Meant for when the sensor registers match the factory tables.
    var vendorSSN: Bool = false
    /// Configure the camera's sensor registers as the vendor app does (then its exact NUC formula applies).
    var vendorSensorSetup: Bool = true
    /// Vendor-style spatial noise filter (3DNR SNF) on the displayed image (temperatures are not affected).
    var spatialFilter: Bool = true
    /// Spatial filter window in multiples of the measured pixel noise.
    var spatialStrength: Double = 2.5
    /// Upscale with the system's on-device super-resolution model instead of bicubic (display only; needs
    /// macOS / iOS 26 and supported hardware, otherwise bicubic is used).
    var aiUpscale: Bool = false
    /// Camera temperature range: normal (up to ~150 °C), high (up to ~650 °C), or automatic as the vendor app
    /// (switch up above 150 °C, down below 130 °C). Needs the vendor sensor setup.
    var temperatureRange: TemperatureRange = .auto
    /// Vendor-style temporal noise filter (3DNR TNF) on the measured values.
    var temporalFilter: Bool = true
    /// Smallest automatic display span, in counts (about 25 counts per °C).
    var minimumSpan: Double = 50
    /// Display upscaling (1 = off, 2, 4, 8, 16): bicubic interpolation of the temperature field before colouring.
    var upscale: Int = 4
    /// Colour distribution: linear in temperature, or histogram-equalised (more detail in busy scenes).
    var equalize: Bool = false
    /// Highlight mode: colour only pixels in a temperature band, the rest in grey.
    var highlight: HighlightMode = .off
    var highlightLow: Double = 30      // °C
    var highlightHigh: Double = 40     // °C

    init() {}
    init(from decoder: Decoder) throws {
        // Tolerate settings saved by older versions (missing keys keep their defaults).
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ProcessingSettings()
        palette = (try? c.decode(Palette.self, forKey: .palette)) ?? d.palette
        temporalSmoothing = (try? c.decode(Double.self, forKey: .temporalSmoothing)) ?? d.temporalSmoothing
        destripe = (try? c.decode(Bool.self, forKey: .destripe)) ?? d.destripe
        repairBadPixels = (try? c.decode(Bool.self, forKey: .repairBadPixels)) ?? d.repairBadPixels
        // Older versions had one switch for both ends.
        let both = try? decoder.container(keyedBy: LegacyKeys.self).decode(Bool.self, forKey: .autoRange)
        autoLow = (try? c.decode(Bool.self, forKey: .autoLow)) ?? both ?? d.autoLow
        autoHigh = (try? c.decode(Bool.self, forKey: .autoHigh)) ?? both ?? d.autoHigh
        manualLow = (try? c.decode(Double.self, forKey: .manualLow)) ?? d.manualLow
        manualHigh = (try? c.decode(Double.self, forKey: .manualHigh)) ?? d.manualHigh
        manualLowC = (try? c.decode(Double.self, forKey: .manualLowC)) ?? d.manualLowC
        manualHighC = (try? c.decode(Double.self, forKey: .manualHighC)) ?? d.manualHighC
        manualInCounts = (try? c.decode(Bool.self, forKey: .manualInCounts))
            ?? (both == false && !c.contains(.manualLowC))
        rotation = (try? c.decode(Rotation.self, forKey: .rotation)) ?? d.rotation
        mirror = (try? c.decode(Bool.self, forKey: .mirror)) ?? d.mirror
        useLensCalibration = (try? c.decode(Bool.self, forKey: .useLensCalibration)) ?? d.useLensCalibration
        removePattern = (try? c.decode(Bool.self, forKey: .removePattern)) ?? d.removePattern
        minimumSpan = (try? c.decode(Double.self, forKey: .minimumSpan)) ?? d.minimumSpan
        upscale = (try? c.decode(Int.self, forKey: .upscale)) ?? d.upscale
        equalize = (try? c.decode(Bool.self, forKey: .equalize)) ?? d.equalize
        highlight = (try? c.decode(HighlightMode.self, forKey: .highlight)) ?? d.highlight
        highlightLow = (try? c.decode(Double.self, forKey: .highlightLow)) ?? d.highlightLow
        highlightHigh = (try? c.decode(Double.self, forKey: .highlightHigh)) ?? d.highlightHigh
        vendorSSN = (try? c.decode(Bool.self, forKey: .vendorSSN)) ?? d.vendorSSN
        vendorSensorSetup = (try? c.decode(Bool.self, forKey: .vendorSensorSetup)) ?? d.vendorSensorSetup
        spatialFilter = (try? c.decode(Bool.self, forKey: .spatialFilter)) ?? d.spatialFilter
        spatialStrength = (try? c.decode(Double.self, forKey: .spatialStrength)) ?? d.spatialStrength
        temporalFilter = (try? c.decode(Bool.self, forKey: .temporalFilter)) ?? d.temporalFilter
        aiUpscale = (try? c.decode(Bool.self, forKey: .aiUpscale)) ?? d.aiUpscale
        temperatureRange = (try? c.decode(TemperatureRange.self, forKey: .temperatureRange)) ?? d.temperatureRange
    }
    private enum LegacyKeys: String, CodingKey { case autoRange }
    /// Noise reduction level for the UI: 0 = off, else spatial window in noise multiples.
    var noiseReduction: Double {
        get { spatialFilter ? spatialStrength : 0 }
        set { spatialFilter = newValue > 0; if newValue > 0 { spatialStrength = newValue } }
    }
}

enum TemperatureRange: String, CaseIterable, Identifiable, Codable {
    case auto = "Auto", normal = "Normal", high = "High"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Automatic"
        case .normal: return "Normal (−20…150 °C)"
        case .high: return "High temperature (100…650 °C)"
        }
    }
}

enum HighlightMode: String, CaseIterable, Identifiable, Codable {
    case off = "Off", above = "Above", below = "Below", between = "Between", outside = "Outside"
    var id: String { rawValue }
}

enum CorrectionMode: String {
    case lensCover = "Lens-cover calibration"
    case factory = "Factory calibration"
    case none = "Uncorrected"
}

struct PixelPoint: Equatable {
    var x: Int
    var y: Int
}

/// Result of processing one frame, already oriented for display.
struct ProcessedFrame {
    var width: Int
    var height: Int
    /// Corrected values in raw-count units, row-major, display orientation, before temporal smoothing
    /// (what readings use, like the vendor). The image is drawn from the smoothed values.
    var values: [Float]
    var image: CGImage
    var minValue: Float
    var minPoint: PixelPoint
    var maxValue: Float
    var maxPoint: PixelPoint
    var centerValue: Float
    var displayLow: Float
    var displayHigh: Float
    var calibrated: Bool
    var mode: CorrectionMode
    /// FPA (sensor) temperature in °C, estimated from the reference column like the original app.
    var fpaTemp: Float
    var sensorWords: (UInt16, UInt16, UInt16)
    var raw: RawFrame
    /// Counts -> °C for this frame (nil when no radiometric calibration is available).
    var celsius: ((Float) -> Float)?
    /// The camera was in its high temperature range.
    var highRange = false

    func value(at p: PixelPoint) -> Float? {
        guard p.x >= 0, p.y >= 0, p.x < width, p.y < height else { return nil }
        return values[p.y * width + p.x]
    }
}

/// Turns raw P09 frames into corrected, colour-mapped images. Not thread-safe: call from one queue.
final class FrameProcessor: @unchecked Sendable {
    var settings = ProcessingSettings()
    var calibration: Calibration? {
        didSet { resetState() }
    }
    /// Factory per-pixel gain (96x96, 1.0 = nominal), applied to the offset-corrected signal.
    var gain: [Float]?
    /// Factory offset tables per FPA temperature (from the camera's background file).
    var factoryBases: [FactoryNUC.Base]? {
        didSet { resetState() }
    }
    /// Radiometric model for °C readings, and the object parameters it uses.
    var radiometry: RadiometricConverter?
    var measurement = MeasurementSettings()
    private var fpaFiltered: Float?
    private var currentBase = -1
    /// Fitted scale of the offset table's fine pattern (see factoryCorrect).
    private var baseX: Float?
    private var framesSinceSearch = 0
    private(set) var lastMode: CorrectionMode = .none

    private let w = FrameLayout.imageWidth    // 96
    private let h = FrameLayout.imageHeight   // 96
    private let x0 = FrameLayout.imageX       // 2
    private let y0 = FrameLayout.imageY       // 4
    private let rw = FrameLayout.width        // raw row stride (100)
    private var smoothed: [Float]?
    /// Scene-based estimate of the remaining fixed pixel pattern, learned while the camera moves.
    private var residual: [Float]?
    private var motionRef: [Float]?
    private(set) var residualLearnedFrames = 0
    // Vendor silent-shutterless (SSN) state: small static correction (+-3), previous SSN input,
    // fraction of pixels that changed at the last SSN step, update counters, FPA at the last reset.
    // Vendor path (sensor registers configured as the vendor app does): cavity temperature history,
    // selected base, cavity value at the last selection, smoothed per-column blind offsets.
    private var cavHistory: [Int] = []
    private var cavRejected = 0
    /// File 0x0A coefficients (see FactoryTables.nonStationary); nil = no level compensation (offset 5000).
    var nonStationary: [Double]?
    private var lastCavC: Float = 0
    // Warm-up speed (degC/min) as the vendor estimates it.
    private var speedLastCav: Float?, speedLastT: Double = 0, speedSample: Float = 0, speedStarted = false
    private var speedRing: [Float] = []
    private var vendorBase = -1
    private var vendorBaseCav = 0
    private var vendorColOff: [Float]?
    /// Called (on the processing queue) with sensor registers to write, in order: the platform byte when the vendor
    /// path selects another base (register 8, or 9 in the high range), and the whole set on a range switch.
    var onSensorRegisters: (([(reg: Int, value: Int)]) -> Void)?
    /// The camera's responsivity factor (NUC_PARAM type 1 slot 0), needed for the range-switch registers.
    var responsivity: Float?
    /// High temperature range tables (second table of the background file).
    var factoryBases2: [FactoryNUC.Base]?
    /// Select the base again on the next frame (and report its platform value): after (re)configuring the sensor.
    func forceBaseReselect() { vendorBase = -1; rangeFailures = 0 }
    /// True when the last frame was corrected with the vendor formula (camera registers configured, either range).
    private(set) var sensorConfigured = false
    /// True when the last processed frame was in the high temperature range.
    private(set) var sensorHighRange = false
    // Range switching: frames still to hold (last good image shown) while the sensor settles, the range of the
    // previous frame, the last switch request, and the requested range until the camera reports it.
    private var holdFrames = 0
    private var lastOutput: ProcessedFrame?
    private var lastFrameHigh: Bool?
    private var lastRangeRequest: Double = -100
    private var pendingHigh: Bool?
    /// Requests in a row that the camera did not follow; after 3 stop trying (each holds the image) until the
    /// sensor is set up again.
    private var rangeFailures = 0
    /// No range switches meanwhile (set while a lens-cover calibration collects frames).
    var rangeSwitchingPaused = false
    /// Last time the platform byte was re-sent because the frame showed another value (high range: word 3 = reg 9).
    private var lastPlatformFix: Double = -100
    private var ssnStatic: [Float]?
    private var ssnPrev: [Int32]?
    private var ssnChangedFraction: Float = 0
    private var ssnFrame = 0, ssnStaticUpdates = 0, ssnMotionUpdates = 0
    private var ssnResetFPA: Float?
    private var gyroMoving = false
    private var temporalPrev: [Float]?
    private var temporalNoise: Float = 5
    /// Camera whose learned pattern is loaded/saved (Application Support/ThermalViewer/Factory/<serial>_pattern.bin).
    var patternSerial: String? {
        didSet {
            guard patternSerial != oldValue else { return }
            // Keep what was learned for the previous camera before switching (camera swap).
            if let old = oldValue { flushPattern(serial: patternKey(old, patternVariant)) }
            residual = patternSerial.flatMap { loadLearnedPattern(patternKey($0, patternVariant)) }
            residualLearnedFrames = residual == nil ? 0 : 100
            unsavedLearnedFrames = 0
            motionRef = nil
            ssnStatic = nil; ssnPrev = nil; ssnResetFPA = nil; temporalPrev = nil
        }
    }
    /// The pattern left after the vendor-path correction (sensor registers configured) differs from the one after
    /// the default-register correction, so each is learned and saved separately (<serial>_v for the vendor path).
    /// The high range (other integration time and gain) has its own pattern too (<serial>_h).
    private enum PatternVariant { case plain, vendor, high }
    private var patternVariant = PatternVariant.plain
    private func patternKey(_ serial: String, _ v: PatternVariant) -> String {
        switch v { case .plain: return serial; case .vendor: return serial + "_v"; case .high: return serial + "_h" }
    }
    private func selectPattern(_ v: PatternVariant) {
        guard v != patternVariant else { return }
        if let sn = patternSerial { flushPattern(serial: patternKey(sn, patternVariant)) }
        patternVariant = v
        residual = patternSerial.flatMap { loadLearnedPattern(patternKey($0, v)) }
        residualLearnedFrames = residual == nil ? 0 : 100
        unsavedLearnedFrames = 0
        motionRef = nil
        ssnStatic = nil; ssnPrev = nil; ssnResetFPA = nil
    }
    /// A saved learned pattern, unless it holds scene structure: the sensor's own pattern is white (neighbouring
    /// pixels unrelated), while scenes burned in by earlier versions (learning while the camera was still) left
    /// edges and blobs that show as lines on a plain wall. Such a pattern is dropped and learned again.
    private func loadLearnedPattern(_ key: String) -> [Float]? {
        guard let p = FactoryTables.loadPattern(serial: key, count: w * h) else { return nil }
        let c = Self.patternStructure(p, width: w)
        guard c <= 0.06 else {
            NSLog("ThermalViewer: learned pattern %@ holds scene structure (neighbour correlation %.3f); learning it again", key, c)
            return nil
        }
        return p
    }

    /// Mean correlation of each pixel with its right and lower neighbours (about 0 for a white pattern).
    static func patternStructure(_ p: [Float], width w: Int) -> Float {
        let h = p.count / w
        guard h > 1, w > 1 else { return 0 }
        let mean = p.reduce(0, +) / Float(p.count)
        var v: Float = 0, c: Float = 0
        for r in 0..<(h - 1) {
            for x in 0..<(w - 1) {
                let a = p[r * w + x] - mean
                v += a * a
                c += a * ((p[r * w + x + 1] - mean) + (p[(r + 1) * w + x] - mean)) / 2
            }
        }
        return v > 0 ? c / v : 0
    }

    /// The learned pattern (for tests and diagnostics).
    var learnedPattern: [Float]? { residual }

    /// Learned frames not yet written to disk.
    private var unsavedLearnedFrames = 0
    /// Write the learned pattern now if anything new was learned (call on disconnect, background, quit).
    func flushPattern(serial: String? = nil) {
        guard persistPattern, unsavedLearnedFrames > 0, let sn = serial ?? patternSerial.map({ patternKey($0, patternVariant) }),
              let r = residual else { return }
        FactoryTables.savePattern(r, serial: sn)
        unsavedLearnedFrames = 0
    }
    /// Save the learned pattern to disk (off for gallery playback and export, which must not touch the live camera's file).
    var persistPattern = true
    /// Pixel-scale pattern of the last output (median |pixel - mean of 4 neighbours|), for diagnostics.
    private(set) var lastPixelNoise: Float = 0
    private let aiUpscaler = AIUpscaler()
    private var agcLow: Float?
    private var agcHigh: Float?

    func resetState() {
        smoothed = nil
        currentBase = -1
        baseX = nil
        framesSinceSearch = 0
        agcLow = nil
        agcHigh = nil
        ssnStatic = nil; ssnPrev = nil; ssnResetFPA = nil; temporalPrev = nil
        cavHistory = []; cavRejected = 0; vendorBase = -1; vendorColOff = nil
        speedLastCav = nil; speedStarted = false; speedRing = []
        holdFrames = 0; lastOutput = nil; lastFrameHigh = nil; pendingHigh = nil; lastRangeRequest = -100; rangeFailures = 0
    }

    /// Measurement settings with the thermometry gear of the camera's current range.
    private var rangeMeasurement: MeasurementSettings {
        var m = measurement
        m.highRange = sensorHighRange
        return m
    }

    /// Asks for the other temperature range: writes the register set and holds the image while the sensor settles.
    private func requestRange(high: Bool, time: Double) {
        guard let k = responsivity, let regs = SensorSetup.registers(responsivity: k, high: high),
              let write = onSensorRegisters else { return }
        lastRangeRequest = time
        pendingHigh = high
        holdFrames = max(holdFrames, 15)
        write(regs)
    }

    /// Range decision after each processed frame: manual setting, or the vendor's automatic rule on the frame
    /// maximum (up above 150 °C, down below 130 °C, 1.5 s between switches).
    private func decideRange(_ f: ProcessedFrame, time: Double) {
        guard !rangeSwitchingPaused, settings.vendorSensorSetup, sensorConfigured, factoryBases2 != nil, responsivity != nil,
              onSensorRegisters != nil, holdFrames == 0, let c = f.celsius else { return }
        if let p = pendingHigh {
            if p == sensorHighRange { pendingHigh = nil; rangeFailures = 0 }
            else if time - lastRangeRequest > 3 || time < lastRangeRequest {
                // Not taken effect: try again a few times.
                pendingHigh = nil; rangeFailures += 1
                if rangeFailures >= 3 { NSLog("ThermalViewer: camera did not change temperature range; giving up") }
            } else { return }
        }
        guard rangeFailures < 3 else { return }
        guard time - lastRangeRequest >= 1.5 || time < lastRangeRequest else { return }
        let want: Bool
        switch settings.temperatureRange {
        case .normal: want = false
        case .high: want = true
        case .auto:
            let maxC = c(f.maxValue)
            want = sensorHighRange ? !(maxC < 130) : maxC > 150
        }
        if want != sensorHighRange { requestRange(high: want, time: time) }
    }

    func process(_ raw: RawFrame) -> ProcessedFrame? {
        guard raw.words.count == FrameLayout.wordCount else { return nil }
        // Range switch seen in the frame metadata: start over on the new range's tables (the vendor re-runs its NUC
        // init) and hold the last image while the sensor settles (garbage raw frames, then the platform write).
        let frameHigh = Self.sensorHigh(raw)
        if let last = lastFrameHigh, last != frameHigh, Self.sensorConfigured(raw) {
            vendorBase = -1; vendorColOff = nil
            smoothed = nil; temporalPrev = nil; agcLow = nil; agcHigh = nil
            ssnStatic = nil; ssnPrev = nil; ssnResetFPA = nil; motionRef = nil
            holdFrames = max(holdFrames, 12)
        }
        if Self.sensorConfigured(raw) { lastFrameHigh = frameHigh }
        // Only with a live camera: gallery playback jumps between positions, where a hold would show another frame.
        if holdFrames > 0, onSensorRegisters != nil, let last = lastOutput {
            holdFrames -= 1
            // Keep the base (and so the platform register) following the new range meanwhile.
            if Self.sensorConfigured(raw), let b = frameHigh ? factoryBases2 : factoryBases {
                selectVendorBase(raw, bases: b, high: frameHigh)
            }
            if holdFrames == 0 { vendorColOff = nil }
            return last
        }
        holdFrames = 0
        var img = [Float](repeating: 0, count: w * h)
        // True when the values end up on the factory (radiometric) count scale; only then are °C valid.
        var radiometric = false

        // FPA temperature, as in the original FpaTempCalculator: mean of raw column 99 every 10th row,
        // T = (0.269*m - 1100)/10 + 25 (sensor type 0). Smoothed, since it drives the base selection.
        var m: Float = 0
        for r in stride(from: 0, to: 100, by: 10) { m += Float(raw.words[r * rw + 99]) }
        let fpaNow = (0.269 * m / 10 - 1100) / 10 + 25
        let fpa = fpaFiltered.map { abs(fpaNow - $0) > 5 ? $0 : $0 * 0.95 + fpaNow * 0.05 } ?? fpaNow
        fpaFiltered = fpa

        let mode: CorrectionMode
        // A lens calibration only fits frames taken with the sensor registers it was made with (the vendor setup
        // changes the integration time and the response); otherwise use the factory path.
        if let cal = calibration, settings.useLensCalibration || factoryBases == nil,
           factoryBases == nil || Self.sameSensorSetup(cal, raw) {
            mode = .lensCover
            let configured = Self.sensorConfigured(raw) && !(frameHigh && factoryBases2 == nil)
            // Under the vendor setup the factory output is 8x raw / 4 = 2 counts per raw count (else 1).
            let scale: Float = configured && factoryBases != nil ? 2 : 1
            // Blind-row drift, as in the original TEC_RefLine_Process: per column median of the
            // reference rows, then the mean of values within 30 counts of it. Only the global level
            // is used: the original also removes the per-column part, but only after applying the
            // factory gain table to the blind rows. On raw counts the blind rows react about twice
            // as strongly as image pixels, and subtracting their column pattern adds stripes.
            var drift = [Float](repeating: 0, count: w)
            var col = [Float](repeating: 0, count: FrameLayout.blindRows.count)
            for c in 0..<w {
                let rc = x0 + c
                for (k, r) in FrameLayout.blindRows.enumerated() { col[k] = Float(raw.words[r * rw + rc]) }
                drift[c] = Self.trimmedMean(&col) - cal.blindColumnMeans[rc]
            }
            let g = drift.reduce(0, +) / Float(w)
            for r in 0..<h {
                for c in 0..<w {
                    let ri = (y0 + r) * rw + x0 + c
                    let k = gain?[r * w + c] ?? 1
                    img[r * w + c] = (Float(raw.words[ri]) - cal.reference[ri] - g) * k * scale + cal.imageLevel
                }
            }
            if settings.repairBadPixels { repairBadPixels(&img, bad: cal.badPixels) }
            if settings.destripe { destripe(&img) }
            // Put the image on the factory (radiometric) scale: one raw count is one factory count after the
            // gain, so only the level differs. Take it from the factory correction of this frame (robust mean).
            if let bases = factoryBases, let k = gain {
                var fac = [Float](repeating: 0, count: w * h)
                if configured { vendorCorrect(raw, bases: frameHigh ? factoryBases2! : bases, high: frameHigh, gain: k, into: &fac) }
                else { factoryCorrect(raw, bases: bases, gain: k, fpa: fpa, into: &fac) }
                sensorConfigured = configured
                sensorHighRange = configured && frameHigh
                var diff = (0..<(w * h)).map { fac[$0] - img[$0] }
                let shift = Self.trimmedMean(&diff, window: 60)
                for i in 0..<img.count { img[i] += shift }
                radiometric = true
            }
        } else if let bases = factoryBases, let k = gain {
            mode = .factory
            radiometric = true
            // High range without its tables: treat as unconfigured, so the apps' self-heal restores the normal setup.
            if Self.sensorConfigured(raw) && !(frameHigh && factoryBases2 == nil) {
                vendorCorrect(raw, bases: frameHigh ? factoryBases2! : bases, high: frameHigh, gain: k, into: &img)
                sensorConfigured = true
                sensorHighRange = frameHigh
                selectPattern(frameHigh ? .high : .vendor)
            } else {
                factoryCorrect(raw, bases: bases, gain: k, fpa: fpa, into: &img)
                selectPattern(.plain)
                sensorConfigured = false
                sensorHighRange = false
            }
            if settings.destripe { destripe(&img) }
        } else {
            mode = .none
            // No calibration: crude column offset removal so the user sees something.
            for r in 0..<h { for c in 0..<w { img[r * w + c] = Float(raw.words[(y0 + r) * rw + x0 + c]) } }
            var colMed = [Float](repeating: 0, count: w)
            for c in 0..<w {
                var col = (0..<h).map { img[$0 * w + c] }
                col.sort()
                colMed[c] = col[h / 2]
            }
            let level = colMed.sorted()[w / 2]
            for r in 0..<h { for c in 0..<w { img[r * w + c] += level - colMed[c] } }
        }

        if settings.removePattern && mode != .none {
            if settings.vendorSSN {
                gyroMoving = Self.gyroMoving(raw)
                removeStaticPattern(&img, fpa: fpa)
            } else {
                // Learn only while the camera moves (its gyro) and the view has changed since the last learned
                // frame: a still view would teach the scene's own fine detail, which then shows as a ghost of that
                // scene once the camera moves (and a shaky hand would teach the same view over and over).
                let learn = (cameraMoving(raw) ?? true) && sceneMoving(img)
                if sensorConfigured { learnFlatPattern(&img, learn: learn) } else { learnStaticPattern(&img, learn: learn) }
            }
        }
        if settings.temporalFilter && mode != .none { temporalFilter(&img) }

        let measure = img
        // Temporal smoothing (exponential moving average), display only. Not on top of the vendor temporal filter:
        // it has no motion detection, and stacked on it moving edges trail (4-6x the error of the filter alone).
        let a = settings.temporalFilter ? 0 : Float(min(max(settings.temporalSmoothing, 0), 0.95))
        if a > 0, var prev = smoothed, prev.count == img.count {
            for i in 0..<img.count { prev[i] = prev[i] * a + img[i] * (1 - a) }
            img = prev
        }
        smoothed = img
        if settings.spatialFilter && mode != .none {
            // Window scaled to this camera's pixel noise (vendor fixed ~4 counts; camera B is noisier).
            let noise = Self.pixelNoise(img, w: w, h: h)
            img = Self.sigmaFilter(img, w: w, h: h, sigma: max(4, Float(settings.spatialStrength) * noise))
        }

        lastMode = mode
        let (oriented, ow, oh) = orient(img, width: w, height: h)
        let (orientedMeasure, _, _) = orient(measure, width: w, height: h)
        let out = render(oriented, measure: orientedMeasure, width: ow, height: oh, raw: raw, mode: mode,
                         fpa: radiometric && sensorConfigured ? lastCavC : fpa,
                         radiometric: radiometric)
        lastOutput = out
        if let out { decideRange(out, time: raw.timestamp) }
        return out
    }

    /// Vendor NUC_NonStbComp_Process plus the delta-matrix mean: 500 + VoCompVal, truncated, where
    /// VoCompVal = (mBase >> 2) - speedVo - VoDrift(cav); VoDrift = e2 cav^2 + e1 cav + e0 (file 0x0A, per base);
    /// speedVo = poly4(cav) * speed / 5, speed = cavity warming rate in degC/min (sampled every 10 s, mean over
    /// 3000 frames, 6000 when slow). Returns 0 without the file (then the level is not compensated).
    /// High range (vendor gear 2): nucOffset = 2500 - speedVo / 8; the mBase and drift terms are dropped (file 0x0A
    /// has no gear-2 data).
    private func nucOffset(base: FactoryNUC.Base, baseIndex: Int, cavF4: Int, time: Double, high: Bool) -> Float {
        let comp = levelCompensation(base: base, baseIndex: baseIndex, cavF4: cavF4, time: time, high: high)
        return (high ? 2500 : 5000) + comp
    }

    private func levelCompensation(base: FactoryNUC.Base, baseIndex: Int, cavF4: Int, time: Double, high: Bool) -> Float {
        let cav = Float(cavF4) / 200
        lastCavC = cav
        guard let e = nonStationary, e.count >= 149, high || baseIndex * 4 + 3 < 144 else { return 0 }
        // warming speed
        if let lc = speedLastCav {
            if abs(cav - lc) > 0.5 || time - speedLastT > 10 {
                let dt = max(time - speedLastT, 0.04)
                let ori = Float(Double(cav - lc) * 60 / dt)
                if !(speedStarted && ori - speedSample > 5) { speedSample = ori }
                speedStarted = true
                speedLastCav = cav; speedLastT = time
            }
        } else { speedLastCav = cav; speedLastT = time }
        var speed: Float = 0
        if speedStarted {
            speedRing.append(speedSample)
            let n = (speedRing.count > 0 && (speedRing.reduce(0, +) / Float(speedRing.count)) > 0.1) ? 3000 : 6000
            if speedRing.count > 6000 { speedRing.removeFirst(speedRing.count - 6000) }
            let tail = speedRing.suffix(n)
            speed = tail.reduce(0, +) / Float(tail.count)
        }
        let c = Double(cav), k = baseIndex * 4
        let sv = (((e[144] * c + e[145]) * c + e[146]) * c + e[147]) * c + e[148]
        let speedVo = sv * Double(speed) / 5
        if high { return Float(Int(-speedVo / 8)) }
        let drift = e[k + 2] * c * c + e[k + 1] * c + e[k]
        var sum = 0.0
        for i in 0..<(96 * 96) { sum += Double(base.offset[i]) }
        let mBase = Int(sum / Double(96 * 96))
        return Float(Int(500 + Double(mBase >> 2) - speedVo - drift))
    }

    /// The camera reports its sensor registers in metadata row 120 (word 3 Vref, word 10 integration time,
    /// word 15 IC). Power-on defaults are 19/118/7; the vendor app sets 16/~75-78/5.
    /// Whether the calibration's frames had the same integration time and IC register as this frame.
    static func sameSensorSetup(_ cal: Calibration, _ raw: RawFrame) -> Bool {
        let m = 120 * FrameLayout.width
        guard cal.reference.count > m + 15 else { return true }
        return Int(cal.reference[m + 10].rounded()) == Int(raw.words[m + 10])
            && Int(cal.reference[m + 15].rounded()) == Int(raw.words[m + 15])
    }

    /// Configured as the vendor app does, in either range.
    /// Same integration time and IC register in two frames.
    static func sameSensorWords(_ a: RawFrame, _ b: RawFrame) -> Bool {
        let m = 120 * FrameLayout.width
        return a.words[m + 10] == b.words[m + 10] && a.words[m + 15] == b.words[m + 15]
    }

    static func sensorConfigured(_ raw: RawFrame) -> Bool {
        let m = 120 * FrameLayout.width
        let it = raw.words[m + 10], ic = raw.words[m + 15]
        return (ic == 5 && it >= 40 && it < 110) || sensorHigh(raw)
    }

    /// High temperature range: IC 7 with the short integration time (about 50). The power-on default also has IC 7,
    /// but integration time 118. (Metadata word 13 is always 0 from the camera: the vendor app fills in its gear.)
    static func sensorHigh(_ raw: RawFrame) -> Bool {
        let m = 120 * FrameLayout.width
        let it = raw.words[m + 10], ic = raw.words[m + 15]
        return ic == 7 && it >= 20 && it < 80
    }

    /// Cavity temperature (degC x 50) from metadata row 120 word 1, as the vendor reads it.
    static func cavity50(_ raw: RawFrame) -> Int {
        let v = Int(raw.words[120 * FrameLayout.width + 1])
        return v >= 0x2000 ? 0x2000 - v : v
    }

    /// Factory correction exactly as the vendor's NUC_SHUTLESS_Process (libifrnuc), for a camera whose sensor
    /// registers were set as the vendor app sets them (then the tables are at 8x raw):
    /// base = highest table at or below the cavity temperature (re-selected after 0.2 degC change);
    /// cavF4 = 4 x 32-sample mean of the cavity temperature; dB = trunc(alpha * (cavF4 - 4 T) * tempDiff / 65536);
    /// r = 8 raw - B - dB (96 x 116); blind rows 0-6: v = 5000 + r/4, colRef = per column median then mean within 30,
    /// mCompRef = mean(colRef) - 5000, column offsets colRef - mean (smoothed over frames);
    /// out = 5000 + (r - 4 mCompRef) * K / 4 - colOff.
    /// Cavity history and base selection (shared with the frames held during a range switch).
    @discardableResult
    private func selectVendorBase(_ raw: RawFrame, bases: [FactoryNUC.Base], high: Bool) -> Int {
        let cav = Self.cavity50(raw)
        // Spike rejection (vendor: > 0.4 degC from the last sample). A real step (stream paused while the camera
        // warmed or cooled) would otherwise be rejected forever: accept it after 5 frames in a row and restart.
        if let last = cavHistory.last, abs(cav - last) > 20 {
            cavRejected += 1
            if cavRejected >= 5 { cavHistory = [cav]; cavRejected = 0 } else { cavHistory.append(last) }
        } else { cavHistory.append(cav); cavRejected = 0 }
        if cavHistory.count > 32 { cavHistory.removeFirst(cavHistory.count - 32) }
        let cavF4 = cavHistory.reduce(0, +) * 4 / cavHistory.count
        let cavF = cavF4 / 4
        if vendorBase < 0 || vendorBase >= bases.count || abs(cavF - vendorBaseCav) >= 10 {
            var idx = 0
            for (i, b) in bases.enumerated() where b.temp <= cavF { idx = i }
            vendorBaseCav = cavF
            if idx != vendorBase {
                if vendorBase >= 0 { speedLastCav = Float(cavF) / 50; speedLastT = raw.timestamp }
                vendorBase = idx
                if high { lastPlatformFix = raw.timestamp }   // the check below waits for this write first
                onSensorRegisters?([(SensorSetup.platformRegister(high: high), bases[idx].platform)])
            }
        }
        // In the high range the platform byte goes to register 9, which the frame reports in word 3: re-send it if a
        // write was lost (the raw level is about half without it, readings far off).
        if high, vendorBase >= 0 {
            let vref = Int(raw.words[120 * FrameLayout.width + 3]), want = bases[vendorBase].platform
            if vref != want, raw.timestamp - lastPlatformFix > 2 || raw.timestamp < lastPlatformFix {
                lastPlatformFix = raw.timestamp
                onSensorRegisters?([(SensorSetup.platformRegister(high: true), want)])
            }
        }
        return cavF4
    }

    private func vendorCorrect(_ raw: RawFrame, bases: [FactoryNUC.Base], high: Bool, gain: [Float], into out: inout [Float]) {
        let cavF4 = selectVendorBase(raw, bases: bases, high: high)
        let base = bases[vendorBase]
        currentBase = vendorBase
        let dF = Float(cavF4 - 4 * base.temp), td = Float(base.tempDiff)
        let rows = base.offset.count / w
        var r = [Float](repeating: 0, count: base.offset.count)
        for row in 0..<rows {
            let rr = row < h ? y0 + row : FrameLayout.blindRows.lowerBound + (row - h)
            for c in 0..<w {
                let i = row * w + c
                let a = base.alpha.isEmpty ? 0 : base.alpha[i]
                let dB = (a * dF * td / 65536).rounded(.towardZero)
                r[i] = 8 * Float(raw.words[rr * rw + x0 + c]) - base.offset[i] - dB
            }
        }
        var colRef = [Float](repeating: 0, count: w)
        var col = [Float](repeating: 0, count: 7)
        for c in 0..<w {
            for k in 0..<7 { col[k] = 5000 + (r[(h + k) * w + c] / 4).rounded(.down) }
            colRef[c] = Self.trimmedMean(&col, window: 30)
        }
        let refMean = colRef.reduce(0, +) / Float(w)
        let nucOffset = nucOffset(base: base, baseIndex: vendorBase, cavF4: cavF4, time: raw.timestamp, high: high)
        let mComp = refMean - 5000
        var colOff = colRef.map { $0 - refMean }
        if let prev = vendorColOff { for c in 0..<w { colOff[c] = (83 * prev[c] + 45 * colOff[c]) / 128 } }
        vendorColOff = colOff
        for row in 0..<h {
            for c in 0..<w {
                let i = row * w + c
                out[i] = nucOffset + (r[i] - 4 * mComp) * gain[i] / 4 - colOff[c]
            }
        }
    }

    /// Shutterless correction with the factory tables, following the original NUC_SHUTLESS_Process:
    /// r = 4*raw - B(base for the FPA temperature) over the 96x116 area (image + blind rows);
    /// G = robust mean of the blind rows (global drift); per-column reference from the blind rows;
    /// out = 5000 + ((r - G) * K - colRef) / 4.
    private func factoryCorrect(_ raw: RawFrame, bases: [FactoryNUC.Base], gain: [Float], fpa: Float,
                                into img: inout [Float]) {
        // The table for the FPA temperature has the right shape and level, but on these cameras the sensor's
        // actual fine pattern is weaker than the table's (best fit ~0.85-0.9 of it, below even the coldest table),
        // so subtracting the table as is leaves grain (worst on camera B). Keep the table's smooth part (3x3 mean)
        // and scale only its fine part by a factor fitted from the image; re-fitted every 2 s and smoothed.
        let pos = basePosition(forFPA50: fpa * 50, bases: bases)
        let bf = blendedBase(bases, at: pos)
        let lf = Self.box3(bf, width: w, imageRows: h)
        framesSinceSearch += 1
        if baseX == nil || framesSinceSearch >= 50 {
            framesSinceSearch = 0
            let found = bestPatternScale(raw, fine: bf, smooth: lf, gain: gain)
            baseX = baseX.map { abs($0 - found) > 0.15 ? found : $0 * 0.7 + found * 0.3 } ?? found
        }
        let scale = baseX ?? 1
        var b = lf
        for i in 0..<b.count { b[i] += scale * (bf[i] - lf[i]) }
        currentBase = Int(pos)
        let blindRows = FrameLayout.blindRows.count       // 19 (rows 100..118)
        var colRef = [Float](repeating: 0, count: w)
        var col = [Float](repeating: 0, count: blindRows)
        for c in 0..<w {
            for k in 0..<blindRows {
                let r = FrameLayout.blindRows.lowerBound + k
                col[k] = 4 * Float(raw.words[r * rw + x0 + c]) - b[(h + k) * w + c]
            }
            colRef[c] = Self.trimmedMean(&col, window: 120)
        }
        var sorted = colRef.sorted()
        let g = Self.trimmedMean(&sorted, window: 120)
        for c in 0..<w { colRef[c] -= g }
        for r in 0..<h {
            for c in 0..<w {
                let i = r * w + c
                let v = 4 * Float(raw.words[(y0 + r) * rw + x0 + c]) - b[i]
                img[i] = 5000 + ((v - g) * gain[i] - colRef[c]) / 4
            }
        }
    }

    private func blendedBase(_ bases: [FactoryNUC.Base], at x: Float) -> [Float] {
        let x = min(max(x, 0), Float(bases.count - 1))
        let i0 = min(Int(x), bases.count - 1), i1 = min(i0 + 1, bases.count - 1)
        let t = x - Float(i0)
        if t == 0 || i0 == i1 { return bases[i0].offset }
        let b0 = bases[i0].offset, b1 = bases[i1].offset
        var out = [Float](repeating: 0, count: b0.count)
        for i in 0..<out.count { out[i] = b0[i] * (1 - t) + b1[i] * t }
        return out
    }

    /// Fractional base index for an FPA temperature (°C x 50), interpolating between table temperatures.
    private func basePosition(forFPA50 f: Float, bases: [FactoryNUC.Base]) -> Float {
        guard let first = bases.first, let last = bases.last else { return 0 }
        if f <= Float(first.temp) { return 0 }
        if f >= Float(last.temp) { return Float(bases.count - 1) }
        for i in 0..<(bases.count - 1) where Float(bases[i + 1].temp) >= f {
            let t0 = Float(bases[i].temp), t1 = Float(bases[i + 1].temp)
            return Float(i) + (f - t0) / max(t1 - t0, 1)
        }
        return Float(bases.count - 1)
    }

    /// 3x3 mean of a 96 x 116 table, keeping image rows and blind rows apart.
    static func box3(_ t: [Float], width w: Int, imageRows h: Int) -> [Float] {
        let rows = t.count / w
        var out = t
        for row in 0..<rows {
            let lo = row < h ? 0 : h, hi = row < h ? h - 1 : rows - 1
            for c in 0..<w {
                var sum: Float = 0, n: Float = 0
                for rr in max(lo, row - 1)...min(hi, row + 1) {
                    for cc in max(0, c - 1)...min(w - 1, c + 1) { sum += t[rr * w + cc]; n += 1 }
                }
                out[row * w + c] = sum / n
            }
        }
        return out
    }

    /// Scale of the table's fine part that leaves the least pixel-scale pattern (column offsets removed),
    /// measured as the median |pixel - mean of its 4 neighbours| on a subsampled grid.
    private func bestPatternScale(_ raw: RawFrame, fine bf: [Float], smooth lf: [Float], gain: [Float]) -> Float {
        var r = [Float](repeating: 0, count: w * h)
        var colMed = [Float](repeating: 0, count: h)
        var res = [Float](); res.reserveCapacity(w * h / 4)
        func cost(_ s: Float) -> Float {
            for row in 0..<h {
                for c in 0..<w {
                    let i = row * w + c
                    let bv = lf[i] + s * (bf[i] - lf[i])
                    r[i] = (4 * Float(raw.words[(y0 + row) * rw + x0 + c]) - bv) * gain[i] / 4
                }
            }
            for c in 0..<w {
                for row in 0..<h { colMed[row] = r[row * w + c] }
                colMed.sort()
                let m = colMed[h / 2]
                for row in 0..<h { r[row * w + c] -= m }
            }
            res.removeAll(keepingCapacity: true)
            for row in stride(from: 2, to: h - 2, by: 2) {
                for c in stride(from: 2, to: w - 2, by: 2) {
                    let i = row * w + c
                    res.append(abs(r[i] - (r[i - 1] + r[i + 1] + r[i - w] + r[i + w]) / 4))
                }
            }
            res.sort()
            return res[res.count / 2]
        }
        var best: Float = 1, bestCost = Float.greatestFiniteMagnitude
        for s in stride(from: Float(0.5), through: 1.3, by: 0.05) {
            let c = cost(s); if c < bestCost { bestCost = c; best = s }
        }
        for s in stride(from: best - 0.04, through: best + 0.04, by: 0.01) {
            let c = cost(s); if c < bestCost { bestCost = c; best = s }
        }
        return best
    }

    /// Scene-based removal of the static pixel pattern the offset tables leave: while the scene moves, the
    /// pixel-scale high-pass of the image averages to zero except for the fixed pattern, which is learned
    /// slowly (edges excluded) and subtracted. No learning while the view is still, so nothing burns in.
    /// Camera motion from the gyro samples the P09 puts in metadata row 122 (word 10 = valid flag,
    /// words 11-58 = 16 x (x, y, z) Int16), classified as in the vendor's Gyrodataprocessing:
    /// |sum x| + |sum y| + |sum z| above 45000 means the camera is turning.
    static func gyroMoving(_ raw: RawFrame) -> Bool {
        let base = 122 * FrameLayout.width
        guard raw.words.count > base + 59, raw.words[base + 10] == 1 else { return false }
        var sx = 0, sy = 0, sz = 0
        for k in 0..<16 {
            sx += Int(Int16(bitPattern: raw.words[base + 11 + 3 * k]))
            sy += Int(Int16(bitPattern: raw.words[base + 12 + 3 * k]))
            sz += Int(Int16(bitPattern: raw.words[base + 13 + 3 * k]))
        }
        return abs(sx) + abs(sy) + abs(sz) > 45000
    }

    /// Pixel-scale noise of the corrected image (median |pixel - mean of 4 neighbours|), for diagnostics.
    private func measurePixelNoise(_ img: [Float]) {
        var res = [Float](); res.reserveCapacity(w * h / 4)
        for r in stride(from: 2, to: h - 2, by: 2) {
            for c in stride(from: 2, to: w - 2, by: 2) {
                let i = r * w + c
                res.append(abs(img[i] - (img[i - 1] + img[i + 1] + img[i - w] + img[i + w]) / 4))
            }
        }
        res.sort()
        lastPixelNoise = res[res.count / 2]
    }

    /// Time of the last frame whose gyro said the camera was turning.
    private var lastCameraMotion = -Double.infinity

    /// Whether the camera is moving, from its own gyro (held for half a second, so short pauses in a pan still
    /// count); nil when the camera does not report gyro data.
    private func cameraMoving(_ raw: RawFrame) -> Bool? {
        guard raw.words.count > 122 * FrameLayout.width + 59, raw.words[122 * FrameLayout.width + 10] == 1 else { return nil }
        if raw.timestamp < lastCameraMotion { lastCameraMotion = -.infinity }   // recording restarted
        if Self.gyroMoving(raw) { lastCameraMotion = raw.timestamp }
        return raw.timestamp - lastCameraMotion < 0.5
    }

    /// Recently learned views (8x-subsampled, blurred), so a shaking camera that keeps returning to the same few
    /// views does not learn them over and over.
    private var learnedViews: [[Float]] = []

    /// Whether this is a new view: it differs (mean absolute change of an 8x-subsampled, slightly blurred image
    /// above 4 counts) from each of the last 16 learned views. A pan keeps producing new views; a camera jittering
    /// around one spot runs out of them after a few frames.
    private func sceneMoving(_ img: [Float]) -> Bool {
        var small = [Float](); small.reserveCapacity(144)
        for r in stride(from: 4, to: h - 4, by: 8) {
            for c in stride(from: 4, to: w - 4, by: 8) {
                var s: Float = 0
                for dr in -2...2 { for dc in -2...2 { s += img[(r + dr) * w + c + dc] } }
                small.append(s / 25)
            }
        }
        guard let prev = motionRef, prev.count == small.count else {
            motionRef = small
            learnedViews = [small]
            return false
        }
        func differs(_ v: [Float]) -> Bool {
            guard v.count == small.count else { return true }
            var d: Float = 0
            for i in 0..<small.count { d += abs(small[i] - v[i]) }
            return d / Float(small.count) > 4
        }
        guard differs(prev), learnedViews.allSatisfy(differs) else { return false }
        motionRef = small
        learnedViews.append(small)
        if learnedViews.count > 16 { learnedViews.removeFirst() }
        return true
    }

    /// Our scene-based learner: absolute 3x3 high-pass target, moving average while the camera moves.
    private func learnStaticPattern(_ img: inout [Float], learn: Bool) {
        let n = w * h
        var hp = [Float](repeating: 0, count: n)
        for r in 1..<(h - 1) {
            for c in 1..<(w - 1) {
                let i = r * w + c
                let nb = (img[i - 1] + img[i + 1] + img[i - w] + img[i + w]) * 0.1875
                    + (img[i - w - 1] + img[i - w + 1] + img[i + w - 1] + img[i + w + 1]) * 0.0625
                hp[i] = img[i] - nb
            }
        }
        if residual == nil { residual = [Float](repeating: 0, count: n) }
        if learn {
            residualLearnedFrames += 1
            let a: Float = residualLearnedFrames < 50 ? 0.06 : 0.02
            for i in 0..<n where abs(hp[i]) < 25 { residual![i] += a * (hp[i] - residual![i]) }
            unsavedLearnedFrames += 1
            // Save often: short sessions (camera swaps on the phone) used to lose everything learned.
            if unsavedLearnedFrames >= 50 { flushPattern() }
        }
        if residualLearnedFrames > 0 { for i in 0..<n { img[i] -= residual![i] } }
        measurePixelNoise(img)
    }

    /// Pixel pattern left after the vendor-path correction (camera B: ~6 counts rms, A: ~3.5; white, and the same in
    /// every session and scene). Learned from flat parts of the image, where the scene has no pixel-scale detail:
    /// residual += a * highpass(img - residual) where the 5x5-smoothed image is flat (gradient < 3 counts/pixel),
    /// the high-pass is small and not part of a thin line. Only while the camera moves (`learn`): a still scene's
    /// faint texture passes those tests too, and learning it for minutes left a negative ghost of the scene when
    /// the camera moved. Fast until ~100 frames are learned, then a time constant of ~4 s of movement.
    /// Saved per camera. All pixels including the border are learned (mirrored neighbours).
    private func learnFlatPattern(_ img: inout [Float], learn: Bool) {
        let n = w * h
        if residual == nil || residual!.count != n { residual = [Float](repeating: 0, count: n); residualLearnedFrames = 0 }
        guard learn else {
            for i in 0..<n { img[i] -= residual![i] }
            measurePixelNoise(img)
            return
        }
        var y = img
        for i in 0..<n { y[i] -= residual![i] }
        // 5x5 box blur (edge-clamped) for the flatness test
        var s = [Float](repeating: 0, count: n)
        for r in 0..<h {
            for c in 0..<w {
                var acc: Float = 0
                for dr in -2...2 {
                    let rr = min(max(r + dr, 0), h - 1)
                    for dc in -2...2 { acc += y[rr * w + min(max(c + dc, 0), w - 1)] }
                }
                s[r * w + c] = acc / 25
            }
        }
        // Mirrored neighbours (-1 -> 1, w -> w-2), so the border is learned too; clamping (edge pixel = its own
        // neighbour) made every border speck look like a line and left a grainy 1-pixel frame.
        @inline(__always) func at(_ a: [Float], _ r: Int, _ c: Int) -> Float {
            let rr = r < 0 ? -r : (r >= h ? 2 * h - 2 - r : r), cc = c < 0 ? -c : (c >= w ? 2 * w - 2 - c : c)
            return a[rr * w + cc]
        }
        var hp = [Float](repeating: 0, count: n)
        for r in 0..<h {
            for c in 0..<w {
                hp[r * w + c] = y[r * w + c] - (at(y, r, c - 1) + at(y, r, c + 1) + at(y, r - 1, c) + at(y, r + 1, c)) * 0.1875
                    - (at(y, r - 1, c - 1) + at(y, r - 1, c + 1) + at(y, r + 1, c - 1) + at(y, r + 1, c + 1)) * 0.0625
            }
        }
        let a: Float = residualLearnedFrames < 100 ? 0.05 : 0.01
        for r in 0..<h {
            for c in 0..<w {
                let i = r * w + c
                let g = max(abs(at(s, r, c + 1) - at(s, r, c - 1)), abs(at(s, r + 1, c) - at(s, r - 1, c))) / 2
                let v = hp[i]
                guard g < 3, abs(v) < 25 else { continue }
                // Thin lines (edges, wires) keep their high-pass along the line; a lone pixel's does not.
                let line = max(max(abs(at(hp, r - 1, c) + v + at(hp, r + 1, c)), abs(at(hp, r, c - 1) + v + at(hp, r, c + 1))),
                               max(abs(at(hp, r - 1, c - 1) + v + at(hp, r + 1, c + 1)),
                                   abs(at(hp, r - 1, c + 1) + v + at(hp, r + 1, c - 1)))) / 3
                if line < 0.6 * abs(v) { residual![i] += a * v }
            }
        }
        // Slow leak (time constant ~2000 learned frames, about 80 s of moving): the high-pass teaching signal hardly
        // sees smooth shapes, so without it they drift in as faint blobs over minutes of use and are never
        // corrected. The real pattern is taught again all the time and stays (at ~95 % strength).
        var sum: Float = 0
        for i in 0..<n { sum += residual![i] }
        let mean = sum / Float(n)
        for i in 0..<n { residual![i] = (residual![i] - mean) * 0.9995; img[i] -= residual![i] }
        residualLearnedFrames += 1
        unsavedLearnedFrames += 1
        if unsavedLearnedFrames >= 250 { flushPattern() }
        measurePixelNoise(img)
    }

    /// Scene-based removal of the remaining pixel pattern, a port of the vendor's silent shutterless NUC
    /// (libifrnuc IFR_SlientShutterlessNUC_Tem). Every 3rd frame each pixel is nudged towards its 4 neighbours,
    /// using only edges smaller than a threshold, with the vendor's integer steps (Q7, so differences under
    /// ~2 counts teach nothing and real texture survives). Still camera: thr 5, rate 16, into a small
    /// correction clamped to +-3 counts. Camera turning (gyro) and >= 70 % of pixels changed: thr 20, rate 32,
    /// only across neighbours that changed, into the main correction clamped to +-63 counts (saved per camera).
    /// Both are periodically high-passed; everything resets when the sensor temperature moves 5 degC.
    private func removeStaticPattern(_ img: inout [Float], fpa: Float) {
        let n = w * h
        if residual == nil || residual!.count != n { residual = [Float](repeating: 0, count: n) }
        if ssnStatic == nil { ssnStatic = [Float](repeating: 0, count: n) }
        if let f0 = ssnResetFPA {
            if abs(fpa - f0) >= 5 {
                residual = [Float](repeating: 0, count: n); ssnStatic = [Float](repeating: 0, count: n)
                ssnPrev = nil; ssnResetFPA = fpa; residualLearnedFrames = 0; unsavedLearnedFrames = 1
            }
        } else { ssnResetFPA = fpa }
        // Apply the current correction (residual is stored as the pattern to subtract).
        for i in 0..<n { img[i] += ssnStatic![i] - residual![i] }
        ssnFrame += 1
        if ssnFrame % 3 == 0 {
            let x = img.map { Int32($0.rounded()) }
            if let prev = ssnPrev, prev.count == n {
                let motion = gyroMoving && ssnChangedFraction >= 0.7
                var changed = [Bool](repeating: false, count: n)
                var count = 0
                for i in 0..<n where abs(x[i] - prev[i]) > 5 { changed[i] = true; count += 1 }
                let thr: Int32 = motion ? 20 : 5, lr: Int32 = motion ? 32 : 16
                var delta = [Int32](repeating: 0, count: n)   // Q7 counts
                for r in 1..<(h - 1) {
                    for c in 1..<(w - 1) {
                        let i = r * w + c
                        var sum: Int32 = 0
                        for j in [i - 1, i + 1, i - w, i + w] {
                            let d = x[i] - x[j]
                            if abs(d) <= thr && (!motion || changed[j]) { sum += d; delta[j] += (d * lr) / 32 }
                        }
                        delta[i] -= (min(max(sum, -thr), thr) * lr) / 32
                    }
                }
                if motion {
                    for i in 0..<n { residual![i] = min(max(residual![i] - Float(delta[i]) / 128, -63), 63) }
                    ssnStatic = [Float](repeating: 0, count: n)
                    ssnMotionUpdates += 1
                    if ssnMotionUpdates % 101 == 0 { residual = Self.ssnHighPass(residual!, w: w, h: h) }
                    residualLearnedFrames += 1
                    unsavedLearnedFrames += 1
                    if unsavedLearnedFrames >= 50 { flushPattern() }
                } else {
                    for i in 0..<n { ssnStatic![i] = min(max(ssnStatic![i] + Float(delta[i]) / 128, -3), 3) }
                    ssnStaticUpdates += 1
                    if ssnStaticUpdates % 51 == 0 { ssnStatic = Self.ssnHighPass(ssnStatic!, w: w, h: h) }
                }
                ssnChangedFraction = Float(count) / Float(n)
            }
            ssnPrev = x
        }
        measurePixelNoise(img)
    }

    /// v -= (left + right + up + down + 5 v) * 455 / 4096, the vendor's periodic high-pass of the SSN correction.
    static func ssnHighPass(_ v: [Float], w: Int, h: Int) -> [Float] {
        var out = v
        for r in 0..<h {
            for c in 0..<w {
                let i = r * w + c
                let l = c > 0 ? v[i - 1] : v[i], rr = c < w - 1 ? v[i + 1] : v[i]
                let u = r > 0 ? v[i - w] : v[i], d = r < h - 1 ? v[i + w] : v[i]
                out[i] = v[i] - (l + rr + u + d + 5 * v[i]) * 455 / 4096
            }
        }
        return out
    }

    /// Spatial noise filter, a port of the vendor's 3DNR SNF: 5x5 range-weighted mean, weight 255 exp(-d^2/32) of the
    /// difference to the centre (capped at 39 counts), so pixel noise of a few counts is averaged away and edges stay.
    static func pixelNoise(_ v: [Float], w: Int, h: Int) -> Float {
        var res = [Float](); res.reserveCapacity(w * h / 4)
        for r in stride(from: 2, to: h - 2, by: 2) {
            for c in stride(from: 2, to: w - 2, by: 2) {
                let i = r * w + c
                res.append(abs(v[i] - (v[i - 1] + v[i + 1] + v[i - w] + v[i + w]) / 4))
            }
        }
        res.sort()
        return res[res.count / 2]
    }
    static func sigmaFilter(_ v: [Float], w: Int, h: Int, sigma: Float = 4) -> [Float] {
        var out = v
        // weight 255 exp(-d^2 / (2 sigma^2)), d capped at ~2.5 sigma (vendor: sigma 4, cap 39)
        let cap = max(10, Int(2.5 * sigma * 4))
        let lut: [Float] = (0...cap).map { let d = Float($0) / 4; return exp(-d * d / (2 * sigma * sigma)) }
        for r in 0..<h {
            for c in 0..<w {
                let p = v[r * w + c]
                var sw: Float = 0, sv: Float = 0
                for dr in -2...2 {
                    var rr = r + dr; if rr < 0 { rr = -rr } else if rr >= h { rr = 2 * h - 2 - rr }
                    for dc in -2...2 {
                        var cc = c + dc; if cc < 0 { cc = -cc } else if cc >= w { cc = 2 * w - 2 - cc }
                        let q = v[rr * w + cc]
                        let wt = lut[min(Int(abs(q - p) * 4), cap)]
                        sw += wt; sv += wt * q
                    }
                }
                out[r * w + c] = sv / sw
            }
        }
        return out
    }

    /// Temporal noise filter, a port of the vendor's raw 3DNR TNF at strength 50 (libifrgisp NR_V2_1_Filter14bit):
    /// per pixel, D = |median of the 4 neighbours - previous output|, smoothed 3x3; where D is below a threshold
    /// (8 counts + the measured noise level) the previous output is weighted up to 999/1024, falling linearly to
    /// ~0 at the threshold, so still areas are averaged over many frames and moving edges are left sharp.
    private func temporalFilter(_ img: inout [Float]) {
        let n = w * h
        guard var prev = temporalPrev, prev.count == n else { temporalPrev = img; return }
        var dd = [Float](repeating: 0, count: n)
        for r in 0..<h {
            for c in 0..<w {
                let i = r * w + c
                let a = img[c > 0 ? i - 1 : i + 1], b = img[c < w - 1 ? i + 1 : i - 1]
                let u = img[r > 0 ? i - w : i + w], d = img[r < h - 1 ? i + w : i - w]
                // median of 4 = mean of the middle two
                let lo1 = min(a, b), hi1 = max(a, b), lo2 = min(u, d), hi2 = max(u, d)
                let med = (max(lo1, lo2) + min(hi1, hi2)) / 2
                dd[i] = abs(med - prev[i])
            }
        }
        var noiseSum: Float = 0, noiseN: Float = 0
        for v in dd where v <= 32 { noiseSum += v; noiseN += 1 }
        let thr = 8 + temporalNoise
        for r in 0..<h {
            for c in 0..<w {
                let i = r * w + c
                var s: Float = 0, k: Float = 0
                for rr in max(0, r - 1)...min(h - 1, r + 1) { for cc in max(0, c - 1)...min(w - 1, c + 1) { s += dd[rr * w + cc]; k += 1 } }
                let d3 = s / k
                let a: Float = d3 < thr ? 999 * (1 - d3 / thr) : 8
                prev[i] = (a * prev[i] + (1024 - a) * img[i]) / 1024
            }
        }
        if noiseN > 0 { temporalNoise = noiseSum / noiseN }
        temporalPrev = prev
        img = prev
    }

    /// Median, then mean of the values within 30 counts of it (sorts `v` in place).
    static func trimmedMean(_ v: inout [Float], window: Float = 30) -> Float {
        v.sort()
        let m = v[v.count / 2]
        var s: Float = 0, n: Float = 0
        for x in v where abs(x - m) < window { s += x; n += 1 }
        return n > 0 ? s / n : m
    }

    // MARK: - Steps

    private func repairBadPixels(_ img: inout [Float], bad: [Bool]) {
        for r in 0..<h {
            for c in 0..<w where bad[(y0 + r) * rw + x0 + c] {
                var s: Float = 0, n: Float = 0
                for (dr, dc) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, 1), (-1, 1), (1, -1)] {
                    let rr = r + dr, cc = c + dc
                    guard rr >= 0, rr < h, cc >= 0, cc < w, !bad[(y0 + rr) * rw + x0 + cc] else { continue }
                    s += img[rr * w + cc]; n += 1
                }
                if n > 0 { img[r * w + c] = s / n }
            }
        }
    }

    /// Column-stripe removal after the original NUC_FPN_CalCalibrationCoef: for every pixel, an
    /// edge-preserving weighted mean of its 8 row neighbours (±4, mirrored at the ends) gives a residual;
    /// pixels on scene edges (sum of differences > 9*thr) contribute 0. The residual is averaged per column
    /// in 4 horizontal bands and subtracted, estimated from the current frame only (like the original).
    private func destripe(_ img: inout [Float]) {
        let thr: Float = 15
        let weightTable: [Float] = [32, 16, 16, 8, 8, 4, 4, 2, 1]   // 1 << {5,4,4,3,3,2,2,1,0}
        let bands = 4, bandH = h / bands
        var coef = [Float](repeating: 0, count: bands * w)
        var row = [Float](repeating: 0, count: w + 8)
        for r in 0..<h {
            // Mirror-pad 4 pixels each side without repeating the edge pixel.
            for c in 0..<w { row[c + 4] = img[r * w + c] }
            for k in 1...4 { row[4 - k] = img[r * w + k]; row[w + 3 + k] = img[r * w + w - 1 - k] }
            let b = min(r / bandH, bands - 1)
            for c in 0..<w {
                let p = row[c + 4]
                var dsum: Float = 0
                var wsum: Float = 32, acc: Float = 32 * p
                for k in [-4, -3, -2, -1, 1, 2, 3, 4] {
                    let n = row[c + 4 + k]
                    let d = abs(p - n)
                    dsum += d
                    let wk = weightTable[min(Int(d) >> 2, 8)]
                    wsum += wk; acc += wk * n
                }
                if dsum <= 9 * thr { coef[b * w + c] += p - acc / wsum }
            }
        }
        for i in 0..<coef.count { coef[i] /= Float(bandH) }
        for r in 0..<h {
            let b = min(r / bandH, bands - 1)
            for c in 0..<w { img[r * w + c] -= coef[b * w + c] }
        }
    }

    private func orient(_ src: [Float], width: Int, height: Int) -> ([Float], Int, Int) {
        let rot = settings.rotation
        let mirror = settings.mirror
        if rot == .r0 && !mirror { return (src, width, height) }
        let (ow, oh) = (rot == .r90 || rot == .r270) ? (height, width) : (width, height)
        var out = [Float](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            for x in 0..<ow {
                let mx = mirror ? (ow - 1 - x) : x
                var sx = 0, sy = 0
                switch rot {
                case .r0: sx = mx; sy = y
                case .r90: sx = y; sy = height - 1 - mx
                case .r180: sx = width - 1 - mx; sy = height - 1 - y
                case .r270: sx = width - 1 - y; sy = mx
                }
                out[y * ow + x] = src[sy * width + sx]
            }
        }
        return (out, ow, oh)
    }

    private func render(_ v: [Float], measure m: [Float], width: Int, height: Int, raw: RawFrame, mode: CorrectionMode,
                        fpa: Float, radiometric: Bool) -> ProcessedFrame? {
        let converter = radiometric ? radiometry : nil
        var minV = Float.greatestFiniteMagnitude, maxV = -Float.greatestFiniteMagnitude
        var minI = 0, maxI = 0
        // Ignore a 1-pixel border for hot/cold search (edges are noisier).
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                if m[i] < minV { minV = m[i]; minI = i }
                if m[i] > maxV { maxV = m[i]; maxI = i }
            }
        }

        var lo: Float, hi: Float
        let sorted = v.sorted()
        // Automatic ends: scene percentiles, smoothed over frames (kept up to date even while an end is fixed,
        // so switching back to automatic does not jump).
        var pLo = sorted[Int(Float(sorted.count) * 0.005)]
        var pHi = sorted[Int(Float(sorted.count) * 0.995)]
        let minSpan = Float(max(settings.minimumSpan, 8))
        if pHi - pLo < minSpan { let mid = (pHi + pLo) / 2; pLo = mid - minSpan / 2; pHi = mid + minSpan / 2 }
        if let l = agcLow, let hh = agcHigh {
            lo = l * 0.85 + pLo * 0.15
            hi = hh * 0.85 + pHi * 0.15
        } else {
            lo = pLo; hi = pHi
        }
        agcLow = lo; agcHigh = hi
        if !settings.autoLow || !settings.autoHigh {
            // Fixed ends. Temperatures map to different counts as the sensor warms, so convert every frame.
            let fLo: Float, fHi: Float
            if let conv = converter, !settings.manualInCounts {
                fLo = counts(forCelsius: Float(settings.manualLowC), fpa: fpa, using: conv, clampToRange: true)
                fHi = counts(forCelsius: Float(settings.manualHighC), fpa: fpa, using: conv, clampToRange: true)
            } else {
                fLo = Float(settings.manualLow); fHi = Float(settings.manualHigh)
            }
            if !settings.autoLow && !settings.autoHigh {
                lo = min(fLo, fHi); hi = max(max(fLo, fHi), lo + 1)
            } else if !settings.autoLow {
                lo = fLo; hi = max(hi, lo + minSpan)
            } else {
                hi = fHi; lo = min(lo, hi - minSpan)
            }
        }

        // Value -> palette index: linear, or histogram-equalised within [lo, hi].
        let span = max(hi - lo, 1)
        var eqTable: [UInt8]?
        if settings.equalize {
            var hist = [Int](repeating: 0, count: 256)
            for x in v { hist[min(max(Int((x - lo) / span * 255), 0), 255)] += 1 }
            var cum = 0, table = [UInt8](repeating: 0, count: 256)
            // Clip the histogram a little so flat areas do not get all the contrast.
            let cap = max(v.count / 64, 1)
            let total = hist.reduce(0) { $0 + min($1, cap) }
            for i in 0..<256 { cum += min(hist[i], cap); table[i] = UInt8(min(255, cum * 255 / max(total, 1))) }
            eqTable = table
        }
        let lut = settings.palette.lut
        let grey = Palette.whiteHot.lut
        // Highlight band in counts (from °C through the radiometric model; counts if none).
        var band: (Float, Float)?
        if settings.highlight != .off, let conv = converter {
            let l = counts(forCelsius: Float(settings.highlightLow), fpa: fpa, using: conv)
            let h = counts(forCelsius: Float(settings.highlightHigh), fpa: fpa, using: conv)
            band = (min(l, h), max(l, h))
        }
        func colour(_ x: Float) -> UInt32 {
            var t = min(max(Int((x - lo) / span * 255), 0), 255)
            if let e = eqTable { t = Int(e[t]) }
            if let (bl, bh) = band {
                let inBand: Bool
                switch settings.highlight {
                case .above: inBand = x >= bh
                case .below: inBand = x <= bl
                case .between: inBand = x >= bl && x <= bh
                case .outside: inBand = x < bl || x > bh
                case .off: inBand = true
                }
                return inBand ? lut[t] : grey[t]
            }
            return lut[t]
        }
        let f = max(1, min(settings.upscale, 16))
        // Colour through a fine lookup table over the value range (plus the highlight band), so the
        // per-pixel work at x8/x16 (up to 1536x1536) is one multiply-add and one table read.
        var tLo = lo, tHi = hi
        if let (bl, bh) = band { tLo = min(tLo, bl); tHi = max(tHi, bh) }
        tLo -= 1; tHi += 1
        let bins = 8192
        let binScale = Float(bins - 1) / (tHi - tLo)
        var ctab = [UInt32](repeating: 0, count: bins)
        for i in 0..<bins { ctab[i] = colour(tLo + Float(i) / binScale) }
        var field: [Float]
        if f == 1 {
            field = v
        } else if settings.aiUpscale, let up = aiUpscaler.upscale(v, width: width, height: height, factor: f, lo: tLo, hi: tHi) {
            field = up
        } else {
            field = Self.bicubic(v, width: width, height: height, factor: f)
        }
        guard let image = Self.colourImage(field, width: width * f, height: height * f,
                                           offset: tLo, scale: binScale, table: ctab) else { return nil }
        let v = m

        return ProcessedFrame(
            width: width, height: height, values: v, image: image,
            minValue: minV, minPoint: PixelPoint(x: minI % width, y: minI / width),
            maxValue: maxV, maxPoint: PixelPoint(x: maxI % width, y: maxI / width),
            centerValue: v[(height / 2) * width + width / 2],
            displayLow: lo, displayHigh: hi,
            calibrated: mode != .none, mode: mode, fpaTemp: fpa,
            sensorWords: raw.sensorWords, raw: raw,
            celsius: converter.map { r in
                let m = rangeMeasurement
                return { r.celsius(counts: $0, fpaTemp: fpa, settings: m) ?? .nan }
            },
            highRange: radiometric && sensorHighRange)
    }

    /// Catmull-Rom bicubic upscaling of a value field (smooth gradients without blocky pixels).
    /// Separable; the tap positions and weights depend only on the output index, so they are computed once.
    static func bicubic(_ v: [Float], width w: Int, height h: Int, factor f: Int) -> [Float] {
        let ow = w * f, oh = h * f
        func taps(_ n: Int, _ size: Int) -> (idx: [Int], wt: [Float]) {
            var idx = [Int](repeating: 0, count: n * 4), wt = [Float](repeating: 0, count: n * 4)
            for o in 0..<n {
                let s = (Float(o) + 0.5) / Float(f) - 0.5
                let i0 = Int(s.rounded(.down)), t = s - Float(i0)
                let t2 = t * t, t3 = t2 * t
                let k: [Float] = [-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1,
                                  -1.5 * t3 + 2 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2]
                for j in 0..<4 { idx[o * 4 + j] = min(max(i0 - 1 + j, 0), size - 1); wt[o * 4 + j] = k[j] }
            }
            return (idx, wt)
        }
        let hx = taps(ow, w), vy = taps(oh, h)
        // Horizontal pass (h rows only: cheap).
        var tmp = [Float](repeating: 0, count: ow * h)
        v.withUnsafeBufferPointer { src in
            tmp.withUnsafeMutableBufferPointer { dst in
                hx.idx.withUnsafeBufferPointer { ix in
                    hx.wt.withUnsafeBufferPointer { wx in
                        for y in 0..<h {
                            let row = y * w, orow = y * ow
                            for x in 0..<ow {
                                let k = x * 4
                                dst[orow + x] = wx[k] * src[row + ix[k]] + wx[k + 1] * src[row + ix[k + 1]]
                                    + wx[k + 2] * src[row + ix[k + 2]] + wx[k + 3] * src[row + ix[k + 3]]
                            }
                        }
                    }
                }
            }
        }
        // Vertical pass: each output row is a weighted sum of four tmp rows (vectorised).
        var out = [Float](repeating: 0, count: ow * oh)
        tmp.withUnsafeBufferPointer { t in
            out.withUnsafeMutableBufferPointer { o in
                let n = vDSP_Length(ow)
                for y in 0..<oh {
                    let k = y * 4, dst = o.baseAddress! + y * ow
                    var a = vy.wt[k], b = vy.wt[k + 1], c = vy.wt[k + 2], d = vy.wt[k + 3]
                    vDSP_vsmul(t.baseAddress! + vy.idx[k] * ow, 1, &a, dst, 1, n)
                    vDSP_vsma(t.baseAddress! + vy.idx[k + 1] * ow, 1, &b, dst, 1, dst, 1, n)
                    vDSP_vsma(t.baseAddress! + vy.idx[k + 2] * ow, 1, &c, dst, 1, dst, 1, n)
                    vDSP_vsma(t.baseAddress! + vy.idx[k + 3] * ow, 1, &d, dst, 1, dst, 1, n)
                }
            }
        }
        return out
    }

    /// RGBX image from a value field through a colour table: index = (value - offset) * scale, clamped.
    static func colourImage(_ v: [Float], width: Int, height: Int, offset: Float, scale: Float,
                            table: [UInt32]) -> CGImage? {
        let n = width * height
        var idx = [Float](repeating: 0, count: n)
        var s = scale, b = -offset * scale, lo: Float = 0, hi = Float(table.count - 1)
        vDSP_vsmsa(v, 1, &s, &b, &idx, 1, vDSP_Length(n))
        vDSP_vclip(idx, 1, &lo, &hi, &idx, 1, vDSP_Length(n))
        var pixels = Data(count: n * 4)
        pixels.withUnsafeMutableBytes { raw in
            let px = raw.bindMemory(to: UInt32.self)
            table.withUnsafeBufferPointer { t in
                idx.withUnsafeBufferPointer { ix in
                    for i in 0..<n {
                        let x = ix[i]
                        px[i] = t[x.isNaN ? 0 : Int(x)]
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Counts for a temperature (inverse of the radiometric model, by bisection); used for highlight bands
    /// and the manual range.
    /// Returns the first count reading at or above `t`.
    /// - clampToRange: the model clamps to its range (about -40...+187 °C at low gain), so every count below
    ///   the floor reads the floor. For colour-range limits, aim just inside it, or a limit at or beyond it
    ///   would land on count 0 / 16383 and squeeze the scene into a sliver of the palette. Highlight bands
    ///   keep the exact target (nothing is known to be below the floor, so "below -50 °C" marks nothing).
    private func counts(forCelsius t: Float, fpa: Float, using r: RadiometricConverter,
                        clampToRange: Bool = false) -> Float {
        var a: Float = 0, b: Float = 16383
        var target = t
        let measurement = rangeMeasurement
        if clampToRange {
            let floor = r.celsius(counts: a, fpaTemp: fpa, settings: rangeMeasurement) ?? -.infinity
            let ceiling = r.celsius(counts: b, fpaTemp: fpa, settings: rangeMeasurement) ?? .infinity
            if ceiling > floor + 0.2 { target = min(max(t, floor + 0.05), ceiling - 0.05) }
        }
        for _ in 0..<24 {
            let mid = (a + b) / 2
            let c = r.celsius(counts: mid, fpaTemp: fpa, settings: measurement) ?? -.infinity
            if c < target { a = mid } else { b = mid }
        }
        return b
    }

}
