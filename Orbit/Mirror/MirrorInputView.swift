import AppKit
import OrbitKit
import os

@MainActor final class MirrorInputView: ScreenPreviewView, @unchecked Sendable {
    var session: ScreenSession?
    var controlEnabled = false {
        didSet {
            if !controlEnabled {
                start = nil
                lastScroll = -.infinity
            }
        }
    }
    var controlReleased: (() -> Void)?
    var canForwardInput: Bool { controlEnabled && session?.canControl == true && window?.isKeyWindow == true }
    private var start: (x: Int, y: Int, time: TimeInterval)?
    private var lastScroll = -Double.infinity

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        controlEnabled && session?.canControl == true
    }

    private func position(_ event: NSEvent, clamp: Bool = false) -> (x: Int, y: Int)? {
        guard canForwardInput, let session, bounds.width > 0, bounds.height > 0 else { return nil }
        let stats = session.stats
        let width = CGFloat(stats.decodedWidth > 0 ? stats.decodedWidth : session.width)
        let height = CGFloat(stats.decodedHeight > 0 ? stats.decodedHeight : session.height)
        let scale = min(bounds.width / width, bounds.height / height)
        let rect = CGRect(x: bounds.midX - width * scale / 2, y: bounds.midY - height * scale / 2,
                          width: width * scale, height: height * scale)
        let local = convert(event.locationInWindow, from: nil)
        guard clamp || rect.contains(local) else { return nil }
        func normalize(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 10_000).rounded()) }
        return (normalize((local.x - rect.minX) / rect.width), normalize((rect.maxY - local.y) / rect.height))
    }

    override func mouseDown(with event: NSEvent) {
        guard let point = position(event) else { super.mouseDown(with: event); return }
        window?.makeFirstResponder(self)
        start = (point.x, point.y, event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        guard let start, let end = position(event, clamp: true) else { return }
        if abs(start.x - end.x) + abs(start.y - end.y) > 160 {
            session?.sendInput(ScreenInput(.swipe, x: start.x, y: start.y, endX: end.x, endY: end.y))
        } else {
            let action: ScreenInput.Action = event.timestamp - start.time >= 0.45 ? .hold : .tap
            #if DEBUG
            if action == .tap && CommandLine.arguments.contains("--mirror-benchmark") {
                Logger(subsystem: "com.tenasia.orbit", category: "mirror-benchmark")
                    .notice("tap \(event.timestamp, privacy: .public)")
            }
            #endif
            session?.sendInput(ScreenInput(action, x: start.x, y: start.y))
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if let p = position(event) { session?.sendInput(ScreenInput(.hold, x: p.x, y: p.y)) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.timestamp - lastScroll > 0.22, abs(event.scrollingDeltaY) >= 1, let point = position(event) else { return }
        let startsAt = min(max(point.y, 2200), 7800)
        let end = startsAt + (event.scrollingDeltaY > 0 ? 2100 : -2100)
        lastScroll = event.timestamp
        session?.sendInput(ScreenInput(.swipe, x: point.x, y: startsAt, endX: point.x, endY: end))
    }

    override func keyDown(with event: NSEvent) {
        guard canForwardInput, let session else { super.keyDown(with: event); return }
        if event.modifierFlags.contains(.command) {
            if event.charactersIgnoringModifiers == "v", let text = NSPasteboard.general.string(forType: .string) {
                sendText(text, via: session)
            } else { super.keyDown(with: event) }
            return
        }
        if event.modifierFlags.contains(.control) { super.keyDown(with: event); return }
        switch event.keyCode {
        case 53: controlReleased?()
        case 51: session.sendInput(ScreenInput(.delete))
        default:
            if let text = event.characters, !text.isEmpty,
               !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .privateUse }) {
                sendText(text, via: session)
            }
        }
    }

    func cancelGesture() { start = nil }

    private func sendText(_ text: String, via session: ScreenSession) {
        if text.utf8.count <= 1024 { session.sendInput(ScreenInput(.text, text: text)) }
    }
}
