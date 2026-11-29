import AppKit
import SwiftUI
import UserNotifications
import OrbitKit

/// First-launch window (also reachable from Settings): what Orbit needs, whether it has it, and a shortcut to System Settings.
struct OnboardingView: View {
    let model: AppModel
    let done: () -> Void
    @State private var launchAtLogin = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Welcome to Orbit").font(.title2.bold())
            Text("Orbit asks for these permissions to talk to your other devices.").foregroundStyle(.secondary)
            PermissionRow(title: "Local Network", why: "Finds your phone and tablet on the same Wi-Fi, and lets them connect to this Mac.",
                          status: model.localNetworkDenied ? "Denied" : "Unknown, likely allowed",
                          ok: !model.localNetworkDenied, url: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
            PermissionRow(title: "Notifications", why: "Asks before accepting files from a device, and tells you when something arrives.",
                          status: model.notificationStatusText, ok: model.notificationsAllowed,
                          url: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
            PermissionRow(title: "System Audio Recording", why: "Only needed to send this Mac's audio to a device. macOS asks the first time you turn that on; there is no way to check it beforehand, so this shows what happened last time.",
                          status: model.tapStatusText, ok: model.tapAllowed, url: AppModel.audioCaptureSettingsURL)
            Toggle("Open Orbit when I log in", isOn: $launchAtLogin)
            HStack {
                Spacer()
                Button("Done") {
                    if launchAtLogin { model.loginItem.setEnabled(true) }
                    done()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .task { while !Task.isCancelled { await model.refreshPermissions(); try? await Task.sleep(for: .seconds(2)) } }
    }
}

private struct PermissionRow: View {
    let title: String, why: String, status: String, ok: Bool, url: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(ok ? Color.green : Color.orange).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(why).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(status).font(.caption)
            }
            Spacer()
            Button("Open System Settings") { if let u = URL(string: url) { NSWorkspace.shared.open(u) } }
        }
    }
}

@MainActor enum OnboardingWindow {
    private static var window: NSWindow?

    static func show(model: AppModel) {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: OnboardingView(model: model) { window?.close() }))
            w.title = "Orbit Setup"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            window = w
        }
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

extension AppModel {
    /// Privacy & Security > Screen & System Audio Recording.
    static let audioCaptureSettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    func openAudioCaptureSettings() { if let u = URL(string: Self.audioCaptureSettingsURL) { NSWorkspace.shared.open(u) } }
    var notificationsAllowed: Bool { [.authorized, .provisional].contains(notificationStatus) }
    var notificationStatusText: String {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral: "Allowed"
        case .denied: "Denied"
        default: "Not asked yet"
        }
    }
}
