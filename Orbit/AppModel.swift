import AppKit
import Foundation
import Observation
import os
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
    private(set) var active: [ActiveTransfer] = []
    private(set) var recent: [RecentTransfer] = []
    /// Files dropped on the general drop zone while several devices are online: waiting for the user to pick one.
    private(set) var pendingURLs: [URL] = []
    private(set) var notice: String?
    @ObservationIgnored private var servicesProvider: ServicesProvider?
    @ObservationIgnored private let notifier = Notifier()
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "app")
    private let dropLog = Logger(subsystem: "com.tenasia.orbit", category: "drop")

    init() {
        do {
            let identity = try FileIdentityStore(directory: FileIdentityStore.appDirectory).loadOrCreate()
            hub = DeviceHub(identity: identity, deviceID: loadOrCreateDeviceID(), deviceName: Host.current().localizedName ?? "Mac")
            startupError = nil
        } catch {
            hub = nil
            startupError = "Identity unavailable: \(error)"
        }
        guard let hub else { return }
        hub.receiver.delegate = self
        notifier.requestAuthorization()
        servicesProvider = ServicesProvider(model: self)
        NSApplication.shared.servicesProvider = servicesProvider
        Task {
            await hub.start()
            #if DEBUG
            if CommandLine.arguments.contains("--start-pairing") { beginPairing() }
            if let path = Self.debugArgument("--send-to-first=") { await sendToFirst(path) }
            #endif
        }
    }

    var paired: [PairedDevice] { hub?.paired ?? [] }
    var nearby: [DiscoveredPeer] { hub?.nearby ?? [] }
    var pairingCode: String? { hub?.pairingCode }
    var pairingURI: String? { hub?.pairingURI }
    var errorText: String? { startupError ?? hub?.lastError }
    func isOnline(_ id: String) -> Bool { hub?.online.contains(id) ?? false }
    var onlineDevices: [PairedDevice] { paired.filter { isOnline($0.id) } }

    func beginPairing() {
        guard let code = hub?.beginPairing() else { return }
        #if DEBUG
        log.notice("DEBUG pairing code: \(code, privacy: .public)")
        #endif
    }

    func cancelPairing() { hub?.cancelPairing() }
    func unpair(_ device: PairedDevice) { hub?.unpair(id: device.id) }

    // MARK: Sending

    /// A drop on a device row sends there. A drop on the general zone sends to the only online device, or asks which one.
    func dropped(_ urls: [URL], on device: PairedDevice?) {
        guard !urls.isEmpty else { return }
        notice = nil
        if let device { return send(urls, to: device) }
        switch onlineDevices.count {
        case 0: notice = "No device is online"
        case 1: send(urls, to: onlineDevices[0])
        default: pendingURLs = urls
        }
    }

    func choose(_ device: PairedDevice) {
        send(pendingURLs, to: device)
        pendingURLs = []
    }

    func cancelPending() { pendingURLs = [] }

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

    func pickAndSend() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        dropped(panel.urls, on: nil)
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

    /// `--send-to-first=<path>`: waits for any paired device to come online, then sends it the file (no UI needed).
    private func sendToFirst(_ path: String) async {
        var waited = 0
        while onlineDevices.isEmpty && waited < 240 { try? await Task.sleep(for: .milliseconds(500)); waited += 1 }
        guard let device = onlineDevices.first else { return log.error("DEBUG send-to-first: no device came online") }
        log.notice("DEBUG send-to-first: sending \(path, privacy: .public) to \(device.name, privacy: .public)")
        send([URL(filePath: path)], to: device)
    }
    #endif
}
