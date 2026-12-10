import CryptoKit
import Foundation

/// Odbiór plików: do `Pobrane/Ferry` (paczki) albo dokładnie pod wskazaną ścieżkę (folder synchronizowany).
/// PROTOCOL 4, 4.1, 6.1 (wznawianie), 6.3 (sync).
final class FileReceiver {
    enum Failure: Error { case code(String) }

    /// Dokąd trafia bieżący plik.
    enum Destination {
        /// Paczka do `directory`, bez nadpisywania (`plik (1).txt`).
        case downloads
        /// Dokładnie ta ścieżka; poprzednia wersja do Kosza; czas modyfikacji jak u nadawcy.
        case exact(URL, modified: Date?)
    }

    static let partialLifetime: TimeInterval = 24 * 3600

    let directory: URL
    let transferID: UUID
    let peerName: String
    private(set) var saved: [URL] = []
    /// Bajty zapisane w tej sesji + już obecne w plikach wznawianych.
    private(set) var totalBytes: Int64 = 0

    /// Pierwszy człon ścieżki w paczce → nazwa po rozwiązaniu konfliktów (folder trafia w całości do jednego miejsca).
    /// Przechowywany między połączeniami dla tej samej paczki (`batch`), żeby wznowienie trafiło do tych samych folderów.
    private(set) var topLevel: [String: String]
    private var current: Current?
    private let fileManager = FileManager.default

    private struct Current {
        var path: String
        var destination: Destination
        var expected: Int64
        var written: Int64
        var temp: URL
        var handle: FileHandle
        var hasher: SHA256
        /// Plik `.ferry-<key>.part` zostaje po przerwaniu (do wznowienia).
        var keepOnAbort: Bool
    }

    init(directory: URL, transferID: UUID, peerName: String, topLevel: [String: String] = [:]) {
        self.directory = directory
        self.transferID = transferID
        self.peerName = peerName
        self.topLevel = topLevel
    }

