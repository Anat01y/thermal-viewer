import AVFoundation
import AVKit
import CoreMedia
import SwiftUI
import UIKit

/// System Picture in Picture: the live thermal image (with the hottest / coldest / centre readings) in a floating
/// window that stays on screen over other apps. Frames are drawn into an AVSampleBufferDisplayLayer, which is the
/// content source of the PiP controller; the layer sits, covered, behind the main thermal view.
@MainActor
final class ThermalPiP: NSObject, ObservableObject {
    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false
    /// Called when the floating window closes while the app is in the background (the stream can stop then).
    var onStopInBackground: () -> Void = {}
    /// Called as the floating window opens, to draw the newest frame into it at once.
    var onWillStart: () -> Void = {}

    let displayLayer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var pool: CVPixelBufferPool?
    private var formatDescription: CMVideoFormatDescription?
    private static let size = 480

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(),
                                        timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }
        guard Self.isSupported else { return }
        // PiP needs an active playback audio session (mixing, so the user's music keeps playing).
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        let c = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self))
        c.delegate = self
        c.requiresLinearPlayback = true
        controller = c
        possibleObservation = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            let possible = c.isPictureInPicturePossible
            Task { @MainActor in self?.isPossible = possible }
        }
    }

    /// Start the floating window automatically when the user leaves the app.
    var startsAutomatically: Bool {
        get { controller?.canStartPictureInPictureAutomaticallyFromInline ?? false }
        set { controller?.canStartPictureInPictureAutomaticallyFromInline = newValue }
    }

    func start() { controller?.startPictureInPicture() }
    func stop() { controller?.stopPictureInPicture() }

    /// Draws one frame into the layer.
    func push(_ f: ProcessedFrame, measurement m: MeasurementSettings, alarm: Bool) {
        guard controller != nil else { return }
        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding { displayLayer.flush() }
        guard let pixelBuffer = render(f, m, alarm), let sample = sampleBuffer(pixelBuffer) else { return }
        displayLayer.enqueue(sample)
    }

    /// Replaces the last frame with a message (camera disconnected), so the floating window does not keep showing a
    /// frozen image.
    func showMessage(_ text: String) {
        guard controller != nil, let pb = canvas({ rect in
            UIColor.black.setFill(); UIRectFill(rect)
            let style = NSMutableParagraphStyle(); style.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34, weight: .semibold),
                                                        .foregroundColor: UIColor.lightGray, .paragraphStyle: style]
            (text as NSString).draw(in: CGRect(x: 20, y: rect.midY - 24, width: rect.width - 40, height: 48), withAttributes: attrs)
        }), let sample = sampleBuffer(pb) else { return }
        displayLayer.flush()
        displayLayer.enqueue(sample)
    }

    /// A pixel buffer of the window's size, drawn with UIKit (origin top left).
    private func canvas(_ draw: (CGRect) -> Void) -> CVPixelBuffer? {
        let n = Self.size
        if pool == nil {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: n, kCVPixelBufferHeightKey as String: n,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        // UIKit coordinates (origin top-left) so text and images draw upright.
        ctx.translateBy(x: 0, y: CGFloat(n)); ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        draw(CGRect(x: 0, y: 0, width: n, height: n))
        UIGraphicsPopContext()
        return pb
    }

    private func render(_ f: ProcessedFrame, _ m: MeasurementSettings, _ alarm: Bool) -> CVPixelBuffer? {
        canvas { rect in draw(f, m, alarm, rect) }
    }

    private func draw(_ f: ProcessedFrame, _ m: MeasurementSettings, _ alarm: Bool, _ rect: CGRect) {
        let n = Int(rect.width)
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        UIColor.black.setFill(); UIRectFill(rect)
        ctx.interpolationQuality = f.image.width > f.width ? .high : .none
        UIImage(cgImage: f.image).draw(in: rect)

        let sx = CGFloat(n) / CGFloat(f.width), sy = CGFloat(n) / CGFloat(f.height)
        func marker(_ p: PixelPoint, _ colour: UIColor) {
            let c = CGPoint(x: (CGFloat(p.x) + 0.5) * sx, y: (CGFloat(p.y) + 0.5) * sy)
            let path = UIBezierPath()
            path.move(to: CGPoint(x: c.x - 9, y: c.y)); path.addLine(to: CGPoint(x: c.x + 9, y: c.y))
            path.move(to: CGPoint(x: c.x, y: c.y - 9)); path.addLine(to: CGPoint(x: c.x, y: c.y + 9))
            path.lineWidth = 5; UIColor.black.withAlphaComponent(0.6).setStroke(); path.stroke()
            path.lineWidth = 2.5; colour.setStroke(); path.stroke()
        }
        if m.showMax { marker(f.maxPoint, .systemRed) }
        if m.showMin { marker(f.minPoint, .cyan) }

        var items: [(String, UIColor)] = []
        if m.showMax { items.append(("▲ " + m.format(f.maxValue, f), .systemRed)) }
        if m.showCenter { items.append(("● " + m.format(f.centerValue, f), .white)) }
        if m.showMin { items.append(("▼ " + m.format(f.minValue, f), .cyan)) }
        if !items.isEmpty {
            let band = CGRect(x: 0, y: CGFloat(n) - 56, width: CGFloat(n), height: 56)
            UIColor.black.withAlphaComponent(0.55).setFill(); UIRectFillUsingBlendMode(band, .normal)
            let w = band.width / CGFloat(items.count)
            for (i, item) in items.enumerated() {
                let style = NSMutableParagraphStyle(); style.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: 30, weight: .semibold),
                                                            .foregroundColor: item.1, .paragraphStyle: style]
                (item.0 as NSString).draw(in: CGRect(x: CGFloat(i) * w, y: band.minY + 9, width: w, height: 40), withAttributes: attrs)
            }
        }
        if alarm {
            let border = UIBezierPath(rect: rect.insetBy(dx: 5, dy: 5)); border.lineWidth = 10
            UIColor.systemRed.setStroke(); border.stroke()
        }
    }

    private func sampleBuffer(_ pb: CVPixelBuffer) -> CMSampleBuffer? {
        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: pb) {
            formatDescription = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &formatDescription)
        }
        guard let formatDescription else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: formatDescription,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        if let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

extension ThermalPiP: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.isActive = true; self.onWillStart() }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = false
            if UIApplication.shared.applicationState == .background { self.onStopInBackground() }
        }
    }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        NSLog("ThermalViewer: PiP failed to start: %@", error.localizedDescription)
        Task { @MainActor in self.isActive = false }
    }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        done(true)
    }
}

extension ThermalPiP: AVPictureInPictureSampleBufferPlaybackDelegate {
    // Live stream: no pause, no seeking.
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval interval: CMTime,
                                                completion: @escaping () -> Void) { completion() }
}

/// Hosts the PiP layer in the view hierarchy (required by AVKit); placed behind the thermal view, so it is covered.
struct PiPLayerHost: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> HostView { HostView(layer) }
    func updateUIView(_ v: HostView, context: Context) {}
    final class HostView: UIView {
        let pipLayer: AVSampleBufferDisplayLayer
        init(_ l: AVSampleBufferDisplayLayer) { pipLayer = l; super.init(frame: .zero); layer.addSublayer(l); isUserInteractionEnabled = false }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() { super.layoutSubviews(); pipLayer.frame = bounds }
    }
}
