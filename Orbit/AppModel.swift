import Foundation
import Observation
import os
import OrbitKit

/// Owns the OrbitKit services; views only read this.
@MainActor @Observable
final class AppModel {
    let hub: DeviceHub?
    let startupError: String?
    private let log = Logger(subsystem: "com.tenasia.orbit", category: "app")

    init() {
        do {
            let identity = try FileIdentityStore(directory: FileIdentityStore.appDirectory).loadOrCreate()
            let hub = DeviceHub(identity: identity, deviceID: loadOrCreateDeviceID(),
                                deviceName: Host.current().localizedName ?? "Mac")
            self.hub = hub
            startupError = nil
            Task {
                await hub.start()
                #if DEBUG
                if CommandLine.arguments.contains("--start-pairing") { beginPairing() }
                #endif
            }
        } catch {
            hub = nil
            startupError = "Identity unavailable: \(error)"
        }
    }

    var paired: [PairedDevice] { hub?.paired ?? [] }
    var nearby: [DiscoveredPeer] { hub?.nearby ?? [] }
    var pairingCode: String? { hub?.pairingCode }
    var pairingURI: String? { hub?.pairingURI }
    var errorText: String? { startupError ?? hub?.lastError }
    func isOnline(_ id: String) -> Bool { hub?.online.contains(id) ?? false }

    func beginPairing() {
        guard let code = hub?.beginPairing() else { return }
        #if DEBUG
        log.notice("DEBUG pairing code: \(code, privacy: .public)")
        #endif
    }

    func cancelPairing() { hub?.cancelPairing() }
    func unpair(_ device: PairedDevice) { hub?.unpair(id: device.id) }
}
