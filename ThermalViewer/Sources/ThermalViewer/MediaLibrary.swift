import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Snapshots and recordings on disk. Each item is a set of files sharing a base name:
///   snapshot:  P09_<stamp>.png (rendered image), .raw (one 100x126 UInt16 LE frame), .json (metadata)
///   recording: P09_<stamp>.p09rec (raw frames), .png (thumbnail), .json (metadata)
struct MediaItem: Identifiable, Hashable {
    enum Kind: String { case snapshot, recording }
    var base: URL
    var kind: Kind
    var date: Date
    var id: String { base.path }
    var name: String { base.lastPathComponent }
    var image: URL { base.appendingPathExtension("png") }
    var raw: URL { base.appendingPathExtension(kind == .recording ? "p09rec" : "raw") }
    var json: URL { base.appendingPathExtension("json") }
    var metadata: [String: Any] {
        (try? Data(contentsOf: json)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
    var serial: String? { metadata["camera_serial"] as? String }
    /// Image and measurement settings in effect at capture (nil for items saved by older versions).
    var capturedSettings: ProcessingSettings? { decode("processing_settings") }
    var capturedMeasurement: MeasurementSettings? { decode("measurement_settings") }
    private func decode<T: Decodable>(_ key: String) -> T? {
        guard let obj = metadata[key], let d = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
    var visiblePhoto: URL? {
        let u = base.appendingPathExtension("jpg"); return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
    var rules: [MeasureRule] {
        (try? Data(contentsOf: base.appendingPathExtension("rules"))).flatMap { try? JSONDecoder().decode([MeasureRule].self, from: $0) } ?? []
    }
    var allFiles: [URL] {
        ["png", "raw", "json", "p09rec", "pdf", "mp4", "jpg", "rules"].map { base.appendingPathExtension($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}

enum MediaLibrary {
    static func items(in dir: URL) -> [MediaItem] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var out: [MediaItem] = []
        let fm = FileManager.default
        // Items have a .json; a recording interrupted by a quit or crash has only its .p09rec, list it too.
        let bases = Set(files.filter { $0.pathExtension == "json" ||
            ($0.pathExtension == "p09rec" && !fm.fileExists(atPath: $0.deletingPathExtension().appendingPathExtension("json").path)) }
            .map { $0.deletingPathExtension() })
        for base in bases {
            let f = fm.fileExists(atPath: base.appendingPathExtension("json").path) ? base.appendingPathExtension("json")
                                                                                     : base.appendingPathExtension("p09rec")
            let kind: MediaItem.Kind
            if fm.fileExists(atPath: base.appendingPathExtension("p09rec").path) { kind = .recording }
            else if fm.fileExists(atPath: base.appendingPathExtension("raw").path) { kind = .snapshot }
            else { continue }
            let date = (try? f.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            out.append(MediaItem(base: base, kind: kind, date: date))
        }
        return out.sorted { $0.date > $1.date }
    }

    static func delete(_ item: MediaItem) {
        for f in item.allFiles { try? FileManager.default.removeItem(at: f) }
    }

    static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; return f
    }()

    static func newBase(in dir: URL) -> URL {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var base = dir.appendingPathComponent("P09_\(stamp.string(from: Date()))")
        var n = 2
        func taken(_ b: URL) -> Bool {
            ["json", "p09rec", "raw", "png"].contains { FileManager.default.fileExists(atPath: b.appendingPathExtension($0).path) }
        }
        while taken(base) {
            base = dir.appendingPathComponent("P09_\(stamp.string(from: Date()))_\(n)"); n += 1
        }
        return base
    }

    static func writePNG(_ image: CGImage, to url: URL, scale: Int = 1) throws {
        var img = image
        if scale > 1, let ctx = CGContext(data: nil, width: image.width * scale, height: image.height * scale,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width * scale, height: image.height * scale))
            img = ctx.makeImage() ?? image
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    static func loadImage(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Saves a snapshot (image, raw frame, metadata) and returns its item.
    static func saveSnapshot(_ f: ProcessedFrame, serial: String, model: String, settings: ProcessingSettings,
                             measurement: MeasurementSettings, in dir: URL) throws -> MediaItem {
        let base = newBase(in: dir)
        try writePNG(f.image, to: base.appendingPathExtension("png"), scale: max(1, 768 / max(f.image.width, 1)))
        try f.raw.words.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: base.appendingPathExtension("raw"))
        try writeMetadata(base: base, kind: .snapshot, serial: serial, model: model, frame: f,
                          settings: settings, measurement: measurement, extra: [:])
        return MediaItem(base: base, kind: .snapshot, date: Date())
    }

    static func writeMetadata(base: URL, kind: MediaItem.Kind, serial: String, model: String, frame f: ProcessedFrame?,
                              settings: ProcessingSettings, measurement: MeasurementSettings, extra: [String: Any]) throws {
        var meta: [String: Any] = [
            "kind": kind.rawValue,
            "camera_serial": serial, "camera_model": model,
            "captured_at": ISO8601DateFormatter().string(from: Date()),
            "raw_format": "uint16 LE, 100x126 (rows 0-99 image, 100-118 blind, 119+ metadata)",
            "palette": settings.palette.rawValue,
            "emissivity": measurement.emissivity, "reflected_temp_c": measurement.reflectedTemp,
            "distance_m": measurement.distance, "humidity_pct": measurement.humidity,
        ]
        if let f {
            meta["correction"] = f.mode.rawValue
            meta["sensor_temp_c"] = f.fpaTemp
            meta["min"] = measurement.value(f.minValue, f); meta["max"] = measurement.value(f.maxValue, f)
            meta["center"] = measurement.value(f.centerValue, f)
            meta["unit"] = measurement.unitLabel(f)
        }
        for (key, value) in [("processing_settings", try? JSONEncoder().encode(settings)),
                             ("measurement_settings", try? JSONEncoder().encode(measurement))] {
            if let value, let obj = try? JSONSerialization.jsonObject(with: value) { meta[key] = obj }
        }
        meta["rotation"] = settings.rotation.rawValue; meta["mirror"] = settings.mirror
        meta.merge(extra) { $1 }
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            .write(to: base.appendingPathExtension("json"))
    }
}

// MARK: - Raw recordings

/// Raw video: 16-byte header "P09REC1\0" + u32 width + u32 rows, then per frame f64 time (s) + width*rows UInt16 LE.
final class RecordingWriter: @unchecked Sendable {
    static let magic = Data("P09REC1\0".utf8)
    let url: URL
    private let handle: FileHandle
    private let start: TimeInterval
    private(set) var frameCount = 0
    var duration: TimeInterval = 0

    init(url: URL, startTime: TimeInterval) throws {
        self.url = url
        start = startTime
        var header = Self.magic
        withUnsafeBytes(of: UInt32(FrameLayout.width).littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(FrameLayout.totalRows).littleEndian) { header.append(contentsOf: $0) }
        try header.write(to: url)
        handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
    }

    func append(_ raw: RawFrame) {
        var d = Data(capacity: 8 + raw.words.count * 2)
        let t = raw.timestamp - start
        duration = t
        withUnsafeBytes(of: t.bitPattern.littleEndian) { d.append(contentsOf: $0) }
        raw.words.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        handle.write(d)
        frameCount += 1
    }

    func close() { try? handle.close() }
}

final class RecordingReader {
    let frameCount: Int
    private let data: Data
    private static let frameBytes = 8 + FrameLayout.wordCount * 2

    init?(url: URL) {
        guard let d = try? Data(contentsOf: url, options: .alwaysMapped), d.count >= 16,
              d.prefix(8) == RecordingWriter.magic else { return nil }
        data = d
        frameCount = (d.count - 16) / Self.frameBytes
    }

    var duration: TimeInterval { frameCount > 0 ? frame(frameCount - 1).timestamp : 0 }

    func frame(_ i: Int) -> RawFrame {
        let o = 16 + i * Self.frameBytes
        return data.withUnsafeBytes { raw in
            let t = Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt64.self)))
            let words = (0..<FrameLayout.wordCount).map {
                UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: o + 8 + $0 * 2, as: UInt16.self))
            }
            return RawFrame(words: words, timestamp: t)
        }
    }

    /// Index of the frame at time t (seconds from the start).
    func index(at t: TimeInterval) -> Int {
        var lo = 0, hi = frameCount - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if frame(mid).timestamp <= t { lo = mid } else { hi = mid - 1 }
        }
        return max(0, lo)
    }
}

