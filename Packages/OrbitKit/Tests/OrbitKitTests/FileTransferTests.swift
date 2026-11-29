import Testing
import Foundation
import Network
@testable import OrbitKit

/// Test delegate: fixed decision, records what it saw.
@MainActor final class StubDelegate: TransferDelegate {
    var decision: DropDecision
    var delay: Double = 0
    var drops: [IncomingDrop] = []
    var began: [Transfer] = []
    var ended: [TransferOutcome] = []
    init(_ decision: DropDecision = .accept) { self.decision = decision }
    func decide(_ drop: IncomingDrop) async -> DropDecision {
        drops.append(drop)
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        return decision
    }
    func transferBegan(_ transfer: Transfer) { began.append(transfer) }
    func transferEnded(_ transfer: Transfer, _ outcome: TransferOutcome) { ended.append(outcome) }
}

/// A receiver ("R", has a FileReceiver) and a sender ("S", has a FileSender) joined by a real mutually pinned TLS control connection.
@MainActor final class Rig {
    let receiver: FileReceiver, sender: FileSender
    let toReceiver: PeerConnection // sender's end
    let dest = tempDir()
    let delegate: StubDelegate
    private var cleanups: [() -> Void] = []
    private var tasks: [Task<Void, Never>] = []

    init(delegate: StubDelegate = StubDelegate(), senderPaired: Bool = true, receiverPaired: Bool = true, offerTimeout: TimeInterval = 60,
         pairedAutoAccept: Bool = true) async throws {
        let (r, rc) = try testIdentity(), (s, sc) = try testIdentity()
        let dir = tempDir()
        let rStore = PairedStore(url: dir.appending(path: "r.json")), sStore = PairedStore(url: dir.appending(path: "s.json"))
        if receiverPaired { try rStore.upsert(PairedDevice(id: "S", name: "Sender", kind: .phone, fingerprint: s.fingerprintHex, autoAccept: pairedAutoAccept)) }
        if senderPaired { try sStore.upsert(PairedDevice(id: "R", name: "Receiver", kind: .mac, fingerprint: r.fingerprintHex)) }
        self.delegate = delegate
        receiver = FileReceiver(identity: r, store: rStore, destination: { [dest] in dest }, idleTimeout: 5, offerTimeout: offerTimeout)
        receiver.delegate = delegate
        sender = FileSender(identity: s, store: sStore, responseTimeout: 10)

        let adv = try Advertiser(parameters: TLS.parameters(identity: r) { $0 == s.fingerprint }, info: nil)
        let port = try await adv.start()
        let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: TLS.parameters(identity: s) { $0 == r.fingerprint })
        toReceiver = PeerConnection(connection: nw, hello: helloMessage("S"))
        toReceiver.start()
        let serverSide = Task { () -> PeerConnection? in
            for await c in adv.connections { let p = PeerConnection(connection: c, hello: helloMessage("R")); p.start(); return p }
            return nil
        }
        guard let fromSender = await serverSide.value else { throw TransferError.eof }
        let rx = receiver, tx = sender
        tasks.append(Task { for await e in fromSender.events { if case .message(let m) = e { rx.handle(m, peerID: "S", via: fromSender) } } })
        tasks.append(Task { for await e in self.toReceiver.events { if case .message(let m) = e { tx.handle(m) } } })
        cleanups = [{ adv.stop(); fromSender.cancel() }, { rc.delete(); sc.delete(); try? FileManager.default.removeItem(at: dir) }]
    }

    func close() {
        toReceiver.cancel(); tasks.forEach { $0.cancel() }; cleanups.forEach { $0() }
        try? FileManager.default.removeItem(at: dest)
    }

    func send(_ urls: [URL]) async -> TransferOutcome { await sender.send(urls, to: "R", via: toReceiver, progress: Progress(totalUnitCount: 0)) }
}

func makeFile(_ name: String, _ data: Data, in dir: URL) throws -> URL {
    let u = dir.appending(path: name); try data.write(to: u); return u
}

@MainActor @Suite(.serialized) struct FileTransferTests {
    @Test func sendsFilesEndToEndAndReportsProgress() async throws {
        let rig = try await Rig(); defer { rig.close() }
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let big = Data((0..<2_500_000).map { UInt8($0 % 251) })
        let files = [try makeFile("big.bin", big, in: src), try makeFile("small.txt", Data("hi".utf8), in: src)]
        let progress = Progress(totalUnitCount: 0)
        let outcome = await rig.sender.send(files, to: "R", via: rig.toReceiver, progress: progress)
        #expect(outcome.ok)
        #expect(names(rig.dest) == ["big.bin", "small.txt"])
        #expect(try Data(contentsOf: rig.dest.appending(path: "big.bin")) == big)
        #expect(progress.completedUnitCount == Int64(big.count + 2) && progress.totalUnitCount == Int64(big.count + 2))
        #expect(rig.delegate.ended.count == 2 && rig.delegate.ended.allSatisfy(\.ok))
    }

    @Test func declinedOfferWritesNothing() async throws {
        let rig = try await Rig(delegate: StubDelegate(.decline)); defer { rig.close() }
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let outcome = await rig.send([try makeFile("a.txt", Data("a".utf8), in: src)])
        #expect(!outcome.ok && outcome.files[0].error?.contains("declined") == true)
        #expect(names(rig.dest).isEmpty)
    }

    @Test func offerFromUnpairedDeviceIsRejected() async throws {
        let rig = try await Rig(receiverPaired: false); defer { rig.close() }
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let outcome = await rig.send([try makeFile("a.txt", Data("a".utf8), in: src)])
        #expect(outcome.files[0].error?.contains("not_paired") == true)
        #expect(rig.delegate.drops.isEmpty && names(rig.dest).isEmpty)
    }

    @Test func autoAcceptSettingDecidesWithoutDelegate() async throws {
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let off = try await Rig(pairedAutoAccept: false); defer { off.close() }
        off.receiver.delegate = nil
        #expect(await off.send([try makeFile("a.txt", Data("a".utf8), in: src)]).files[0].error?.contains("declined") == true)
        let on = try await Rig(pairedAutoAccept: true); defer { on.close() }
        on.receiver.delegate = nil
        #expect(await on.send([try makeFile("a.txt", Data("a".utf8), in: src)]).ok)
    }

    @Test func cancellingDeletesThePartialFile() async throws {
        let rig = try await Rig(); defer { rig.close() }
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let url = try makeFile("big.bin", Data(), in: src)
        let fh = try FileHandle(forWritingTo: url); try fh.truncate(atOffset: 3_000_000_000); try fh.close() // sparse, so transfer takes a while
        let progress = Progress(totalUnitCount: 0)
        let task = Task { await rig.sender.send([url], to: "R", via: rig.toReceiver, progress: progress) }
        var spins = 0
        while progress.fractionCompleted == 0 && spins < 4000 { try await Task.sleep(for: .milliseconds(5)); spins += 1 }
        #expect(progress.fractionCompleted > 0 && progress.fractionCompleted < 1)
        task.cancel()
        let outcome = await task.value
        #expect(!outcome.ok, "\(outcome)")
        try await Task.sleep(for: .milliseconds(500))
        #expect(names(rig.dest).isEmpty) // neither final nor .orbitpart
        #expect(rig.delegate.ended.last?.ok == false)
    }
}
