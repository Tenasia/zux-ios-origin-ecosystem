import AVFoundation
import AppKit
import OrbitKit
import os

/// Window showing one device's mirrored screen: aspect-locked to the stream, with an always-on-top toggle and a stats overlay.
@MainActor final class MirrorWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let session: ScreenSession
    private let view = MirrorInputView(frame: .zero)
    private var pinButton: NSButton?
    private var navigationBar: NSTitlebarAccessoryViewController?
    private let pinChanged: @MainActor (Bool) -> Void
    private let overlay = NSTextField(labelWithString: "")
    private let banner = NSTextField(labelWithString: "")
    private var timer: Timer?
    private var lastDecoded = 0, lastTick = Date()
    private var ended = false
    private var windowClosed = false
    private let onClosed: @MainActor () -> Void
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "mirror")

    init(session: ScreenSession, showOverlay: Bool, pinned: Bool, frameHook: (@Sendable (DecodedFrame) -> Void)?,
         pinChanged: @escaping @MainActor (Bool) -> Void, onClosed: @escaping @MainActor () -> Void) {
        self.session = session; self.onClosed = onClosed; self.pinChanged = pinChanged
        let aspect = NSSize(width: session.width, height: session.height)
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let scale = min(1, 960 / aspect.width, (visible.height * 0.8) / aspect.height, (visible.width * 0.8) / aspect.width)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: (aspect.width * scale).rounded(), height: (aspect.height * scale).rounded())),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = session.peerName
        window.isReleasedWhenClosed = false
        window.contentAspectRatio = aspect
        window.contentMinSize = NSSize(width: 160, height: 160 * aspect.height / aspect.width)
        window.delegate = self
        view.session = session
        window.contentView = view
        window.center()

        for (label, font) in [(overlay, NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)), (banner, NSFont.systemFont(ofSize: 22, weight: .semibold))] {
            label.font = font; label.textColor = .white; label.backgroundColor = NSColor.black.withAlphaComponent(0.6); label.drawsBackground = true
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
        }
        overlay.isHidden = !showOverlay
        banner.isHidden = true
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8), overlay.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor), banner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        let pin = NSButton(checkboxWithTitle: "Always on top", target: self, action: #selector(togglePin(_:)))
        let stats = NSButton(checkboxWithTitle: "Stats", target: self, action: #selector(toggleStats(_:)))
        pinButton = pin
        setPinned(pinned)
        stats.state = showOverlay ? .on : .off
        let stack = NSStackView(views: [pin, stats]); stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.frame.size = stack.fittingSize // titlebar accessories are laid out from the view's frame, not constraints
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = stack; accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)

        let navigation = ["Back", "Home", "Recents"].enumerated().map { index, name in
            let button = NSButton(title: name, target: self, action: #selector(navigate(_:)))
            button.tag = index
            return button
        }
        let controls = NSStackView(views: navigation)
        controls.spacing = 6
        controls.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        controls.frame.size = controls.fittingSize
        let navigationBar = NSTitlebarAccessoryViewController()
        navigationBar.view = controls
        navigationBar.layoutAttribute = .bottom
        window.addTitlebarAccessoryViewController(navigationBar)
        navigationBar.isHidden = !session.canControl
        self.navigationBar = navigationBar

        let present = view
        session.onFrame = { f in present.present(f.pixelBuffer); frameHook?(f) }
        session.onEnd = { [weak self] reason in self?.streamEnded(reason) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate()
    }

    /// Closes the window; closing it is what stops the stream (`windowWillClose`).
    func close() { window.close() }

    func setPinned(_ pinned: Bool) {
        pinButton?.state = pinned ? .on : .off
        window.level = pinned ? .floating : .normal
    }

    @objc private func togglePin(_ sender: NSButton) { pinChanged(sender.state == .on) }

    @objc private func navigate(_ sender: NSButton) {
        let actions: [ScreenInput.Action] = [.back, .home, .recents]
        session.sendInput(ScreenInput(actions[sender.tag]))
        window.makeFirstResponder(view)
    }
    @objc private func toggleStats(_ sender: NSButton) { overlay.isHidden = sender.state != .on }

    private func tick() {
        navigationBar?.isHidden = !session.canControl
        let s = session.stats, now = Date(), dt = now.timeIntervalSince(lastTick)
        let fps = Double(s.decoded - lastDecoded) / max(dt, 0.001)
        lastDecoded = s.decoded; lastTick = now
        let width = s.decodedWidth > 0 ? s.decodedWidth : session.width
        let height = s.decodedHeight > 0 ? s.decodedHeight : session.height
        let aspect = NSSize(width: width, height: height)
        if aspect != window.contentAspectRatio {
            let available = window.screen?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
            let scale = min(window.contentView?.frame.width ?? 640, available.width * 0.8) / aspect.width
            let fitted = min(scale, available.height * 0.75 / aspect.height)
            window.contentAspectRatio = aspect
            window.contentMinSize = NSSize(width: 160, height: 160 * aspect.height / aspect.width)
            window.setContentSize(NSSize(width: aspect.width * fitted, height: aspect.height * fitted))
        }
        overlay.stringValue = String(format: " %.1f fps  decode %.1f ms  %dx%d \n dropped %d  errors %d  key req %d ", fps, s.lastDecodeMs, width, height, s.dropped, s.errors, s.keyframeRequests)
    }

    private func streamEnded(_ reason: String) {
        guard !ended else { return }
        ended = true
        timer?.invalidate(); timer = nil
        banner.stringValue = "  Disconnected  "
        banner.isHidden = false
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if let self, !self.windowClosed { self.close() }
        } // leave "Disconnected" visible for a moment, then clean up
    }

    func windowWillClose(_ notification: Notification) {
        guard !windowClosed else { return }
        windowClosed = true
        timer?.invalidate(); timer = nil
        if !ended { ended = true; session.stop() } // the person closed it: tell the device
        session.onFrame = nil
        onClosed()
    }
}

/// One mirror window per device. Opens when a stream starts.
@MainActor final class MirrorWindows {
    private var open: [String: MirrorWindowController] = [:]
    var frameHook: (@Sendable (DecodedFrame) -> Void)?
    var showOverlay = false
    var pinned = false {
        didSet { for controller in open.values { controller.setPinned(pinned) } }
    }
    var pinChanged: @MainActor (Bool) -> Void = { _ in }

    func show(peer: String) { open[peer]?.show() }

    func start(_ session: ScreenSession) {
        open[session.peerID]?.close() // a new offer replaces the old stream
        let peer = session.peerID
        let c = MirrorWindowController(session: session, showOverlay: showOverlay, pinned: pinned, frameHook: frameHook,
                                       pinChanged: { [weak self] in self?.pinChanged($0) }) { [weak self] in self?.open[peer] = nil }
        open[peer] = c
        c.show()
    }

    func closeAll() { Array(open.values).forEach { $0.close() } }
}
