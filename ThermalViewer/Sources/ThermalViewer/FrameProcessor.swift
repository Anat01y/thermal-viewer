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
    var autoRange: Bool = true
    /// Manual display range in raw counts (used when autoRange is false).
    var manualLow: Double = 3800
    var manualHigh: Double = 4400
    var rotation: Rotation = .r0
    var mirror: Bool = false
    /// Prefer the lens-cover calibration over the factory tables when one exists.
    var useLensCalibration: Bool = false
    /// Learn and remove the remaining static pixel pattern while the camera moves.
    var removePattern: Bool = true
    /// Smallest automatic display span, in counts (about 25 counts per °C).
    var minimumSpan: Double = 50
    /// Display upscaling (1 = off, 2, 4): bicubic interpolation of the temperature field before colouring.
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
        autoRange = (try? c.decode(Bool.self, forKey: .autoRange)) ?? d.autoRange
        manualLow = (try? c.decode(Double.self, forKey: .manualLow)) ?? d.manualLow
        manualHigh = (try? c.decode(Double.self, forKey: .manualHigh)) ?? d.manualHigh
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
    /// Position in the base list (fractional = blend of two neighbours), found from the image itself.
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
    /// Camera whose learned pattern is loaded/saved (Application Support/ThermalViewer/Factory/<serial>_pattern.bin).
    var patternSerial: String? {
        didSet {
            guard patternSerial != oldValue else { return }
            residual = patternSerial.flatMap { FactoryTables.loadPattern(serial: $0, count: w * h) }
            residualLearnedFrames = residual == nil ? 0 : 100
            motionRef = nil
        }
    }
    /// Save the learned pattern to disk (off for gallery playback and export, which must not touch the live camera's file).
    var persistPattern = true
    /// Pixel-scale pattern of the last output (median |pixel - mean of 4 neighbours|), for diagnostics.
    private(set) var lastPixelNoise: Float = 0
    private var agcLow: Float?
    private var agcHigh: Float?

    func resetState() {
        smoothed = nil
        currentBase = -1
        baseX = nil
        framesSinceSearch = 0
        agcLow = nil
        agcHigh = nil
    }

    func process(_ raw: RawFrame) -> ProcessedFrame? {
        guard raw.words.count == FrameLayout.wordCount else { return nil }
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
        if let cal = calibration, settings.useLensCalibration || factoryBases == nil {
            mode = .lensCover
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
                    img[r * w + c] = (Float(raw.words[ri]) - cal.reference[ri] - g) * k + cal.imageLevel
                }
            }
            if settings.repairBadPixels { repairBadPixels(&img, bad: cal.badPixels) }
            if settings.destripe { destripe(&img) }
            // Put the image on the factory (radiometric) scale: one raw count is one factory count after the
            // gain, so only the level differs. Take it from the factory correction of this frame (robust mean).
            if let bases = factoryBases, let k = gain {
                var fac = [Float](repeating: 0, count: w * h)
                factoryCorrect(raw, bases: bases, gain: k, fpa: fpa, into: &fac)
                var diff = (0..<(w * h)).map { fac[$0] - img[$0] }
                let shift = Self.trimmedMean(&diff, window: 60)
                for i in 0..<img.count { img[i] += shift }
                radiometric = true
            }
        } else if let bases = factoryBases, let k = gain {
            mode = .factory
            radiometric = true
            factoryCorrect(raw, bases: bases, gain: k, fpa: fpa, into: &img)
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

        if settings.removePattern && mode != .none { removeStaticPattern(&img) }

        let measure = img
        // Temporal smoothing (exponential moving average), display only.
        let a = Float(min(max(settings.temporalSmoothing, 0), 0.95))
        if a > 0, var prev = smoothed, prev.count == img.count {
            for i in 0..<img.count { prev[i] = prev[i] * a + img[i] * (1 - a) }
            img = prev
        }
        smoothed = img

        lastMode = mode
        let (oriented, ow, oh) = orient(img, width: w, height: h)
        let (orientedMeasure, _, _) = orient(measure, width: w, height: h)
        return render(oriented, measure: orientedMeasure, width: ow, height: oh, raw: raw, mode: mode, fpa: fpa,
                      radiometric: radiometric)
    }

    /// Shutterless correction with the factory tables, following the original NUC_SHUTLESS_Process:
    /// r = 4*raw - B(base for the FPA temperature) over the 96x116 area (image + blind rows);
    /// G = robust mean of the blind rows (global drift); per-column reference from the blind rows;
    /// out = 5000 + ((r - G) * K - colRef) / 4.
    private func factoryCorrect(_ raw: RawFrame, bases: [FactoryNUC.Base], gain: [Float], fpa: Float,
                                into img: inout [Float]) {
        // Which offset table fits is not reliably given by the FPA temperature: on some units the best
        // match is a table labelled tens of degrees lower. So the base is chosen from the image itself:
        // the (blended) table that leaves the least pixel-scale pattern. Re-checked every 2 s and smoothed.
        framesSinceSearch += 1
        if baseX == nil || framesSinceSearch >= 50 {
            framesSinceSearch = 0
            let found = bestBasePosition(raw, bases: bases, gain: gain)
            baseX = baseX.map { abs($0 - found) > 3 ? found : $0 * 0.7 + found * 0.3 } ?? found
        }
        // Fine (pixel-scale) pattern from the best-fitting table; large-scale shape (3x3 average of the
        // difference) from the table matching the FPA temperature, which gets gradients right.
        let bb = blendedBase(bases, at: baseX ?? 0)
        let bf = blendedBase(bases, at: basePosition(forFPA50: fpa * 50, bases: bases))
        let rowsB = bb.count / w
        var diff = [Float](repeating: 0, count: bb.count)
        for i in 0..<diff.count { diff[i] = bf[i] - bb[i] }
        var b = bb
        for row in 0..<rowsB {
            let lo = row < h ? 0 : h, hi = row < h ? h - 1 : rowsB - 1   // keep image and blind rows apart
            for c in 0..<w {
                var sum: Float = 0, n: Float = 0
                for rr in max(lo, row - 1)...min(hi, row + 1) {
                    for cc in max(0, c - 1)...min(w - 1, c + 1) { sum += diff[rr * w + cc]; n += 1 }
                }
                b[row * w + c] += sum / n
            }
        }
        currentBase = Int(baseX ?? 0)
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

    /// Fractional base index minimising the pixel-scale residual pattern (column offsets removed),
    /// measured as the median |pixel - mean of its 4 neighbours| on a subsampled grid.
    private func bestBasePosition(_ raw: RawFrame, bases: [FactoryNUC.Base], gain: [Float]) -> Float {
        guard bases.count > 1 else { return 0 }
        var r = [Float](repeating: 0, count: w * h)
        var colMed = [Float](repeating: 0, count: h)
        var res = [Float](); res.reserveCapacity(w * h / 4)
        func cost(_ x: Float) -> Float {
            let i0 = min(Int(x), bases.count - 2), t = x - Float(i0)
            let b0 = bases[i0].offset, b1 = bases[i0 + 1].offset
            for row in 0..<h {
                for c in 0..<w {
                    let i = row * w + c
                    let bv = b0[i] * (1 - t) + b1[i] * t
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
        let last = Float(bases.count - 1)
        var best: Float = 0, bestCost = Float.greatestFiniteMagnitude
        for x in stride(from: Float(0), through: last, by: 0.5) {
            let c = cost(x); if c < bestCost { bestCost = c; best = x }
        }
        for x in stride(from: max(0, best - 0.4), through: min(last, best + 0.4), by: 0.1) {
            let c = cost(x); if c < bestCost { bestCost = c; best = x }
        }
        return best
    }

    /// Scene-based removal of the static pixel pattern the offset tables leave: while the scene moves, the
    /// pixel-scale high-pass of the image averages to zero except for the fixed pattern, which is learned
    /// slowly (edges excluded) and subtracted. No learning while the view is still, so nothing burns in.
    private func removeStaticPattern(_ img: inout [Float]) {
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
        // Motion: mean absolute change of an 8x-subsampled, slightly blurred image since the last check.
        var small = [Float](); small.reserveCapacity(144)
        for r in stride(from: 4, to: h - 4, by: 8) {
            for c in stride(from: 4, to: w - 4, by: 8) {
                var s: Float = 0
                for dr in -2...2 { for dc in -2...2 { s += img[(r + dr) * w + c + dc] } }
                small.append(s / 25)
            }
        }
        var motion: Float = 0
        if let prev = motionRef, prev.count == small.count {
            for i in 0..<small.count { motion += abs(small[i] - prev[i]) }
            motion /= Float(small.count)
        }
        if residual == nil { residual = [Float](repeating: 0, count: n) }
        if motion > 4 {
            motionRef = small
            residualLearnedFrames += 1
            let a: Float = residualLearnedFrames < 50 ? 0.06 : 0.02
            for i in 0..<n where abs(hp[i]) < 25 { residual![i] += a * (hp[i] - residual![i]) }
            if persistPattern, residualLearnedFrames % 250 == 0, let sn = patternSerial { FactoryTables.savePattern(residual!, serial: sn) }
        } else if motionRef == nil {
            motionRef = small
        }
        if residualLearnedFrames > 0 { for i in 0..<n { img[i] -= residual![i] } }
        var res = [Float](); res.reserveCapacity(n / 4)
        for r in stride(from: 2, to: h - 2, by: 2) {
            for c in stride(from: 2, to: w - 2, by: 2) {
                let i = r * w + c
                res.append(abs(img[i] - (img[i - 1] + img[i + 1] + img[i - w] + img[i + w]) / 4))
            }
        }
        res.sort()
        lastPixelNoise = res[res.count / 2]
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
        if settings.autoRange {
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
        } else {
            lo = Float(settings.manualLow)
            hi = Float(max(settings.manualHigh, settings.manualLow + 1))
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
        let f = max(1, min(settings.upscale, 8))
        let image: CGImage
        if f == 1 {
            var pixels = [UInt32](repeating: 0, count: width * height)
            for i in 0..<pixels.count { pixels[i] = colour(v[i]) }
            guard let img = Self.makeImage(pixels, width: width, height: height) else { return nil }
            image = img
        } else {
            let up = Self.bicubic(v, width: width, height: height, factor: f)
            var pixels = [UInt32](repeating: 0, count: up.count)
            for i in 0..<pixels.count { pixels[i] = colour(up[i]) }
            guard let img = Self.makeImage(pixels, width: width * f, height: height * f) else { return nil }
            image = img
        }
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
                let m = measurement
                return { r.celsius(counts: $0, fpaTemp: fpa, settings: m) ?? .nan }
            })
    }

    /// Catmull-Rom bicubic upscaling of a value field (smooth gradients without blocky pixels).
    static func bicubic(_ v: [Float], width w: Int, height h: Int, factor f: Int) -> [Float] {
        let ow = w * f, oh = h * f
        func cubic(_ t: Float) -> (Float, Float, Float, Float) {
            let t2 = t * t, t3 = t2 * t
            return (-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1, -1.5 * t3 + 2 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2)
        }
        // Horizontal pass.
        var tmp = [Float](repeating: 0, count: ow * h)
        for y in 0..<h {
            let row = y * w
            for x in 0..<ow {
                let sx = (Float(x) + 0.5) / Float(f) - 0.5
                let x0 = Int(sx.rounded(.down)), t = sx - Float(x0)
                let (a, b, c, d) = cubic(t)
                func at(_ i: Int) -> Float { v[row + min(max(i, 0), w - 1)] }
                tmp[y * ow + x] = a * at(x0 - 1) + b * at(x0) + c * at(x0 + 1) + d * at(x0 + 2)
            }
        }
        // Vertical pass.
        var out = [Float](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let sy = (Float(y) + 0.5) / Float(f) - 0.5
            let y0 = Int(sy.rounded(.down)), t = sy - Float(y0)
            let (a, b, c, d) = cubic(t)
            let r0 = min(max(y0 - 1, 0), h - 1) * ow, r1 = min(max(y0, 0), h - 1) * ow
            let r2 = min(max(y0 + 1, 0), h - 1) * ow, r3 = min(max(y0 + 2, 0), h - 1) * ow
            for x in 0..<ow {
                out[y * ow + x] = a * tmp[r0 + x] + b * tmp[r1 + x] + c * tmp[r2 + x] + d * tmp[r3 + x]
            }
        }
        return out
    }

    /// Counts for a temperature (inverse of the radiometric model, by bisection); used for highlight bands.
    private func counts(forCelsius t: Float, fpa: Float, using r: RadiometricConverter) -> Float {
        var a: Float = 0, b: Float = 16383
        for _ in 0..<24 {
            let mid = (a + b) / 2
            let c = r.celsius(counts: mid, fpaTemp: fpa, settings: measurement) ?? -.infinity
            if c < t { a = mid } else { b = mid }
        }
        return (a + b) / 2
    }

    static func makeImage(_ pixels: [UInt32], width: Int, height: Int) -> CGImage? {
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
