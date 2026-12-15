import Foundation

/// Layout of one P09 UVC frame (advertised as YUY2 100x126, really little-endian UInt16 words).
enum FrameLayout {
    static let width = 100
    static let totalRows = 126
    static let wordCount = width * totalRows          // 12600 words = 25200 bytes
    /// Valid image, as cropped by the original app (DetectorRawLayoutF0Adapter in libMicroDM):
    /// rows 4-99, columns 2-97 = 96x96. Rows 0-3 and columns 0-1 / 98-99 are discarded.
    static let imageRows = 0..<100
    static let imageX = 2
    static let imageY = 4
    static let imageWidth = 96
    static let imageHeight = 96
    /// Pixels in the image rows at raw stride (100 per row), including the excluded column.
    static var imagePixelCount: Int { width * 100 }
    /// Shielded reference ("blind") rows: same column pattern as the image, but they never see the scene.
    static let blindRows = 100..<119
    /// Metadata row (header 0x1211, 0x3cf0, ... followed by slowly drifting sensor values).
    static let metaRow = 119
}

/// One raw frame as delivered by the camera.
struct RawFrame {
    var words: [UInt16]          // FrameLayout.wordCount entries, row-major
    var timestamp: TimeInterval

    subscript(row: Int, col: Int) -> UInt16 { words[row * FrameLayout.width + col] }

    /// Slowly drifting values in the metadata row; most likely sensor (FPA) / housing temperature readings.
    var sensorWords: (UInt16, UInt16, UInt16) {
        let base = FrameLayout.metaRow * FrameLayout.width
        return (words[base + 5], words[base + 6], words[base + 7])
    }

    /// Frame counter carried in the trailing rows.
    var frameCounter: UInt16 { words[124 * FrameLayout.width + 2] }
}
