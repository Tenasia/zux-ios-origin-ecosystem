import AppKit
import OrbitKit

/// Target of the Finder "Send with Orbit" service (NSServices in Info.plist).
@MainActor final class ServicesProvider: NSObject {
    private let model: AppModel
    init(model: AppModel) { self.model = model }

    @objc func sendWithOrbit(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        MainActor.assumeIsolated {
            let online = model.onlineDevices
            switch online.count {
            case 0: Self.alert("No device is online", "Open Orbit on your phone or tablet and try again.")
            case 1: model.send(urls, to: online[0])
            default: if let device = pick(online) { model.send(urls, to: device) }
            }
        }
    }

    private func pick(_ devices: [PairedDevice]) -> PairedDevice? {
        let alert = NSAlert()
        alert.messageText = "Send with Orbit"
        alert.informativeText = "Choose a device."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        popup.addItems(withTitles: devices.map(\.name))
        alert.accessoryView = popup
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn ? devices[popup.indexOfSelectedItem] : nil
    }

    private static func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate(); a.runModal()
    }
}
