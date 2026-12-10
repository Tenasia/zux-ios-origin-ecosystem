import AppKit
import Observation
import UserNotifications
import os
import OrbitKit

/// Quick Drop banners: one notification per offered batch with Accept / Accept & Open / Decline, and "Received" banners with Reveal.
@MainActor @Observable final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private enum Action {
        static let accept = "orbit.accept", acceptOpen = "orbit.acceptOpen", decline = "orbit.decline", reveal = "orbit.reveal"
    }
    private enum Category { static let drop = "orbit.drop", received = "orbit.received" }

    private let center = UNUserNotificationCenter.current()
    private(set) var offers: [IncomingDrop] = []
    @ObservationIgnored private var pending: [String: CheckedContinuation<DropDecision, Never>] = [:]
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "drop")

    override init() {
        super.init()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Category.drop, actions: [
                UNNotificationAction(identifier: Action.accept, title: "Accept", options: []),
                UNNotificationAction(identifier: Action.acceptOpen, title: "Accept & Open", options: []),
                UNNotificationAction(identifier: Action.decline, title: "Decline", options: [.destructive]),
            ], intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: Category.received, actions: [
                UNNotificationAction(identifier: Action.reveal, title: "Reveal in Finder", options: []),
            ], intentIdentifiers: [], options: []),
        ])
    }

    /// Asks for permission (the system shows its prompt only the first time).
    func requestAuthorization() {
        Task {
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                log.notice("notification permission granted: \(granted, privacy: .public)")
            } catch { log.error("notification permission request failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Keep the offer available in Orbit even when macOS cannot deliver a banner.
    func ask(_ drop: IncomingDrop) async -> DropDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<DropDecision, Never>) in
                pending[drop.id] = continuation
                offers.append(drop)
                Task {
                    guard pending[drop.id] != nil else { return }
                    let content = UNMutableNotificationContent()
                    content.title = "\(drop.peerName) wants to send you \(drop.title)"
                    content.body = Self.body(for: drop)
                    content.categoryIdentifier = Category.drop
                    content.userInfo = ["did": drop.id]
                    content.sound = .default
                    do {
                        try await center.add(UNNotificationRequest(identifier: drop.id, content: content, trigger: nil))
                        if pending[drop.id] == nil {
                            center.removeDeliveredNotifications(withIdentifiers: [drop.id])
                        }
                    } catch {
                        log.error("cannot show incoming drop banner: \(error.localizedDescription, privacy: .public)")
                    }
                }
                if Task.isCancelled { resolve(drop.id, .decline) } // cancellation may have fired before the continuation was registered
            }
        } onCancel: {
            Task { @MainActor in
                self.resolve(drop.id, .decline) // offer timed out
            }
        }
    }

    func postReceived(title: String, body: String, revealing path: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let path { content.categoryIdentifier = Category.received; content.userInfo = ["path": path] }
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { [log] error in
            if let error { log.error("cannot post notification: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private static func body(for drop: IncomingDrop) -> String {
        if let text = drop.text { return String(text.prefix(140)) }
        if let url = drop.url { return url }
        let names = drop.items.prefix(3).map { FileName.sanitize($0.name) }.joined(separator: ", ")
        return drop.items.count > 3 ? names + ", …" : names
    }

    func resolve(_ id: String, _ decision: DropDecision) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        offers.removeAll { $0.id == id }
        center.removeDeliveredNotifications(withIdentifiers: [id])
        continuation.resume(returning: decision)
    }

    private func handle(action: String, did: String?, path: String?) {
        switch action {
        case Action.accept: if let did { resolve(did, .accept) }
        case Action.acceptOpen: if let did { resolve(did, .acceptAndOpen) }
        case Action.decline, UNNotificationDismissActionIdentifier: if let did { resolve(did, .decline) }
        case Action.reveal, UNNotificationDefaultActionIdentifier:
            if let path { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)]) }
        default: break
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier, did = info["did"] as? String, path = info["path"] as? String
        await MainActor.run { handle(action: action, did: did, path: path) }
    }

    /// Orbit is a menu-bar app that is never frontmost: show banners anyway.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
