import SwiftUI
import Sparkle

@main
struct OrbitApp: App {
    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("Orbit", systemImage: "dot.radiowaves.left.and.right") {
            DeviceListView(model: model) { updater.checkForUpdates(nil) }
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(model: model) }
    }
}
