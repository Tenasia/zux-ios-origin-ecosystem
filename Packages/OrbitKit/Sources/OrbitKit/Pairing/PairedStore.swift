import Foundation

public struct PairedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: DeviceKind
    /// Full certificate SHA-256, lowercase hex.
    public var fingerprint: String
    /// Accept incoming drops from this device without asking (default on).
    public var autoAccept: Bool

    public init(id: String, name: String, kind: DeviceKind, fingerprint: String, autoAccept: Bool = true) {
        self.id = id; self.name = name; self.kind = kind; self.fingerprint = fingerprint; self.autoAccept = autoAccept
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                  kind: try c.decode(DeviceKind.self, forKey: .kind), fingerprint: try c.decode(String.self, forKey: .fingerprint),
                  autoAccept: try c.decodeIfPresent(Bool.self, forKey: .autoAccept) ?? true)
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

    public func setAutoAccept(id: String, _ value: Bool) throws {
        guard var d = device(id: id) else { return }
        d.autoAccept = value
        try upsert(d)
    }

    public func remove(id: String) throws { try write(devices.filter { $0.id != id }) }

    private func write(_ devices: [PairedDevice]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(devices).write(to: url, options: .atomic)
    }
}
