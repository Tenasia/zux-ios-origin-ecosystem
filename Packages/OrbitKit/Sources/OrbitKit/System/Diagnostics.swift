import Foundation

/// The plain text behind "Copy Diagnostics". Takes only what is safe to share: device names and kinds, never fingerprints,
/// keys or pairing codes. Long hex runs in log lines (a fingerprint or key would be 32+ hex characters) are redacted too.
public enum Diagnostics {
    public static func text(appVersion: String, build: String, os: String, deviceID: String, paired: [PairedDevice], online: Set<String>,
                            port: UInt16?, listenerState: String, path: String, logs: [String], now: Date = Date()) -> String {
        let onlineNames = paired.filter { online.contains($0.id) }.map(\.name)
        var lines = [
            "Orbit \(appVersion) (\(build))",
            "macOS \(os)",
            "Generated \(now.formatted(.iso8601))",
            "This Mac: \(deviceID)",
            "Paired devices (\(paired.count)): " + (paired.isEmpty ? "none" : paired.map { "\($0.name) [\($0.kind.rawValue)]" }.joined(separator: ", ")),
            "Online (\(onlineNames.count)): " + (onlineNames.isEmpty ? "none" : onlineNames.joined(separator: ", ")),
            "Listener: port \(port.map(String.init) ?? "none"), state \(listenerState)",
            "Network path: \(path)",
            "",
            "Last \(logs.count) log lines:",
        ]
        lines += logs.map(redact)
        return lines.joined(separator: "\n")
    }

    static func redact(_ line: String) -> String {
        line.replacing(/[0-9a-fA-F]{32,}/, with: "<redacted>")
    }
}
