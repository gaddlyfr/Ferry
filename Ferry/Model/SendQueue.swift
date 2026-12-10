import Foundation

/// Pliki czekające na urządzenie, które jest poza siecią.
struct QueuedSend: Codable, Equatable, Sendable {
    var id: UUID
    var peerID: String
    var paths: [String]
    var added: Date
}

/// Kolejka „wyślij, gdy się pojawi” (`~/Library/Application Support/Ferry/queue.json`) — przetrwa ponowne uruchomienie.
@MainActor
final class SendQueue {
    private let url: URL
    private var items: [QueuedSend] = []

    init(directory: URL) {
        url = directory.appending(path: "queue.json")
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder.ferry.decode([QueuedSend].self, from: data) { items = list }
    }

    func items(for peerID: String) -> [QueuedSend] { items.filter { $0.peerID == peerID } }

    /// Ile różnych plików i folderów czeka na urządzenie.
    func count(for peerID: String) -> Int { Set(items(for: peerID).flatMap(\.paths)).count }

    func add(_ urls: [URL], for peerID: String) {
        guard !urls.isEmpty else { return }
        items.append(QueuedSend(id: UUID(), peerID: peerID, paths: urls.map(\.path), added: Date()))
        save()
    }

    /// Zabiera wszystko dla urządzenia (do wysłania). Pliki, których już nie ma, są pomijane.
    func take(_ peerID: String) -> [URL] {
        let taken = items(for: peerID)
        guard !taken.isEmpty else { return [] }
        items.removeAll { $0.peerID == peerID }
        save()
        var seen = Set<String>()
        return taken.flatMap(\.paths).filter { seen.insert($0).inserted && FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    func clear(_ peerID: String) {
        let before = items.count
        items.removeAll { $0.peerID == peerID }
        if items.count != before { save() }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder.ferry.encode(items) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
