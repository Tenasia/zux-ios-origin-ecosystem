import Foundation
import CryptoKit

public enum TransferError: Error, Equatable, CustomStringConvertible {
    case tooLong, short, hashMismatch, eof, protocolViolation(String), io(String)
    public var description: String {
        switch self {
        case .tooLong: "more bytes than announced"
        case .short: "fewer bytes than announced"
        case .hashMismatch: "SHA-256 mismatch"
        case .eof: "stream ended early"
        case .protocolViolation(let m): "protocol violation: \(m)"
        case .io(let m): m
        }
    }
}

/// One incoming file: bytes go to a hidden `.orbitpart` file next to the destination while SHA-256 is computed incrementally.
/// `finish()` renames it to its sanitized, collision-free name only if the byte count and the hash match exactly.
final class IncomingFile {
    private let directory: URL, name: String, size: Int, expectedSHA: String
    private let partURL: URL
    private var handle: FileHandle?
    private var hasher = SHA256()
    private(set) var received = 0

    init(directory: URL, name: String, size: Int, sha256: String) throws {
        self.directory = directory; self.name = name; self.size = size; expectedSHA = sha256.lowercased()
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) } catch { throw TransferError.io("\(error)") }
        partURL = self.directory.appending(path: ".\(UUID().uuidString).orbitpart")
        guard FileManager.default.createFile(atPath: partURL.path, contents: nil) else { throw TransferError.io("cannot write in \(directory.path)") }
        do { handle = try FileHandle(forWritingTo: partURL) } catch { abort(); throw TransferError.io("\(error)") }
    }

    func write(_ data: Data) throws {
        guard received + data.count <= size else { throw TransferError.tooLong }
        do { try handle?.write(contentsOf: data) } catch { throw TransferError.io("\(error)") }
        hasher.update(data: data)
        received += data.count
    }

    /// On any throw the caller must `abort()`.
    func finish() throws -> URL {
        guard received == size else { throw received < size ? TransferError.short : TransferError.tooLong }
        guard Data(hasher.finalize()).hex == expectedSHA else { throw TransferError.hashMismatch }
        try? handle?.close(); handle = nil
        let base = FileName.sanitize(name)
        for i in 0..<10_000 {
            let dest = directory.appending(path: FileName.numbered(base, i))
            guard dest.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path else {
                throw TransferError.io("path escapes destination")
            }
            // RENAME_EXCL: atomic "move unless the name exists", so concurrent transfers never overwrite each other.
            if renamex_np(partURL.path, dest.path, UInt32(RENAME_EXCL)) == 0 { return dest }
            if errno != EEXIST { throw TransferError.io(String(cString: strerror(errno))) }
        }
        throw TransferError.io("too many name collisions")
    }

    func abort() {
        try? handle?.close(); handle = nil
        try? FileManager.default.removeItem(at: partURL)
    }
}
