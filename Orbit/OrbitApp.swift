import SwiftUI
import Sparkle

@main
struct OrbitApp: App {
    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            DeviceListView(model: model) { updater.checkForUpdates(nil) }
        } label: {
            Image(systemName: model.active.isEmpty ? "dot.radiowaves.left.and.right" : "arrow.up.arrow.down.circle.fill")
                .accessibilityLabel(model.active.isEmpty ? "Orbit" : "Orbit, \(model.active.count) active transfers")
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(model: model) }
    }
}
