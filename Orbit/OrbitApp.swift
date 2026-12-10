import SwiftUI
import Sparkle

@main
struct OrbitApp: App {
    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    @State private var model = AppModel()
    @State private var settingsWindow: NSWindow?

    var body: some Scene {
        MenuBarExtra {
            DeviceListView(model: model, showSettings: showSettings) { updater.checkForUpdates(nil) }
        } label: {
            (model.active.isEmpty ? Image("OrbitMark") : Image(systemName: "arrow.up.arrow.down.circle.fill"))
                .accessibilityLabel(model.active.isEmpty ? "Orbit" : "Orbit, \(model.active.count) active transfers")
        }
        .menuBarExtraStyle(.window)
    }

    private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            window.title = "Orbit Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
