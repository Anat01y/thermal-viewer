import ImageIO
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Browser for snapshots and recordings (shared by the macOS and iOS apps).
struct GalleryView: View {
    let directory: URL
    let settings: ProcessingSettings
    let measurement: MeasurementSettings
    @State private var items: [MediaItem] = []
    @State private var selection: MediaItem?

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty {
                    ContentUnavailableView("No snapshots or recordings yet", systemImage: "photo.on.rectangle",
                                           description: Text("Take a snapshot or record a video from the live view."))
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                            ForEach(items) { item in
                                NavigationLink(value: item) { Thumbnail(item: item) }.buttonStyle(.plain)
                            }
                        }
                        .padding()
                    }
                }
            }
            .navigationTitle("Gallery")
            .navigationDestination(for: MediaItem.self) { item in
                MediaDetailView(item: item, settings: settings, measurement: measurement) { reload() }
            }
            .toolbar {
                #if os(macOS)
                ToolbarItem { Button { NSWorkspace.shared.open(directory) } label: { Label("Show in Finder", systemImage: "folder") } }
                #endif
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() { items = MediaLibrary.items(in: directory) }
}

private struct Thumbnail: View {
    let item: MediaItem
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottomTrailing) {
                if let img = MediaLibrary.loadImage(item.image) {
                    Image(decorative: img, scale: 1).resizable().aspectRatio(1, contentMode: .fit)
                } else {
                    Rectangle().fill(.gray.opacity(0.3)).aspectRatio(1, contentMode: .fit)
                }
                if item.kind == .recording {
                    Image(systemName: "video.fill").padding(6).foregroundStyle(.white).shadow(radius: 2)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).lineLimit(1)
        }
    }
}

struct MediaDetailView: View {
    let item: MediaItem
    @State var settings: ProcessingSettings
    let measurement: MeasurementSettings
    var onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var frame: ProcessedFrame?
    @State private var reader: RecordingReader?
    @State private var processor: FrameProcessor?
    @State private var position: Double = 0
    @State private var playing = false
    @State private var exportProgress: Double?
    @State private var shareURLs: [URL] = []
    @State private var notes = ""
    @State private var message: String?
    @State private var confirmDelete = false
    @State private var showVisible = false
    @State private var savedRules: [MeasureRule] = []
    @State private var noSpot: PixelPoint?

    init(item: MediaItem, settings: ProcessingSettings, measurement: MeasurementSettings, onDelete: @escaping () -> Void) {
        self.item = item
        // Re-render with the settings used at capture (rotation, mirror, emissivity …), so the image,
        // the saved rules and the readings match what was saved. Older items fall back to the current ones.
        _settings = State(initialValue: item.capturedSettings ?? settings)
        self.measurement = item.capturedMeasurement ?? measurement
        self.onDelete = onDelete
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ZStack {
                    Color.black
                    if showVisible, let url = item.visiblePhoto, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                       let photo = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                        Image(decorative: photo, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    } else if let f = frame {
                        ThermalCanvas(frame: f, measurement: measurement, rules: $savedRules, spot: $noSpot, tool: .spot)
                    } else {
                        ProgressView()
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 560)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onAppear { savedRules = item.rules }
                if item.visiblePhoto != nil {
                    Picker("", selection: $showVisible) { Text("Thermal").tag(false); Text("Photo").tag(true) }
                        .pickerStyle(.segmented).frame(maxWidth: 240)
                }

                if let r = reader {
                    HStack {
                        Button { playing.toggle() } label: { Image(systemName: playing ? "pause.fill" : "play.fill") }
                        Slider(value: $position, in: 0...max(r.duration, 0.1)) { editing in if editing { playing = false } }
                        Text(String(format: "%.1f / %.1f s", position, r.duration)).monospacedDigit().font(.caption)
                    }
                }

                Picker("Palette", selection: $settings.palette) {
                    ForEach(Palette.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)

                if let f = frame {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        GridRow { Text("Maximum").foregroundStyle(.secondary); Text(measurement.format(f.maxValue, f)) }
                        GridRow { Text("Minimum").foregroundStyle(.secondary); Text(measurement.format(f.minValue, f)) }
                        GridRow { Text("Centre").foregroundStyle(.secondary); Text(measurement.format(f.centerValue, f)) }
                        GridRow { Text("Camera").foregroundStyle(.secondary); Text("\(item.metadata["camera_model"] as? String ?? "P09") · \(item.serial ?? "–")") }
                        GridRow { Text("Captured").foregroundStyle(.secondary); Text(item.date.formatted(date: .abbreviated, time: .standard)) }
                    }
                    .font(.callout)
                }

                if item.kind == .snapshot {
                    TextField("Report notes", text: $notes, axis: .vertical).lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 12) {
                    if item.kind == .snapshot {
                        Button { makeReport() } label: { Label("Create report", systemImage: "doc.richtext") }
                    } else {
                        Button { exportVideo() } label: { Label("Export MP4", systemImage: "film") }
                            .disabled(exportProgress != nil)
                    }
                    if !shareURLs.isEmpty {
                        ShareLink(items: shareURLs) { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                    Spacer()
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                }
                .buttonStyle(.bordered)
                if let p = exportProgress { ProgressView(value: p) { Text("Exporting video…").font(.caption) } }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            .padding()
        }
        .navigationTitle(item.kind == .recording ? "Recording" : "Snapshot")
        .task { load() }
        .onChange(of: settings.palette) { _, _ in processor?.settings = settings; render() }
        .onChange(of: position) { _, _ in render() }
        .task(id: playing) {
            guard playing, let r = reader else { return }
            if position >= r.duration { position = 0 }
            while playing && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                position = min(position + 0.04, r.duration)
                if position >= r.duration { playing = false }
            }
        }
        .confirmationDialog("Delete this \(item.kind.rawValue)?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { MediaLibrary.delete(item); onDelete(); dismiss() }
        }
    }

    private func load() {
        processor = OfflineProcessor.make(serial: item.serial, settings: settings, measurement: measurement)
        shareURLs = item.allFiles
        if item.kind == .recording { reader = RecordingReader(url: item.raw) }
        render()
    }

    private func render() {
        guard let p = processor else { return }
        if let r = reader {
            guard r.frameCount > 0 else { return }
            frame = p.process(r.frame(r.index(at: position)))
        } else if let raw = OfflineProcessor.load(snapshot: item) {
            p.resetState()
            frame = p.process(raw)
        }
    }

    private func makeReport() {
        guard let f = frame else { return }
        let url = item.base.appendingPathExtension("pdf")
        do {
            try ReportBuilder.build(frame: f, item: item, cameraModel: item.metadata["camera_model"] as? String ?? "HIKMICRO P09",
                                    serial: item.serial ?? "–", settings: settings, measurement: measurement,
                                    notes: notes, to: url)
            shareURLs = [url] + item.allFiles.filter { $0 != url }
            message = "Report saved: \(url.lastPathComponent)"
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #endif
        } catch { message = "Could not create the report: \(error.localizedDescription)" }
    }

    private func exportVideo() {
        exportProgress = 0
        let s = settings
        Task {
            do {
                let url = try await VideoExporter.export(item, settings: s, measurement: measurement) { p in
                    Task { @MainActor in exportProgress = p }
                }
                exportProgress = nil
                shareURLs = [url] + item.allFiles.filter { $0 != url }
                message = "Video saved: \(url.lastPathComponent)"
            } catch {
                exportProgress = nil
                message = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}
