import AppKit
@preconcurrency import ApplicationServices
import OrbitKit
import Observation
import os

@MainActor @Observable final class DeskPointerControl {
    enum Edge { case left, right }

    private(set) var peer: String?
    private(set) var controlling = false
    @ObservationIgnored private var send: ((ScreenInput) -> Void)?
    @ObservationIgnored private var tap: CFMachPort?
    @ObservationIgnored private var source: CFRunLoopSource?
    @ObservationIgnored private var watchdog: Timer?
    @ObservationIgnored private let log = Logger(subsystem: "com.tenasia.orbit", category: "desk-input")
    @ObservationIgnored private var displayObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var desktop: [(id: CGDirectDisplayID, bounds: CGRect)] = []
    @ObservationIgnored private var workspaceObservers: [any NSObjectProtocol] = []
    private var edge: Edge = .right
    private var display = CGMainDisplayID()
    private var point = CGPoint.zero
    private var lastMove = -Double.infinity
    private var lastScroll = -Double.infinity
    private var pressure: CGFloat = 0
    private var pinY: CGFloat = 0
    private var cursorHidden = false
    private var dragStart: CGPoint?
    private var loggedClick = false
    private var loggedTyping = false

    func arm(peer: String, edge: Edge, send: @escaping (ScreenInput) -> Void) -> Bool {
        stop()
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(prompt) else {
            log.notice("Waiting for macOS Accessibility approval")
            return false
        }
        guard CGPreflightListenEventAccess() || CGRequestListenEventAccess() else {
            log.notice("Waiting for macOS Input Monitoring approval")
            return false
        }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged, .scrollWheel, .keyDown, .keyUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                // The tap source is installed only on the main run loop.
                nonisolated(unsafe) let mainEvent = event
                let consumed = MainActor.assumeIsolated {
                    Unmanaged<DeskPointerControl>.fromOpaque(refcon).takeUnretainedValue().handle(type, mainEvent)
                }
                return consumed ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            log.error("macOS would not create the input event tap")
            return false
        }
        self.tap = tap
        self.source = source
        self.peer = peer
        self.edge = edge
        self.send = send
        refreshDesktop()
        displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releasePointer()
                self?.refreshDesktop()
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        watchdog = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.controlling else { return }
                self.sendMove()
            }
        }
        if let watchdog { RunLoop.main.add(watchdog, forMode: .common) }
        workspaceObservers = [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification].map { name in
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
        }
        log.notice("Armed keyboard and mouse sharing across the \(String(describing: edge), privacy: .public) desktop edge with \(self.desktop.count) display(s)")
        return true
    }

    private func refreshDesktop() {
        desktop = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = number.uint32Value
            return (id, CGDisplayBounds(id))
        }
    }

    func stop() {
        releasePointer()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
        watchdog?.invalidate()
        watchdog = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
        peer = nil
        send = nil
        pressure = 0
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            log.notice("macOS disabled the input tap")
            stop()
            return false
        }
        let deltaX = CGFloat(event.getIntegerValueField(.mouseEventDeltaX))
        let deltaY = CGFloat(event.getIntegerValueField(.mouseEventDeltaY))
        if !controlling {
            guard type == .mouseMoved else { return false }
            guard let i = DeskDisplayLayout.edgeDisplay(at: event.location, displays: desktop.map(\.bounds), right: edge == .right) else {
                pressure = 0
                return false
            }
            let toward = edge == .right ? deltaX : -deltaX
            if toward < 0 { pressure = 0; return false }
            pressure += toward
            guard pressure >= 9 else { return false }
            let (id, bounds) = desktop[i]
            display = id
            pinY = event.location.y
            point = CGPoint(x: edge == .right ? 0 : 10_000, y: (pinY - bounds.minY) * 10_000 / bounds.height)
            guard CGDisplayHideCursor(display) == .success else { pressure = 0; return false }
            cursorHidden = true
            loggedClick = false
            loggedTyping = false
            controlling = true
            log.notice("Pointer handed to the tablet from Mac display \(id)")
            // Leave the hidden Mac cursor at the edge so a recenter cannot affect the first relative movement.
            sendMove()
            return true
        }

        let bounds = CGDisplayBounds(display)
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            point.x += deltaX * 10_000 / max(1, bounds.width)
            point.y = min(max(0, point.y + deltaY * 10_000 / max(1, bounds.height)), 10_000)
            if dragStart == nil && (edge == .right ? point.x < -100 : point.x > 10_100) {
                releasePointer()
            } else {
                point.x = min(max(-110, point.x), 10_110)
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastMove >= 1.0 / 60 { lastMove = now; sendMove() }
            }
        case .leftMouseDown:
            dragStart = point
        case .leftMouseUp:
            let (x, y) = coordinates
            if let down = dragStart {
                let (sx, sy) = Self.coordinates(down)
                if abs(x - sx) + abs(y - sy) > 160 {
                    send?(ScreenInput(.swipe, x: sx, y: sy, endX: x, endY: y))
                } else {
                    send?(ScreenInput(.tap, x: x, y: y))
                    if !loggedClick { log.notice("Forwarded a click to the tablet"); loggedClick = true }
                }
            }
            dragStart = nil
        case .rightMouseDown:
            send?(ScreenInput(.hold, x: coordinates.0, y: coordinates.1))
        case .scrollWheel:
            let delta = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let now = ProcessInfo.processInfo.systemUptime
            if abs(delta) >= 1, now - lastScroll >= 0.2 {
                lastScroll = now
                let (x, y) = coordinates
                let start = min(max(y, 2200), 7800)
                send?(ScreenInput(.swipe, x: x, y: start, endX: x, endY: start + (delta > 0 ? 2100 : -2100)))
            }
        case .keyDown:
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 53: releasePointer()
            case 51: send?(ScreenInput(.delete))
            default:
                guard !event.flags.contains(.maskControl) else { return true }
                if event.flags.contains(.maskCommand) {
                    if NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.lowercased() == "v",
                       let text = NSPasteboard.general.string(forType: .string) { sendText(text) }
                } else if let text = NSEvent(cgEvent: event)?.characters { sendText(text) }
            }
        default: break
        }
        return true
    }

    private var coordinates: (Int, Int) { Self.coordinates(point) }
    private static func coordinates(_ point: CGPoint) -> (Int, Int) {
        (Int(min(max(0, point.x), 10_000).rounded()), Int(min(max(0, point.y), 10_000).rounded()))
    }

    private func sendMove() { send?(ScreenInput(.move, x: coordinates.0, y: coordinates.1)) }

    private func sendText(_ text: String) {
        guard !text.isEmpty, text.utf8.count <= 1024,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .privateUse }) else { return }
        send?(ScreenInput(.text, text: text))
        if !loggedTyping { log.notice("Forwarded keyboard input to the tablet"); loggedTyping = true }
    }

    private func releasePointer() {
        guard controlling else { return }
        send?(ScreenInput(.leave))
        log.notice("Pointer returned to the Mac")
        controlling = false
        dragStart = nil
        pressure = 0
        let bounds = CGDisplayBounds(display)
        let x = edge == .right ? bounds.maxX - 28 : bounds.minX + 28
        CGWarpMouseCursorPosition(CGPoint(x: x, y: pinY))
        if cursorHidden { CGDisplayShowCursor(display) }
        cursorHidden = false
    }
}
