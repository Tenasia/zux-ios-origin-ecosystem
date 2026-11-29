import Testing
import Foundation
@testable import OrbitKit

@Suite struct DropSessionTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func offered() -> DropSession { DropSession(did: "d", now: t0) }

    @Test func acceptedThenTransferringThenDone() {
        var s = offered()
        let accepted = s.accept(port: 4000, now: t0 + 5)
        #expect(accepted && s.state == .accepted(port: 4000))
        let began = s.begin()
        #expect(began && s.state == .transferring)
        let finished = s.finish([DropResult(fid: "a", ok: true)])
        #expect(finished)
        #expect(s.state == .done([DropResult(fid: "a", ok: true)]) && s.isTerminal && s.failedFiles.isEmpty)
    }

    @Test func declineIsTerminalAndBlocksAccept() {
        var s = offered()
        let declined = s.decline()
        #expect(declined && s.state == .declined && s.isTerminal)
        let accepted = s.accept(port: 1, now: t0 + 1), began = s.begin(), finished = s.finish([])
        #expect(!accepted && !began && !finished)
        #expect(s.state == .declined)
    }

    @Test func offerExpiresAfter60SecondsOnTheInjectedClock() {
        var s = offered()
        s.tick(now: t0 + 59.9)
        #expect(s.state == .offered)
        s.tick(now: t0 + 60)
        #expect(s.state == .timedOut && s.isTerminal)
        let accepted = s.accept(port: 1, now: t0 + 61), declined = s.decline()
        #expect(!accepted && !declined) // too late
    }

    @Test func acceptAtTheDeadlineIsTooLate() {
        var s = offered()
        let late = s.accept(port: 1, now: t0 + 60)
        #expect(!late && s.state == .timedOut)
        var ok = offered()
        let early = ok.accept(port: 1, now: t0 + 59.9)
        #expect(early)
    }

    @Test func tickDoesNotTouchAnAcceptedBatch() {
        var s = offered()
        s.accept(port: 1, now: t0)
        s.tick(now: t0 + 600)
        #expect(s.state == .accepted(port: 1))
    }

    @Test func partialFailureReportsPerFile() {
        var s = offered()
        s.accept(port: 1, now: t0); s.begin()
        s.finish([DropResult(fid: "a", ok: true), DropResult(fid: "b", ok: false), DropResult(fid: "c", ok: true), DropResult(fid: "d", ok: false)])
        #expect(s.failedFiles == ["b", "d"])
    }

    @Test func failIsIgnoredOnceTerminal() {
        var s = offered()
        s.fail("boom")
        #expect(s.state == .failed("boom"))
        s.decline(); s.fail("again")
        #expect(s.state == .failed("boom"))
    }

    // MARK: payload validation

    static let good = OfferedFile(fid: "f", name: "a", size: 1, sha256: String(repeating: "0", count: 64))

    @Test func textAndUrlOver64KiBAreRejected() throws {
        let max = DropSession.maxInlineBytes
        try DropSession.validate(items: [], text: String(repeating: "a", count: max), url: nil)
        #expect(throws: DropSession.Invalid.textTooLarge) { try DropSession.validate(items: [], text: String(repeating: "a", count: max + 1), url: nil) }
        #expect(throws: DropSession.Invalid.textTooLarge) { try DropSession.validate(items: [Self.good], text: String(repeating: "é", count: max / 2 + 1), url: nil) } // bytes, not characters
        #expect(throws: DropSession.Invalid.urlTooLarge) { try DropSession.validate(items: [], text: nil, url: "https://e.com/" + String(repeating: "a", count: max)) }
        #expect(throws: DropSession.Invalid.textTooLarge) { try DropSession.checkInlineSize(text: String(repeating: "a", count: max + 1), url: nil) }
    }

    @Test func emptyOrMalformedOffersAreRejected() {
        #expect(throws: DropSession.Invalid.empty) { try DropSession.validate(items: [], text: nil, url: nil) }
        let badHash = OfferedFile(fid: "f", name: "a", size: 1, sha256: "zz")
        let negative = OfferedFile(fid: "f", name: "a", size: -1, sha256: String(repeating: "0", count: 64))
        let kind = OfferedFile(fid: "f", name: "a", size: 1, sha256: String(repeating: "0", count: 64), kind: "text")
        for bad in [badHash, negative, kind] {
            #expect(throws: DropSession.Invalid.badItem) { try DropSession.validate(items: [bad], text: nil, url: nil) }
        }
    }

    @Test(arguments: ["https://example.com", "http://example.com/a?b=c", "HTTPS://Example.com", "http://127.0.0.1:8080/x"])
    func allowsWebUrls(_ s: String) throws {
        #expect(DropSession.safeURL(s) != nil)
        try DropSession.validate(items: [], text: nil, url: s)
    }

    @Test(arguments: ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi", "ftp://example.com", "orbit://pair", "tel:123",
                      "x-apple.systempreferences:", "http://", "https:///path", "example.com", "", "/etc/passwd"])
    func refusesEverythingElse(_ s: String) {
        #expect(DropSession.safeURL(s) == nil)
        #expect(throws: DropSession.Invalid.urlNotAllowed) { try DropSession.validate(items: [], text: nil, url: s) }
    }
}