/// A processor set up like the live one for a given camera (factory tables and lens calibration from the caches).
enum OfflineProcessor {
    /// Set by the app once a radiometric model exists: gives the converter for a camera serial.
    nonisolated(unsafe) static var radiometry: ((String) -> RadiometricConverter?)?

    static func make(serial: String?, settings: ProcessingSettings,
                     measurement: MeasurementSettings = MeasurementSettings()) -> FrameProcessor {
        let p = FrameProcessor()
        p.settings = settings
        p.measurement = measurement
        p.persistPattern = false
        if let serial { p.radiometry = radiometry?(serial); p.patternSerial = serial }
        if let serial {
            p.gain = FactoryTables.gain(serial: serial) { nil }
            let background = FactoryTables.cachedBackground(serial: serial)
            p.factoryBases = background.flatMap { FactoryTables.parseBackground($0) }
            p.factoryBases2 = background.flatMap { FactoryTables.parseBackground($0, gear: 2) }
            // Needed for the vendor-path level (recordings made after the sensor setup); without it they read ~14 degC low.
            p.nonStationary = FactoryTables.nonStationary(serial: serial) { nil }
            p.calibration = CalibrationStore.load(serial: serial)
        }
        return p
    }

    static func load(snapshot item: MediaItem) -> RawFrame? {
        guard let d = try? Data(contentsOf: item.raw), d.count == FrameLayout.wordCount * 2 else { return nil }
        return RawFrame(words: d.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }, timestamp: 0)
    }
}
