import Foundation

/// Factory NUC data for one camera: gain matrix plus per-temperature offset ("base") tables.
struct FactoryNUC {
    struct Base {
        var temp: Int          // FPA temperature of the base, in °C x 50 (same scale as fpaTemp50)
        var offset: [Float]    // 96 x 116 (image rows, then 20 blind rows), 4x raw counts
        /// Per-pixel temperature slope (s16), image rows made zero-mean as the vendor does (gear 1).
        var alpha: [Float] = []
        /// Sensor register 8 value the vendor writes when this base is selected ("AvgVal", platform byte).
        var platform: Int = 0
        /// Scale of the alpha term (vendor tempDiff).
        var tempDiff: Int = 0
    }
    var gain: [Float]          // 96 x 96, 1.0 = nominal
    var bases: [Base]          // sorted by temp

    /// Base used by the original: the highest base at or below the current FPA temperature.
    func baseIndex(for fpaTemp50: Float) -> Int {
        var idx = 0
        for (i, b) in bases.enumerated() where Float(b.temp) <= fpaTemp50 { idx = i }
        return idx
    }
}

/// Sensor register setup the vendor app writes at every connection (libMicroDM updateSmartData; values
/// from its log): IC 5, integration time from the camera's responsivity factor, then fixed values.
/// Register 8 is later set to the selected base's platform value. Registers reset when the camera is unplugged.
enum SensorSetup {
    /// k = NUC_PARAM type 1 slot 0. Integration time = trunc(T1 + (T2 - T1) k) with T1 39 and T2 89 (normal range)
    /// or 54 (high range). The high range ("gear 2") is the same set of registers with other values; afterwards the
    /// selected base's platform byte goes to register 9 instead of 8 (vendor AvgType 1 vs 2).
    static func registers(responsivity k: Float, high: Bool = false) -> [(reg: Int, value: Int)]? {
        guard k.isFinite, k > 0.3, k < 1.5 else { return nil }
        if high { return [(1, 7), (2, Int(39 + 15 * k)), (6, 1), (8, 16), (9, 19), (16, 3), (17, 39), (22, 1)] }
        return [(1, 5), (2, Int(39 + 50 * k)), (6, 0), (8, 17), (9, 16), (16, 3), (17, 39), (22, 1)]
    }
    /// Register that takes the selected base's platform byte.
    static func platformRegister(high: Bool) -> Int { high ? 9 : 8 }
}

enum FactoryTables {
    static let gainFileType: UInt8 = 0x0B
    static let backgroundGUID: UInt32 = 0x0101_0000
    static let streamTypeWithBackground: UInt8 = 0x16
    static let streamTypeNormal: UInt8 = 0x15

