import Foundation

/// THERMALVIEWER_SELFTEST=<raw capture> THERMALVIEWER_SELFTEST_OUT=<dir>: exercises snapshot, report,
/// recording and MP4 export on recorded frames (camera A tables from the cache), then exits.
enum SelfTest {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["THERMALVIEWER_SELFTEST"], let outPath = env["THERMALVIEWER_SELFTEST_OUT"] else { return }
        let out = URL(fileURLWithPath: outPath)
        let serial = env["THERMALVIEWER_SELFTEST_SERIAL"] ?? "P09"
        let data = try! Data(contentsOf: URL(fileURLWithPath: input))
        let n = data.count / (FrameLayout.wordCount * 2)
        let frames = (0..<n).map { i in
            RawFrame(words: data.withUnsafeBytes { raw in
                (0..<FrameLayout.wordCount).map { raw.loadUnaligned(fromByteOffset: (i * FrameLayout.wordCount + $0) * 2, as: UInt16.self) }
            }, timestamp: Double(i) / 25)
        }.filter { !FilePacketAssembler.isFilePacket($0.words) && $0.words[0] != 0x5555 }
            .enumerated().map { RawFrame(words: $1.words, timestamp: Double($0) / 25) }
        var settings = ProcessingSettings(); settings.palette = .ironbow
        settings.temporalSmoothing = 0
        OfflineProcessor.radiometry = { FactoryTables.radiometry(serial: $0) { nil } }
        var meas = MeasurementSettings(); meas.reflectedTemp = 25
        let p = OfflineProcessor.make(serial: serial, settings: settings, measurement: meas)
        let p1 = OfflineProcessor.make(serial: serial, settings: settings, measurement: meas)
        if let f0 = p1.process(frames[0]), let c = f0.celsius {
            let t = f0.values.map { c($0) }
            print(String(format: "frame0 °C min %.2f max %.2f centre %.2f mean %.2f fpa %.2f", t.min()!, t.max()!,
                         c(f0.centerValue), t.reduce(0, +) / Float(t.count), f0.fpaTemp))
        } else { print("no radiometry") }
        if env["THERMALVIEWER_SELFTEST_ONLYTEMP"] != nil { exit(0) }
        var last: ProcessedFrame?
        for f in frames.prefix(30) { last = p.process(f) }
        let f = last!
        print("frames \(n), mode \(f.mode.rawValue), range \(f.minValue)-\(f.maxValue)")
        let snap = try! MediaLibrary.saveSnapshot(f, serial: serial, model: "HIKMICRO P09", settings: settings,
                                                  measurement: MeasurementSettings(), in: out)
        try! ReportBuilder.build(frame: f, item: snap, cameraModel: "HIKMICRO P09", serial: serial, settings: settings,
                                 measurement: MeasurementSettings(), spots: [.init(label: "test", point: PixelPoint(x: 20, y: 30))],
                                 notes: "Self-test report.", to: snap.base.appendingPathExtension("pdf"))
        let base = MediaLibrary.newBase(in: out).appendingPathExtension("rec").deletingPathExtension()
        let recBase = URL(fileURLWithPath: base.path + "_rec")
        let w = try! RecordingWriter(url: recBase.appendingPathExtension("p09rec"), startTime: 0)
        for fr in frames { w.append(fr) }
        w.close()
        try! MediaLibrary.writePNG(f.image, to: recBase.appendingPathExtension("png"), scale: 4)
        try! MediaLibrary.writeMetadata(base: recBase, kind: .recording, serial: serial, model: "HIKMICRO P09", frame: f,
                                        settings: settings, measurement: MeasurementSettings(),
                                        extra: ["frames": w.frameCount, "duration_s": w.duration])
        let items = MediaLibrary.items(in: out)
        print("items:", items.map { "\($0.kind.rawValue) \($0.name)" })
        let reader = RecordingReader(url: recBase.appendingPathExtension("p09rec"))!
        print("reader frames \(reader.frameCount) duration \(reader.duration) idx(1.0s)=\(reader.index(at: 1.0)) same=\(reader.frame(5).words == frames[5].words)")
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let url = try await VideoExporter.export(items.first { $0.kind == .recording }!, settings: settings) { _ in }
                print("mp4", url.lastPathComponent, (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) ?? 0)
            } catch { print("mp4 failed", error) }
            sem.signal()
        }
        sem.wait()
        exit(0)
    }
}
