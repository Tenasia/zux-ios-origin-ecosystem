import Foundation

public struct PairedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: DeviceKind
    /// Full certificate SHA-256, lowercase hex.
    public var fingerprint: String

    public init(id: String, name: String, kind: DeviceKind, fingerprint: String) {
        self.id = id; self.name = name; self.kind = kind; self.fingerprint = fingerprint
    }
}

/// Paired devices as JSON on disk. Every read goes to the file, so external edits take effect immediately.
public struct PairedStore: Sendable {
    public let url: URL

    public static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "Orbit/paired.json")
    }

    public init(url: URL = PairedStore.defaultURL) { self.url = url }

    public var devices: [PairedDevice] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
    }

    public func device(id: String) -> PairedDevice? { devices.first { $0.id == id } }

    public func upsert(_ device: PairedDevice) throws {
        try write(devices.filter { $0.id != device.id } + [device])
    }

    public func remove(id: String) throws { try write(devices.filter { $0.id != id }) }

    private func write(_ devices: [PairedDevice]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(devices).write(to: url, options: .atomic)
    }
}
