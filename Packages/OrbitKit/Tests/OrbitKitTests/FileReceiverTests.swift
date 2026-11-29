import Testing
import Foundation
import Network
import CryptoKit
@testable import OrbitKit

func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "orbit-files-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}
func sha(_ d: Data) -> String { Data(SHA256.hash(data: d)).hex }
func names(_ d: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).sorted() }

@Suite struct FileNameTests {
    @Test(arguments: [
        ("../../etc/passwd", "passwd"), ("../evil", "evil"), ("..\\..\\win\\evil.exe", "evil.exe"), (".hidden", "hidden"),
        ("...", "file"), ("", "file"), ("   ", "file"), ("a/b/", "b"), ("résumé 日本語 🚀.pdf", "résumé 日本語 🚀.pdf"),
        ("evil\u{202E}fdp.exe", "evilfdp.exe"), ("a\u{0}b\nc.txt", "abc.txt"), ("normal.tar.gz", "normal.tar.gz"),
    ]) func sanitizes(_ raw: String, _ expected: String) {
        #expect(FileName.sanitize(raw) == expected)
    }

    @Test func capsLengthAtBytesKeepingExtension() {
        let long = String(repeating: "é", count: 400) + ".pdf"
        let out = FileName.sanitize(long)
        #expect(out.utf8.count <= 255)
        #expect(out.hasSuffix(".pdf"))
        #expect(FileName.sanitize(String(repeating: "x", count: 1000)).utf8.count == 255)
        #expect(FileName.numbered(out, 12).utf8.count <= 255)
        #expect(FileName.numbered(out, 12).hasSuffix(" (12).pdf"))
    }

    @Test func numbersBeforeExtension() {
        #expect(FileName.numbered("a.txt", 0) == "a.txt")
        #expect(FileName.numbered("a.txt", 2) == "a (2).txt")
        #expect(FileName.numbered("noext", 1) == "noext (1)")
    }
}

@Suite struct IncomingFileTests {
    let data = Data("hello orbit".utf8)

    @Test func landsUnderSanitizedNameWithCollisionSuffix() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for _ in 0..<3 {
            let f = try IncomingFile(directory: dir, name: "../evil.txt", size: data.count, sha256: sha(data))
            try f.write(data)
            urls.append(try f.finish())
        }
        #expect(urls.map(\.lastPathComponent) == ["evil.txt", "evil (1).txt", "evil (2).txt"])
        #expect(names(dir) == ["evil (1).txt", "evil (2).txt", "evil.txt"]) // no partial left
        #expect(try Data(contentsOf: urls[0]) == data)
    }

    @Test func createsMissingDestinationFolderBehindSymlinks() throws {
        let root = URL(filePath: "/private/tmp/orbit-test-\(UUID().uuidString)"); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appending(path: "Downloads/Orbit") // does not exist yet; /private/tmp is reached through the /tmp symlink
        let f = try IncomingFile(directory: dir, name: "a.txt", size: data.count, sha256: sha(data))
        try f.write(data)
        #expect(try f.finish().deletingLastPathComponent().resolvingSymlinksInPath().path == dir.resolvingSymlinksInPath().path)
    }

    @Test func hashMismatchLeavesNoFinalFile() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = try IncomingFile(directory: dir, name: "x", size: data.count, sha256: sha(Data("other".utf8)))
        try f.write(data)
        #expect(throws: TransferError.hashMismatch) { try f.finish() }
        f.abort()
        #expect(names(dir).isEmpty)
    }

    @Test func shortAndLongCountsAreRejected() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let short = try IncomingFile(directory: dir, name: "s", size: data.count + 1, sha256: sha(data))
        try short.write(data)
        #expect(throws: TransferError.short) { try short.finish() }
        short.abort()
        let long = try IncomingFile(directory: dir, name: "l", size: data.count - 1, sha256: sha(data))
        #expect(throws: TransferError.tooLong) { try long.write(data) }
        long.abort()
        #expect(names(dir).isEmpty)
    }

    @Test func unwritableDestinationThrowsAndLeavesNothing() throws {
        let dir = tempDir()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path); try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        #expect(throws: TransferError.self) { try IncomingFile(directory: dir, name: "x", size: 1, sha256: sha(Data([0]))) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        #expect(names(dir).isEmpty)
    }
}

/// Real TLS over loopback: IncomingStream (receiver) and OutgoingStream (sender), pinned both ways.
@Suite(.serialized) struct FileStreamTests {
    struct Run { var results: [FileResult]; var dir: URL }

