import Foundation

/// False-colour palettes. Each one is a 256-entry RGB lookup table built from control points.
enum Palette: String, CaseIterable, Identifiable, Codable {
    case whiteHot = "White Hot"
    case blackHot = "Black Hot"
    case ironbow = "Ironbow"
    case rainbow = "Rainbow"
    case redHot = "Red Hot"
    case lava = "Lava"
    case arctic = "Arctic"
    case fusion = "Fusion"

    var id: String { rawValue }

    private var stops: [(Double, Double, Double)] {
        switch self {
        case .whiteHot: return [(0, 0, 0), (255, 255, 255)]
        case .blackHot: return [(255, 255, 255), (0, 0, 0)]
        case .ironbow:
            return [(0, 0, 0), (32, 0, 90), (110, 0, 145), (190, 25, 110), (235, 80, 30),
                    (252, 160, 0), (255, 225, 70), (255, 255, 255)]
        case .rainbow:
            return [(0, 0, 130), (0, 60, 255), (0, 210, 255), (0, 230, 90), (200, 240, 0),
                    (255, 160, 0), (255, 30, 0), (255, 255, 255)]
        case .redHot:
            return [(0, 0, 0), (90, 0, 0), (190, 20, 0), (255, 90, 0), (255, 200, 40), (255, 255, 230)]
        case .lava:
            return [(10, 0, 30), (60, 0, 90), (150, 0, 60), (220, 50, 0), (255, 150, 0), (255, 240, 120)]
        case .arctic:
            return [(0, 0, 20), (0, 40, 120), (0, 140, 220), (150, 230, 255), (255, 255, 255),
                    (255, 220, 80), (255, 120, 0)]
        case .fusion:
            return [(0, 0, 0), (60, 0, 120), (180, 0, 120), (255, 60, 40), (255, 180, 0), (255, 255, 200)]
        }
    }

    /// 256 RGBA entries packed as UInt32 (little-endian RGBA byte order in memory).
    var lut: [UInt32] { Palette.luts[self]! }

    /// All tables, built once (immutable, so safe to read from any thread).
    private static let luts: [Palette: [UInt32]] = Dictionary(
        uniqueKeysWithValues: Palette.allCases.map { ($0, $0.buildLUT()) })

    private func buildLUT() -> [UInt32] {
        let s = stops
        var out = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            let t = Double(i) / 255 * Double(s.count - 1)
            let k = min(Int(t), s.count - 2)
            let f = t - Double(k)
            let a = s[k], b = s[k + 1]
            let r = UInt32((a.0 + (b.0 - a.0) * f).rounded())
            let g = UInt32((a.1 + (b.1 - a.1) * f).rounded())
            let bl = UInt32((a.2 + (b.2 - a.2) * f).rounded())
            out[i] = r | (g << 8) | (bl << 16) | (255 << 24)
        }
        return out
    }
}
