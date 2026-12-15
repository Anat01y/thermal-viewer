import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// Display-only AI upscaling with the system's on-device super-resolution model (VideoToolbox low-latency
/// super-resolution scaler, macOS / iOS 26 and later; no model is bundled). The value field is mapped to 8-bit luma
/// over the colour range, upscaled x2 or x4 by the model (x8 / x16: x4, then bicubic), and mapped back to values,
/// so palettes, equalisation and highlight work as before. Readings never use the upscaled image.
final class AIUpscaler {
    /// The model runs on this device (OS version and hardware).
    static var isAvailable: Bool {
        if #available(macOS 26.0, iOS 26.0, *) { return VTLowLatencySuperResolutionScalerConfiguration.isSupported }
        return false
    }

    private var session: AnyObject?
    private var sessionKey: [Int] = []
    private var frameIndex: Int64 = 0
    private var failures = 0

    /// Upscale `v` (w x h) by `factor` (2, 4, 8 or 16). `lo`...`hi` is the value range that matters for colouring.
    /// Returns nil (caller falls back to bicubic) if the model is unavailable or fails.
    func upscale(_ v: [Float], width w: Int, height h: Int, factor: Int, lo: Float, hi: Float) -> [Float]? {
        guard factor >= 2, failures < 5, hi > lo else { return nil }
        guard #available(macOS 26.0, iOS 26.0, *) else { return nil }
        let s = factor >= 4 ? 4 : 2
        let key = [w, h, s]
        if sessionKey != key || session == nil {
            session = Session(width: w, height: h, scale: s)
            sessionKey = key
            if session == nil { failures = 5; return nil }
        }
        guard let ses = session as? Session else { return nil }
        let k = 255 / (hi - lo)
        let luma = v.map { UInt8(min(max(($0 - lo) * k, 0), 255).rounded()) }
        frameIndex += 1
        guard let out = ses.run(luma, frame: frameIndex) else { failures += 1; return nil }
        failures = 0
        let back = (hi - lo) / 255
        let field = out.map { lo + Float($0) * back }
        return factor > s ? FrameProcessor.bicubic(field, width: w * s, height: h * s, factor: factor / s) : field
    }

    @available(macOS 26.0, iOS 26.0, *)
    private final class Session {
        let processor = VTFrameProcessor()
        let w: Int, h: Int, s: Int

        init?(width: Int, height: Int, scale: Int) {
            w = width; h = height; s = scale
            let cfg = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height,
                                                                     scaleFactor: Float(scale))
            do { try processor.startSession(configuration: cfg) } catch {
                NSLog("ThermalViewer: AI upscaler unavailable: %@", "\(error)")
                return nil
            }
        }
        deinit { processor.endSession() }

        private func buffer(_ w: Int, _ h: Int) -> CVPixelBuffer? {
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
            return pb
        }

        /// Full-range 8-bit luma in, full-range 8-bit luma (w*s x h*s) out. The model takes video-range 4:2:0.
        func run(_ y: [UInt8], frame: Int64) -> [UInt8]? {
            guard let src = buffer(w, h), let dst = buffer(w * s, h * s) else { return nil }
            CVPixelBufferLockBaseAddress(src, [])
            guard let yp = CVPixelBufferGetBaseAddressOfPlane(src, 0)?.assumingMemoryBound(to: UInt8.self),
                  let cp = CVPixelBufferGetBaseAddressOfPlane(src, 1)?.assumingMemoryBound(to: UInt8.self) else {
                CVPixelBufferUnlockBaseAddress(src, []); return nil
            }
            let ys = CVPixelBufferGetBytesPerRowOfPlane(src, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
            for r in 0..<h { for c in 0..<w { yp[r * ys + c] = UInt8(16 + Int(y[r * w + c]) * 219 / 255) } }
            for r in 0..<((h + 1) / 2) { for c in 0..<(2 * ((w + 1) / 2)) { cp[r * cs + c] = 128 } }
            CVPixelBufferUnlockBaseAddress(src, [])

            let pts = CMTime(value: CMTimeValue(frame), timescale: 25)
            guard let sf = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: pts),
                  let df = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: pts) else { return nil }
            let params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: sf, destinationFrame: df)
            let done = DispatchSemaphore(value: 0)
            var failed = false
            processor.process(parameters: params) { _, error in
                if error != nil { failed = true }
                done.signal()
            }
            guard done.wait(timeout: .now() + 0.25) == .success, !failed else { return nil }

            let ow = w * s, oh = h * s
            CVPixelBufferLockBaseAddress(dst, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
            guard let op = CVPixelBufferGetBaseAddressOfPlane(dst, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let os = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
            var out = [UInt8](repeating: 0, count: ow * oh)
            for r in 0..<oh {
                for c in 0..<ow { out[r * ow + c] = UInt8(min(max((Int(op[r * os + c]) - 16) * 255 / 219, 0), 255)) }
            }
            return out
        }
    }
}