    /// Receives `expected` while the sender writes `payloads` (which may disagree with `expected`).
    func run(expected: [OfferedFile], payloads: [(fid: String, data: Data)], dir: URL, idle: TimeInterval = 5) async throws -> [FileResult] {
        let (recv, rc) = try testIdentity(), (send, sc) = try testIdentity()
        defer { rc.delete(); sc.delete() }
        let incoming = try IncomingStream(identity: recv, pinned: send.fingerprint, idleTimeout: idle)
        let port = try await incoming.start()
        let src = tempDir(); defer { try? FileManager.default.removeItem(at: src) }
        let files = try payloads.map { p -> OutgoingStream.File in
            let u = src.appending(path: p.fid); try p.data.write(to: u)
            return .init(fid: p.fid, url: u, size: p.data.count, progress: Progress(totalUnitCount: Int64(p.data.count)))
        }
        let out = try OutgoingStream(host: "127.0.0.1", port: port, identity: send, pinned: recv.fingerprint)
        defer { out.close() }
        async let results = incoming.receive(expected, into: dir, progress: Progress(totalUnitCount: Int64(expected.reduce(0) { $0 + $1.size })))
        try? await out.send(files)
        return await results
    }

    func offer(_ fid: String, _ name: String, _ d: Data, hash: Data? = nil) -> OfferedFile {
        OfferedFile(fid: fid, name: name, size: d.count, sha256: sha(hash ?? d))
    }

    @Test func transfersBatchAndVerifiesHashes() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = Data((0..<3_000_000).map { UInt8($0 & 0xff) }), b = Data("b".utf8), z = Data()
        let r = try await run(expected: [offer("1", "a.bin", a), offer("2", "../b.txt", b), offer("3", "empty", z)],
                              payloads: [("1", a), ("2", b), ("3", z)], dir: dir)
        #expect(r.map(\.ok) == [true, true, true])
        #expect(names(dir) == ["a.bin", "b.txt", "empty"])
        #expect(try Data(contentsOf: dir.appending(path: "a.bin")) == a)
    }

    @Test func partialFailureIsPerFile() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = Data("good".utf8), b = Data("tampered".utf8)
        let r = try await run(expected: [offer("1", "bad", b, hash: Data("other".utf8)), offer("2", "good", a)], payloads: [("1", b), ("2", a)], dir: dir)
        #expect(r.map(\.ok) == [false, true], "\(r)")
        #expect(names(dir) == ["good"])
    }

    @Test func shortStreamFailsAndLeavesNoPartial() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let full = Data(repeating: 7, count: 100_000)
        let r = try await run(expected: [offer("1", "f", full)], payloads: [("1", full.prefix(60_000))], dir: dir, idle: 0.5) // sender goes quiet: idle timeout
        #expect(r.map(\.ok) == [false])
        #expect(names(dir).isEmpty)
    }

    @Test func longStreamIsRejected() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let announced = Data("12345".utf8)
        // Sender writes 5 announced bytes, then... the OutgoingStream sends exactly `size` bytes, so lie about the size on the wire instead.
        var o = offer("1", "f", announced)
        o.size = 3 // receiver expects 3 bytes; the sender really sends 5, so the stream is not at its end after the last file
        let r = try await run(expected: [o], payloads: [("1", announced)], dir: dir)
        #expect(r.map(\.ok) == [false])
        #expect(names(dir).isEmpty)
    }

    @Test func diskFailureFailsAllAndLeavesNoPartial() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path); try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let a = Data("abc".utf8)
        let r = try await run(expected: [offer("1", "a", a), offer("2", "b", a)], payloads: [("1", a), ("2", a)], dir: dir)
        #expect(r.map(\.ok) == [false, false])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        #expect(names(dir).isEmpty)
    }

    @Test func unpinnedSenderIsRefused() async throws {
        let (recv, rc) = try testIdentity(), (send, sc) = try testIdentity(), (other, oc) = try testIdentity()
        defer { rc.delete(); sc.delete(); oc.delete() }
        let incoming = try IncomingStream(identity: recv, pinned: other.fingerprint, idleTimeout: 1)
        let port = try await incoming.start()
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let d = Data("x".utf8), src = dir.appending(path: "src"); try d.write(to: src)
        let out = try OutgoingStream(host: "127.0.0.1", port: port, identity: send, pinned: recv.fingerprint)
        defer { out.close() }
        async let results = incoming.receive([offer("1", "x", d)], into: dir.appending(path: "dst"), progress: Progress(totalUnitCount: 1))
        try? await out.send([.init(fid: "1", url: src, size: 1, progress: Progress(totalUnitCount: 1))])
        #expect(await results.map(\.ok) == [false])
        #expect(names(dir.appending(path: "dst")).isEmpty)
    }
}
