import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import IOKit
import IOKit.usb

/// A connected P09 camera.
struct ThermalDevice: Identifiable, Hashable {
    let id: String              // AVCaptureDevice.uniqueID, e.g. "0x11000002bdf0183"
    let locationID: UInt32
    let serial: String
    let productName: String

    var displayName: String {
        let short = serial.count > 6 ? "…" + serial.suffix(6) : serial
        return "\(productName) \(short)"
    }
}

enum P09 {
    static let vendorID = 0x2bdf
    static let productID = 0x0183

    static func isP09(_ d: AVCaptureDevice) -> Bool {
        d.modelID.contains("VendorID_\(vendorID)") && d.modelID.contains("ProductID_\(productID)")
    }

    /// The UVC uniqueID macOS gives is "0x" + locationID + VID + PID in hex.
    static func locationID(fromUniqueID uid: String) -> UInt32? {
        guard uid.hasPrefix("0x"), let v = UInt64(uid.dropFirst(2), radix: 16) else { return nil }
        return UInt32(truncatingIfNeeded: v >> 32)
    }

    /// Reads USB serial numbers and product names of all P09s from the IORegistry, keyed by locationID.
    static func usbInfoByLocation() -> [UInt32: (serial: String, product: String)] {
        var result: [UInt32: (String, String)] = [:]
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iter) == KERN_SUCCESS
        else { return [:] }
        defer { IOObjectRelease(iter) }
        while case let dev = IOIteratorNext(iter), dev != 0 {
            defer { IOObjectRelease(dev) }
            func prop(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(dev, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            guard let vid = prop("idVendor") as? Int, let pid = prop("idProduct") as? Int,
                  vid == vendorID, pid == productID,
                  let loc = prop("locationID") as? Int else { continue }
            let serial = prop("USB Serial Number") as? String ?? String(format: "loc%08x", loc)
            let product = prop("USB Product Name") as? String ?? "Thermal Imager"
            result[UInt32(truncatingIfNeeded: loc)] = (serial, product)
        }
        return result
    }

    static func discover() -> [ThermalDevice] {
        let avDevices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: .video, position: .unspecified).devices.filter(isP09)
        let usb = usbInfoByLocation()
        return avDevices.map { d in
            let loc = locationID(fromUniqueID: d.uniqueID) ?? 0
            let info = usb[loc]
            return ThermalDevice(id: d.uniqueID, locationID: loc,
                                 serial: info?.serial ?? d.uniqueID,
                                 productName: "P09")
        }.sorted { $0.serial < $1.serial }
    }
}

/// Captures raw frames from one P09 through AVFoundation.
/// The camera advertises YUY2; asking for '2vuy'/'yuvs' passthrough keeps the payload bytes intact.
final class CaptureController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "thermal.capture", qos: .userInteractive)
    private var session: AVCaptureSession?
    private(set) var deviceID: String?

    /// Called on `queue` for each frame.
    var onFrame: ((RawFrame) -> Void)?
    /// Called on `queue` for in-band file packets (the camera's NUC background file).
    var onFilePacket: (([UInt16]) -> Void)?
    var onError: ((String) -> Void)?

    func start(deviceID: String) {
        stop()
        guard let dev = AVCaptureDevice(uniqueID: deviceID) else {
            onError?("Camera not found"); return
        }
        let s = AVCaptureSession()
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            guard s.canAddInput(input) else { onError?("Cannot use this camera"); return }
            s.addInput(input)
        } catch {
            onError?("Cannot open camera: \(error.localizedDescription)"); return
        }
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8_yuvs]
        out.alwaysDiscardsLateVideoFrames = false   // file packets must not be dropped
        out.setSampleBufferDelegate(self, queue: queue)
        guard s.canAddOutput(out) else { onError?("Cannot capture from this camera"); return }
        s.addOutput(out)
        session = s
        self.deviceID = deviceID
        queue.async { s.startRunning() }
    }

    func stop() {
        if let s = session {
            queue.async { s.stopRunning() }
        }
        session = nil
        deviceID = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let width = CVPixelBufferGetWidth(pb), height = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard width == FrameLayout.width, height == FrameLayout.totalRows,
              let base = CVPixelBufferGetBaseAddress(pb) else { return }
        var words = [UInt16](repeating: 0, count: FrameLayout.wordCount)
        words.withUnsafeMutableBytes { dst in
            for r in 0..<height {
                memcpy(dst.baseAddress! + r * width * 2, base + r * bpr, width * 2)
            }
        }
        // Payload is little-endian; Apple silicon is little-endian too, so no swap needed.
        if FilePacketAssembler.isFilePacket(words) { onFilePacket?(words); return }
        let ts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        onFrame?(RawFrame(words: words, timestamp: ts))
    }
}
