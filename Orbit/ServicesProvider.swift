import AppKit

/// Target of the Finder "Send with Orbit" service (NSServices in Info.plist).
@MainActor final class ServicesProvider: NSObject {
    private let model: AppModel
    init(model: AppModel) { self.model = model }

    @objc func sendWithOrbit(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        Task { @MainActor [model] in model.dropped(urls, on: nil) }
    }
}
