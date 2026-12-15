import Foundation

/// One-point non-uniformity calibration captured with the lens covered by a uniform object.
struct Calibration: Codable {
    var serial: String
    var createdAt: Date
    var frameCount: Int
    /// Mean of the covered frames, full 100x126 frame (image + blind rows + metadata), as Float.
    var reference: [Float]
    /// Per-pixel bad flags for the 100x100 image area.
    var badPixels: [Bool]
    /// Per-column mean of the blind rows at calibration time (used for drift compensation).
    var blindColumnMeans: [Float]
    /// Mean reference level of the image area (added back so values stay in raw-count units).
    var imageLevel: Float

    var badPixelCount: Int { badPixels.lazy.filter { $0 }.count }

    /// Builds a calibration from a set of raw frames taken while the lens was covered.
    static func build(serial: String, frames: [RawFrame]) -> Calibration? {
        guard frames.count >= 8 else { return nil }
        let n = FrameLayout.wordCount
        var sum = [Double](repeating: 0, count: n)
        var sumSq = [Double](repeating: 0, count: n)
        for f in frames {
            for i in 0..<n {
                let v = Double(f.words[i])
                sum[i] += v
                sumSq[i] += v * v
            }
        }
        let count = Double(frames.count)
        var reference = [Float](repeating: 0, count: n)
        var noise = [Double](repeating: 0, count: FrameLayout.imagePixelCount)
        for i in 0..<n {
            let mean = sum[i] / count
            reference[i] = Float(mean)
            if i < FrameLayout.imagePixelCount {
                noise[i] = max(0, sumSq[i] / count - mean * mean).squareRoot()
            }
        }
        // Bad pixels: temporal noise far above (or far below) the typical pixel.
        let medianNoise = noise.sorted()[noise.count / 2]
        let bad = noise.map { $0 > medianNoise * 4 || $0 < medianNoise * 0.15 }

        let w = FrameLayout.width
        var blind = [Float](repeating: 0, count: w)
        // Blind-row reference per raw column (median + trimmed mean, same as the live path).
        var col = [Float](repeating: 0, count: FrameLayout.blindRows.count)
        for c in 0..<w {
            for (k, r) in FrameLayout.blindRows.enumerated() { col[k] = reference[r * w + c] }
            blind[c] = FrameProcessor.trimmedMean(&col)
        }
        var level: Double = 0
        for r in 0..<FrameLayout.imageHeight {
            for c in 0..<FrameLayout.imageWidth {
                level += Double(reference[(FrameLayout.imageY + r) * w + FrameLayout.imageX + c])
            }
        }
        level /= Double(FrameLayout.imageHeight * FrameLayout.imageWidth)

        return Calibration(serial: serial, createdAt: Date(), frameCount: frames.count,
                           reference: reference, badPixels: bad, blindColumnMeans: blind,
                           imageLevel: Float(level))
    }
}

/// Stores calibrations per camera serial in Application Support.
enum CalibrationStore {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("ThermalViewer/Calibration", isDirectory: true)
    }

    private static func url(for serial: String) -> URL {
        let safe = serial.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("\(safe).plist")
    }

    static func load(serial: String) -> Calibration? {
        guard let data = try? Data(contentsOf: url(for: serial)),
              let cal = try? PropertyListDecoder().decode(Calibration.self, from: data) else { return nil }
        // Reject files from another layout or a truncated write (the processor indexes these arrays directly).
        guard cal.reference.count == FrameLayout.wordCount, cal.badPixels.count == FrameLayout.wordCount,
              cal.blindColumnMeans.count >= FrameLayout.width else { return nil }
        return cal
    }

    static func save(_ cal: Calibration) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        try enc.encode(cal).write(to: url(for: cal.serial), options: .atomic)
    }

    static func delete(serial: String) {
        try? FileManager.default.removeItem(at: url(for: serial))
    }
}
