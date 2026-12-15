import SwiftUI

@main
struct ThermalViewerApp: App {
    @StateObject private var model = ThermalModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .onChange(of: phase) { _, p in
                    if p == .active { model.resume() } else if p == .background { model.pause() }
                }
        }
    }
}
