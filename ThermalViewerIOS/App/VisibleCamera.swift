import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The phone's own (visible-light) camera, for picture-in-picture and fusion.
final class VisibleCamera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    @Published var image: CGImage?
    @Published var edges: CGImage?
    @Published var denied = false
    var wantEdges = false
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "visible.camera")
    private let ci = CIContext()
    private var configured = false
    private var busy = false

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async { self.denied = !ok }
            guard ok else { return }
            self.queue.async {
                if !self.configured { self.configure() }
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
        DispatchQueue.main.async { self.image = nil; self.edges = nil }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        if let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
            session.addInput(input)
        }
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(out) { session.addOutput(out) }
        if let c = out.connection(with: .video) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }   // portrait
        }
        session.commitConfiguration()
        configured = true
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        guard !busy, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        busy = true
        let img = CIImage(cvPixelBuffer: pb)
        let cg = ci.createCGImage(img, from: img.extent)
        var edgeImage: CGImage?
        if wantEdges {
            let small = img.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
            let e = CIFilter.edges(); e.inputImage = small; e.intensity = 6
            let mono = CIFilter.colorControls(); mono.inputImage = e.outputImage; mono.saturation = 0; mono.contrast = 1.4
            if let out = mono.outputImage { edgeImage = ci.createCGImage(out, from: small.extent) }
        }
        DispatchQueue.main.async {
            self.image = cg
            self.edges = edgeImage
            self.busy = false
        }
    }
}

/// How the visible camera is combined with the thermal image.
enum ViewMode: String, CaseIterable, Identifiable, Codable {
    case thermal = "Thermal", pip = "Picture in picture", fusion = "Fusion", fusionBW = "Fusion B/W", edges = "Edges"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .thermal: return "flame"
        case .pip: return "pip"
        case .fusion: return "square.2.layers.3d"
        case .fusionBW: return "circle.lefthalf.filled"
        case .edges: return "scribble"
        }
    }
    var usesCamera: Bool { self != .thermal }
}

/// Alignment of the thermal image over the visible image: scale and offset (fractions of the view size),
/// calibrated at a near and a far distance; other distances are interpolated in 1/distance (parallax).
struct FusionSettings: Codable, Equatable {
    struct Align: Codable, Equatable { var scale: Double = 0.75; var dx: Double = 0; var dy: Double = 0 }
    var mode: ViewMode = .thermal
    var opacity: Double = 0.6
    var near = Align()
    var far = Align()
    var nearDistance: Double = 0.5
    var farDistance: Double = 3
    var distance: Double = 1.5
    var calibrated = false
    var pipSwapped = false

    func align(at d: Double) -> Align {
        let inv = 1 / max(d, 0.1), i0 = 1 / nearDistance, i1 = 1 / farDistance
        let t = (inv - i0) / (i1 - i0)
        return Align(scale: near.scale + (far.scale - near.scale) * t,
                     dx: near.dx + (far.dx - near.dx) * t, dy: near.dy + (far.dy - near.dy) * t)
    }
}

