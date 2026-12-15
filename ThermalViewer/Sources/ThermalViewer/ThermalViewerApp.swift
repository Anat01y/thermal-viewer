import SwiftUI

@main
struct ThermalViewerApp: App {
    @StateObject private var model = AppModel()

    init() { SelfTest.runIfRequested() }

    var body: some Scene {
        Window("Thermal Viewer", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 760, minHeight: 560)
        }
        Window("Gallery", id: "gallery") {
            GalleryView(directory: AppModel.snapshotDirectory, settings: model.settings, measurement: model.measurement)
                .frame(minWidth: 520, minHeight: 480)
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Take Snapshot") { model.snapshot() }
                    .keyboardShortcut("s", modifiers: [.command])
                Button(model.recordingSince == nil ? "Start Recording" : "Stop Recording") { model.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command])
            }
        }
    }
}
