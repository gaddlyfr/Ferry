import CryptoKit
import Foundation

/// Odbiór paczki plików do `Pobrane/Ferry` (PROTOCOL 4, 4.1).
final class FileReceiver {
    enum Failure: Error { case code(String) }

    let directory: URL
    let transferID: UUID
    let peerName: String
    private(set) var saved: [URL] = []
    private(set) var totalBytes: Int64 = 0

    /// Pierwszy człon ścieżki w paczce → nazwa po rozwiązaniu konfliktów (żeby folder trafił w całości do jednego miejsca).
    private var topLevel: [String: String] = [:]
    private var current: (path: String, expected: Int64, written: Int64, temp: URL, handle: FileHandle, hasher: SHA256)?
    private let fileManager = FileManager.default

    init(directory: URL, transferID: UUID, peerName: String) {
        self.directory = directory
        self.transferID = transferID
        self.peerName = peerName
    }

    func begin(name: String, size: Int64) throws {
        abort()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appending(path: ".ferry-\(UUID().uuidString).part")
        guard fileManager.createFile(atPath: temp.path, contents: nil), let handle = try? FileHandle(forWritingTo: temp) else {
            throw FerryError.protocolViolation("nie można zapisać")
        }
        current = (FileNames.sanitize(name), size, 0, temp, handle, SHA256())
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
        // Pokazujemy w historii najwyższy poziom (folder albo plik), raz.
        let shown = directory.appending(path: resolved)
        if !saved.contains(shown) { saved.append(shown) }
        return target
    }

    /// Usuwa niedokończony plik tymczasowy.
    func abort() {
        guard let file = current else { return }
        current = nil
        try? file.handle.close()
        try? fileManager.removeItem(at: file.temp)
    }
}

/// Lista plików do wysłania (foldery rozwinięte rekurencyjnie).
enum FileSender {
    struct Item: Equatable {
        let url: URL
        let relativePath: String
        let size: Int64
    }

    static func collect(_ urls: [URL], fileManager: FileManager = .default) -> [Item] {
        var items: [Item] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            let base = url.lastPathComponent
            if isDirectory.boolValue {
                let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
                guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: keys) else { continue }
                var children: [Item] = []
                for case let child as URL in enumerator {
                    guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                          values.isSymbolicLink != true, child.lastPathComponent != ".DS_Store" else { continue }
                    let relative = child.standardizedFileURL.path.dropFirst(url.standardizedFileURL.path.count)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    children.append(Item(url: child, relativePath: base + "/" + relative, size: Int64(values.fileSize ?? 0)))
                }
                items += children.sorted { $0.relativePath < $1.relativePath }
            } else {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                items.append(Item(url: url, relativePath: base, size: Int64(size)))
            }
        }
        return items
    }
}
