// orbit-sim: a fake Orbit peer (phone-like) for testing the Mac app without the Android app.
// Usage: orbit-sim [--name NAME] discover | pair --code 123456 | connect
//        | send [--as-name N] <files…> | receive --dir <dir> [--policy accept|decline]
//        | drop <files…> | drop --text "…" | drop --url …
//        | pair also takes --mac-id ID
//        | stream <file>|--tone HZ [--loss PCT] [--jitter MS] [--seconds N] [--send-log PATH]
//        | screen [--fps 30|60] [--size WxH] [--seconds N] [--codec h264] [--corrupt-at N]   (synthetic video, no real screen)
//        | screen-view [--seconds N] [--headless]   (receives the Mac’s screen)
//        | listen [--record PATH] [--mute]   (receives the Mac's audio; advertises audio_rx)
import AVFoundation
import AppKit
import CryptoKit
import Foundation
import Network
import OrbitKit
import os

setvbuf(stdout, nil, _IONBF, 0)
func log(_ s: String) { print("[\(Date().formatted(.iso8601.time(includingFractionalSeconds: true)))] \(s)") }
func die(_ s: String) -> Never { log("error: \(s)"); exit(1) }

let args = Array(CommandLine.arguments.dropFirst())
func option(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let name = option("--name") ?? "sim"
let valueFlags: Set<String> = ["--name", "--code", "--seconds", "--dir", "--policy", "--as-name", "--text", "--url", "--mac-id", "--loss", "--jitter", "--tone", "--send-log", "--record", "--fps", "--size", "--codec", "--corrupt-at", "--data-dir"]
/// Non-flag arguments (the command first, then its operands), skipping the values of flags that take one.
let operands: [String] = {
    var out: [String] = [], skip = false
    for a in args { if skip { skip = false } else if valueFlags.contains(a) { skip = true } else if !a.hasPrefix("--") { out.append(a) } }
    return out
}()
guard let command = operands.first else {
    die("usage: orbit-sim [--name NAME] discover | pair --code 123456 | connect | send <files…> | receive --dir <dir> | drop <files…>|--text|--url | stream <file>|--tone HZ | screen-view")
}
let fileArguments = operands.dropFirst().map { URL(filePath: $0) }

let simDirectory = option("--data-dir").map { URL(filePath: $0) }
    ?? URL.homeDirectory.appending(path: ".orbit-sim/\(name)")
let identity: Identity
do { identity = try FileIdentityStore(directory: simDirectory).loadOrCreate() } catch { die("identity: \(error)") }
let deviceID: String
if option("--data-dir") != nil {
    let idFile = simDirectory.appending(path: "device-id")
    deviceID = (try? String(contentsOf: idFile, encoding: .utf8)) ?? UUID().uuidString.lowercased()
    do { try deviceID.write(to: idFile, atomically: true, encoding: .utf8) } catch { die("device id: \(error)") }
} else {
    deviceID = loadOrCreateDeviceID(key: "orbit.sim.\(name).id")
}
let store = PairedStore(url: simDirectory.appending(path: "paired.json"))
let caps: [String] = switch command {
case "listen": ["audio_rx", "file"]
case "screen": ["screen_tx", "file"]
case "screen-view": ["screen_rx", "file"]
default: ["audio_tx", "file"]
}
let kind: DeviceKind = args.contains("--tablet") ? .tablet : .phone
let hello = Message.hello(id: deviceID, name: "Sim \(name)", kind: kind, v: OrbitKit.protocolVersion, caps: caps)

/// Test delegate for the receiving side: answers every offer with `policy` and logs what happens.
@MainActor final class SimDelegate: TransferDelegate {
    let policy: DropDecision
    init(policy: DropDecision) { self.policy = policy }
    func decide(_ drop: IncomingDrop) async -> DropDecision {
        log("offer from \(drop.peerName): \(drop.items.map { "\($0.name) (\($0.size) B)" }.joined(separator: ", ")) -> \(policy)")
        return policy
    }
    func transferBegan(_ transfer: Transfer) { log("receiving \(transfer.title)") }
    func transferEnded(_ transfer: Transfer, _ outcome: TransferOutcome) {
        for f in outcome.files { log(f.ok ? "RECEIVED \(f.name) -> \(f.url?.path ?? "?")" : "FAILED \(f.name): \(f.error ?? "?")") }
        if outcome.declined { log("declined \(transfer.title)") }
    }
}

let receiveDirectory = option("--dir").map { URL(filePath: ($0 as NSString).expandingTildeInPath) } ?? simDirectory.appending(path: "received")
let simDelegate = SimDelegate(policy: option("--policy") == "decline" ? .decline : .accept)
let sender = FileSender(identity: identity, store: store)
let receiver = FileReceiver(identity: identity, store: store, destination: { receiveDirectory })
receiver.delegate = simDelegate

/// `audio_*` replies from the Mac, for `stream`.
let (audioMessages, audioContinuation) = AsyncStream<Message>.makeStream()
/// `screen_*` and `keyframe_req` messages from the Mac, for `screen`.
let (screenMessages, screenContinuation) = AsyncStream<Message>.makeStream()

/// Connects to the paired Mac, waits until it answers with its hello, then keeps routing file messages in the background.
@MainActor func goOnline() async -> (conn: PeerConnection, host: PairedDevice) {
    guard let host = store.devices.first else { die("not paired; run `orbit-sim --name \(name) pair --code ...` first") }
    while true {
        guard let peer = await findPeer(timeout: 10, where: { $0.id == host.id }) else { log("\(host.name) not found, retrying"); continue }
        let conn = open(peer) { $0.hex == host.fingerprint }
        for await event in conn.events {
            switch event {
            case .message(.hello):
                log("ONLINE: \(host.name) accepted us")
                Task {
                    for await e in conn.events {
                        switch e {
                        case .message(let m) where m.isFileMessage: receiver.handle(m, peerID: host.id, via: conn); sender.handle(m)
                        case .message(let m) where m.isAudioMessage: audioContinuation.yield(m)
                        case .message(let m) where m.isScreenMessage: screenContinuation.yield(m)
                        case .message(.unpair): log("host unpaired us"); try? store.remove(id: host.id); exit(0)
                        case .closed(let reason): die("connection closed: \(reason)")
                        default: break
                        }
                    }
                }
                return (conn, host)
            case .closed(let reason): log("closed before hello: \(reason)")
            default: break
            }
        }
        try? await Task.sleep(for: .seconds(1))
    }
}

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

/// Browses for the paired Mac for as long as the process runs.
@MainActor final class HostWatcher {
    private let hostID: String
    private let browser = Browser(ignoringID: deviceID)
    private(set) var peer: DiscoveredPeer?
    /// Bumped each time the Mac's service shows up after being absent.
    private(set) var appearances = 0

    init(hostID: String) {
        self.hostID = hostID
        browser.start()
        let stream = browser.peers, errors = browser.errors
        Task { for await e in errors { log("browse error: \(e)") } }
        Task { for await peers in stream { self.update(peers.first { $0.id == hostID }) } }
    }

    private func update(_ found: DiscoveredPeer?) {
        if found != nil && peer == nil { appearances += 1; log("Bonjour: \(found!.name) appeared") }
        if found == nil && peer != nil { log("Bonjour: Mac service gone") }
        peer = found
    }

    func waitForPeer(timeout: Double) async -> DiscoveredPeer? {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while peer == nil && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
        return peer
    }
}

func open(_ peer: DiscoveredPeer, accept: @escaping @Sendable (Data) -> Bool) -> PeerConnection {
    let nw = NWConnection(to: peer.endpoint, using: TLS.parameters(identity: identity, accept: accept))
    let conn = PeerConnection(connection: nw, hello: hello)
    conn.start()
    return conn
}

@MainActor final class ScreenViewDelegate: NSObject, NSWindowDelegate {
    var window: NSWindow?
    var session: ScreenSession?
    func windowWillClose(_ notification: Notification) { session?.stop() }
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
    let wantedMac = option("--mac-id") // pick one Mac when several run (an installed app next to a debug build)
guard let mac = await findPeer(timeout: 10, where: { $0.kind == .mac && (wantedMac == nil || $0.id == wantedMac) }) else { die("no Mac found (Local Network permission? same Wi-Fi?)") }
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
        case .message(.hello(let id, let n, let kind, _, _, _)): host = (id, n, kind)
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
    // The reference client loop (PROTOCOL.md "Reconnecting"): browse continuously, reconnect with backoff, and
    // reconnect at once when Bonjour shows the Mac again.
    guard let host = store.devices.first else { die("not paired; run `orbit-sim --name \(name) pair --code ...` first") }
    let watcher = HostWatcher(hostID: host.id)
    var backoff = Backoff()
    var onlineFor: TimeInterval = 0, attempt = 0, everOnline = false
    while true {
        if attempt > 0 {
            let delay = backoff.next(afterOnline: onlineFor), seen = watcher.appearances
            log("reconnect attempt \(attempt) in \(String(format: "%.1f", delay)) s")
            let deadline = ContinuousClock.now + .seconds(delay)
            while ContinuousClock.now < deadline && watcher.appearances == seen { try? await Task.sleep(for: .milliseconds(100)) }
            if watcher.appearances != seen { log("Bonjour shows \(host.name) again; reconnecting now") }
        }
        attempt += 1
        onlineFor = 0
        log("looking for \(host.name) (\(host.id))")
        guard let peer = await watcher.waitForPeer(timeout: attempt == 1 && !everOnline ? 5 : 0) else { log("\(host.name) not found"); continue }
        let conn = open(peer) { fp in // pinned
            if fp.hex == host.fingerprint { return true }
            log("REFUSED: \(host.name)'s certificate (\(fp.hex.prefix(16))…) does not match the pinned fingerprint")
            exit(2)
        }
        var onlineSince: ContinuousClock.Instant?
        let giveUp = Task { try? await Task.sleep(for: .seconds(10)); if onlineSince == nil { log("no hello within 10 s"); conn.cancel() } }
        for await event in conn.events {
            switch event {
            case .ready: log("TLS up, certificate matches pin")
            case .message(.hello): onlineSince = .now; everOnline = true; log("ONLINE: \(host.name) accepted us")
            case .message(.unpair): log("host unpaired us"); try? store.remove(id: host.id); exit(0)
            case .message(let m): log("message: \(m)")
            case .closed(let reason):
                if let since = onlineSince { onlineFor = Double((ContinuousClock.now - since).components.seconds) }
                log("OFFLINE: \(reason) (was online \(Int(onlineFor)) s)")
            }
        }
        giveUp.cancel()
        if onlineSince != nil { attempt = 1 } // it was up: the next try is a reconnect, with the backoff rules
    }

case "send":
    guard !fileArguments.isEmpty else { die("send needs at least one file") }
    let (conn, host) = await goOnline()
    let bytes = fileArguments.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    let started = Date()
    let outcome = await sender.send(fileArguments, to: host.id, via: conn, progress: Progress(totalUnitCount: 0), nameOverride: option("--as-name"))
    let seconds = Date().timeIntervalSince(started)
    for f in outcome.files { log(f.ok ? "SENT \(f.name)" : "FAILED \(f.name): \(f.error ?? "?")") }
    log("\(outcome.ok ? "OK" : "FAILED"): \(bytes) bytes in \(String(format: "%.2f", seconds)) s = \(String(format: "%.1f", Double(bytes) / 1e6 / max(seconds, 0.001))) MB/s")
    exit(outcome.ok ? 0 : 1)

case "drop":
    let text = option("--text"), link = option("--url")
    guard !fileArguments.isEmpty || text != nil || link != nil else { die("drop needs files, --text or --url") }
    let (conn, host) = await goOnline()
    log("offering \(fileArguments.count) file(s)\(text != nil ? " + text" : "")\(link != nil ? " + link" : "") to \(host.name); waiting for the answer")
    let started = Date()
    let outcome = await sender.drop(urls: fileArguments, text: text, url: link, to: host.id, via: conn, progress: Progress(totalUnitCount: 0))
    for f in outcome.files { log(f.ok ? "DROPPED \(f.name)" : "FAILED \(f.name): \(f.error ?? "?")") }
    if outcome.declined { log("DECLINED (declined, refused or timed out)") }
    if let e = outcome.error { log("ERROR: \(e)") }
    log("\(outcome.ok ? "OK" : "NOT DELIVERED") after \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
    exit(outcome.ok ? 0 : outcome.declined ? 3 : 1)

case "stream":
    let tone = option("--tone").flatMap(Double.init)
    guard tone != nil || fileArguments.count == 1 else { die("stream needs a file or --tone HZ") }
    let lossPercent = Double(option("--loss") ?? "0") ?? 0, jitterMs = Double(option("--jitter") ?? "0") ?? 0
    let limit = option("--seconds").flatMap(Double.init)
    let sendLog = option("--send-log").flatMap { path -> FileHandle? in
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }
    var pcm: [Int16] = []
    if tone == nil { do { pcm = try decodeToStereo48k(fileArguments[0]) } catch { die("cannot decode \(fileArguments[0].path): \(error)") } }
    let (conn, host) = await goOnline()
    guard let macHost = conn.remoteHost else { die("unknown Mac address") }
    let sid = UUID().uuidString.lowercased()
    conn.send(.audioOffer(sid: sid, rate: 48000, ch: 2, fmt: "s16le", frameMs: 10))
    log("offered audio to \(host.name); waiting for the answer")
    var accepted: (port: Int, key: Data, salt: Data)?
    for await m in audioMessages {
        if case .audioAccept(let s, let port, let key, let salt) = m, s == sid, let k = Data(base64Encoded: key), let sl = Data(base64Encoded: salt) { accepted = (port, k, sl); break }
        if case .audioStop = m { die("Mac refused the stream (receive audio off for this device?)") }
        if case .error(let c, let msg) = m { die("Mac refused the stream: \(c) \(msg)") }
    }
    guard let accepted else { die("no audio_accept") }
    log("ACCEPTED: udp port \(accepted.port) on \(macHost); \(tone.map { "tone \(Int($0)) Hz" } ?? fileArguments[0].lastPathComponent), loss \(lossPercent)%, jitter 0-\(Int(jitterMs)) ms")
    let udp = NWConnection(host: macHost, port: NWEndpoint.Port(rawValue: UInt16(accepted.port))!, using: .udp)
    udp.start(queue: .global())
    Task { for await m in audioMessages { if case .audioStop = m { log("Mac stopped the stream"); exit(0) } } }

    let key = SymmetricKey(data: accepted.key)
    let totalFrames = tone == nil ? pcm.count / 960 : Int.max
    let startedAt = ContinuousClock.now
    var sent = 0, dropped = 0
    var n = 0
    while n < totalFrames {
        // Frame n goes out at start + n x 10 ms on a monotonic clock, so the cadence never drifts.
        try? await Task.sleep(until: startedAt + .milliseconds(n * 10), clock: .continuous)
        if let limit, Double(n) * 0.01 >= limit { break }
        var frame = [Int16](repeating: 0, count: 960)
        if let tone {
            for i in 0..<480 {
                let v = Int16(0.5 * 32767 * sin(2 * .pi * tone * Double(n * 480 + i) / 48000))
                frame[2 * i] = v; frame[2 * i + 1] = v
            }
        } else { frame = Array(pcm[(n * 960)..<((n + 1) * 960)]) }
        let payload = frame.withUnsafeBytes { Data($0) } // native little-endian = s16le on Apple Silicon and x86
        guard let datagram = try? AudioPacket(seq: UInt32(n), ts: UInt32(n * 480), payload: payload).seal(key: key, salt: accepted.salt) else { die("seal failed") }
        n += 1
        if Double.random(in: 0..<100) < lossPercent { dropped += 1; continue }
        let ts = (n - 1) * 480, delay = jitterMs > 0 ? Double.random(in: 0...jitterMs) : 0
        let transmit = {
            sendLog?.write(Data("\(ts) \(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))\n".utf8))
            udp.send(content: datagram, completion: .idempotent)
        }
        if delay > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + delay / 1000, execute: transmit) } else { transmit() }
        sent += 1
    }
    try? await Task.sleep(for: .milliseconds(Int(jitterMs) + 100))
    conn.send(.audioStop(sid: sid))
    try? await Task.sleep(for: .milliseconds(200))
    log("DONE: \(sent) packets sent, \(dropped) dropped on purpose, over \(String(format: "%.2f", Double(n) * 0.01)) s of audio")
    exit(0)

case "screen-view":
    let (conn, host) = await goOnline()
    let screen = ScreenReceiver(identity: identity, store: store)
    let headless = args.contains("--headless")
    let deadline = option("--seconds").flatMap(Double.init).map { ContinuousClock.now + .seconds($0) }
    let stats = OSAllocatedUnfairLock(initialState: 0)
    let (ended, endSignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let windowDelegate = ScreenViewDelegate()
    if !headless { NSApplication.shared.setActivationPolicy(.regular) }
    screen.onStart = { session in
        log("VIEWING: \(session.codec.rawValue) \(session.width)x\(session.height) @\(session.fps)")
        let view: ScreenPreviewView? = headless ? nil : ScreenPreviewView(frame: .zero)
        if let view {
            let scale = min(1, 1000.0 / Double(session.width), 700.0 / Double(session.height))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Double(session.width) * scale, height: Double(session.height) * scale),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentAspectRatio = NSSize(width: session.width, height: session.height)
            window.title = "Orbit · \(host.name)"
            window.contentView = view
            window.delegate = windowDelegate
            windowDelegate.window = window
            windowDelegate.session = session
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
        }
        session.onFrame = { frame in
            stats.withLock { $0 += 1 }
            view?.present(frame.pixelBuffer)
        }
        session.onEnd = { reason in log("Screen ended: \(reason)"); endSignal.finish() }
    }
    Task {
        for await message in screenMessages { screen.handle(message, peerID: host.id, owner: conn, send: conn.send) }
    }
    if let deadline {
        Task { try? await Task.sleep(until: deadline, clock: .continuous); endSignal.finish() }
    }
    log("Waiting for a screen share from \(host.name)")
    for await _ in ended {}
    screen.teardown(peerID: host.id, reason: "viewer closed")
    let total = stats.withLock { $0 }
    log("DONE: \(total) frames decoded")
    exit(total > 0 ? 0 : 1)

case "screen":
    // Synthetic video (a scrolling gradient, a bouncing box and a frame stamp), H.264 encoded in real time; never the real screen.
    let fps = Int(option("--fps") ?? "30") ?? 30
    let dims = (option("--size") ?? "1280x800").split(separator: "x").compactMap { Int($0) }
    guard dims.count == 2 else { die("--size must look like 1280x800") }
    let (width, height) = (dims[0], dims[1])
    let limit = option("--seconds").flatMap(Double.init) ?? 10
    let corruptAt = option("--corrupt-at").flatMap(Int.init)
    guard let codec = ScreenCodec(rawValue: option("--codec") ?? "h264"),
          ScreenFraming.validate(codec: codec.rawValue, w: width, h: height, fps: fps) == nil else { die("invalid screen format") }
    let (conn, host) = await goOnline()
    guard let macHost = conn.remoteHost else { die("unknown Mac address") }
    let sid = UUID().uuidString.lowercased()
    conn.send(.screenOffer(sid: sid, codec: codec.rawValue, w: width, h: height, fps: fps))
    log("offered \(width)x\(height) @\(fps) \(codec.rawValue) to \(host.name); waiting for the answer")
    var port = 0
    for await m in screenMessages {
        if case .screenAccept(let s, let p) = m, s == sid { port = p; break }
        if case .screenStop = m { die("Mac refused the screen (accept screen off for this device, or a bad offer)") }
        if case .error(let c, let msg) = m { log("Mac error: \(c) \(msg)") }
    }
    log("ACCEPTED: port \(port) on \(macHost)")
    let writer: ScreenStreamWriter
    do { writer = try ScreenStreamWriter(host: macHost, port: UInt16(port), identity: identity, pinnedHex: host.fingerprint); try await writer.start() } catch { die("cannot connect to the Mac's screen listener: \(error)") }
    let (frames, framesCont) = AsyncStream<ScreenFrame>.makeStream()
    let encoder: ScreenEncoder
    do { encoder = try ScreenEncoder(width: width, height: height, fps: fps, codec: codec) { framesCont.yield($0) } } catch { die("encoder: \(error)") }
    Task { // the Mac's requests and its stop
        for await m in screenMessages {
            switch m {
            case .keyframeReq(let s) where s == sid: log("keyframe_req received; next frame is a keyframe"); encoder.requestKeyframe()
            case .screenStop(let s) where s == sid: log("Mac stopped the screen stream (screen_stop received)"); exit(0)
            default: break
            }
        }
    }
    let writing = Task { () -> (sent: Int, keys: Int) in
        var sent = 0, keys = 0, deltas = 0
        for await f in frames {
            var f = f
            if f.type == .keyframe { keys += 1 }
            if f.type == .frame {
                deltas += 1
                if deltas == corruptAt { // garbage that still frames correctly: a valid start code and NAL header, random slice data
                    f.payload = Data([0, 0, 0, 1, 0x41] + (0..<max(32, f.payload.count)).map { _ in UInt8.random(in: 0...255) })
                    log("CORRUPTED delta frame #\(deltas) (pts \(f.ptsUs) us)")
                }
            }
            do { try await writer.send(f); if f.type != .config { sent += 1 } } catch { log("write failed: \(error)"); exit(1) }
        }
        return (sent, keys)
    }
    let synth = SyntheticScreen(width: width, height: height)
    let startedAt = ContinuousClock.now
    var n = 0
    log("streaming synthetic frames for \(Int(limit)) s")
    while Double(n) / Double(fps) < limit {
        try? await Task.sleep(until: startedAt + .microseconds(n * 1_000_000 / fps), clock: .continuous)
        guard let pb = synth.makeFrame(number: UInt32(n), sendMs: FrameStamp.nowMs()) else { die("cannot allocate a frame") }
        encoder.encode(pb, ptsUs: UInt64(n * 1_000_000 / fps))
        n += 1
    }
    encoder.finish()
    framesCont.finish()
    let (sent, keys) = await writing.value
    conn.send(.screenStop(sid: sid))
    try? await Task.sleep(for: .milliseconds(300))
    writer.close()
    log("DONE: \(n) frames generated, \(sent) frames sent (\(keys) keyframes) in \(String(format: "%.2f", Double((ContinuousClock.now - startedAt).components.seconds) + Double((ContinuousClock.now - startedAt).components.attoseconds) / 1e18)) s")
    exit(0)

case "receive":
    _ = await goOnline()
    log("receiving into \(receiveDirectory.path), policy \(simDelegate.policy)")
    while true { try? await Task.sleep(for: .seconds(3600)) }

case "listen":
    // The receiving end of Mac-to-device audio: accepts the Mac's audio_offer and plays it through the Phase 3 receive pipeline.
    let (conn, host) = await goOnline()
    let mixer = AudioMixer(defaults: UserDefaults(suiteName: "orbit-sim")!)
    if args.contains("--mute") { mixer.masterVolume = 0 } // the recording tap sits before the master volume, so it still gets the audio
    let rx = AudioReceiver(mixer: mixer, store: store)
    let recordPath = option("--record").map { ($0 as NSString).expandingTildeInPath }
    log("listening for the Mac's audio\(args.contains("--mute") ? " (output muted)" : "")\(recordPath.map { ", recording to \($0)" } ?? "")")
    Task { // stream start / end, as seen from the mixer
        var streams = 0, live = false, played = 0
        while true {
            try? await Task.sleep(for: .milliseconds(50))
            if live { played = mixer.counters(id: host.id)?.played ?? played }
            if !live && rx.active.contains(host.id) {
                live = true; streams += 1
                if let p = recordPath {
                    let path = streams == 1 ? p : (p as NSString).deletingPathExtension + "-\(streams)." + (p as NSString).pathExtension
                    do { try mixer.startRecording(to: URL(filePath: path)); log("recording stream \(streams) to \(path)") } catch { log("record failed: \(error)") }
                }
                log("STREAM STARTED (\(streams))")
            } else if live && !rx.active.contains(host.id) {
                live = false
                if recordPath != nil { mixer.stopRecording() }
                log("STREAM ENDED (\(streams)); played ~\(played) frames")
            }
        }
    }
    for await m in audioMessages {
        switch m {
        case .audioOffer(let sid, let rate, let ch, let fmt, _): log("audio_offer \(sid.prefix(8)) \(rate) Hz \(ch) ch \(fmt)")
        case .audioStop(let sid): log("audio_stop \(sid.prefix(8)) received")
        default: break
        }
        rx.handle(m, peerID: host.id, peerHost: conn.remoteHost, owner: conn) { conn.send($0) }
    }

default:
    die("unknown command \(command)")
}


/// Any audio file AVAudioFile can read, as interleaved 48 kHz s16 stereo.
func decodeToStereo48k(_ url: URL) throws -> [Int16] {
    let file = try AVAudioFile(forReading: url)
    let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
    guard let converter = AVAudioConverter(from: file.processingFormat, to: outFormat) else { throw CocoaError(.fileReadUnsupportedScheme) }
    let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192)!
    let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 8192)!
    var samples: [Int16] = []
    var finished = false
    while !finished {
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, inputStatus in
            if (try? file.read(into: input)) != nil, input.frameLength > 0 { inputStatus.pointee = .haveData; return input }
            inputStatus.pointee = .endOfStream
            return nil
        }
        if let failure { throw failure }
        samples += UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength) * 2)
        finished = status == .endOfStream || status == .error
    }
    samples.removeLast(samples.count % 960) // whole 10 ms frames only
    return samples
}
