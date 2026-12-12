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
        return limited(text)
    }

    /// Najwyżej 200 znaków (PROTOCOL 4.1) i 255 bajtów UTF-8 (limit systemu plików Maca — nazwa, która może istnieć na dysku, zostaje bez zmian, więc Ferry Sync nic nie „gubi”), z zachowanym
    /// rozszerzeniem. Wcześniej ucinane w znakach od końca — znikało rozszerzenie, a długa polska nazwa (2 bajty na znak)
    /// kończyła się błędem zapisu. Krótsze nazwy bez zmian.
    static func limited(_ name: String, maxCharacters: Int = 200, maxBytes: Int = 255) -> String {
        guard name.count > maxCharacters || name.utf8.count > maxBytes else { return name }
        var (stem, ext) = split(name)
        if ext.count > 20 { (stem, ext) = (name, "") }
        var result = ""
        var bytes = ext.utf8.count
        for character in stem {
            let size = String(character).utf8.count
            if result.count + 1 + ext.count > maxCharacters || bytes + size > maxBytes { break }
            result.append(character)
            bytes += size
        }
        while let last = result.last, last == "." || last == " " { result.removeLast() }
        return (result.isEmpty ? fallback : result) + ext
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