@MainActor @Suite(.serialized) struct DropTransferTests {
    @Test func batchOfThreeFilesArrivesWithOneDecision() async throws {
        let rig = try await Rig(); defer { rig.close() }
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let datas = [Data("jpeg".utf8), Data((0..<1_500_000).map { UInt8($0 % 253) }), Data()]
        let urls = try zip(["a.jpg", "b.pdf", "c.mov"], datas).map { try makeFile($0, $1, in: src) }
        let outcome = await rig.sender.drop(urls: urls, to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(outcome.ok && outcome.files.count == 3)
        #expect(rig.delegate.drops.count == 1 && rig.delegate.drops[0].items.count == 3) // one decision for the batch
        #expect(names(rig.dest) == ["a.jpg", "b.pdf", "c.mov"])
        for (n, d) in zip(["a.jpg", "b.pdf", "c.mov"], datas) { #expect(try Data(contentsOf: rig.dest.appending(path: n)) == d) }
        #expect(rig.delegate.ended.count == 1)
    }

    @Test func declineWritesNothing() async throws {
        let rig = try await Rig(delegate: StubDelegate(.decline)); defer { rig.close() }
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let outcome = await rig.sender.drop(urls: [try makeFile("a", Data("a".utf8), in: src)], to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(outcome.declined && !outcome.ok)
        #expect(names(rig.dest).isEmpty)
    }

    @Test func unansweredOfferTimesOutAsDeclined() async throws {
        let stub = StubDelegate(.accept); stub.delay = 30
        let rig = try await Rig(delegate: stub, offerTimeout: 0.3); defer { rig.close() }
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let started = Date()
        let outcome = await rig.sender.drop(urls: [try makeFile("a", Data("a".utf8), in: src)], to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(outcome.declined)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(names(rig.dest).isEmpty)
    }

    @Test func textOnlyDropIsDeliveredInlineWithoutAStream() async throws {
        let rig = try await Rig(); defer { rig.close() }
        let outcome = await rig.sender.drop(urls: [], text: "hello orbit", to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(outcome.ok)
        #expect(rig.delegate.ended.first?.text == "hello orbit" && rig.delegate.ended.first?.decision == .accept)
        #expect(names(rig.dest).isEmpty)
    }

    @Test func webLinkIsDeliveredAndFileLinkIsRefused() async throws {
        let rig = try await Rig(); defer { rig.close() }
        let ok = await rig.sender.drop(urls: [], url: "https://example.com", to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(ok.ok && rig.delegate.ended.first?.url == "https://example.com")
        let bad = await rig.sender.drop(urls: [], url: "file:///etc/passwd", to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(bad.declined)
        #expect(rig.delegate.drops.count == 1) // the refused offer never reached the delegate
    }

    @Test func senderRefusesOversizedTextLocally() async throws {
        let rig = try await Rig(); defer { rig.close() }
        let outcome = await rig.sender.drop(urls: [], text: String(repeating: "x", count: 70_000), to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(outcome.error != nil && rig.delegate.drops.isEmpty)
    }

    @Test func dropFromUnpairedDeviceIsDeclined() async throws {
        let rig = try await Rig(receiverPaired: false); defer { rig.close() }
        let outcome = await rig.sender.drop(urls: [], text: "hi", to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(outcome.declined && rig.delegate.drops.isEmpty)
    }

    @Test func autoAcceptIsReportedToTheAppSoItNeverOpensLinks() async throws {
        let rig = try await Rig(pairedAutoAccept: true); defer { rig.close() }
        rig.receiver.delegate = nil // default policy: the paired record's auto-accept setting
        let probe = StubDelegate(.autoAccept); rig.receiver.delegate = probe
        _ = await rig.sender.drop(urls: [], url: "https://example.com", to: "R", via: rig.toReceiver, progress: Progress(totalUnitCount: 0))
        #expect(probe.ended.first?.decision == .autoAccept)
    }
}

@Suite struct PairedStoreAutoAcceptTests {
    @Test func defaultsOnAndPersists() throws {
        let url = tempDir().appending(path: "p.json")
        let store = PairedStore(url: url)
        try store.upsert(PairedDevice(id: "a", name: "A", kind: .phone, fingerprint: "ff"))
        #expect(store.device(id: "a")?.autoAccept == true)
        try store.setAutoAccept(id: "a", false)
        #expect(PairedStore(url: url).device(id: "a")?.autoAccept == false)
    }

    @Test func recordsWithoutTheFieldDecodeAsOn() throws {
        let url = tempDir().appending(path: "p.json")
        try Data(#"[{"id":"a","name":"A","kind":"phone","fingerprint":"ff"}]"#.utf8).write(to: url)
        #expect(PairedStore(url: url).device(id: "a")?.autoAccept == true)
    }
}
