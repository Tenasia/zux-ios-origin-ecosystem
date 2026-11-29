import Foundation

/// Names arrive from the peer: a trust boundary (PROTOCOL.md §5).
public enum FileName {
    public static let maxBytes = 255

    /// Last path component only, no control or bidi-override characters, no leading dots, at most 255 UTF-8 bytes; empty becomes "file".
    public static func sanitize(_ raw: String) -> String {
        var s = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        s.unicodeScalars.removeAll { $0.properties.generalCategory == .control || (0x202A...0x202E).contains($0.value) }
        s = s.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix(".") { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return "file" }
        let (stem, ext) = split(s)
        return compose(stem, ext)
    }

    /// `name` for 0, otherwise `stem (i).ext`.
    public static func numbered(_ name: String, _ i: Int) -> String {
        guard i > 0 else { return name }
        let (stem, ext) = split(name)
        return compose(stem, " (\(i))" + ext)
    }

    /// (stem, ".ext" or "").
    private static func split(_ name: String) -> (String, String) {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, ext.utf8.count <= 16 else { return (name, "") }
        return (String(name.dropLast(ext.count + 1)), "." + ext)
    }

    /// stem + tail, with the stem shortened (on character boundaries) until the result fits.
    private static func compose(_ stem: String, _ tail: String) -> String {
        var stem = stem
        while stem.utf8.count + tail.utf8.count > maxBytes, !stem.isEmpty { stem.removeLast() }
        return stem + tail
    }
}