    static let gainSize = 18432   // 96 x 96 x u16, Q15

    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ThermalViewer/Factory", isDirectory: true)
    }
    /// Non-stationary compensation file (type 0x0A, 1200 bytes = 150 x f64): per base [e0, e1, e2, x] at
    /// (base-1)*4 (1-based base), warm-up speed polynomial at 144...148. Cached like the gain table.
    static let nonStationaryFileType: UInt8 = 0x0A
    static func nonStationary(serial: String, download: () -> Data?) -> [Double]? {
        let file = url(serial, "nonstat")
        var data = try? Data(contentsOf: file)
        if (data?.count ?? 0) < 1200 {
            guard let d = download(), d.count >= 1200 else { return nil }
            data = d
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? d.write(to: file, options: .atomic)
        }
        return data!.withUnsafeBytes { raw in
            (0..<150).map { Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self))) }
        }
    }

    private static func url(_ serial: String, _ suffix: String) -> URL {
        directory.appendingPathComponent("\(serial.replacingOccurrences(of: "/", with: "_"))_\(suffix).bin")
    }

    // MARK: Gain

    /// Returns the gain matrix (9216 floats) from the cache, or from `download` (then cached).
    static func gain(serial: String, download: () -> Data?) -> [Float]? {
        let file = url(serial, "gain")
        var data = try? Data(contentsOf: file)
        if data?.count != gainSize {
            guard let d = download() else { return nil }
            guard d.count == gainSize else {
                NSLog("ThermalViewer: gain table has unexpected size %d", d.count)
                return nil
            }
            data = d
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? d.write(to: file, options: .atomic)
        }
        return data.flatMap(parseGain)
    }

    static func parseGain(_ data: Data) -> [Float]? {
        guard data.count == gainSize else { return nil }
        let k: [Float] = data.withUnsafeBytes { raw in
            (0..<9216).map { Float(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self))) / 32768 }
        }
        let mean = k.reduce(0, +) / Float(k.count)
        return (0.5...2.0).contains(mean) ? k : nil
    }

    // MARK: Learned residual pattern (scene-based)

    static func loadPattern(serial: String, count: Int) -> [Float]? {
        guard let d = try? Data(contentsOf: url(serial, "pattern")), d.count == count * 4 else { return nil }
        return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    static func savePattern(_ p: [Float], serial: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? p.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: url(serial, "pattern"), options: .atomic)
    }

    // MARK: Background (offset tables)

    static func cachedBackground(serial: String) -> Data? {
        guard let d = try? Data(contentsOf: url(serial, "background")), d.count > 0x10000 else { return nil }
        return d
    }

    static func saveBackground(_ data: Data, serial: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(serial, "background"), options: .atomic)
    }

    /// Parses the background file: 64 KB table area (one 0x800-byte table per gear), then the data segment.
    /// Gear table: entries of 32 bytes from offset 0x20: u8 baseIndex, u8 alphaIndex, u8 platform, u8 oocIndex,
    /// s16 baseTemp, s16 temp1..3, u32 baseAddr, u32 alphaAddr, u32 oocAddr, u16 tempDiff.
    /// Address A maps to data-segment offset A - 0xE0000 + 9 (each block has a 9-byte header).
    static func parseBackground(_ data: Data, gear: Int = 1) -> [FactoryNUC.Base]? {
        let tabStart = (gear - 1) * 0x800
        let seg = 0x10000
        let n = 96 * 116
        var bases: [FactoryNUC.Base] = []
        return data.withUnsafeBytes { raw -> [FactoryNUC.Base]? in
            func u32(_ o: Int) -> Int { Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))) }
            func s16(_ o: Int) -> Int { Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: Int16.self))) }
            for i in 0..<62 {
                let e = tabStart + 0x20 + 32 * i
                guard e + 32 <= seg else { break }
                if raw[e] == 0xFF || (0..<32).allSatisfy({ raw[e + $0] == 0 }) { break }
                let baseTemp = s16(e + 4)
                let addr = u32(e + 12)
                let off = seg + addr - 0xE0000 + 9
                guard addr >= 0xE0000, off + n * 2 <= raw.count else { return nil }
                var t = [Float](repeating: 0, count: n)
                for k in 0..<n {
                    t[k] = Float(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: off + k * 2, as: UInt16.self)))
                }
                var a = [Float](repeating: 0, count: n)
                let aaddr = u32(e + 16), aoff = seg + aaddr - 0xE0000 + 9
                if aaddr >= 0xE0000, aoff + n * 2 <= raw.count {
                    var sum = 0
                    for k in 0..<n {
                        let v = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: aoff + k * 2, as: Int16.self)))
                        a[k] = Float(v)
                        if k < 96 * 96 { sum += v }
                    }
                    let mean = Float(sum / (96 * 96))   // C division: truncates toward zero
                    for k in 0..<(96 * 96) { a[k] -= mean }
                }
                let td = Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: e + 24, as: UInt16.self)))
                bases.append(.init(temp: baseTemp, offset: t, alpha: a, platform: Int(raw[e + 2]), tempDiff: td))
            }
            return bases.isEmpty ? nil : bases.sorted { $0.temp < $1.temp }
        }
    }
}

/// Reassembles the background file the camera sends in-band ("ELIF" packets in place of image frames).
final class FilePacketAssembler: @unchecked Sendable {
    private var packets: [Int: Data] = [:]
    private var total = 0
    private(set) var guid: UInt32 = 0

    /// Packet header: u32 magic 'ELIF', u32 guid, u16 seq (1-based), u16 count, u32 length, payload.
    static func isFilePacket(_ words: [UInt16]) -> Bool { words.count >= 8 && words[0] == 0x4C45 && words[1] == 0x4649 }

    var progress: Double { total == 0 ? 0 : Double(packets.count) / Double(total) }

    /// Adds a packet; returns the complete file when all packets are present.
    func add(_ words: [UInt16]) -> Data? {
        let bytes = words.withUnsafeBufferPointer { Data(buffer: $0) }
        return bytes.withUnsafeBytes { raw -> Data? in
            let g = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let seq = Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt16.self)))
            let count = Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 10, as: UInt16.self)))
            let len = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
            guard g == FactoryTables.backgroundGUID, seq >= 1, count >= 1, seq <= count, len >= 0, len <= bytes.count - 16 else { return nil }
            if count != total || g != guid { packets = [:]; total = count; guid = g }
            packets[seq] = bytes.subdata(in: 16..<(16 + len))
            guard packets.count == total else { return nil }
            var out = Data()
            for s in 1...total {
                guard let p = packets[s] else { return nil }
                out.append(p)
            }
            packets = [:]
            return out
        }
    }

    var hasPartial: Bool { !packets.isEmpty }
    var missingCount: Int { max(0, total - packets.count) }

    func reset() { packets = [:]; total = 0 }
}
