import AVFoundation
import CoreVideo
import Foundation

/// Renders a raw recording to an H.264 MP4 with the current palette and processing settings.
enum VideoExporter {
    static func export(_ item: MediaItem, settings: ProcessingSettings, measurement: MeasurementSettings = MeasurementSettings(), scale: Int = 6,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard let reader = RecordingReader(url: item.raw), reader.frameCount > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let out = item.base.appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: out)
        let processor = OfflineProcessor.make(serial: item.serial, settings: settings, measurement: measurement)
        let first = processor.process(reader.frame(0))
        let w = (first?.width ?? 96) * scale, h = (first?.height ?? 96) * scale
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<reader.frameCount {
            let raw = reader.frame(i)
            guard let f = processor.process(raw), let pool = adaptor.pixelBufferPool else { continue }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(f.image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            adaptor.append(pb, withPresentationTime: CMTime(seconds: raw.timestamp, preferredTimescale: 600))
            if i % 10 == 0 { progress(Double(i) / Double(reader.frameCount)) }
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        progress(1)
        return out
    }
}
