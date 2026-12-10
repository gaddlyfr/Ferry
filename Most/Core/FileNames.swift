import Foundation

/// Bezpieczne nazwy odbieranych plików (docs/PROTOCOL.md, 4.1).
enum FileNames {
    static let fallback = "plik"
    private static let forbidden = Set("<>:\"|?*")
    private static let reserved: Set<String> = {
        var names: Set<String> = ["con", "prn", "aux", "nul"]
        for i in 1...9 { names.insert("com\(i)"); names.insert("lpt\(i)") }
        return names
    }()

    /// Ścieżka względna z `/`, bez `..`, znaków niedozwolonych i nazw zastrzeżonych. Nigdy pusta.
    static func sanitize(_ name: String) -> String {
        let parts = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).compactMap { cleanComponent(String($0)) }
        return parts.isEmpty ? fallback : parts.joined(separator: "/")
    }

    static func components(_ sanitized: String) -> [String] {
        sanitized.split(separator: "/").map(String.init)
    }

    private static func cleanComponent(_ raw: String) -> String? {
        var text = String(raw.unicodeScalars.filter { scalar in
            !(scalar.value < 0x20 || scalar.value == 0x7F) && !forbidden.contains(Character(scalar))
        }.map(Character.init))
        while let last = text.last, last == "." || last == " " { text.removeLast() }
        guard !text.isEmpty else { return nil }
        let stem = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
        if reserved.contains(stem.lowercased()) { text = "_" + text }
        if text.count > 200 { text = String(text.prefix(200)) }
        return text
    }

    /// Pierwsza wolna nazwa w katalogu: „a.txt”, „a (1).txt”, „a (2).txt”…
    static func unique(_ name: String, in directory: URL, fileManager: FileManager = .default) -> String {
        guard fileManager.fileExists(atPath: directory.appending(path: name).path) else { return name }
        let (stem, ext) = split(name)
        var index = 1
        while true {
            let candidate = "\(stem) (\(index))\(ext)"
            if !fileManager.fileExists(atPath: directory.appending(path: candidate).path) { return candidate }
            index += 1
        }
    }

    /// „raport.pdf” → („raport”, „.pdf”); „.bashrc” → („.bashrc”, „”).
    static func split(_ name: String) -> (String, String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }
}