    /// Klucz wznawiania: 32 znaki hex (PROTOCOL 6.1).
    static func isValidKey(_ key: String?) -> Bool {
        guard let key, key.count == 32 else { return false }
        return key.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// Zaczyna plik. Zwraca, ile bajtów już jest (przy wznawianiu) — nadawca je pomija.
    @discardableResult
    func begin(name: String, size: Int64, key: String? = nil, destination: Destination = .downloads) throws -> Int64 {
        abort()
        let tempDirectory: URL
        switch destination {
        case .downloads: tempDirectory = directory
        case let .exact(url, _): tempDirectory = url.deletingLastPathComponent()
        }
        do {
            try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        } catch {
            throw Failure.code("io")
        }
        let resumable = Self.isValidKey(key)
        let temp = tempDirectory.appending(path: resumable ? ".ferry-\(key!).part" : ".ferry-\(UUID().uuidString).part")
        var hasher = SHA256()
        var existing: Int64 = 0
        if resumable, let attributes = try? fileManager.attributesOfItem(atPath: temp.path),
           let length = (attributes[.size] as? NSNumber)?.int64Value, length <= size {
            existing = length
        }
        if existing == 0 {
            guard fileManager.createFile(atPath: temp.path, contents: nil) else { throw Failure.code("io") }
        }
        guard let handle = try? FileHandle(forUpdating: temp) else { throw Failure.code("io") }
        if existing > 0 {
            // Suma kontrolna obejmuje cały plik — liczymy ją także z części odebranej wcześniej.
            do {
                try handle.seek(toOffset: 0)
                var remaining = existing
                while remaining > 0 {
                    let chunk = try handle.read(upToCount: Int(min(1 << 20, remaining))) ?? Data()
                    guard !chunk.isEmpty else { break }
                    hasher.update(data: chunk)
                    remaining -= Int64(chunk.count)
                }
                existing -= remaining
                try handle.truncate(atOffset: UInt64(existing))
                try handle.seekToEnd()
            } catch {
                try? handle.close()
                throw Failure.code("io")
            }
        }
        totalBytes += existing
        current = Current(path: FileNames.sanitize(name), destination: destination, expected: size, written: existing,
                          temp: temp, handle: handle, hasher: hasher, keepOnAbort: resumable)
        return existing
    }

    func append(_ data: Data) throws {
        guard var file = current else { throw FerryError.protocolViolation("dane bez pliku") }
        guard file.written + Int64(data.count) <= file.expected else { throw FerryError.protocolViolation("za dużo danych") }
        do {
            try file.handle.write(contentsOf: data)
        } catch {
            throw Failure.code("io")
        }
        file.hasher.update(data: data)
        file.written += Int64(data.count)
        totalBytes += Int64(data.count)
        current = file
    }

    /// Sprawdza rozmiar i SHA-256, przenosi plik na miejsce. Zwraca ścieżkę zapisanego pliku.
    @discardableResult
    func finish(sha256: String) throws -> URL {
        guard let file = current else { throw FerryError.protocolViolation("file-end bez pliku") }
        current = nil
        try? file.handle.close()
        let digest = file.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard file.written == file.expected, digest == sha256.lowercased() else {
            try? fileManager.removeItem(at: file.temp)
            throw Failure.code("checksum")
        }
        let target: URL
        switch file.destination {
        case .downloads:
            target = try placeInDownloads(file)
        case let .exact(url, modified):
            if fileManager.fileExists(atPath: url.path) {
                // Poprzednia wersja do Kosza (da się przywrócić); gdy się nie da — nadpisujemy.
                if (try? fileManager.trashItem(at: url, resultingItemURL: nil)) == nil { try? fileManager.removeItem(at: url) }
            }
            do {
                try fileManager.moveItem(at: file.temp, to: url)
            } catch {
                try? fileManager.removeItem(at: file.temp)
                throw Failure.code("io")
            }
            if let modified { try? fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
            target = url
            if !saved.contains(url) { saved.append(url) }
        }
        return target
    }

    private func placeInDownloads(_ file: Current) throws -> URL {
        var parts = FileNames.components(file.path)
        let first = parts.removeFirst()
        let resolved = topLevel[first] ?? FileNames.unique(first, in: directory)
        topLevel[first] = resolved
        var folder = directory.appending(path: resolved)
        var target = folder
        if !parts.isEmpty {
            let last = parts.removeLast()
            for part in parts { folder.append(path: part) }
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                try? fileManager.removeItem(at: file.temp)
                throw Failure.code("io")
            }
            target = folder.appending(path: FileNames.unique(last, in: folder))
        }
        do {
            try fileManager.moveItem(at: file.temp, to: target)
        } catch {
            try? fileManager.removeItem(at: file.temp)
            throw Failure.code("io")
        }
        // W historii pokazujemy najwyższy poziom (folder albo plik), raz.
        let shown = directory.appending(path: resolved)
        if !saved.contains(shown) { saved.append(shown) }
        return target
    }

    /// Przerywa bieżący plik: wznawialny zostaje na dysku, zwykły jest usuwany.
    func abort() {
        guard let file = current else { return }
        current = nil
        try? file.handle.close()
        if !file.keepOnAbort { try? fileManager.removeItem(at: file.temp) }
    }

    /// Usuwa porzucone pliki `.ferry-*.part` starsze niż doba.
    static func removeStalePartials(in directory: URL, now: Date = Date(), fileManager: FileManager = .default) {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(".ferry-") && name.hasSuffix(".part") {
            let url = directory.appending(path: name)
            let modified = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
            if now.timeIntervalSince(modified) > partialLifetime { try? fileManager.removeItem(at: url) }
        }
    }
}

/// Lista plików do wysłania (foldery rozwinięte rekurencyjnie).
enum FileSender {
    struct Item: Equatable {
        let url: URL
        let relativePath: String
        let size: Int64
        var modified: Date = .distantPast

        /// Klucz wznawiania (PROTOCOL 6.1): SHA-256 z `id|ścieżka|rozmiar|czas`, pierwsze 16 bajtów.
        func resumeKey(senderID: String) -> String {
            let text = "\(senderID)|\(relativePath)|\(size)|\(Int64(modified.timeIntervalSince1970 * 1000))"
            return SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        }
    }

    static func collect(_ urls: [URL], fileManager: FileManager = .default) -> [Item] {
        var items: [Item] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey, .contentModificationDateKey]
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            let base = url.lastPathComponent
            if isDirectory.boolValue {
                guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: keys) else { continue }
                var children: [Item] = []
                for case let child as URL in enumerator {
                    guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                          values.isSymbolicLink != true, child.lastPathComponent != ".DS_Store" else { continue }
                    let relative = child.standardizedFileURL.path.dropFirst(url.standardizedFileURL.path.count)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    children.append(Item(url: child, relativePath: base + "/" + relative, size: Int64(values.fileSize ?? 0),
                                         modified: values.contentModificationDate ?? .distantPast))
                }
                items += children.sorted { $0.relativePath < $1.relativePath }
            } else {
                let values = try? url.resourceValues(forKeys: Set(keys))
                items.append(Item(url: url, relativePath: base, size: Int64(values?.fileSize ?? 0),
                                  modified: values?.contentModificationDate ?? .distantPast))
            }
        }
        return items
    }
}
