import Foundation

public struct PairedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: DeviceKind
    /// Full certificate SHA-256, lowercase hex.
    public var fingerprint: String
    /// Accept incoming drops from this device without asking (default on).
    public var autoAccept: Bool
    /// Play this device's audio on the Mac when it offers a stream (default on).
    public var receiveAudio: Bool
    /// Mixer volume for this device's stream, 0...1.
    public var volume: Double
    /// Show this device's screen in a Mirror window when it offers a stream (default on).
    public var receiveScreen: Bool

    public init(id: String, name: String, kind: DeviceKind, fingerprint: String, autoAccept: Bool = true, receiveAudio: Bool = true, volume: Double = 1, receiveScreen: Bool = true) {
        self.id = id; self.name = name; self.kind = kind; self.fingerprint = fingerprint; self.autoAccept = autoAccept
        self.receiveAudio = receiveAudio; self.volume = volume; self.receiveScreen = receiveScreen
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                  kind: try c.decode(DeviceKind.self, forKey: .kind), fingerprint: try c.decode(String.self, forKey: .fingerprint),
                  autoAccept: try c.decodeIfPresent(Bool.self, forKey: .autoAccept) ?? true,
                  receiveAudio: try c.decodeIfPresent(Bool.self, forKey: .receiveAudio) ?? true,
                  volume: try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1,
                  receiveScreen: try c.decodeIfPresent(Bool.self, forKey: .receiveScreen) ?? true)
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

    public func setReceiveAudio(id: String, _ value: Bool) throws {
        guard var d = device(id: id) else { return }
        d.receiveAudio = value
        try upsert(d)
    }

    public func setReceiveScreen(id: String, _ value: Bool) throws {
        guard var d = device(id: id) else { return }
        d.receiveScreen = value
        try upsert(d)
    }

    public func setVolume(id: String, _ value: Double) throws {
        guard var d = device(id: id) else { return }
        d.volume = min(1, max(0, value))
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
