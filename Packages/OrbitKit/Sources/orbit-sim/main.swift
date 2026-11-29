// orbit-sim: a fake Orbit peer (phone-like) for testing the Mac app without the Android app.
// Usage: orbit-sim [--name NAME] discover | pair --code 123456 | connect
import Foundation
import Network
import OrbitKit

setvbuf(stdout, nil, _IONBF, 0)
func log(_ s: String) { print("[\(Date().formatted(.iso8601.time(includingFractionalSeconds: true)))] \(s)") }
func die(_ s: String) -> Never { log("error: \(s)"); exit(1) }

let args = Array(CommandLine.arguments.dropFirst())
func option(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let name = option("--name") ?? "sim"
guard let command = args.first(where: { !$0.hasPrefix("--") && $0 != name && $0 != option("--code") }) else {
    die("usage: orbit-sim [--name NAME] discover | pair --code 123456 | connect")
}

let simDirectory = URL.homeDirectory.appending(path: ".orbit-sim/\(name)")
let identity: Identity
do { identity = try FileIdentityStore(directory: simDirectory).loadOrCreate() } catch { die("identity: \(error)") }
let deviceID = loadOrCreateDeviceID(key: "orbit.sim.\(name).id")
let store = PairedStore(url: simDirectory.appending(path: "paired.json"))
let hello = Message.hello(id: deviceID, name: "Sim \(name)", kind: .phone, v: OrbitKit.protocolVersion, caps: [])

/// First peer matching `predicate` within `timeout` seconds, else nil. Also reports browse errors.
func findPeer(timeout: Double, where predicate: @escaping @Sendable (DiscoveredPeer) -> Bool) async -> DiscoveredPeer? {
    let browser = Browser(ignoringID: deviceID)
    browser.start()
    defer { browser.stop() }
    return await withTaskGroup(of: DiscoveredPeer?.self) { group in
        group.addTask { for await peers in browser.peers { if let p = peers.first(where: predicate) { return p } }; return nil }
        group.addTask { for await e in browser.errors { log("browse error: \(e)") }; return nil }
        group.addTask { try? await Task.sleep(for: .seconds(timeout)); return nil }
        while let r = await group.next() { if r != nil { group.cancelAll(); return r } else if group.isEmpty { break } }
        group.cancelAll()
        return nil
    }
}

func open(_ peer: DiscoveredPeer, accept: @escaping @Sendable (Data) -> Bool) -> PeerConnection {
    let nw = NWConnection(to: peer.endpoint, using: TLS.parameters(identity: identity, accept: accept))
    let conn = PeerConnection(connection: nw, hello: hello)
    conn.start()
    return conn
}

switch command {
case "discover":
    let seconds = Double(option("--seconds") ?? "5") ?? 5
    let browser = Browser(ignoringID: deviceID)
    browser.start()
    Task { for await e in browser.errors { log("browse error: \(e)") } }
    Task {
        for await peers in browser.peers {
            log("peers: \(peers.count)")
            for p in peers { log("  \(p.id)  \(p.name)  \(p.kind.rawValue)  fp=\(p.fingerprintPrefix)  \(p.endpoint)") }
        }
    }
    try? await Task.sleep(for: .seconds(seconds))
    browser.stop()

case "pair":
    guard let code = option("--code") else { die("pair needs --code") }
    guard let mac = await findPeer(timeout: 10, where: { $0.kind == .mac }) else { die("no Mac found (Local Network permission? same Wi-Fi?)") }
    log("pairing with \(mac.name) (\(mac.id))")
    let conn = open(mac) { _ in true } // pairing mode: accept any certificate; the HMAC binds the code to both fingerprints
    let timeout = Task { try? await Task.sleep(for: .seconds(15)); die("pairing timed out") }
    var fpMac: Data?
    var host: (id: String, name: String, kind: DeviceKind)?
    for await event in conn.events {
        switch event {
        case .ready(let fp):
            fpMac = fp
            conn.send(.pairProof(mac: PairingProof.mac(code: code, fpMac: fp, fpPeer: identity.fingerprint).hex))
        case .message(.hello(let id, let n, let kind, _, _)): host = (id, n, kind)
        case .message(.pairProof(let proof)):
            guard let fpMac, let host, PairingProof.isValid(hex: proof, code: code, fpMac: fpMac, fpPeer: identity.fingerprint) else {
                die("host proof invalid (possible man in the middle)")
            }
            do { try store.upsert(PairedDevice(id: host.id, name: host.name, kind: host.kind, fingerprint: fpMac.hex)) } catch { die("store: \(error)") }
            timeout.cancel()
            log("paired with \(host.name); saved to \(store.url.path)")
            conn.cancel()
            exit(0)
        case .message(.error(let c, let m)): die("host refused: \(c) \(m)")
        case .message(let m): log("message: \(m)")
        case .closed(let reason): die("closed before pairing finished: \(reason)")
        }
    }

case "connect":
    guard let host = store.devices.first else { die("not paired; run `orbit-sim --name \(name) pair --code ...` first") }
    while true {
        log("looking for \(host.name) (\(host.id))")
        guard let peer = await findPeer(timeout: 10, where: { $0.id == host.id }) else { log("not found, retrying"); continue }
        let conn = open(peer) { fp in // pinned
            if fp.hex == host.fingerprint { return true }
            log("REFUSED: \(host.name)'s certificate (\(fp.hex.prefix(16))…) does not match the pinned fingerprint")
            exit(2)
        }
        for await event in conn.events {
            switch event {
            case .ready: log("TLS up, certificate matches pin")
            case .message(.hello): log("ONLINE: \(host.name) accepted us")
            case .message(.unpair): log("host unpaired us"); try? store.remove(id: host.id); exit(0)
            case .message(let m): log("message: \(m)")
            case .closed(let reason): log("OFFLINE: \(reason)")
            }
        }
        try? await Task.sleep(for: .seconds(1))
    }

default:
    die("unknown command \(command)")
}
