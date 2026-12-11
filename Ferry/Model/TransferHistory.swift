import Foundation

/// Zakończone przesyłanie (historia w `~/Library/Application Support/Ferry/history.json`).
struct HistoryEntry: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var date: Date
    var peerID: String?
    var peerName: String
    var incoming: Bool
    var files: Int
    var bytes: Int64
    var paths: [String]
    var ok: Bool
    var error: String?
    var seconds: Double
    /// Przesyłka w grupie (PROTOCOL 9.6); nil = zwykła.
    var groupID: String?

    var urls: [URL] { paths.map { URL(fileURLWithPath: $0) } }

    /// „zdjecie.png, Folder i 3 więcej”.
    var names: String {
        let names = urls.map(\.lastPathComponent).filter { !$0.isEmpty }
        guard names.count > 3 else { return names.joined(separator: ", ") }
        return String(localized: "\(names.prefix(3).joined(separator: ", ")) i \(names.count - 3) więcej")
    }

    var detail: String {
        var text = date.formatted(.dateTime.day().month(.abbreviated).hour().minute()) + " · "
            + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        if ok, seconds >= 0.5, bytes > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: Int64(Double(bytes) / seconds), countStyle: .file) + "/s"
        }
        return text
    }
}

/// Ostatnie 200 wysłanych i odebranych paczek (najnowsze pierwsze).
@MainActor
final class TransferHistory {
    static let limit = 200
    private let url: URL
    private(set) var all: [HistoryEntry] = []

    init(directory: URL) {
        url = directory.appending(path: "history.json")
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder.ferry.decode([HistoryEntry].self, from: data) {
            all = list
        }
    }

    func add(_ entry: HistoryEntry) {
        all.removeAll { $0.id == entry.id }
        all.insert(entry, at: 0)
        if all.count > Self.limit { all.removeLast(all.count - Self.limit) }
        save()
    }

    func clear() {
        all.removeAll()
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder.ferry.encode(all) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