/// Live view composition for every view mode.
struct FusionView<Thermal: View>: View {
    let mode: ViewMode
    let settings: FusionSettings
    @ObservedObject var camera: VisibleCamera
    let thermalImage: CGImage
    @ViewBuilder var thermal: () -> Thermal
    var alignOverride: FusionSettings.Align? = nil
    var onSwapPiP: () -> Void = {}

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                Color.black
                switch mode {
                case .thermal:
                    thermal()
                case .pip:
                    if settings.pipSwapped {
                        visible(side: side, saturation: 1)
                        thermalImageView.frame(width: side * 0.34, height: side * 0.34)
                            .clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 1))
                            .position(x: geo.size.width - side * 0.2, y: geo.size.height - side * 0.2)
                            .onTapGesture(perform: onSwapPiP)
                    } else {
                        thermal()
                        if let v = camera.image {
                            Image(decorative: v, scale: 1).resizable().aspectRatio(contentMode: .fill)
                                .frame(width: side * 0.34, height: side * 0.34).clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 1))
                                .position(x: geo.size.width - side * 0.2, y: geo.size.height - side * 0.2)
                                .onTapGesture(perform: onSwapPiP)
                        }
                    }
                case .fusion, .fusionBW:
                    visible(side: side, saturation: mode == .fusionBW ? 0 : 1)
                    alignedThermal(side: side).opacity(settings.opacity)
                case .edges:
                    thermal()
                    if let e = camera.edges {
                        let a = alignOverride ?? settings.align(at: settings.distance)
                        // The visible frame mapped into thermal space: inverse of the thermal-over-visible alignment.
                        Image(decorative: e, scale: 1).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: side / a.scale, height: side / a.scale)
                            .offset(x: -a.dx * side / a.scale, y: -a.dy * side / a.scale)
                            .frame(width: side, height: side).clipped()
                            .blendMode(.screen).opacity(settings.opacity).allowsHitTesting(false)
                    }
                }
                if mode.usesCamera && camera.image == nil {
                    Text(camera.denied ? "Camera access is off (Settings › Thermal)" : "Starting camera…")
                        .font(.caption).padding(6).background(.black.opacity(0.6), in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 8)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var thermalImageView: some View {
        // Upscaling off (96 px wide): show the sensor's pixels; smooth resizing made Off look like x16.
        Image(decorative: thermalImage, scale: 1).resizable().interpolation(thermalImage.width > 128 ? .high : .none)
    }

    @ViewBuilder private func visible(side: CGFloat, saturation: Double) -> some View {
        if let v = camera.image {
            Image(decorative: v, scale: 1).resizable().aspectRatio(contentMode: .fill)
                .frame(width: side, height: side).clipped().saturation(saturation)
        }
    }

    private func alignedThermal(side: CGFloat) -> some View {
        let a = alignOverride ?? settings.align(at: settings.distance)
        return thermalImageView.frame(width: side * a.scale, height: side * a.scale)
            .offset(x: a.dx * side, y: a.dy * side)
            .frame(width: side, height: side).clipped().allowsHitTesting(false)
    }
}

/// Two-step alignment: at a near and a far reference object, drag and pinch the thermal image onto the photo.
struct FusionCalibrationView: View {
    @Binding var settings: FusionSettings
    @ObservedObject var camera: VisibleCamera
    let thermalImage: CGImage?
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0
    @State private var align = FusionSettings.Align()
    @State private var base = FusionSettings.Align()
    @State private var zoom: CGFloat = 1

    private var halfOpacity: FusionSettings { var s = settings; s.opacity = 0.5; return s }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text(step == 0
                     ? String(format: "Step 1 of 2: point at an object about %.1f m away.", settings.nearDistance)
                     : String(format: "Step 2 of 2: point at an object about %.0f m away.", settings.farDistance))
                    .font(.headline)
                Text("Drag and pinch the thermal image until the object's edges line up with the photo.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                GeometryReader { geo in
                    let side = min(geo.size.width, geo.size.height)
                    if let t = thermalImage {
                        FusionView(mode: .fusion, settings: halfOpacity, camera: camera, thermalImage: t,
                                   thermal: { EmptyView() }, alignOverride: align)
                            .contentShape(Rectangle())
                            .gesture(DragGesture()
                                .onChanged { g in
                                    align.dx = base.dx + g.translation.width / side
                                    align.dy = base.dy + g.translation.height / side
                                }
                                .onEnded { _ in base = align })
                            .simultaneousGesture(MagnificationGesture()
                                .onChanged { m in align.scale = min(max(base.scale * m, 0.2), 2) }
                                .onEnded { _ in base = align })
                    } else {
                        Text("Connect the thermal camera first.")
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                HStack {
                    Button("Reset") { align = FusionSettings.Align(); base = align }
                    Spacer()
                    Button(step == 0 ? "Next" : "Done") {
                        if step == 0 {
                            settings.near = align; step = 1; align = settings.far; base = align
                        } else {
                            settings.far = align; settings.calibrated = true; dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .navigationTitle("Fusion calibration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { camera.start(); align = settings.near; base = align }
        }
    }
}
