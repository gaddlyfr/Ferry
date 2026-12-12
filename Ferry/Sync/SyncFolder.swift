import CryptoKit
import Foundation

/// Przenoszenie do Kosza — w testach podmieniane na zwykłe usuwanie (żeby nie śmiecić w Koszu użytkownika).
enum Trash {
    static var move: (URL) -> Void = { url in
        if (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) == nil { try? FileManager.default.removeItem(at: url) }
    }
}

/// Folder synchronizowany na dysku: skanowanie (z pamięcią sum), bezpieczne ścieżki, usuwanie do Kosza.
final class SyncFolder: @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    /// ścieżka → (rozmiar, czas, sha256): plik niezmieniony nie jest liczony ponownie.
    private var cache: [String: (size: Int64, mtime: Double, sha: String)] = [:]
    private let fileManager = FileManager.default
    private var skippedPaths: Set<String> = []

    /// Pominięte w ostatnim skanie, bo nie dało się ich odczytać: pliki i foldery (z „/” na końcu). Synchronizacja nie traktuje
    /// ich jako usuniętych — wcześniej plik chwilowo zablokowany znikał z listy i mógł zostać usunięty po drugiej stronie.
    var skipped: Set<String> { lock.withLock { skippedPaths } }

    init(root: URL) {
        self.root = root
    }

    /// Pomijane: ukryte, tymczasowe Ferry i Office, pliki systemowe Windows (PROTOCOL 6.3).
    static func isIgnored(_ name: String) -> Bool {
        name.hasPrefix(".") || name.hasPrefix("~$") || name.lowercased() == "thumbs.db" || name.lowercased() == "desktop.ini"
    }

    /// Ścieżka względna → URL w folderze; nil, gdy ścieżka nie jest bezpieczna (po oczyszczeniu wygląda inaczej).
    func url(for path: String) -> URL? {
        let clean = FileNames.sanitize(path)
        guard clean == path, !FileNames.components(path).contains(where: Self.isIgnored) else { return nil }
        return root.appending(path: path)
    }

    func scan() -> [String: SyncEntry] {
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        var result: [String: SyncEntry] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let rootPath = root.standardizedFileURL.path
        var skipped: Set<String> = []
        func relative(_ url: URL) -> String {
            String(url.standardizedFileURL.path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        defer { lock.withLock { skippedPaths = skipped } }
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles], errorHandler: { url, _ in
            // Folder (albo plik), którego nie da się odczytać — nie „usunięty”.
            let path = relative(url)
            if !path.isEmpty { skipped.insert(path + "/") }
            return true
        }) else { return [:] }
        for case let url as URL in enumerator {
            if Self.isIgnored(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                let path = relative(url)
                if !path.isEmpty { skipped.insert(path) }
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let path = relative(url)
            guard FileNames.sanitize(path) == path else { continue } // nazwy, których druga strona nie zapisze
            let size = Int64(values.fileSize ?? 0)
            let mtime = (values.contentModificationDate ?? .distantPast).timeIntervalSince1970
            let sha: String
            lock.lock()
            let cached = cache[path]
            lock.unlock()
            if let cached, cached.size == size, cached.mtime == mtime {
                sha = cached.sha
            } else {
                guard let computed = Self.hash(url) else {
                    if fileManager.fileExists(atPath: url.path) { skipped.insert(path) } // istnieje, ale nieczytelny
                    continue
                }
                sha = computed
                lock.lock()
                cache[path] = (size, mtime, sha)
                lock.unlock()
            }
            result[path] = SyncEntry(path: path, size: size, mtime: mtime, sha256: sha)
        }
        return result
    }

    /// Pliki do pokazania w oknie „Sieć”: ścieżka i rozmiar, bez liczenia sum (szybko), najwyżej `limit`.
    func list(limit: Int = 2000) -> [NetworkGraph.SyncFile] {
        var result: [NetworkGraph.SyncFile] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in enumerator {
            if Self.isIgnored(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let path = String(url.standardizedFileURL.path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            result.append(NetworkGraph.SyncFile(path: path, size: Int64(values.fileSize ?? 0)))
            if result.count >= limit { break }
        }
        return result
    }

    /// Szybki „odcisk” stanu (bez sum): zmienia się, gdy coś dodano, usunięto albo zmieniono.
    /// Skrót stanu folderu (ścieżki, rozmiary, czasy) — tylko do porównania „coś się zmieniło”. Liczony poza wątkiem głównym
    /// (duży folder co 5 s przycinał okno); trzymany jako SHA-256 zamiast całej listy.
    func signature() -> String {
        var parts: [String] = []
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        if let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                parts.append("\(url.path)|\(values.fileSize ?? 0)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
        }
        var hasher = SHA256()
        for part in parts.sorted() { hasher.update(data: Data(part.utf8)); hasher.update(data: Data([0x0A])) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `signature()` w tle (enumeracja dysku nie blokuje okna).
    func backgroundSignature() async -> String {
        await Task.detached(priority: .utility) { self.signature() }.value
    }

    static func hash(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        // Błąd odczytu w połowie = brak sumy (wcześniej powstawała suma z części pliku — fałszywa „zmiana”).
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Plik do Kosza (puste foldery po nim też znikają).
    func delete(_ path: String) {
        guard let url = url(for: path), fileManager.fileExists(atPath: url.path) else { return }
        Trash.move(url)
        var folder = url.deletingLastPathComponent()
        while folder.standardizedFileURL.path.count > root.standardizedFileURL.path.count,
              let items = try? fileManager.contentsOfDirectory(atPath: folder.path), items.allSatisfy({ $0 == ".DS_Store" }) {
            try? fileManager.removeItem(at: folder)
            folder = folder.deletingLastPathComponent()
        }
        lock.lock()
        cache[path] = nil
        lock.unlock()
    }

    /// Zmiana nazwy w folderze (kopia konfliktu).
    func move(_ path: String, to newPath: String) throws {
        guard let from = url(for: path), let to = url(for: newPath) else { throw FerryError.remote(code: "bad-name", message: nil) }
        try fileManager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: to.path) { try? fileManager.removeItem(at: to) }
        try fileManager.moveItem(at: from, to: to)
    }
}
