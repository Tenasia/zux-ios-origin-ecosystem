import SwiftUI
import Sparkle

@main
struct OrbitApp: App {
    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    var body: some Scene {
        MenuBarExtra("Orbit", systemImage: "dot.radiowaves.left.and.right") {
            Text("No devices")
            Divider()
            Button("Check for Updates…") { updater.checkForUpdates(nil) }
            Button("Quit Orbit") { NSApplication.shared.terminate(nil) }
        }
    }
}
