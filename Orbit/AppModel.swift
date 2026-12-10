import AppKit
import Foundation
import Observation
import os
import OSLog
import UserNotifications
@preconcurrency import ScreenCaptureKit
import notify
import OrbitKit

struct ActiveTransfer: Identifiable {
    let id: String
    let title: String
    let peerName: String
    let direction: TransferDirection
    let progress: Progress
    let started = Date()
}

struct RecentTransfer: Identifiable {
    let id = UUID()
    let title: String
    let peerName: String
    let direction: TransferDirection
    let ok: Bool
    let detail: String
}

/// Owns the OrbitKit services; views only read this.
@MainActor @Observable
final class AppModel: TransferDelegate {
    let hub: DeviceHub?
    let startupError: String?
    let loginItem = LoginItem()
    private(set) var active: [ActiveTransfer] = []
    private(set) var recent: [RecentTransfer] = []
    private(set) var notice: String?
    private(set) var downloadFolder = URL.downloadsDirectory.appending(path: "Orbit")
    @ObservationIgnored private var downloadFallback: URL?
    private(set) var preparingScreenShare = false
    private(set) var screenCodec: ScreenCodec = .hevc
    private(set) var extendedDisplayEnabled = false
    private(set) var extendedWidth = 3200
    private(set) var extendedHeight = 2000
    @ObservationIgnored private let screenPicker = ScreenSharePicker()
    private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    @ObservationIgnored private var servicesProvider: ServicesProvider?
    let notifier = Notifier()
    @ObservationIgnored let mirrors = MirrorWindows()
    let desk = DeskPointerControl()
    private(set) var mirrorPinned = false
    private static let onboardingKey = "orbit.onboardingShown"
    private static let audioModeKey = "orbit.audio.mode", tapStatusKey = "orbit.audio.tapStatus"
    /// Isolate the Debug instance's preferences from the installed build.
    nonisolated private static var preferenceSuite: String? {
        #if DEBUG
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--data-dir=") }) { return "com.tenasia.orbit.debug" }
        #endif
        return nil
    }
    private let defaults = AppModel.preferenceSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "app")
    private let dropLog = Logger(subsystem: "com.tenasia.orbit", category: "drop")

    init() {
        var debugDestination: URL?
        do {
            var directory = FileIdentityStore.appDirectory, store = PairedStore(), deviceID: String
            let preferenceSuite = Self.preferenceSuite
            #if DEBUG
            // `--data-dir=<dir>`: a private identity, device id and paired list, so a debug run never shares state (or a pinned
            // certificate) with an installed Orbit that is running at the same time.
            if let dir = Self.debugArgument("--data-dir=").map({ URL(filePath: $0) }) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                directory = dir
                debugDestination = dir.appending(path: "received")
                store = PairedStore(url: dir.appending(path: "paired.json"))
                let idFile = dir.appending(path: "device-id")
                deviceID = (try? String(contentsOf: idFile, encoding: .utf8)) ?? UUID().uuidString.lowercased()
                try deviceID.write(to: idFile, atomically: true, encoding: .utf8)
            } else {
                deviceID = loadOrCreateDeviceID()
            }
            #else
            deviceID = loadOrCreateDeviceID()
            #endif
            let defaultDestination = debugDestination
            let identity = try FileIdentityStore(directory: directory).loadOrCreate()
            var tapTarget = SystemAudioTap.Target.allExceptSelf
            #if DEBUG
            // `--tap-pid=<pid>`: tap only that process, so verification never captures the person's own audio.
            if let pid = Self.debugArgument("--tap-pid=").flatMap({ Int32($0) }) { tapTarget = .process(pid) }
            #endif
            let target = tapTarget
            let saved = TapMode(rawValue: defaults.string(forKey: Self.audioModeKey) ?? "") ?? .mirror
            hub = DeviceHub(identity: identity, deviceID: deviceID, deviceName: Host.current().localizedName ?? "Mac", store: store,
                            destination: {
                                let preferences = preferenceSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
                                return TransferSettings.destination(defaults: preferences, fallback: defaultDestination)
                            },
                            mixer: AudioMixer(defaults: defaults), capture: { SystemAudioTap(target: target) }, audioMode: saved)
            startupError = nil
        } catch {
            hub = nil
            startupError = "Identity unavailable: \(error)"
        }
        downloadFallback = debugDestination
        downloadFolder = TransferSettings.destination(defaults: defaults, fallback: debugDestination)
        screenCodec = ScreenCodec(rawValue: defaults.string(forKey: "orbit.screen.codec") ?? "") ?? .hevc
        extendedDisplayEnabled = defaults.bool(forKey: "orbit.screen.extended")
        extendedWidth = defaults.object(forKey: "orbit.screen.extendedWidth") as? Int ?? 3200
        extendedHeight = defaults.object(forKey: "orbit.screen.extendedHeight") as? Int ?? 2000
        guard let hub else { return }
        hub.receiver.delegate = self
        mirrorPinned = defaults.bool(forKey: "orbit.mirror.pinned")
        mirrors.pinned = mirrorPinned
        mirrors.pinChanged = { [weak self] in self?.setMirrorPinned($0) }
        hub.onDeskSessionEnded = { [weak desk] id in if desk?.peer == id { desk?.stop() } }
        hub.screen.onStart = { [mirrors] in mirrors.start($0) }
        hub.tx.restore(status: AudioSender.Status(rawValue: defaults.string(forKey: Self.tapStatusKey) ?? "") ?? .notAsked)
        hub.tx.onStatusChange = { [defaults] in defaults.set($0.rawValue, forKey: Self.tapStatusKey) }
        log.notice("login item status \(String(describing: self.loginItem.status), privacy: .public)")
        #if DEBUG
        if Self.debugArgument("--data-dir=") == nil { notifier.requestAuthorization() }
        #else
        notifier.requestAuthorization()
        #endif
        servicesProvider = ServicesProvider(model: self)
        NSApplication.shared.servicesProvider = servicesProvider
        #if DEBUG
        setUpAudioDebug(hub)
        setUpMirrorDebug()
        #endif
        Task { @MainActor in
            if !defaults.bool(forKey: Self.onboardingKey) {
                defaults.set(true, forKey: Self.onboardingKey)
                #if DEBUG
                if !CommandLine.arguments.contains("--no-onboarding") { showOnboarding() }
                #else
                showOnboarding()
                #endif
            }
        }
        Task {
            await hub.start()
            #if DEBUG
            if CommandLine.arguments.contains("--start-pairing") { beginPairing() }
            if let path = Self.debugArgument("--send-to-first=") { await sendToFirst(path) }
            if Self.debugArgument("--data-dir=") != nil, let id = Self.debugArgument("--share-test-pattern-to=") {
                await shareTestPattern(to: id)
            }
            #endif
        }
    }

    var localNetworkDenied: Bool { hub?.localNetworkDenied ?? false }
    func showOnboarding() { OnboardingWindow.show(model: self) }
    func refreshPermissions() async {
        notificationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    var paired: [PairedDevice] { hub?.paired ?? [] }
    var nearby: [DiscoveredPeer] { hub?.nearby ?? [] }
    private(set) var bluetoothPairing: BluetoothPairing?
    var pairingCode: String? { hub?.pairingCode }
    var pairingTargetName: String? { hub?.pairingTarget?.name }
    var pairingURI: String? { hub?.pairingURI }
    var errorText: String? { startupError ?? hub?.lastError }
    func isOnline(_ id: String) -> Bool { hub?.online.contains(id) ?? false }
    var onlineDevices: [PairedDevice] { paired.filter { isOnline($0.id) } }

    func beginPairing(with target: DiscoveredPeer? = nil) {
        guard let code = hub?.beginPairing(target: target) else { return }
        #if DEBUG
        log.notice("DEBUG pairing code: \(code, privacy: .public)")
        #endif
    }

    func beginBluetoothPairing() {
        guard let uri = pairingURI, let pairing = BluetoothPairing(pairingURI: uri) else { return }
        bluetoothPairing?.stop()
        bluetoothPairing = pairing
        watchBluetoothPairing(pairing, uri: uri)
    }

    private func watchBluetoothPairing(_ pairing: BluetoothPairing, uri: String) {
        withObservationTracking {
            _ = pairingURI
        } onChange: { [weak self, weak pairing] in
            Task { @MainActor in
                guard let self, let pairing, self.bluetoothPairing === pairing else { return }
                if self.pairingURI == uri {
                    self.watchBluetoothPairing(pairing, uri: uri)
                } else {
                    pairing.stop()
                    self.bluetoothPairing = nil
                }
            }
        }
    }

    func cancelPairing() { hub?.cancelPairing() }
    func unpair(_ device: PairedDevice) { hub?.unpair(id: device.id) }

    // MARK: Diagnostics

    /// The last `count` Orbit log lines of this process.
    private func recentLogs(_ count: Int = 200) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let entries = try? store.getEntries(at: store.position(timeIntervalSinceLatestBoot: 0)) else { return ["(log store unavailable)"] }
        let lines = entries.compactMap { $0 as? OSLogEntryLog }.filter { $0.subsystem == "com.tenasia.orbit" }
            .map { "\($0.date.formatted(.iso8601.time(includingFractionalSeconds: true))) [\($0.category)] \($0.composedMessage)" }
        return Array(lines.suffix(count))
    }

    func diagnosticsText() -> String {
        let info = Bundle.main.infoDictionary
        return Diagnostics.text(appVersion: info?["CFBundleShortVersionString"] as? String ?? "?", build: info?["CFBundleVersion"] as? String ?? "?",
                                os: ProcessInfo.processInfo.operatingSystemVersionString, deviceID: hub?.deviceID ?? "none", paired: paired,
                                online: hub?.online ?? [], port: hub?.port, listenerState: hub?.listenerState ?? "no hub",
                                path: hub?.lastPath ?? "unknown", logs: recentLogs())
    }

    func copyDiagnostics() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnosticsText(), forType: .string)
        log.notice("diagnostics copied to the clipboard")
    }

    // MARK: Sending

    /// A drop on a device row sends there. Files without a target get an explicit recipient.
    func dropped(_ urls: [URL], on device: PairedDevice?) {
        guard !urls.isEmpty else { return }
        notice = nil
        if let device { return send(urls, to: device) }

        let devices = onlineDevices
        let alert = NSAlert()
        NSApp.activate()
        guard !devices.isEmpty else {
            alert.messageText = "No device is online"
            alert.informativeText = "Open Orbit on your phone or tablet and connect both devices to the same Wi-Fi."
            alert.runModal()
            return
        }

        alert.messageText = urls.count == 1 ? "Send \(urls[0].lastPathComponent)" : "Send \(urls.count) files"
        alert.informativeText = "Choose the device that should receive the files."
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        picker.addItems(withTitles: devices.map { "\($0.name) · \($0.kind.rawValue.capitalized)" })
        picker.setAccessibilityLabel("Receiving device")
        alert.accessoryView = picker
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,
              devices.indices.contains(picker.indexOfSelectedItem) else { return }
        send(urls, to: devices[picker.indexOfSelectedItem])
    }

    func send(_ urls: [URL], to device: PairedDevice) {
        guard let hub else { return }
        guard isOnline(device.id) else { notice = "\(device.name) is offline"; return }
        let id = UUID().uuidString, progress = Progress(totalUnitCount: 0)
        let title = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files"
        let row = ActiveTransfer(id: id, title: title, peerName: device.name, direction: .outgoing, progress: progress)
        active.append(row)
        let task = Task {
            let outcome = await hub.sendDrop(urls: urls, to: device.id, progress: progress)
            finish(row, outcome)
        }
        progress.cancellationHandler = { task.cancel() }
    }

    func cancel(_ transfer: ActiveTransfer) { transfer.progress.cancel() }

    func pickAndSend(to device: PairedDevice? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = device == nil ? "Choose Files" : "Send"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        dropped(panel.urls, on: device)
    }

    /// Loads the file URLs from a SwiftUI drop, then routes them like any other drop.
    func handleDrop(_ providers: [NSItemProvider], on device: PairedDevice?) {
        Task {
            var urls: [URL] = []
            for p in providers {
                let url: URL? = await withCheckedContinuation { c in _ = p.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url) } }
                if let url, url.isFileURL { urls.append(url) }
            }
            dropped(urls, on: device)
        }
    }

    func setAutoAccept(_ device: PairedDevice, _ value: Bool) { hub?.setAutoAccept(id: device.id, value) }

    // MARK: Audio

    var mixer: AudioMixer? { hub?.audio.mixer }
    func isReceivingAudio(_ id: String) -> Bool { hub?.audio.active.contains(id) ?? false }
    func audioLevel(_ id: String) -> Float { hub?.audio.level(id: id) ?? 0 }
    func setReceiveAudio(_ device: PairedDevice, _ value: Bool) { hub?.setReceiveAudio(id: device.id, value) }
    func setVolume(_ device: PairedDevice, _ value: Double) { hub?.setVolume(id: device.id, value) }
    func supportsDeskControl(_ id: String) -> Bool { hub?.capabilities[id]?.contains("desk_control") == true }
    func canShareDesk(_ id: String) -> Bool { hub?.deskSessions[id] != nil }

    func shareDesk(with device: PairedDevice, edge: DeskPointerControl.Edge) {
        guard let hub, let sid = hub.deskSessions[device.id] else { return }
        let id = device.id
        if !desk.arm(peer: id, edge: edge, send: { [weak hub] in hub?.sendDeskInput($0, to: id, sid: sid) }) {
            notice = "Allow Orbit in Mac Accessibility to share your keyboard and mouse. If macOS asks, also allow Input Monitoring, then try again."
        }
    }

    // Screen mirroring
    func setMirrorPinned(_ value: Bool) {
        mirrorPinned = value
        defaults.set(value, forKey: "orbit.mirror.pinned")
        mirrors.pinned = value
    }

    func showMirror(_ id: String) { mirrors.show(peer: id) }
    func isMirroring(_ id: String) -> Bool { hub?.screen.active.contains(id) ?? false }
    func setReceiveScreen(_ device: PairedDevice, _ value: Bool) { hub?.setReceiveScreen(id: device.id, value) }
    var screenShareTarget: String? { hub?.screenSender.sharing }
    var screenShareError: String? { hub?.screenSender.lastError }
    func supportsScreenRx(_ id: String) -> Bool { hub?.supportsScreenRx(id) == true }

    func setScreenCodec(_ codec: ScreenCodec) {
        screenCodec = codec
        defaults.set(codec.rawValue, forKey: "orbit.screen.codec")
    }

    func setExtendedDisplay(_ enabled: Bool) {
        extendedDisplayEnabled = enabled
        defaults.set(enabled, forKey: "orbit.screen.extended")
    }

    func setExtendedSize(width: Int, height: Int) {
        extendedWidth = width
        extendedHeight = height
        defaults.set(width, forKey: "orbit.screen.extendedWidth")
        defaults.set(height, forKey: "orbit.screen.extendedHeight")
    }

    func stopScreenShare() { hub?.screenSender.stop() }

    func shareScreen(to device: PairedDevice, window: Bool) {
        guard let hub, supportsScreenRx(device.id), !preparingScreenShare, screenShareTarget == nil else { return }
        preparingScreenShare = true
        notice = nil
        screenPicker.choose(window: window) { [weak self] result in
            guard let self else { return }
            preparingScreenShare = false
            switch result {
            case .success(let filter):
                guard supportsScreenRx(device.id) else { screenPicker.close(); notice = "\(device.name) is offline"; return }
                let capture = MacScreenCapture(filter: filter, onStop: { [weak self] in self?.screenPicker.close() })
                hub.shareScreen(id: device.id, source: capture, width: capture.width, height: capture.height, fps: capture.fps, codec: screenCodec)
            case .failure(let error):
                if !(error is CancellationError) { notice = error.localizedDescription }
            }
        }
    }

    func extendScreen(to device: PairedDevice) {
        guard let hub, extendedDisplayEnabled, supportsScreenRx(device.id), !preparingScreenShare, screenShareTarget == nil else { return }
        preparingScreenShare = true
        notice = nil
        Task {
            defer { preparingScreenShare = false }
            do {
                let display = try VirtualDisplay(width: extendedWidth, height: extendedHeight)
                let filter = try await display.captureFilter()
                let capture = MacScreenCapture(filter: filter, maxDimension: 4096, onStop: { display.close() })
                guard supportsScreenRx(device.id) else { capture.stop(); notice = "\(device.name) is offline"; return }
                hub.shareScreen(id: device.id, source: capture, width: capture.width, height: capture.height, fps: capture.fps, codec: screenCodec)
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    func chooseDownloadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = downloadFolder
        if panel.runModal() == .OK, let url = panel.url {
            defaults.set(url.path, forKey: TransferSettings.destinationKey)
            downloadFolder = url
        }
    }

    func resetDownloadFolder() {
        defaults.removeObject(forKey: TransferSettings.destinationKey)
        downloadFolder = TransferSettings.destination(defaults: defaults, fallback: downloadFallback)
    }

    // Mac to device
    func supportsAudioRx(_ id: String) -> Bool { hub?.supportsAudioRx(id) ?? false }
    func isSendingMacAudio(_ id: String) -> Bool { hub?.tx.sending.contains(id) ?? false }
    func setSendMacAudio(_ device: PairedDevice, _ on: Bool) { hub?.sendMacAudio(id: device.id, on) }
    var audioMode: TapMode { hub?.tx.mode ?? .mirror }
    func setAudioMode(_ mode: TapMode) {
        defaults.set(mode.rawValue, forKey: Self.audioModeKey)
        hub?.tx.setMode(mode)
    }
    var tapError: String? { hub?.tx.lastError }
    var tapStatusText: String {
        switch hub?.tx.status ?? .notAsked {
        case .granted: "Allowed (audio was captured)"
        case .denied: "Denied"
        case .unavailable: "Capture failed: \(tapError ?? "unknown")"
        case .notAsked: "Not asked yet (macOS asks the first time you send audio)"
        }
    }
    var tapAllowed: Bool { hub?.tx.status == .granted }

    var outputDevices: [AudioOutputDevice] { AudioDevices.outputs() }
    var outputUID: String? { mixer?.outputUID }
    func setOutput(uid: String?) { mixer?.setOutput(uid: uid) }
    var latencyMs: Int { mixer?.latencyMs ?? 60 }
    func setLatency(ms: Int) { mixer?.setLatency(ms: ms) }

    // MARK: TransferDelegate

    func decide(_ drop: IncomingDrop) async -> DropDecision {
        let decision = await decision(for: drop)
        dropLog.notice("drop \(drop.id, privacy: .public) from \(drop.peerName, privacy: .public) (\(drop.title, privacy: .public)): \(String(describing: decision), privacy: .public)")
        return decision
    }

    private func decision(for drop: IncomingDrop) async -> DropDecision {
        #if DEBUG
        switch Self.debugArgument("--drop-policy=") { // overrides the person's decision, for scripted verification
        case "accept": return .accept
        case "decline": return .decline
        case "ask": return await notifier.ask(drop)
        default: break
        }
        #endif
        if paired.first(where: { $0.id == drop.peerID })?.autoAccept == true { return .autoAccept }
        return await notifier.ask(drop)
    }

    func transferBegan(_ transfer: Transfer) {
        active.append(ActiveTransfer(id: transfer.id, title: transfer.title, peerName: transfer.peerName, direction: transfer.direction, progress: transfer.progress))
    }

    func transferEnded(_ transfer: Transfer, _ outcome: TransferOutcome) {
        let row = active.first { $0.id == transfer.id }
            ?? ActiveTransfer(id: transfer.id, title: transfer.title, peerName: transfer.peerName, direction: transfer.direction, progress: transfer.progress)
        finish(row, outcome)
        if outcome.decision?.accepted == true { apply(outcome, from: row) }
    }

    /// Effects of an accepted drop. Links open only after an explicit Accept (never auto-accept), and only http/https.
    private func apply(_ outcome: TransferOutcome, from row: ActiveTransfer) {
        let arrived = outcome.files.filter(\.ok)
        if let text = outcome.text {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            dropLog.notice("text from \(row.peerName, privacy: .public) copied to the clipboard (\(text.count) characters)")
            notifier.postReceived(title: "Text from \(row.peerName) copied", body: String(text.prefix(140)), revealing: nil)
        }
        if let link = outcome.url {
            if outcome.decision == .autoAccept {
                dropLog.notice("link from \(row.peerName, privacy: .public) not opened (auto-accepted): \(link, privacy: .public)")
                notifier.postReceived(title: "Link from \(row.peerName)", body: link, revealing: nil)
            } else if let url = DropSession.safeURL(link) {
                NSWorkspace.shared.open(url)
                dropLog.notice("opened URL \(url.absoluteString, privacy: .public)")
            } else {
                dropLog.error("refused to open URL \(link, privacy: .public)")
            }
        }
        if !arrived.isEmpty {
            notifier.postReceived(title: "Received \(row.title) from \(row.peerName)", body: arrived.map(\.name).joined(separator: ", "), revealing: arrived[0].url?.path)
            if outcome.decision == .acceptAndOpen { arrived.compactMap(\.url).forEach { NSWorkspace.shared.open($0) } }
        }
    }

    private func finish(_ row: ActiveTransfer, _ outcome: TransferOutcome) {
        active.removeAll { $0.id == row.id }
        let detail = outcome.declined ? "Declined" : outcome.error ?? outcome.files.first { !$0.ok }?.error ?? (row.direction == .incoming ? "Received" : "Sent")
        recent.insert(RecentTransfer(title: row.title, peerName: row.peerName, direction: row.direction, ok: outcome.ok, detail: detail), at: 0)
        recent = Array(recent.prefix(10))
        let seconds = Date().timeIntervalSince(row.started), bytes = row.progress.totalUnitCount
        log.notice("transfer \(row.title, privacy: .public) \(row.direction == .incoming ? "from" : "to", privacy: .public) \(row.peerName, privacy: .public): ok=\(outcome.ok) bytes=\(bytes) seconds=\(seconds, format: .fixed(precision: 2)) MB/s=\(Double(bytes) / 1e6 / max(seconds, 0.001), format: .fixed(precision: 1)) \(detail, privacy: .public)")
    }

    // MARK: Debug

    #if DEBUG
    static func debugArgument(_ prefix: String) -> String? {
        CommandLine.arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    /// Debug-only audio verification hooks (never compiled into Release):
    /// `--mute-output` silences the speakers (the mixer still runs); `--record-mix=<path.caf>` records the main mixer, finished by
    /// the Darwin notification `orbit.debug.record.stop`; `--latency-log=<path>` writes `stream ts uptime_ns` per played frame;
    /// `--debug-volume-target=<name substring>` makes `orbit.debug.volume.<0|1>` set that device's volume.
    private func setUpAudioDebug(_ hub: DeviceHub) {
        let mixer = hub.audio.mixer
        if CommandLine.arguments.contains("--mute-output") { mixer.masterVolume = 0 }
        Self.onDarwinNotification("orbit.debug.diagnostics") { [weak self] in self?.copyDiagnostics() }
        // `orbit.debug.path.changed` replays an interface change through the same handler NWPathMonitor drives (no network is touched).
        var simulated = 0
        Self.onDarwinNotification("orbit.debug.path.changed") { [weak self] in
            simulated += 1
            self?.log.notice("DEBUG simulated network path change #\(simulated)")
            hub.pathChanged(satisfied: true, interfaces: ["debug\(simulated)"])
        }
        // `--audio-mode=move|mirror` overrides the saved mode for this run; `orbit.debug.send-audio.on|off` turns "Send Mac audio"
        // on or off for the first online device that advertises audio_rx.
        if let m = Self.debugArgument("--audio-mode=").flatMap(TapMode.init(rawValue:)) { hub.tx.setMode(m) }
        for on in [true, false] {
            Self.onDarwinNotification("orbit.debug.send-audio.\(on ? "on" : "off")") { [weak self] in
                guard let self, let d = self.onlineDevices.first(where: { self.supportsAudioRx($0.id) }) else { return }
                self.log.notice("DEBUG send Mac audio \(on ? "on" : "off", privacy: .public) for \(d.name, privacy: .public)")
                self.setSendMacAudio(d, on)
            }
        }
        if let path = Self.debugArgument("--record-mix=") {
            do { try mixer.startRecording(to: URL(filePath: path)); log.notice("DEBUG recording the mix to \(path, privacy: .public)") }
            catch { log.error("DEBUG record-mix failed: \(error.localizedDescription, privacy: .public)") }
            Self.onDarwinNotification("orbit.debug.record.stop") { [weak self] in mixer.stopRecording(); self?.log.notice("DEBUG recording stopped") }
        }
        if let path = Self.debugArgument("--latency-log=") {
            FileManager.default.createFile(atPath: path, contents: nil)
            let handle = FileHandle(forWritingAtPath: path)
            let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
                MainActor.assumeIsolated {
                    let lines = mixer.drainPlayLog().map { "\($0.stream) \($0.ts) \($0.ns)\n" }.joined()
                    if !lines.isEmpty { handle?.write(Data(lines.utf8)) }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
        if let target = Self.debugArgument("--debug-volume-target=") {
            for v in [0, 1] {
                Self.onDarwinNotification("orbit.debug.volume.\(v)") { [weak self] in
                    guard let self, let d = hub.paired.first(where: { $0.name.contains(target) }) else { return }
                    self.log.notice("DEBUG volume of \(d.name, privacy: .public) set to \(v)")
                    self.setVolume(d, Double(v))
                }
            }
        }
    }

    /// Debug-only mirror hooks: `--frame-stamp-log=<path>` reads the frame stamp from every decoded buffer and logs
    /// `frame=N sendMs=T decodeMs=now` (low 32 bits of the shared uptime clock, ms); `--mirror-overlay` starts with the stats overlay on;
    /// the Darwin notification `orbit.debug.mirror.close` closes the mirror windows (as if the person had).
    private func setUpMirrorDebug() {
        if CommandLine.arguments.contains("--mirror-overlay") { mirrors.showOverlay = true }
        if let path = Self.debugArgument("--frame-stamp-log=") {
            FileManager.default.createFile(atPath: path, contents: nil)
            let handle = FileHandle(forWritingAtPath: path)
            let lock = NSLock()
            mirrors.frameHook = { f in
                let line: String
                if let s = FrameStamp.read(f.pixelBuffer) { line = "frame=\(s.frame) sendMs=\(s.sendMs) decodeMs=\(FrameStamp.nowMs())\n" } else { line = "frame=? unreadable stamp\n" }
                lock.lock(); handle?.write(Data(line.utf8)); lock.unlock()
            }
        }
        Self.onDarwinNotification("orbit.debug.mirror.close") { [weak self] in
            self?.log.notice("DEBUG closing the mirror windows")
            self?.mirrors.closeAll()
        }
    }

    private static func onDarwinNotification(_ name: String, _ action: @escaping @MainActor () -> Void) {
        var token: Int32 = 0
        notify_register_dispatch(name, &token, .main) { _ in MainActor.assumeIsolated { action() } }
    }

    /// `--send-to-first=<path>`: waits for any paired device to come online, then sends it the file (no UI needed).
    private func sendToFirst(_ path: String) async {
        var waited = 0
        while onlineDevices.isEmpty && waited < 240 { try? await Task.sleep(for: .milliseconds(500)); waited += 1 }
        guard let device = onlineDevices.first else { return log.error("DEBUG send-to-first: no device came online") }
        log.notice("DEBUG send-to-first: sending \(path, privacy: .public) to \(device.name, privacy: .public)")
        send([URL(filePath: path)], to: device)
    }
    private func shareTestPattern(to id: String) async {
        guard let hub else { return }
        for _ in 0..<80 {
            if hub.supportsScreenRx(id) {
                hub.shareScreen(id: id, source: TestPatternCapture(), width: 640, height: 480, fps: 30, codec: screenCodec)
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        log.error("DEBUG synthetic screen share: target did not come online")
    }
    #endif
}
